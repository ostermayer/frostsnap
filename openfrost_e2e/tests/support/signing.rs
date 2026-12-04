//! Remote signing over the wallet's Nostr channel, as the app runs it. The first site asks, each
//! site offers nonces for its chosen devices, and each site signs with them once the round is
//! confirmed.

use super::site::Site;
use super::{identity, Tagged};
use frostsnap_coordinator::Sink;
use frostsnap_core::coordinator::remote_signing::combine_signatures;
use frostsnap_core::coordinator::signing::RemoteSignSessionId;
use frostsnap_core::coordinator::{KeyContext, ParticipantSignatureShares};
use frostsnap_core::schnorr_fun::Signature;
use frostsnap_core::test::TEST_ENCRYPTION_KEY;
use frostsnap_core::{AccessStructureRef, DeviceId, WireSignTask};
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
const EVENT_LIMIT: Duration = Duration::from_secs(30);

impl Sink<ChannelEvent> for Tagged<ChannelEvent> {
    fn send(&self, event: ChannelEvent) {
        let _ = self.tx.try_send((self.site, event));
    }
}

/// The wallet's channel, joined by every site.
pub struct WalletChannel {
    access: AccessStructureRef,
    key_context: KeyContext,
    handles: Vec<ChannelHandle>,
    events: mpsc::Receiver<(usize, ChannelEvent)>,
    rounds: u8,
}

impl WalletChannel {
    /// The first site creates the channel and the others join it.
    pub async fn open(sites: &[Site], relay_url: &str, access: AccessStructureRef) -> Self {
        let init = channel_init(sites, access);
        let key_context = init.key_context();
        let (tx, events) = mpsc::channel(1024);
        let mut handles = Vec::new();
        for (i, site) in sites.iter().enumerate() {
            let init = (i == 0).then(|| init.clone());
            handles.push(join(site, i, relay_url, &key_context, init, &tx).await);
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

        let (session_id, offer_ids, binonces, randomness) = loop {
            if let (
                _,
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
                    let offers = subset
                        .iter()
                        .map(|entry| entry.event_id)
                        .collect::<Vec<_>>();
                    let binonces = subset.into_iter().flat_map(|entry| entry.binonces);
                    break (session_id, offers, binonces.collect::<Vec<_>>(), randomness);
                }
            }
        };
        assert_eq!(
            binonces.len(),
            signers.len(),
            "every chosen device made the round"
        );

        for (&i, devices) in &by_site {
            let site = &mut sites[i];
            for &device in devices {
                let request = site.coordinator.sign_with_nonce_reservation(
                    reservation,
                    device,
                    &binonces,
                    &randomness,
                    TEST_ENCRYPTION_KEY,
                );
                site.route(request.expect("the confirmed round can be signed"));
            }
            site.run_until("its devices sign", |site| {
                let signed = site.shares.iter().filter(|(id, _)| *id == session_id);
                signed.count() == devices.len()
            });
            let shares = site.shares.iter().filter(|(id, _)| *id == session_id);
            for (_, shares) in shares.cloned().collect::<Vec<_>>() {
                let keys = &site.nostr_keys;
                let sent =
                    self.handles[i].send_sign_partial(keys, request_id, offer_ids.clone(), shares);
                sent.await.unwrap();
            }
        }

        let received = self.partials_at_first_site(request_id, signers.len()).await;
        let received: Vec<_> = received.iter().collect();
        let combined =
            combine_signatures(task, &self.key_context, &binonces, &randomness, &received);
        combined
            .expect("the shares combine")
            .into_iter()
            .map(|signature| signature.into_decoded().unwrap())
            .collect()
    }

    async fn partials_at_first_site(
        &mut self,
        request_id: EventId,
        count: usize,
    ) -> Vec<ParticipantSignatureShares> {
        let mut received = Vec::new();
        while received.len() < count {
            if let (
                0,
                SigningEvent::Partial {
                    request_id: id,
                    signature_shares,
                    ..
                },
            ) = self.next().await
            {
                if id == request_id {
                    received.push(signature_shares);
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
    tx: &mpsc::Sender<(usize, ChannelEvent)>,
) -> ChannelHandle {
    let client = Client::builder().build();
    client.add_relay(relay_url).await.unwrap();
    client.connect().await;
    let channel =
        ChannelClient::new(key_context.clone(), init).with_settling_window(SETTLING_WINDOW);
    let me = identity(&site.nostr_keys, &format!("site {i}"));
    channel.run(client, Tagged::new(i, tx), me).await.unwrap()
}
