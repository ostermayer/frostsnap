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
