use super::*;
use common::{Run, TEST_ENCRYPTION_KEY};
use frostsnap_core::{
    coordinator::{signing::SigningMutation, Mutation},
    device::KeyPurpose,
    nonce_stream::NonceStreamSegment,
    DeviceId, WireSignTask,
};
use rand::{rngs::StdRng, SeedableRng};

struct Env;
impl common::Env for Env {}

fn deliver(c: &mut FrostCoordinator, from: DeviceId, segment: NonceStreamSegment) {
    let reply = DeviceSigning::NonceResponse {
        segments: vec![segment],
    };
    c.recv_device_message(from, reply.into()).unwrap();
}

fn legacy_wallet() -> (FrostCoordinator, DeviceId, StdRng) {
    let mut rng = StdRng::seed_from_u64(23);
    let run = Run::start_after_keygen(1, 1, &mut Env, &mut rng, KeyPurpose::Test);
    let id = *run.devices.keys().next().unwrap();
    (run.coordinator.clone(), id, rng)
}

#[test]
fn late_v1_response_does_not_undo_consumption_of_a_reserved_window() {
    let (mut c, id, mut rng) = legacy_wallet();
    let earlier = Wallet::new(1).snapshot().segments.remove(0);
    let mut current = earlier.clone();
    current.index = 2 * earlier.nonces.len() as u32;
    let endpoint = current.index + 1;
    deliver(&mut c, id, current);
    let key = c
        .iter_access_structures()
        .next()
        .unwrap()
        .access_structure_ref();
    let task = WireSignTask::Test {
        message: "late".into(),
    };
    let session = c.start_sign(key, task, &[id].into(), &mut rng).unwrap();
    deliver(&mut c, id, earlier);
    let request = c
        .request_device_sign(session, id, TEST_ENCRYPTION_KEY)
        .unwrap();
    assert_eq!(
        request.request_sign.device_sign_req.nonces.index + 1,
        endpoint
    );
    c.cancel_sign_session(session);
    assert!(c.nonces_available(id).is_empty());
    assert_consumed(&c, endpoint);
}

fn assert_consumed(c: &FrostCoordinator, endpoint: u32) {
    assert!(c.staged_mutations().iter().any(|m| matches!(
        m.mutation, Mutation::Signing(SigningMutation::ConsumeNonces { up_to_but_not_including, .. })
        if up_to_but_not_including == endpoint
    )));
}

#[test]
fn v1_segment_empty_at_zero_or_far_away_changes_nothing() {
    let original = Wallet::new(1).snapshot().segments.remove(0);
    assert_eq!(original.index, 0);
    let mut current = original.clone();
    for index in [0, u32::MAX] {
        let mut empty = original.clone();
        empty.index = index;
        empty.nonces.clear();
        assert!(current.check_can_extend(&empty).is_ok());
        assert_eq!(current.extend(empty), Ok(false));
        assert_eq!(current, original);
    }
}

#[test]
fn v1_segment_empty_on_a_new_stream_does_not_create_a_cache_entry() {
    let mut w = Wallet::new(1);
    let mut empty = w.snapshot().segments.remove(0);
    empty.nonces.clear();
    let mut c = FrostCoordinator::new();
    let before = c.clone();
    deliver(&mut c, w.id(), empty);
    assert!(c == before);
}

#[test]
fn v1_segment_disjoint_and_shorter_returns_an_error() {
    let mut w = Wallet::new(1);
    let mut current = w.snapshot().segments.remove(0);
    let original = current.clone();
    let mut shorter = original.clone();
    shorter.index = original.index_after_last().unwrap() + 1;
    shorter.nonces.pop_back().unwrap();
    assert!(current.check_can_extend(&shorter).is_err());
    assert!(current.extend(shorter.clone()).is_err());
    assert_eq!(current, original);
    let mut c = FrostCoordinator::new();
    deliver(&mut c, w.id(), current);
    let before = c.clone();
    let update = DeviceSigning::NonceResponse {
        segments: vec![shorter],
    };
    assert!(c.recv_device_message(w.id(), update.into()).is_err());
    assert!(c == before);
}

#[test]
fn v1_segment_extension_preserves_overlaps_and_adjacent_ranges() {
    let expected = Wallet::new(1).snapshot().segments.remove(0);
    let slice = |start: usize, end: usize| NonceStreamSegment {
        stream_id: expected.stream_id,
        index: start as u32,
        nonces: expected.nonces.range(start..end).copied().collect(),
    };
    let mut current = slice(3, 7);
    assert_eq!(current.extend(slice(1, 5)), Ok(true));
    assert_eq!(current.extend(slice(0, 1)), Ok(true));
    assert_eq!(current.extend(slice(7, 9)), Ok(true));
    assert_eq!(current.extend(slice(3, 8)), Ok(false));
    assert_eq!(current.extend(slice(6, expected.nonces.len())), Ok(true));
    assert_eq!(current, expected);
}

