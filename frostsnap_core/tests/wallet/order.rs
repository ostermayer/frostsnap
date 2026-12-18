use super::*;
use frostsnap_core::message::DeviceToCoordinatorMessage::Signing;

struct NoEntropy;
impl rand::RngCore for NoEntropy {
    fn next_u32(&mut self) -> u32 {
        panic!("infallible draw")
    }
    fn next_u64(&mut self) -> u64 {
        panic!("infallible draw")
    }
    fn fill_bytes(&mut self, _: &mut [u8]) {
        panic!("infallible draw")
    }
    fn try_fill_bytes(&mut self, _: &mut [u8]) -> Result<(), rand::Error> {
        Err(rand::Error::new("no entropy"))
    }
}

#[test]
fn no_entropy_means_no_signing_session() {
    let mut w = Wallet::new(1);
    w.sync(1);
    let key = w
        .core
        .iter_access_structures()
        .next()
        .unwrap()
        .access_structure_ref();
    let before = w.core.clone();
    let result = w
        .core
        .start_sign(key, w.task(1), &[w.id()].into(), &mut NoEntropy);
    assert!(result.is_err());
    assert_eq!(w.core, before);
}

#[test]
fn pending_shares_and_their_streams_settle_in_either_order() {
    let mut w = Wallet::new(1);
    let id = w.id();
    w.sync(1);
    let older = w.start(1);
    let newer = w.start(1);
    let first = w.request(older);
    let second = w.request(newer);
    let first = w.answer(first);
    let second = w.answer(second);
    w.core.recv_device_message(id, second).unwrap();
    w.core.recv_device_message(id, first).unwrap();
    assert!(w.core.finished_signing_sessions().contains_key(&older));
    assert!(w.core.nonces_available(id).values().all(|&n| n == 30));
    assert!(w.core.finished_signing_sessions().contains_key(&newer));
}

#[test]
fn the_correct_session_on_a_different_stream_fails_share_verification() {
    let mut w = Wallet::new(1);
    let id = w.id();
    w.sync(1);
    let session = w.start(1);
    let req = w.request(session);
    let mut wrong = req.clone();
    wrong.device_sign_req.nonces.stream_id = *w.core.nonces_available(id).keys().next().unwrap();
    let mut reply = w.answer(wrong);
    let Signing(DeviceSigning::SignatureShare {
        replenish_nonces: Some(s),
        ..
    }) = &mut reply
    else {
        panic!()
    };
    s.stream_id = req.device_sign_req.nonces.stream_id;
    let error = w.core.recv_device_message(id, reply).unwrap_err();
    assert!(error.to_string().contains("Invalid signature share"));
    assert!(w.core.active_signing_sessions_by_ssid()[&session]
        .received_from()
        .next()
        .is_none());
}

#[test]
fn an_unrelated_refusal_cannot_cancel_an_unsent_session() {
    let mut w = Wallet::new(1);
    let id = w.id();
    w.sync(1);
    let reserved = w.start(1);
    let mut reply = w.snapshot();
    reply.refused = Some(reserved);
    assert!(w
        .core
        .recv_device_message(id, DeviceSigning::GenerationNonces(reply).into())
        .is_err());
    assert!(w.core.get_sign_session(reserved).is_some());
}

#[test]
fn a_generation_change_before_a_late_refusal_cannot_roll_the_cache_back() {
    let mut w = Wallet::new(1);
    let id = w.id();
    w.sync(1);
    let session = w.start(1);
    let request = w.request(session);
    w.rotate();
    let delayed = w.answer(request);
    w.rotate();
    let snapshot = w.snapshot();
    let expected = snapshot.generation;
    w.hello(HelloSource::Live, snapshot);
    assert!(w.core.recv_device_message(id, delayed).is_err());
    assert_eq!(w.core.generation(id), Some(expected));
}

#[test]
fn a_file_hello_does_not_hide_the_first_sync() {
    let mut w = Wallet::new(1);
    let id = w.id();
    let file = w.snapshot();
    let ticket = w.core.sync_nonce_streams(id, 0).unwrap();
    w.rotate();
    let reply = w.snapshot();
    let expected = reply.generation;
    assert_eq!(w.hello(HelloSource::File, file), GenerationEffect::Applied);
    assert_eq!(
        w.core.recv_nonce_sync(id, &ticket, reply).unwrap(),
        GenerationEffect::Applied
    );
    assert_eq!(w.core.generation(id), Some(expected));
}

#[test]
fn a_signer_can_only_have_one_sync_in_flight() {
    let mut w = Wallet::new(1);
    let id = w.id();
    let first = w.core.sync_nonce_streams(id, 0).unwrap();
    assert_eq!(
        w.core.sync_nonce_streams(id, 0),
        Err(GenerationError::Pending)
    );
    let snapshot = w.snapshot();
    w.core.recv_nonce_sync(id, &first, snapshot).unwrap();
    assert!(w.core.sync_nonce_streams(id, 0).is_ok());
}

#[test]
fn stale_refusal_still_reports_the_abandoned_session() {
    use frostsnap_core::coordinator::{CoordinatorSend, CoordinatorToUserMessage};
    let mut w = Wallet::new(1);
    let id = w.id();
    w.sync(1);
    let session = w.start(1);
    w.request(session);
    let mut refusal = w.snapshot();
    refusal.refused = Some(session);
    let current = w.snapshot();
    w.hello(HelloSource::Live, current);
    let msg = DeviceSigning::GenerationNonces(refusal);
    let events = w.core.recv_device_message(id, msg.into()).unwrap();
    assert!(matches!(events.as_slice(), [CoordinatorSend::ToUser(
        CoordinatorToUserMessage::SigningAbandoned { session_id })] if *session_id == session));
}
