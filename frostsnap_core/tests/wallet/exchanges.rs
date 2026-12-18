use super::*;
use frostsnap_core::coordinator::{CoordinatorSend, CoordinatorToUserMessage};

#[test]
fn refusal_of_a_resend_abandons_a_partially_signed_session() {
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
    let refusal = w.answer(retry);
    let events = w.core.recv_device_message(id, refusal).unwrap();
    assert!(events.iter().any(|event| matches!(event,
        CoordinatorSend::ToUser(CoordinatorToUserMessage::SigningAbandoned { session_id })
            if *session_id == session)));
    assert!(w.core.get_sign_session(session).is_none());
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
