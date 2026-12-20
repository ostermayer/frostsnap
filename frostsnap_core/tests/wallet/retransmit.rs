use super::*;
use common::TEST_ENCRYPTION_KEY;
use frostsnap_core::{
    message::signing::{CoordinatorSigning, GenerationNonces},
    DeviceId, SignSessionId,
};

fn send(w: &mut Wallet, id: DeviceId, session: SignSessionId) -> CoordinatorSigning {
    let req = w
        .core
        .request_device_sign(session, id, TEST_ENCRYPTION_KEY)
        .unwrap();
    CoordinatorSigning::RequestSign(Box::new(req.request_sign))
}

fn rotate_and_refuse(w: &mut Wallet, id: DeviceId, req: CoordinatorSigning) -> GenerationNonces {
    w.signers
        .get_mut(&id)
        .unwrap()
        .open_generation(&mut w.rng)
        .unwrap();
    let DeviceSigning::GenerationNonces(reply) = w.deliver(id, req) else {
        panic!("expected refusal");
    };
    assert!(reply.refused.is_some());
    reply
}

#[test]
fn delayed_first_refusal_does_not_supersede_the_next_session() {
    let mut w = Wallet::new(2);
    w.sync(1);
    let a = w.id();
    let b = *w.signers.keys().next_back().unwrap();
    let x = w.start(1);
    let y = w.start(1);
    let ax = send(&mut w, a, x);
    let bx = send(&mut w, b, x);
    let by = send(&mut w, b, y);
    let rx = rotate_and_refuse(&mut w, b, bx);
    let ry = rotate_and_refuse(&mut w, b, by);
    let second = ry.generation;
    send(&mut w, b, x);
    let abandon = rotate_and_refuse(&mut w, a, ax);
    w.core.recv_generation_refusal(a, abandon).unwrap();
    assert!(w.core.get_sign_session(x).is_none());
    assert!(w.core.get_sign_session(y).is_none());
    assert_eq!(
        w.core.recv_generation_refusal(b, rx),
        Ok(GenerationEffect::Applied)
    );
    assert_eq!(
        w.core.recv_generation_refusal(b, ry),
        Ok(GenerationEffect::Applied)
    );
    assert_eq!(w.core.generation(b), Some(second));
}

#[test]
fn a_delayed_refusal_cannot_borrow_an_order_after_a_live_hello() {
    let mut w = Wallet::new(2);
    w.sync(1);
    let id = w.id();
    let session = w.start(1);
    let request = w.request(session);
    w.request(session);
    let share = w.answer(request);
    let mut delayed = w.snapshot();
    delayed.refused = Some(session);
    let hello = w.snapshot();
    w.hello(HelloSource::Live, hello);
    w.request(session);
    w.core.recv_device_message(id, share).unwrap();
    assert_eq!(
        w.core.recv_generation_refusal(id, delayed.clone()),
        Ok(GenerationEffect::Ignored)
    );
    assert!(w.core.get_sign_session(session).is_some());
    assert_eq!(
        w.core.recv_generation_refusal(id, delayed),
        Ok(GenerationEffect::Ignored)
    );
    assert!(w.core.get_sign_session(session).is_some());
}

#[test]
fn many_resends_keep_the_first_order_and_leave_the_counter_unchanged() {
    const RESENDS: usize = 256;
    let mut w = Wallet::new(1);
    let id = w.id();
    w.sync(1);
    let session = w.start(1);
    let first = w.request(session);
    let mut once = w.core.clone();
    for _ in 0..RESENDS {
        assert!(w.request(session) == first);
    }
    let unchanged = w.core == once;
    // Probe the issued counter with the next ticket after freeing the stream.
    w.core.cancel_sign_session(session);
    once.cancel_sign_session(session);
    assert_eq!(
        w.core.sync_nonce_streams(id, 1).unwrap(),
        once.sync_nonce_streams(id, 1).unwrap()
    );
    assert!(unchanged);
}

