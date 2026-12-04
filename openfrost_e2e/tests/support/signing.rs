//! Remote signing over the wallet's Nostr channel, as the app runs it. The first site asks, each
//! site offers nonces for its chosen devices, and each site signs with them once the round is
//! confirmed.

use super::site::Site;
use super::{identity, Tagged};
use frostsnap_coordinator::Sink;
use frostsnap_core::coordinator::remote_signing::combine_signatures;
use frostsnap_core::coordinator::signing::RemoteSignSessionId;
use frostsnap_core::coordinator::{
    KeyContext, ParticipantBinonces, ParticipantSignatureShares, RemoteSignRandomness,
};
use frostsnap_core::schnorr_fun::Signature;
use frostsnap_core::test::TEST_ENCRYPTION_KEY;
use frostsnap_core::{AccessStructureRef, DeviceId, SignSessionId, WireSignTask};
use frostsnap_nostr::{
    ChannelClient, ChannelEvent, ChannelHandle, ChannelInitData, EventId, ParticipantShares,
    SigningEvent,
};
use nostr_sdk::Client;
use std::collections::BTreeMap;
use std::time::Duration;
use tokio::sync::mpsc;

/// The app's settling window, shortened so a round confirms quickly.
const SETTLING_WINDOW: Duration = Duration::from_millis(400);
const SUBSCRIPTION_SETTLES: Duration = Duration::from_millis(500);
/// How long a round may go without the event the test waits for. Keygen and signing are CPU work,
/// and a busy machine stretches them.
const EVENT_LIMIT: Duration = Duration::from_secs(60);

impl Sink<ChannelEvent> for Tagged<ChannelEvent> {
    fn send(&self, event: ChannelEvent) {
        let _ = self.tx.send((self.site, event));
    }
}

/// A signing round as one site confirmed the round.
#[derive(Clone)]
struct Round {
    session_id: SignSessionId,
    binonces: Vec<ParticipantBinonces>,
    randomness: RemoteSignRandomness,
    offer_ids: Vec<EventId>,
}

/// The wallet's channel, joined by every site.
pub struct WalletChannel {
    access: AccessStructureRef,
    key_context: KeyContext,
    handles: Vec<ChannelHandle>,
    events: mpsc::UnboundedReceiver<(usize, ChannelEvent)>,
    rounds: u8,
}

impl WalletChannel {
    /// The first site creates the channel and the others join the channel.
    pub async fn open(sites: &[Site], relay_url: &str, access: AccessStructureRef) -> Self {
        let init_data = channel_init(sites, access);
        let key_context = init_data.key_context();
        let (tx, events) = mpsc::unbounded_channel();
        let mut handles = Vec::new();
        for (i, site) in sites.iter().enumerate() {
            let init = (i == 0).then(|| init_data.clone());
            let owners = init_data.participants.clone();
            handles.push(join(site, i, relay_url, &key_context, init, owners, &tx).await);
        }
        tokio::time::sleep(SUBSCRIPTION_SETTLES).await;
        WalletChannel {
            access,
            key_context,
            handles,
            events,
            rounds: 0,
        }
    }

    /// Signs `task` with `signers`, each a site and one of its devices. Returns the signatures
    /// the first site combined from the shares that came over Nostr.
    pub async fn sign(
        &mut self,
        sites: &mut [Site],
        signers: &[(usize, DeviceId)],
        task: WireSignTask,
    ) -> Vec<Signature> {
        self.rounds += 1;
        // Each coordinator keeps its own reservations, so one id per round is enough.
        let reservation = RemoteSignSessionId::new([self.rounds; 32]);
        let mut by_site = BTreeMap::<usize, Vec<DeviceId>>::new();
        for &(i, device) in signers {
            by_site.entry(i).or_default().push(device);
        }

        let asked =
            self.handles[0].send_sign_request(&sites[0].nostr_keys, task.clone(), "".into());
        let request_id = asked.await.unwrap();
        for (&i, devices) in &by_site {
            let binonces = devices
                .iter()
                .map(|&device| {
                    let offer = sites[i].coordinator.offer_to_sign(
                        reservation,
                        self.access,
                        task.clone(),
                        device,
                    );
                    offer.expect("the device has nonces").participant_binonces
                })
                .collect();
            let sent = self.handles[i].send_sign_offer(&sites[i].nostr_keys, request_id, binonces);
            sent.await.unwrap();
        }

        // Every site settles the round on its own, and all must settle it the same way.
        let rounds = self.confirmations(request_id, sites.len()).await;
        let round = rounds[0].clone();
        for other in &rounds[1..] {
            assert_eq!(
                other.session_id, round.session_id,
                "the sites agree on the round"
            );
            assert_eq!(
                other.offer_ids, round.offer_ids,
                "the sites agree on the offers"
            );
        }
        assert_eq!(
            round.binonces.len(),
            signers.len(),
            "every chosen device made the round"
        );

        for (&i, devices) in &by_site {
            let site = &mut sites[i];
            let Round {
                session_id,
                binonces,
                randomness,
                offer_ids,
            } = &rounds[i];
            for &device in devices {
                let request = site.coordinator.sign_with_nonce_reservation(
                    reservation,
                    device,
                    binonces,
                    randomness,
                    TEST_ENCRYPTION_KEY,
                );
                site.route(request.expect("the confirmed round can be signed"));
            }
            site.run_until("its devices sign", |site| {
                let signed = site.shares.iter().filter(|(id, _)| id == session_id);
                signed.count() == devices.len()
            });
            let shares = site.shares.iter().filter(|(id, _)| id == session_id);
            for (_, shares) in shares.cloned().collect::<Vec<_>>() {
                let keys = &site.nostr_keys;
                let sent =
                    self.handles[i].send_sign_partial(keys, request_id, offer_ids.clone(), shares);
                sent.await.unwrap();
            }
        }

        let partials = self.partials(request_id, sites.len(), signers.len()).await;
        let received: Vec<_> = partials[0].iter().collect();
        let combined = combine_signatures(
            task,
            &self.key_context,
            &round.binonces,
            &round.randomness,
            &received,
        );
        combined
            .expect("the shares combine")
            .into_iter()
            .map(|signature| signature.into_decoded().unwrap())
            .collect()
    }

