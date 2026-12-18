use super::*;
use frostsnap_core::{
    coordinator::{CoordinatorSend, CoordinatorToUserMessage},
    message::{signing::CoordinatorSigning, CoordinatorToDeviceMessage},
};

const COUNT: usize = 31;

#[test]
fn a_rotated_signer_needs_another_wide_sync() {
    let mut w = Wallet::new(1);
    let id = w.id();
    w.sync(1);
    let ticket = w.core.sync_nonce_streams(id, COUNT).unwrap();
    w.rotate();
    let reply = w.read(id, ticket.request());
    let generation = reply.generation;
    assert_eq!(
        w.core.recv_nonce_sync(id, &ticket, reply),
        Err(GenerationError::NeedsSync)
    );
    assert_eq!(w.core.generation(id), Some(generation));
    w.sync(COUNT);
    w.start(COUNT);
}

#[test]
fn an_empty_wide_stream_does_not_complete_the_sync() {
    let mut w = Wallet::new(1);
    let id = w.id();
    w.sync(1);
    let ticket = w.core.sync_nonce_streams(id, COUNT).unwrap();
    let wide = ticket.request().wide.unwrap();
    let mut reply = w.read(id, ticket.request());
    let stream = reply
        .segments
        .iter_mut()
        .find(|s| s.stream_id == wide.stream_id)
        .unwrap();
    stream.index = u32::MAX - wide.count;
    stream.nonces.clear();
    assert_eq!(
        w.core.recv_nonce_sync(id, &ticket, reply),
        Err(GenerationError::NeedsSync)
    );
    let next = w.core.sync_nonce_streams(id, COUNT).unwrap();
    assert_ne!(next.request().wide.unwrap().stream_id, wide.stream_id);
}

fn receive(
    w: &mut Wallet,
    request: frostsnap_core::message::signing::SyncNonceStreams,
) -> CoordinatorSend {
    let id = w.id();
    let reply = w.read(id, request);
    let msg = DeviceSigning::GenerationNonces(reply).into();
    let mut events = w.core.recv_device_message(id, msg).unwrap();
    assert_eq!(events.len(), 1);
    events.pop().unwrap()
}

#[test]
fn generic_receive_sends_the_wide_request_against_the_new_generation() {
    let mut w = Wallet::new(1);
    let id = w.id();
    w.sync(1);
    let original = w.core.sync_nonce_streams(id, COUNT).unwrap();
    w.rotate();
    let CoordinatorSend::ToDevice {
        message: CoordinatorToDeviceMessage::Signing(CoordinatorSigning::SyncNonceStreams(retry)),
        destinations,
    } = receive(&mut w, original.request())
    else {
        panic!("expected a wide retry")
    };
    assert_eq!(destinations, [id].into());
    assert_eq!(retry.generation, w.core.generation(id));
    assert_eq!(retry.wide.unwrap().count as usize, COUNT);
    assert!(matches!(receive(&mut w, retry),
        CoordinatorSend::ToUser(CoordinatorToUserMessage::NonceSyncFinished {
            ticket, effect: GenerationEffect::Applied
        }) if ticket == original));
    w.start(COUNT);
}

#[test]
fn a_standard_window_is_not_wide_enough() {
    let mut w = Wallet::new(1);
    w.sync(1);
    let id = w.id();
    let ticket = w.core.sync_nonce_streams(id, COUNT).unwrap();
    let reply = w.snapshot();
    assert_eq!(
        w.core.recv_nonce_sync(id, &ticket, reply),
        Err(GenerationError::NeedsSync)
    );
}

#[test]
fn preflight_requires_one_free_window_on_every_generation_signer() {
    let mut w = Wallet::new(2);
    let first = w.id();
    let both = w.signers.keys().copied().collect();
    let check = |w: &Wallet, n| w.core.check_signing_inputs(&both, n);
    assert_eq!(check(&w, 1), Err(GenerationError::NeedsSync));
    w.sync(1);
    assert_eq!(check(&w, 30), Ok(()));
    assert_eq!(check(&w, COUNT), Err(GenerationError::NeedsSync));
    let ticket = w.core.sync_nonce_streams(first, COUNT).unwrap();
    let reply = w.read(first, ticket.request());
    w.core.recv_nonce_sync(first, &ticket, reply).unwrap();
    assert_eq!(w.core.check_signing_inputs(&[first].into(), COUNT), Ok(()));
    assert_eq!(check(&w, COUNT), Err(GenerationError::NeedsSync));
    w.sync(COUNT);
    assert_eq!(check(&w, COUNT), Ok(()));
    let reserved = w.start(COUNT);
    assert_eq!(check(&w, COUNT), Err(GenerationError::NeedsSync));
    w.core.cancel_sign_session(reserved);
    assert_eq!(check(&w, COUNT), Ok(()));
    assert_eq!(check(&w, 0), Err(GenerationError::InvalidWindow));
    assert_eq!(check(&w, 91), Err(GenerationError::TooManyInputs));
}

