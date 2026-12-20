use super::*;
use common::TEST_ENCRYPTION_KEY;
use frostsnap_core::{message::signing::CoordinatorSigning, DeviceId, SignSessionId};

fn sign(w: &mut Wallet, id: DeviceId, session: SignSessionId) -> DeviceSigning {
    let request = w
        .core
        .request_device_sign(session, id, TEST_ENCRYPTION_KEY)
        .unwrap();
    let reply = w.deliver(
        id,
        CoordinatorSigning::RequestSign(Box::new(request.request_sign)),
    );
    w.core
        .recv_device_message(id, reply.clone().into())
        .unwrap();
    reply
}

fn check_replay(w: &mut Wallet, id: DeviceId, reply: &DeviceSigning) {
    let before = w.core.clone();
    let events = w
        .core
        .recv_device_message(id, reply.clone().into())
        .unwrap();
    assert!(events.is_empty());
    assert!(w.core == before);
}

fn restore(w: &mut Wallet, mut log: FrostCoordinator) {
    let config = bincode::config::standard();
    let bytes = bincode::encode_to_vec(w.core.generation_state().unwrap(), config).unwrap();
    let (state, used) = bincode::decode_from_slice(&bytes, config).unwrap();
    assert_eq!(used, bytes.len());
    log.restore_generation_state(GenerationState::default());
    for entry in w.core.take_staged_mutations() {
        log.apply_mutation(entry.mutation);
    }
    log.restore_generation_state(state);
    w.core = log;
}

#[test]
fn finished_replay_checks_every_share_and_the_selected_device_after_restore() {
    let mut w = Wallet::new(2);
    w.sync(2);
    w.core.take_staged_mutations();
    let log = w.core.clone();
    let a = w.id();
    let b = *w.signers.keys().next_back().unwrap();
    let session = w.start(2);
    let first = sign(&mut w, a, session);
    let second = sign(&mut w, b, session);
    restore(&mut w, log);
    assert!(w.core.finished_signing_sessions().contains_key(&session));
    check_sender(&mut w, b, &first);
    let before = w.core.clone();
    check_conflict(&mut w, a, first.clone());
    assert!(w.core == before);
    check_replay(&mut w, a, &first);
    check_replay(&mut w, b, &second);
    w.core.forget_finished_sign_session(session).unwrap();
    assert!(w.core.recv_device_message(a, first.into()).is_err());
}

fn check_sender(w: &mut Wallet, b: DeviceId, first: &DeviceSigning) {
    let unknown = DeviceId([9; 33]);
    w.core
        .record_signer_protocol(unknown, SignerProtocol::OpenFrostGenerations)
        .unwrap();
    let before = w.core.clone();
    assert!(w
        .core
        .recv_device_message(unknown, first.clone().into())
        .is_err());
    assert!(w.core.recv_device_message(b, first.clone().into()).is_err());
    assert!(w.core == before);
}

fn check_conflict(w: &mut Wallet, id: DeviceId, mut reply: DeviceSigning) {
    let DeviceSigning::SignatureShare {
        signature_shares, ..
    } = &mut reply
    else {
        panic!("expected shares");
    };
    assert_ne!(signature_shares[0], signature_shares[1]);
    signature_shares[1] = signature_shares[0];
    assert!(w.core.recv_device_message(id, reply.into()).is_err());
}
