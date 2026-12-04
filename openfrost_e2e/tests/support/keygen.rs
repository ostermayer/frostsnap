//! A remote keygen over Nostr, as the app's lobby runs one. The first site hosts the lobby. Every
//! site registers each device it can reach, and the host starts the keygen once all are in.

use super::site::Site;
use super::{identity, Tagged};
use frostsnap_coordinator::Sink;
use frostsnap_core::coordinator::remote_keygen::RemoteKeygenMessage;
use frostsnap_core::device::KeyPurpose;
use frostsnap_core::KeygenId;
use frostsnap_nostr::channel::{ChannelKeys, ChannelSecret, LobbyInvite};
use frostsnap_nostr::keygen::{
    DeviceKind, DeviceRegistration, LobbyChannelMetadata, LobbyClient, LobbyEvent, LobbyHandle,
    ProtocolClient, ProtocolHandle, ResolvedKeygen, SelectedCoordinator,
};
use nostr_sdk::Client;
use std::time::Duration;
use tokio::sync::mpsc;

/// How long the relay takes to hand a new subscription what it already holds.
const SUBSCRIPTION_SETTLES: Duration = Duration::from_secs(1);
/// The site that hosts the lobby.
const HOST: usize = 0;
/// How long the keygen may go without any event before the test gives up.
const QUIET_LIMIT: Duration = Duration::from_secs(60);

enum Event {
    Lobby(LobbyEvent),
    Keygen(RemoteKeygenMessage),
}

impl Sink<LobbyEvent> for Tagged<Event> {
    fn send(&self, event: LobbyEvent) {
        let _ = self.tx.send((self.site, Event::Lobby(event)));
    }
}

impl Sink<RemoteKeygenMessage> for Tagged<Event> {
    fn send(&self, message: RemoteKeygenMessage) {
        let _ = self.tx.send((self.site, Event::Keygen(message)));
    }
}

struct Member {
    client: Client,
    lobby: LobbyHandle,
    resolved: Option<(ResolvedKeygen, ChannelKeys)>,
    all_acked: bool,
    protocol: Option<ProtocolHandle>,
}

/// Runs a keygen for a `purpose` key over every device at every site, with `threshold` of them
/// needed to sign.
pub async fn keygen(
    sites: &mut [Site],
    relay_url: &str,
    key_name: &str,
    purpose: KeyPurpose,
    threshold: u16,
) -> KeygenId {
    let (tx, mut rx) = mpsc::unbounded_channel();
    let secret = ChannelSecret::random(sites[HOST].rng());
    let invite = LobbyInvite {
        secret,
        host: sites[HOST].nostr_keys.public_key().into(),
    };
    let mut members = Vec::new();
    for (i, site) in sites.iter().enumerate() {
        let lobby = join_lobby(site, i, relay_url, &invite, key_name, purpose, &tx);
        members.push(lobby.await);
    }
    tokio::time::sleep(SUBSCRIPTION_SETTLES).await;

    let mut selected = Vec::new();
    for (site, member) in sites.iter().zip(&members) {
        let registrations = site
            .local_devices()
            .into_iter()
            .enumerate()
            .map(|(j, device_id)| DeviceRegistration {
                device_id,
                name: format!("device {j}"),
                // The app registers every device it can reach as a Frostsnap device, third-party
                // signers too, because the lobby has no kind for them yet.
                kind: DeviceKind::Frostsnap,
            })
            .collect();
        let sent = member
            .lobby
            .register_devices(&site.nostr_keys, registrations);
        selected.push(SelectedCoordinator {
            register_event_id: sent.await.unwrap().inner_event_id,
            pubkey: site.nostr_keys.public_key().into(),
        });
    }
    tokio::time::sleep(SUBSCRIPTION_SETTLES).await;
    let host = &sites[HOST].nostr_keys;
    let start = members[HOST].lobby.start_keygen(host, &selected, threshold);
    start.await.unwrap();

    let mut keygen_id = None;
    while !keygen_id.is_some_and(|id| sites.iter().all(|site| site.finalized.contains(&id))) {
        let (i, event) = tokio::time::timeout(QUIET_LIMIT, rx.recv())
            .await
            .expect("the keygen stalled")
            .unwrap();
        let site = &mut sites[i];
        let member = &mut members[i];
        match event {
            Event::Lobby(LobbyEvent::KeygenResolved {
                resolved,
                channel_keys,
            }) if member.resolved.is_none() => {
                keygen_id = Some(resolved.keygen_event_id.into());
                // The host acks by starting the keygen. Everyone else acks the start, as the app
                // does, and no one begins until all have acked.
                if i != HOST {
                    let ack = member
                        .lobby
                        .ack_keygen(&site.nostr_keys, resolved.keygen_event_id);
                    ack.await.unwrap();
                }
                member.resolved = Some((resolved, channel_keys));
            }
            Event::Lobby(LobbyEvent::AllAcked) => member.all_acked = true,
            Event::Keygen(message) => {
                let id = keygen_id.expect("keygen messages come after the keygen starts");
                let sends = site.coordinator.apply_keygen_message(id, message);
                site.route(sends.unwrap());
            }
            Event::Lobby(_) => continue,
        }
        if member.all_acked && member.protocol.is_none() {
            if let Some((resolved, channel_keys)) = member.resolved.clone() {
                let protocol = ProtocolClient::run(
                    member.client.clone(),
                    channel_keys,
                    resolved.keygen_event_id,
                    resolved.allowed_senders(),
                    Tagged::new(i, &tx),
                );
                member.protocol = Some(protocol.await.unwrap());
                site.begin_remote_keygen(resolved.to_begin_keygen(), &resolved.coordinator_ids());
            }
        }
        site.settle();
        publish(site, member.protocol.as_ref()).await;
    }
    for site in sites.iter_mut() {
        site.settle();
    }
    keygen_id.unwrap()
}

async fn join_lobby(
    site: &Site,
    i: usize,
    relay_url: &str,
    invite: &LobbyInvite,
    key_name: &str,
    purpose: KeyPurpose,
    tx: &mpsc::UnboundedSender<(usize, Event)>,
) -> Member {
    let client = Client::builder().build();
    client.add_relay(relay_url).await.unwrap();
    client.connect().await;
    let lobby_client = LobbyClient::new(invite.clone());
    let creation = match i {
        HOST => {
            let metadata = LobbyChannelMetadata {
                key_name: key_name.into(),
                purpose,
            };
            let event = lobby_client.build_creation_event(&site.nostr_keys, &metadata);
            Some(event.await.unwrap())
        }
        _ => None,
    };
    let me = identity(&site.nostr_keys, &format!("site {i}"));
    let lobby = lobby_client.run(client.clone(), me, creation, Tagged::new(i, tx));
    Member {
        client,
        lobby: lobby.await.unwrap(),
        resolved: None,
        all_acked: false,
        protocol: None,
    }
}

/// Carries the site's keygen messages to the other coordinators over Nostr.
async fn publish(site: &mut Site, protocol: Option<&ProtocolHandle>) {
    for (_, from, payload) in std::mem::take(&mut site.broadcasts) {
        let protocol = protocol.expect("a site broadcasts only once its keygen started");
        let sent = protocol.send_keygen_payload(&site.nostr_keys, from, payload);
        sent.await.unwrap();
    }
}
