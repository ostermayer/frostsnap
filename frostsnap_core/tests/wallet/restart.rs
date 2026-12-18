use super::*;
use common::TEST_ENCRYPTION_KEY;
use frostsnap_core::message::signing::CoordinatorSigning;

fn restart(w: &mut Wallet) {
    let config = bincode::config::standard();
    let bytes = bincode::encode_to_vec(w.core.generation_state().unwrap(), config).unwrap();
    let (state, used) = bincode::decode_from_slice(&bytes, config).unwrap();
    assert_eq!(used, bytes.len());
    w.core = FrostCoordinator::new();
    w.core.restore_generation_state(state);
}

#[test]
fn ended_orders_stay_retired_after_restore() {
    let mut w = Wallet::new(1);
    let id = w.id();
    let ended = w.core.sync_nonce_streams(id, 0).unwrap();
    assert!(w.core.end_nonce_sync(&ended));
    let bad = w.core.sync_nonce_streams(id, 0).unwrap();
    let mut malformed = w.snapshot();
    malformed.segments.clear();
    assert!(w.core.recv_nonce_sync(id, &bad, malformed).is_err());
    let flushed = w.core.sync_nonce_streams(id, 0).unwrap();
    w.core.nonce_channel_flushed(id);
    let cancelled = w.core.dispatch_nonce_sync(id, 0).unwrap();
    cancelled.cancel();
    restart(&mut w);
    for ticket in [ended, bad, flushed, cancelled.ticket()] {
        let reply = w.snapshot();
        assert_eq!(
            w.core.recv_nonce_sync(id, &ticket, reply),
            Ok(GenerationEffect::Ignored)
        );
    }
    assert_eq!(w.core.generation(id), None);
}

#[test]
fn offline_sync_counts_until_a_newer_reply_applies() {
    let mut w = Wallet::new(1);
    let id = w.id();
    let saved = w.core.sync_nonce_streams(id, 0).unwrap();
    let first = w.snapshot();
    restart(&mut w);
    let live = w.core.sync_nonce_streams(id, 0).unwrap();
    assert_eq!(
        w.core.recv_nonce_sync(id, &saved, first),
        Ok(GenerationEffect::Applied)
    );
    assert_eq!(
        w.core.check_nonce_sync(id, 0),
        Err(GenerationError::Pending)
    );
    w.rotate();
    let second = w.snapshot();
    let generation = second.generation;
    let msg = DeviceSigning::GenerationNonces(second).into();
    let events = w.core.recv_device_message(id, msg).unwrap();
    assert!(
        matches!(&events[..], [frostsnap_core::coordinator::CoordinatorSend::ToUser(
        frostsnap_core::coordinator::CoordinatorToUserMessage::NonceSyncFinished {
            ticket, effect: GenerationEffect::Applied
        })] if *ticket == live)
    );
    assert_eq!(w.core.generation(id), Some(generation));
}

#[test]
fn retiring_an_offline_ticket_does_not_close_the_live_exchange() {
    let mut w = Wallet::new(1);
    let id = w.id();
    let old = w.core.sync_nonce_streams(id, 0).unwrap();
    restart(&mut w);
    let new = w.core.sync_nonce_streams(id, 0).unwrap();
    assert!(w.core.end_nonce_sync(&old));
    assert_eq!(
        w.core.check_nonce_sync(id, 0),
        Err(GenerationError::Pending)
    );
    restart(&mut w);
    let reply = w.snapshot();
    assert_eq!(
        w.core.recv_nonce_sync(id, &old, reply.clone()),
        Ok(GenerationEffect::Ignored)
    );
    assert_eq!(
        w.core.recv_nonce_sync(id, &new, reply),
        Ok(GenerationEffect::Applied)
    );
}

fn rotate_last(w: &mut Wallet, id: frostsnap_core::DeviceId) -> GenerationId {
    w.signers
        .get_mut(&id)
        .unwrap()
        .open_generation(&mut w.rng)
        .unwrap()
}

