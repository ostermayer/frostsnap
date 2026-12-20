use super::*;
use common::TestDeviceKeyGen;
use frostsnap_core::{
    device::{DeviceToUserMessage, NONCE_BATCH_SIZE},
    message::{signing::OpenNonceStreams, DeviceSend},
    nonce_stream::CoordNonceStreamState,
};

fn stream(w: &mut Wallet) -> CoordNonceStreamState {
    let id = w.id();
    let mut request = w
        .core
        .maybe_request_nonce_replenishment(&[id].into(), 1, &mut w.rng);
    let mut streams = request.replenish_requests.remove(&id).unwrap();
    assert_eq!(streams.len(), 1);
    streams.pop().unwrap()
}

fn pending_response(w: &mut Wallet) -> NonceStreamSegment {
    let id = w.id();
    let open = OpenNonceStreams {
        streams: vec![stream(w)],
    };
    let signer = w.signers.get_mut(&id).unwrap();
    let mut out = signer
        .recv_coordinator_message(open.into(), &mut w.rng)
        .unwrap();
    let DeviceSend::ToUser(prompt) = out.pop().unwrap() else {
        panic!("expected a nonce job");
    };
    let DeviceToUserMessage::NonceJobs(mut batch) = *prompt else {
        panic!("expected a nonce batch");
    };
    batch.run_until_finished(&mut TestDeviceKeyGen);
    let mut segments = batch.into_segments();
    assert_eq!(segments.len(), 1);
    segments.pop().unwrap()
}

fn sign_batch(w: &mut Wallet, start: u32) -> NonceStreamSegment {
    let session = w.start(NONCE_BATCH_SIZE as usize);
    let req = w.request(session);
    assert_eq!(req.device_sign_req.nonces.index, start);
    // The device still has the old window until it approves this signing request.
    let delayed = pending_response(w);
    assert_eq!(delayed.index, start);
    assert_eq!(delayed.index_after_last(), Some(start + NONCE_BATCH_SIZE));
    let reply = w.answer(req);
    w.core.recv_device_message(w.id(), reply).unwrap();
    assert!(w.core.finished_signing_sessions().contains_key(&session));
    delayed
}

#[test]
fn v1_delayed_responses_cannot_cost_a_valid_share() {
    let mut w = legacy_signer();
    let id = w.id();
    let first = sign_batch(&mut w, 0);
    let second = sign_batch(&mut w, NONCE_BATCH_SIZE);
    let session = w.start(1);
    let req = w.request(session);
    let used = 2 * NONCE_BATCH_SIZE;
    assert_eq!(req.device_sign_req.nonces.index, used);
    deliver(&mut w.core, id, first);
    deliver(&mut w.core, id, second);
    let cached = stream(&mut w);
    assert_eq!((cached.index, cached.remaining), (0, used));
    let reply = w.answer(req);
    let DeviceToCoordinatorMessage::Signing(DeviceSigning::SignatureShare {
        replenish_nonces: Some(segment),
        ..
    }) = &reply
    else {
        panic!("expected a v1 replenishment");
    };
    assert_eq!(segment.stream_id, cached.stream_id);
    assert_eq!(segment.index, used + 1);
    let end = used + 1 + NONCE_BATCH_SIZE;
    assert_eq!(segment.index_after_last(), Some(end));
    assert_share_only(&mut w.core, id, reply);
    assert!(w.core.finished_signing_sessions().contains_key(&session));
    assert_eq!(stream(&mut w), cached);
}

#[test]
fn v1_empty_replenishment_is_a_no_op_for_the_cache() {
    v1_share_with_ignored_segment(|segment| {
        segment.index = 0;
        segment.nonces.clear();
    });
}

#[test]
fn v1_shorter_disjoint_response_skips_only_the_stale_segment() {
    let mut w = legacy_signer();
    let id = w.id();
    let cached = stream(&mut w);
    let mut later = Wallet::new(1).snapshot().segments.remove(0);
    later.stream_id = cached.stream_id;
    later.index = cached.index + cached.remaining;
    let mut stale = later.clone();
    stale.index += 1;
    stale.nonces.pop_back().unwrap();
    let mut expected = w.core.clone();
    deliver(&mut expected, id, later.clone());
    let response = DeviceSigning::NonceResponse {
        segments: vec![stale, later],
    };
    w.core.recv_device_message(id, response.into()).unwrap();
    assert!(w.core == expected);
}

#[test]
fn v1_overflow_on_a_cached_stream_is_still_an_error() {
    let mut w = legacy_signer();
    let id = w.id();
    let mut segment = Wallet::new(1).snapshot().segments.remove(0);
    segment.stream_id = stream(&mut w).stream_id;
    reject_overflow(&mut w.core, id, segment);
}
