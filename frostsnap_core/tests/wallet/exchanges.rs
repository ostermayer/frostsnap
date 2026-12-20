use super::*;
use frostsnap_core::message::DeviceToCoordinatorMessage;

#[test]
fn refusal_of_a_resend_after_a_share_keeps_the_session() {
    let mut w = Wallet::new(2);
    w.sync(1);
    let id = w.id();
    let session = w.start(1);
    let first = w.request(session);
    let retry = w.request(session);
    let answer = w.answer(first);
    w.core.recv_device_message(id, answer).unwrap();
    assert!(w.core.get_sign_session(session).is_some());
    w.rotate();
    let DeviceToCoordinatorMessage::Signing(DeviceSigning::GenerationNonces(refusal)) =
        w.answer(retry)
    else {
        panic!("expected refusal");
    };
    let before = w.core.clone();
    assert_eq!(
        w.core.recv_generation_refusal(id, refusal),
        Ok(GenerationEffect::Ignored)
    );
    assert!(w.core == before);
    assert!(w.core.get_sign_session(session).is_some());
    assert!(!w.core.finished_signing_sessions().contains_key(&session));
}

#[test]
fn malformed_stale_refusal_cannot_abandon_the_session() {
    let mut w = Wallet::new(1);
    w.sync(1);
    let id = w.id();
    let session = w.start(1);
    w.request(session);
    let mut bad = w.snapshot();
    w.hello(HelloSource::Live, bad.clone());
    bad.refused = Some(session);
    bad.segments.pop();
    let result = w.core.recv_generation_refusal(id, bad);
    assert_eq!(result, Err(GenerationError::InvalidReply));
    assert!(w.core.get_sign_session(session).is_some());
}

#[test]
fn stale_sync_still_checks_the_snapshot() {
    let mut w = Wallet::new(1);
    let id = w.id();
    let ticket = w.core.sync_nonce_streams(id, 0).unwrap();
    let mut bad = w.snapshot();
    w.hello(HelloSource::Live, bad.clone());
    bad.segments[0] = bad.segments[1].clone();
    assert_eq!(
        w.core.recv_nonce_sync(id, &ticket, bad),
        Err(GenerationError::InvalidWindow)
    );
}

#[test]
fn a_held_generation_does_not_excuse_a_malformed_file() {
    let mut w = Wallet::new(1);
    w.sync(1);
    let mut bad = w.snapshot();
    bad.segments.clear();
    assert_eq!(
        w.core.recv_generation_hello(w.id(), HelloSource::File, bad),
        Err(GenerationError::InvalidReply)
    );
}

#[test]
fn invalid_reply_ends_only_its_exchange() {
    let mut w = Wallet::new(1);
    let id = w.id();
    let failed = w.core.sync_nonce_streams(id, 0).unwrap();
    let first = w.snapshot();
    let mut bad = first.clone();
    bad.segments.clear();
    assert!(w.core.recv_nonce_sync(id, &failed, bad).is_err());
    let current = w.core.sync_nonce_streams(id, 0).unwrap();
    assert_eq!(
        w.core.recv_nonce_sync(id, &failed, first).unwrap(),
        GenerationEffect::Ignored
    );
    w.rotate();
    let good = w.snapshot();
    assert_eq!(
        w.core.recv_nonce_sync(id, &current, good).unwrap(),
        GenerationEffect::Applied
    );
}

#[test]
fn cancelled_or_lost_exchanges_can_be_ended_explicitly() {
    let mut w = Wallet::new(1);
    let id = w.id();
    for cancel in [true, false] {
        let handle = w.core.dispatch_nonce_sync(id, 0).unwrap();
        let ticket = handle.ticket();
        if cancel {
            handle.cancel();
        }
        assert!(w.core.end_nonce_sync(&ticket));
        let late = w.snapshot();
        let msg = DeviceSigning::GenerationNonces(late.clone()).into();
        assert!(w.core.recv_device_message(id, msg).unwrap().is_empty());
        let fresh = w.core.sync_nonce_streams(id, 0).unwrap();
        assert!(!w.core.end_nonce_sync(&ticket));
        assert_eq!(
            w.core.recv_nonce_sync(id, &ticket, late).unwrap(),
            GenerationEffect::Ignored
        );
        let reply = w.snapshot();
        assert_eq!(
            w.core.recv_nonce_sync(id, &fresh, reply).unwrap(),
            GenerationEffect::Applied
        );
    }
}

#[test]
fn superseded_refusal_after_a_share_keeps_the_session_alive() {
    for resend in [false, true] {
        let mut w = Wallet::new(2);
        let id = w.id();
        w.sync(1);
        let session = w.start(1);
        let first = w.request(session);
        if resend {
            w.request(session);
        }
        let share = w.answer(first);
        w.core.recv_device_message(id, share).unwrap();
        let mut refusal = w.snapshot();
        w.hello(HelloSource::Live, refusal.clone());
        refusal.refused = Some(session);
        assert_eq!(
            w.core.recv_generation_refusal(id, refusal),
            Ok(GenerationEffect::Ignored)
        );
        assert!(w.core.get_sign_session(session).is_some());
        assert!(w.core.take_abandonments().next().is_none());
    }
}

#[test]
fn invalid_live_hello_leaves_the_next_order_unchanged() {
    let mut w = Wallet::new(1);
    let id = w.id();
    let mut before = w.core.clone();
    let mut invalid = w.snapshot();
    invalid.segments.pop();
    assert_eq!(
        w.core.recv_generation_hello(id, HelloSource::Live, invalid),
        Err(GenerationError::InvalidReply)
    );
    assert_eq!(
        w.core.sync_nonce_streams(id, 0).unwrap(),
        before.sync_nonce_streams(id, 0).unwrap()
    );
    assert!(w.core == before);
}
