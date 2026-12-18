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