#[test]
fn a_reserved_wide_cache_cannot_mask_a_short_reply() {
    let mut w = Wallet::new(1);
    let id = w.id();
    w.sync(1);
    w.sync(90);
    let ticket = w.core.sync_nonce_streams(id, COUNT).unwrap();
    let reply = w.snapshot();
    let session = w.start(COUNT);
    let stream = w.request(session).device_sign_req.nonces.stream_id;
    assert_eq!(stream, ticket.request().wide.unwrap().stream_id);
    assert_eq!(
        w.core.recv_nonce_sync(id, &ticket, reply),
        Err(GenerationError::NeedsSync)
    );
    assert!(w.core.get_sign_session(session).is_some());
    w.core.cancel_sign_session(session);
    assert_eq!(w.core.nonces_available(id)[&stream], 90 - COUNT as u32);
}

#[test]
fn ending_the_original_ticket_also_stops_its_wide_retry() {
    let mut w = Wallet::new(1);
    w.sync(1);
    let id = w.id();
    let original = w.core.sync_nonce_streams(id, COUNT).unwrap();
    w.rotate();
    let CoordinatorSend::ToDevice {
        message: CoordinatorToDeviceMessage::Signing(CoordinatorSigning::SyncNonceStreams(retry)),
        ..
    } = receive(&mut w, original.request())
    else {
        panic!("expected a wide retry")
    };
    assert!(w.core.end_nonce_sync(&original));
    let late = DeviceSigning::GenerationNonces(w.read(id, retry)).into();
    assert!(w.core.recv_device_message(id, late).unwrap().is_empty());
    assert_eq!(
        w.core.check_signing_inputs(&[id].into(), COUNT),
        Err(GenerationError::NeedsSync)
    );
    w.sync(COUNT);
    w.start(COUNT);
}

#[test]
fn coverage_excludes_a_full_reply_for_a_pending_stream() {
    let mut w = Wallet::new(1);
    let id = w.id();
    w.sync(1);
    w.sync(90);
    let ticket = w.core.sync_nonce_streams(id, COUNT).unwrap();
    let reply = w.read(id, ticket.request());
    let session = w.start(COUNT);
    let stream = w.request(session).device_sign_req.nonces.stream_id;
    assert_eq!(stream, ticket.request().wide.unwrap().stream_id);
    assert_eq!(
        w.core.recv_nonce_sync(id, &ticket, reply),
        Err(GenerationError::NeedsSync)
    );
    assert!(w.core.get_sign_session(session).is_some());
}

#[test]
fn coverage_failure_delivers_abandonments_and_sync_status() {
    for rotate in [false, true] {
        let mut w = Wallet::new(1);
        let id = w.id();
        w.sync(1);
        w.sync(90);
        let ticket = w.core.sync_nonce_streams(id, COUNT).unwrap();
        let session = w.start(COUNT);
        if rotate {
            w.rotate();
        }
        let mut reply = w.snapshot();
        if rotate {
            for segment in &mut reply.segments {
                segment.index = u32::MAX - 1;
                segment.nonces.clear();
            }
        }
        let generation = reply.generation;
        let msg = DeviceSigning::GenerationNonces(reply).into();
        let events = w.core.recv_device_message(id, msg).unwrap();
        assert_eq!(w.core.generation(id), Some(generation));
        assert!(w.core.get_sign_session(session).is_none());
        assert!(w.core.take_abandonments().next().is_none());
        assert_incomplete(&events, session, ticket);
    }
}

fn assert_incomplete(
    events: &[CoordinatorSend],
    session: frostsnap_core::SignSessionId,
    original: NonceSync,
) {
    use CoordinatorSend::ToUser;
    use CoordinatorToUserMessage::*;
    assert!(matches!(events, [
        ToUser(SigningAbandoned {session_id}),
        ToUser(NonceSyncFinished {ticket, effect})
    ] if *session_id == session && *ticket == original && *effect == GenerationEffect::AppliedNeedsSync));
}