    /// Each site's confirmation of the round for `request_id`, in site order.
    async fn confirmations(&mut self, request_id: EventId, sites: usize) -> Vec<Round> {
        let mut rounds = BTreeMap::new();
        while rounds.len() < sites {
            if let (
                i,
                SigningEvent::RoundConfirmed {
                    request_id: id,
                    session_id,
                    subset,
                    randomness,
                    ..
                },
            ) = self.next().await
            {
                if id == request_id {
                    let offer_ids = subset.iter().map(|entry| entry.event_id).collect();
                    let binonces = subset.into_iter().flat_map(|entry| entry.binonces);
                    rounds.entry(i).or_insert(Round {
                        session_id,
                        binonces: binonces.collect(),
                        randomness,
                        offer_ids,
                    });
                }
            }
        }
        rounds.into_values().collect()
    }

    /// The signature shares for `request_id` that each site received, once every site has all
    /// `count` shares.
    async fn partials(
        &mut self,
        request_id: EventId,
        sites: usize,
        count: usize,
    ) -> Vec<Vec<ParticipantSignatureShares>> {
        let mut received = vec![Vec::new(); sites];
        while received.iter().any(|shares| shares.len() < count) {
            if let (
                i,
                SigningEvent::Partial {
                    request_id: id,
                    signature_shares,
                    ..
                },
            ) = self.next().await
            {
                if id == request_id {
                    received[i].push(signature_shares);
                }
            }
        }
        received
    }

    /// The next signing event any site saw.
    async fn next(&mut self) -> (usize, SigningEvent) {
        loop {
            let (i, event) = tokio::time::timeout(EVENT_LIMIT, self.events.recv())
                .await
                .expect("the signing round stalled")
                .unwrap();
            if let ChannelEvent::Signing { event, .. } = event {
                return (i, event);
            }
        }
    }
}

/// The wallet's channel as its creator publishes it: the wallet's key, and which shares belong
/// to which site.
fn channel_init(sites: &[Site], access: AccessStructureRef) -> ChannelInitData {
    // Each app knows only its own devices' shares, so each site says which shares are its own.
    let participants = sites
        .iter()
        .map(|site| {
            let structure = site.coordinator.get_access_structure(access).unwrap();
            ParticipantShares {
                pubkey: site.nostr_keys.public_key().into(),
                share_indices: structure.device_to_share_indicies().into_values().collect(),
            }
        })
        .collect();
    let key = sites[0].coordinator.get_frost_key(access.key_id).unwrap();
    let root_shared_key = key
        .complete_key
        .root_shared_key(access.access_structure_id, TEST_ENCRYPTION_KEY)
        .unwrap();
    ChannelInitData {
        key_name: key.key_name.clone(),
        purpose: key.purpose,
        root_shared_key,
        participants,
    }
}

async fn join(
    site: &Site,
    i: usize,
    relay_url: &str,
    key_context: &KeyContext,
    init: Option<ChannelInitData>,
    owners: Vec<ParticipantShares>,
    tx: &mpsc::UnboundedSender<(usize, ChannelEvent)>,
) -> ChannelHandle {
    let client = Client::builder().build();
    client.add_relay(relay_url).await.unwrap();
    client.connect().await;
    // Every member knows who owns which share from the keygen, as in the app.
    let channel = ChannelClient::new(key_context.clone(), init)
        .with_share_owners(owners)
        .with_settling_window(SETTLING_WINDOW);
    let me = identity(&site.nostr_keys, &format!("site {i}"));
    channel.run(client, Tagged::new(i, tx), me).await.unwrap()
}
