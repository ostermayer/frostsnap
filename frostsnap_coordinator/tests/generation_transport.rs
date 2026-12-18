pub mod fake_ports;

use fake_ports::{FakeDevice, FakePorts};
use frostsnap_comms::{
    signer_protocol::{
        SignerAnnouncement, SIGNER_PROTOCOL_OPENFROST_GENERATIONS, SUPPORTED_SIGNER_PROTOCOLS,
    },
    CoordinatorSendBody, CoordinatorSendMessage, Destination, DeviceSendBody,
};
use frostsnap_coordinator::{
    nonce_replenish::NonceReplenishProtocol,
    persist::{Persist, TakeStaged},
    PortDesc, UiProtocol, UsbSerialManager,
};
use frostsnap_core::{
    coordinator::{generations::*, *},
    device::{DevicePrf, DeviceToUserMessage, FrostSigner, KeyPurpose, NonceMode},
    device_nonces::GENERATION_SLOTS,
    message::{signing::*, CoordinatorToDeviceMessage, DeviceSend},
    DeviceId, SymmetricKey, WireSignTask,
};
use rand::{rngs::StdRng, SeedableRng};
use sha2::{Digest, Sha256};
use std::collections::VecDeque;

const KEY: SymmetricKey = SymmetricKey([42; 32]);
struct TestPrf;

impl DevicePrf for TestPrf {
    fn prf(&mut self, parts: &[&[u8]]) -> [u8; 32] {
        let mut h = Sha256::new();
        for part in parts {
            h.update(part);
        }
        h.finalize().into()
    }
}

fn connection(id: DeviceId) -> (UsbSerialManager, FakePorts) {
    let ports = FakePorts::default();
    let announcement = SignerAnnouncement {
        protocol: SIGNER_PROTOCOL_OPENFROST_GENERATIONS,
        maker: "Acme".into(),
        model: "S2".into(),
        software_version: "1".into(),
    };
    let device = FakeDevice {
        id,
        says_first: vec![DeviceSendBody::AnnounceSigner(announcement)],
        says_after_ack: vec![DeviceSendBody::NeedName],
    };
    let port = PortDesc {
        id: "usb".into(),
        vid: 0x1209,
        pid: 1,
        product: Some("FROST Signer".into()),
    };
    ports.plug(port, vec![device]);
    (
        UsbSerialManager::new(Box::new(ports.clone()))
            .with_signer_protocols(SUPPORTED_SIGNER_PROTOCOLS),
        ports,
    )
}

fn is_open(body: &Option<CoordinatorSendBody>) -> bool {
    matches!(
        body,
        Some(CoordinatorSendBody::Core(
            CoordinatorToDeviceMessage::Signing(CoordinatorSigning::OpenNonceStreams(_))
        ))
    )
}

#[test]
fn usb_filters_legacy_opens_even_if_they_were_queued_before_the_announcement() {
    let id = DeviceId([7; 33]);
    let (mut manager, ports) = connection(id);
    for _ in 0..10 {
        manager.poll_ports();
    }
    assert!(ports
        .received("usb")
        .iter()
        .any(|b| matches!(b, Some(CoordinatorSendBody::AnnounceAck))));
    for target_destinations in [Destination::from([id]), Destination::All] {
        manager.usb_sender().send(CoordinatorSendMessage {
            target_destinations,
            message_body: CoordinatorSendBody::Core(OpenNonceStreams { streams: vec![] }.into()),
        });
    }
    for _ in 0..10 {
        manager.poll_ports();
    }
    assert!(!ports.received("usb").iter().any(is_open));
}

#[path = "generation_transport/pair.rs"]
mod pair;
use pair::Pair;

fn start(p: &mut Pair) -> (frostsnap_core::SignSessionId, RequestDeviceSign) {
    let access = p
        .core
        .iter_access_structures()
        .next()
        .unwrap()
        .access_structure_ref();
    let task = WireSignTask::Test {
        message: "test".into(),
    };
    let session = p
        .core
        .start_sign(access, task, &[p.id].into(), &mut p.rng)
        .unwrap();
    let req = p.core.try_request_device_sign(session, p.id, KEY).unwrap();
    p.restart_wallet();
    assert_eq!(
        p.core.session_generation(session, p.id),
        p.core.generation(p.id)
    );
    assert_eq!(
        p.core.try_request_device_sign(session, p.id, KEY).unwrap(),
        req
    );
    (session, req)
}