#[test]
fn a_resend_does_not_give_a_refusal_priority_over_an_intervening_hello() {
    let mut w = Wallet::new(1);
    w.sync(1);
    let id = w.id();
    let session = w.start(1);
    send(&mut w, id, session);
    let live = w.snapshot();
    let generation = live.generation;
    w.hello(HelloSource::Live, live);
    let retry = send(&mut w, id, session);
    let refused = rotate_and_refuse(&mut w, id, retry);
    assert_eq!(
        w.core.recv_generation_refusal(id, refused),
        Ok(GenerationEffect::Ignored)
    );
    assert_eq!(w.core.generation(id), Some(generation));
    assert!(w.core.get_sign_session(session).is_none());
}

#[test]
fn refusal_after_completion_leaves_the_finished_session_intact() {
    let mut w = Wallet::new(1);
    w.sync(1);
    let id = w.id();
    let session = w.start(1);
    let first = send(&mut w, id, session);
    let retry = send(&mut w, id, session);
    let answer = w.deliver(id, first);
    w.core.recv_device_message(id, answer.into()).unwrap();
    assert!(w.core.finished_signing_sessions().contains_key(&session));
    let refused = rotate_and_refuse(&mut w, id, retry);
    let before = w.core.clone();
    assert_eq!(
        w.core.recv_generation_refusal(id, refused.clone()),
        Ok(GenerationEffect::Ignored)
    );
    let mut malformed = refused;
    malformed.segments.clear();
    assert_eq!(
        w.core.recv_generation_refusal(id, malformed),
        Err(GenerationError::InvalidReply)
    );
    assert!(w.core == before);
}

fn receive_twice(w: &mut Wallet, id: DeviceId, first: DeviceSigning, second: DeviceSigning) {
    let bytes =
        |msg: &DeviceSigning| bincode::encode_to_vec(msg, bincode::config::standard()).unwrap();
    assert!(bytes(&first) == bytes(&second));
    w.core.recv_device_message(id, first.into()).unwrap();
    let before = w.core.clone();
    let events = w.core.recv_device_message(id, second.into()).unwrap();
    assert!(events.is_empty());
    assert!(w.core == before);
}

#[test]
fn exact_share_replay_and_late_refusal_still_allow_completion() {
    let mut w = Wallet::new(2);
    w.sync(1);
    let a = w.id();
    let b = *w.signers.keys().next_back().unwrap();
    let session = w.start(1);
    let first = send(&mut w, a, session);
    let retry = send(&mut w, a, session);
    let hello = w.snapshot();
    w.hello(HelloSource::Live, hello);
    let last = send(&mut w, a, session);
    let share = w.deliver(a, first);
    let duplicate = w.deliver(a, retry);
    receive_twice(&mut w, a, share, duplicate);
    let refusal = rotate_and_refuse(&mut w, a, last);
    let before = w.core.clone();
    assert_eq!(
        w.core.recv_generation_refusal(a, refusal),
        Ok(GenerationEffect::Ignored)
    );
    assert!(w.core == before);
    assert!(w
        .core
        .active_signing_sessions_by_ssid()
        .contains_key(&session));
    let request = send(&mut w, b, session);
    let reply = w.deliver(b, request);
    w.core.recv_device_message(b, reply.into()).unwrap();
    assert!(w.core.finished_signing_sessions().contains_key(&session));
}

#[test]
fn a_share_replay_must_match_every_recorded_item() {
    let mut w = Wallet::new(2);
    w.sync(2);
    let id = w.id();
    let session = w.start(2);
    let first = send(&mut w, id, session);
    let retry = send(&mut w, id, session);
    let share = w.deliver(id, first);
    let duplicate = w.deliver(id, retry);
    let mut conflict = duplicate.clone();
    let DeviceSigning::SignatureShare {
        signature_shares, ..
    } = &mut conflict
    else {
        panic!("expected two shares");
    };
    assert_ne!(signature_shares[0], signature_shares[1]);
    signature_shares[1] = signature_shares[0];
    w.core.recv_device_message(id, share.into()).unwrap();
    let before = w.core.clone();
    assert!(w.core.recv_device_message(id, conflict.into()).is_err());
    assert!(w.core == before);
    let events = w.core.recv_device_message(id, duplicate.into()).unwrap();
    assert!(events.is_empty());
    assert!(w.core == before);
}
