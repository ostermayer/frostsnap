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

fn malformed_windows(reply: &DeviceSigning) -> Vec<DeviceSigning> {
    let mut variants = Vec::new();
    let DeviceSigning::SignatureShare {
        replenish_nonces: Some(original),
        ..
    } = reply
    else {
        panic!("expected replenishment");
    };
    let mut stream = original.clone();
    stream.stream_id.0[0] ^= 1;
    let mut index = original.clone();
    index.index += 1;
    let mut short = original.clone();
    short.nonces.pop_back().unwrap();
    for replacement in [None, Some(stream), Some(index), Some(short)] {
        let mut bad = reply.clone();
        let DeviceSigning::SignatureShare {
            replenish_nonces, ..
        } = &mut bad
        else {
            unreachable!();
        };
        *replenish_nonces = replacement;
        variants.push(bad);
    }
    variants
}

fn check_windows(w: &mut Wallet, id: DeviceId, reply: &DeviceSigning) {
    let before = w.core.clone();
    for bad in malformed_windows(reply) {
        assert!(w.core.recv_device_message(id, bad.into()).is_err());
        assert!(w.core == before);
    }
    check_replay(w, id, reply);
}

#[test]
fn active_replay_checks_the_original_window() {
    let mut w = Wallet::new(2);
    w.sync(2);
    let id = w.id();
    let session = w.start(2);
    let reply = sign(&mut w, id, session);
    check_windows(&mut w, id, &reply);
}

#[test]
fn finished_replay_checks_the_original_window_after_the_stream_moves() {
    let mut w = Wallet::new(1);
    w.sync(2);
    let id = w.id();
    let session = w.start(2);
    let reply = sign(&mut w, id, session);
    let next = w.start(1);
    sign(&mut w, id, next);
    check_windows(&mut w, id, &reply);
}