#[test]
fn announced_signer_syncs_and_signs_through_the_coordinator() {
    let mut p = Pair::connect();
    p.keygen();
    p.sync();
    let (session, req) = start(&mut p);
    p.sign(req);
    assert_eq!(
        p.core.finished_signing_sessions()[&session]
            .signatures
            .len(),
        1
    );
}

#[test]
fn mixed_versions_send_one_sync_and_only_legacy_opens() {
    let mut pair = Pair::connect();
    let legacy = DeviceId([8; 33]);
    let mut protocol = NonceReplenishProtocol::for_signers(
        &mut pair.core,
        [pair.id, legacy].into(),
        4,
        1,
        &mut pair.rng,
        (),
    )
    .unwrap();
    let messages = protocol.poll_with_coordinator(&mut pair.core).unwrap();
    assert_eq!(messages.len(), 2);
    for message in messages {
        check_target(message, legacy, pair.id);
    }
    assert!(protocol.poll().is_empty());
}

fn check_target(message: CoordinatorSendMessage, legacy: DeviceId, modern: DeviceId) {
    let CoordinatorSendBody::Core(CoordinatorToDeviceMessage::Signing(body)) = message.message_body
    else {
        panic!()
    };
    let expected = match body {
        CoordinatorSigning::OpenNonceStreams(open) => {
            assert_eq!(open.streams.len(), 1);
            legacy
        }
        CoordinatorSigning::SyncNonceStreams(_) => modern,
        _ => panic!(),
    };
    let Destination::Particular(ids) = message.target_destinations else {
        panic!()
    };
    assert_eq!(ids, [expected].into());
}

#[test]
fn app_accepts_v1_only() {
    use frostsnap_comms::signer_protocol::SIGNER_PROTOCOL_V1;
    let (manager, ports) = connection(DeviceId([7; 33]));
    let mut manager = manager.with_signer_protocols(&[SIGNER_PROTOCOL_V1]);
    for _ in 0..10 {
        assert!(manager.poll_ports().is_empty());
    }
    assert!(!ports
        .received("usb")
        .iter()
        .any(|b| matches!(b, Some(CoordinatorSendBody::AnnounceAck))));
}

#[test]
fn app_bridge_keeps_its_device_set() {
    fn mirror(
        state: frostsnap_coordinator::nonce_replenish::NonceReplenishState,
    ) -> std::collections::HashSet<DeviceId> {
        state.devices
    }
    let _ = mirror;
}

fn ack_count(ports: &FakePorts) -> usize {
    ports
        .received("usb")
        .iter()
        .filter(|b| matches!(b, Some(CoordinatorSendBody::AnnounceAck)))
        .count()
}

#[test]
fn downgrade_is_reported_before_acknowledgement() {
    let id = DeviceId([7; 33]);
    let (mut manager, ports) = connection(id);
    let mut core = FrostCoordinator::new();
    for _ in 0..10 {
        manager.poll_with_coordinator(&mut core).unwrap();
    }
    let announcement = SignerAnnouncement {
        protocol: frostsnap_comms::signer_protocol::SIGNER_PROTOCOL_V1,
        maker: "Acme".into(),
        model: "S1".into(),
        software_version: "1".into(),
    };
    ports.say("usb", id, DeviceSendBody::AnnounceSigner(announcement));
    let mut events = vec![];
    for _ in 0..10 {
        events.extend(manager.poll_with_coordinator(&mut core).unwrap());
    }
    assert!(manager.identity_for_device(id).is_none());
    assert_eq!(ack_count(&ports), 1);
    use frostsnap_coordinator::DeviceChange::*;
    assert!(
        matches!(events.as_slice(), [Disconnected { id: first }, ProtocolRejected { id: second, .. }] if *first == id && *second == id)
    );
}

#[path = "generation_transport/retry.rs"]
mod retry;

#[path = "generation_transport/cancel.rs"]
mod cancel;

#[path = "generation_transport/plain.rs"]
mod plain;

#[path = "generation_transport/dispatch.rs"]
mod dispatch;