#[test]
fn late_refusal_after_another_party_abandons_can_update_only_its_view() {
    let mut w = Wallet::new(2);
    w.sync(1);
    let session = w.start(1);
    let first = w.id();
    let last = *w.signers.keys().next_back().unwrap();
    let a = w.request(session);
    let b = w
        .core
        .request_device_sign(session, last, TEST_ENCRYPTION_KEY)
        .unwrap();
    let message = CoordinatorSigning::RequestSign(Box::new(b.request_sign));
    let share = w.deliver(last, message.clone());
    w.rotate();
    let refusal = w.answer(a);
    w.core.recv_device_message(first, refusal).unwrap();
    assert!(w.core.get_sign_session(session).is_none());
    assert!(w.core.recv_device_message(last, share.into()).is_err());
    let next = rotate_last(&mut w, last);
    let late = w.deliver(last, message);
    restart(&mut w);
    w.core
        .recv_device_message(last, late.clone().into())
        .unwrap();
    assert_eq!(w.core.generation(last), Some(next));
    assert!(w.core.get_sign_session(session).is_none());
    assert!(w.core.finished_signing_sessions().is_empty());
    assert!(w.core.take_abandonments().next().is_none());
    assert!(w.core.recv_device_message(last, late.into()).is_err());
}

#[test]
fn a_newer_signature_supersedes_an_offline_sync_after_restore() {
    let mut w = Wallet::new(1);
    let id = w.id();
    w.sync(1);
    let old = w.core.sync_nonce_streams(id, 0).unwrap();
    let old_reply = w.snapshot();
    let session = w.start(1);
    let request = w.request(session);
    let reply = w.answer(request);
    w.core.recv_device_message(id, reply).unwrap();
    let generation = w.core.generation(id);
    let available = w.core.nonces_available(id);
    restart(&mut w);
    assert_eq!(
        w.core.recv_nonce_sync(id, &old, old_reply),
        Ok(GenerationEffect::Ignored)
    );
    assert_eq!(w.core.generation(id), generation);
    assert_eq!(w.core.nonces_available(id), available);
}

#[test]
fn restore_prunes_missing_sessions_and_their_superseded_orders() {
    let mut w = Wallet::new(1);
    w.sync(1);
    let id = w.id();
    let sent = w.start(1);
    let unsent = w.start(1);
    w.request(sent);
    let mut late = w.snapshot();
    w.hello(HelloSource::Live, late.clone());
    late.refused = Some(sent);
    restart(&mut w);
    for session in [sent, unsent] {
        assert!(w.core.get_sign_session(session).is_none());
        assert_eq!(w.core.session_generation(session, id), None);
    }
    assert_eq!(
        w.core.recv_generation_refusal(id, late),
        Err(GenerationError::InvalidReply)
    );
}

#[test]
fn restore_prunes_only_reservations_missing_from_the_log() {
    let mut w = Wallet::new(1);
    w.sync(1);
    let id = w.id();
    let finished = w.start(1);
    let request = w.request(finished);
    let share = w.answer(request);
    w.core.recv_device_message(id, share).unwrap();
    let active = w.start(1);
    let absent = w.start(1);
    let saved = w.core.generation_state().unwrap().clone();
    w.core.cancel_sign_session(absent);
    w.core.restore_generation_state(saved);
    for session in [finished, active] {
        assert_eq!(
            w.core.session_generation(session, id),
            w.core.generation(id)
        );
    }
    assert_eq!(w.core.session_generation(absent, id), None);
}

fn wide_retry(
    w: &mut Wallet,
) -> (
    NonceSync,
    frostsnap_core::message::signing::GenerationNonces,
) {
    use frostsnap_core::{coordinator::CoordinatorSend, message::CoordinatorToDeviceMessage};
    let id = w.id();
    w.sync(1);
    let original = w.core.sync_nonce_streams(id, 31).unwrap();
    w.rotate();
    let rotated = DeviceSigning::GenerationNonces(w.read(id, original.request())).into();
    let events = w.core.recv_device_message(id, rotated).unwrap();
    let [CoordinatorSend::ToDevice {
        message: CoordinatorToDeviceMessage::Signing(CoordinatorSigning::SyncNonceStreams(retry)),
        ..
    }] = events.as_slice()
    else {
        panic!("expected wide retry")
    };
    (original, w.read(id, *retry))
}

#[test]
fn restored_wide_retry_accepts_the_original_ticket_once() {
    let mut w = Wallet::new(1);
    let id = w.id();
    let (original, reply) = wide_retry(&mut w);
    restart(&mut w);
    let newer = w.core.sync_nonce_streams(id, 0).unwrap();
    assert_eq!(
        w.core.recv_nonce_sync(id, &original, reply.clone()),
        Ok(GenerationEffect::Applied)
    );
    assert_eq!(w.core.check_signing_inputs(&[id].into(), 31), Ok(()));
    assert!(w.core.end_nonce_sync(&newer));
    restart(&mut w);
    assert_eq!(
        w.core.recv_nonce_sync(id, &original, reply),
        Ok(GenerationEffect::Ignored)
    );
}