fn legacy_signer() -> Wallet {
    let mut rng = StdRng::seed_from_u64(23);
    let purpose = KeyPurpose::Bitcoin(bitcoin::Network::Regtest);
    let mut env = env::TestEnv::default();
    let run = Run::start_after_keygen_and_nonces(1, 1, &mut env, &mut rng, 1, purpose);
    Wallet {
        core: run.coordinator.clone(),
        rng,
        signers: run.devices.clone(),
    }
}

fn v1_share_with_bad_segment(change: impl FnOnce(&mut NonceStreamSegment)) {
    use frostsnap_core::message::DeviceToCoordinatorMessage::Signing;
    let mut w = legacy_signer();
    let id = w.id();
    let session = w.start(1);
    let request = w.request(session);
    let reply = w.answer(request);
    let mut bad = reply.clone();
    let Signing(DeviceSigning::SignatureShare {
        replenish_nonces: Some(segment),
        ..
    }) = &mut bad
    else {
        panic!("expected a v1 share with replenishment");
    };
    change(segment);
    let before = w.core.clone();
    assert!(w.core.recv_device_message(id, bad).is_err());
    assert!(w.core == before);
    w.core.recv_device_message(id, reply).unwrap();
    assert!(w.core.finished_signing_sessions().contains_key(&session));
}

#[test]
fn v1_share_rejects_overflow_before_staging_any_mutations() {
    v1_share_with_bad_segment(|segment| segment.index = u32::MAX);
}

#[test]
fn v1_share_rejects_shorter_disjoint_replenishment() {
    v1_share_with_bad_segment(|segment| {
        segment.index = segment.index_after_last().unwrap() + 1;
        segment.nonces.truncate(1);
    });
}

#[test]
fn v1_overflow_check_and_insert_agree_on_new_streams() {
    use frostsnap_core::{coord_nonces::NonceCache, nonce_stream::NonceSegmentIncompatible};
    let mut w = Wallet::new(1);
    let mut segment = w.snapshot().segments.remove(0);
    let mut cache = NonceCache::default();
    segment.index = u32::MAX;
    assert_eq!(
        cache.check_can_extend(w.id(), &segment),
        Err(NonceSegmentIncompatible::Overflows)
    );
    let before = cache.clone();
    assert_eq!(
        cache.extend_segment(w.id(), segment.clone()),
        Err(NonceSegmentIncompatible::Overflows)
    );
    assert_eq!(cache, before);
    segment.index = u32::MAX - segment.nonces.len() as u32;
    assert_eq!(cache.check_can_extend(w.id(), &segment), Ok(()));
    assert_eq!(cache.extend_segment(w.id(), segment), Ok(true));
}

fn reject_overflow(c: &mut FrostCoordinator, id: DeviceId, mut segment: NonceStreamSegment) {
    segment.index = u32::MAX;
    let before = c.clone();
    let bad = DeviceSigning::NonceResponse {
        segments: vec![segment],
    };
    assert!(c.recv_device_message(id, bad.into()).is_err());
    assert!(*c == before);
}

#[test]
fn v1_overflow_on_an_unknown_device_is_rejected() {
    let mut w = Wallet::new(1);
    reject_overflow(
        &mut FrostCoordinator::new(),
        w.id(),
        w.snapshot().segments.remove(0),
    );
}

#[test]
fn v1_overflow_on_a_second_stream_is_rejected() {
    let mut w = Wallet::new(1);
    let mut segments = w.snapshot().segments;
    let mut core = FrostCoordinator::new();
    deliver(&mut core, w.id(), segments.remove(0));
    reject_overflow(&mut core, w.id(), segments.remove(0));
}

#[test]
fn v1_overflow_on_a_new_stream_in_a_share_is_rejected() {
    v1_share_with_bad_segment(|segment| {
        segment.stream_id.0[0] ^= 1;
        segment.index = u32::MAX;
    });
}

fn reject_address_request(purpose: KeyPurpose) {
    let mut rng = StdRng::seed_from_u64(23);
    let mut env = env::TestEnv::default();
    let mut run = Run::start_after_keygen(1, 1, &mut env, &mut rng, purpose);
    let id = run.coordinator.iter_keys().next().unwrap().key_id;
    let request = run
        .coordinator
        .verify_address(id, frostsnap_core::tweak::NormalIndex::ZERO)
        .unwrap();
    let before = run.devices.clone();
    run.extend(request);
    assert!(matches!(
        run.run_until_finished(&mut env, &mut rng),
        Err(frostsnap_core::Error::InvalidMessage {
            kind: "VerifyAddress",
            ..
        })
    ));
    assert!(env.verification_requests.is_empty());
    assert_eq!(run.devices, before);
}

#[test]
fn v1_verify_address_rejects_a_nostr_key() {
    reject_address_request(KeyPurpose::Nostr);
}

#[test]
fn v1_verify_address_rejects_a_test_key() {
    reject_address_request(KeyPurpose::Test);
}
