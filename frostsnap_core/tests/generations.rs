mod common;
#[path = "generations/harness.rs"]
mod harness;
#[path = "generations/storage.rs"]
mod storage;
use common::TestDeviceKeyGen;
use frostsnap_core::{
    device::{DeviceToUserMessage, FrostSigner, NonceMode, SignPhase1},
    device_nonces::GenerationJobs,
    message::{
        signing::*, CoordinatorToDeviceMessage, DeviceSend, DeviceSignReq,
        DeviceToCoordinatorMessage, GroupSignReq, RequestSign,
    },
    nonce_stream::{CoordNonceStreamState, GenerationId, NonceStreamId, NonceStreamSegment},
    SignSessionId,
};
use harness::{transaction, Wallet};
use rand::{rngs::StdRng, SeedableRng};
use schnorr_fun::fun::prelude::*;

fn wide(generation: GenerationId, stream_id: NonceStreamId, count: u32) -> SyncNonceStreams {
    SyncNonceStreams {
        generation: Some(generation),
        wide: Some(WideWindow { stream_id, count }),
    }
}

#[test]
fn digest_vector() {
    let req = DeviceSignReq {
        nonces: CoordNonceStreamState {
            stream_id: NonceStreamId([2; 16]),
            index: 3,
            remaining: 99,
        },
        rootkey: g!(1 * G).normalize(),
        coord_share_decryption_contrib: "04".repeat(32).parse().unwrap(),
    };
    let expected = [
        134, 149, 28, 6, 196, 114, 105, 199, 197, 12, 164, 226, 171, 85, 252, 123, 160, 45, 100,
        244, 12, 122, 28, 114, 171, 6, 85, 3, 250, 37, 193, 103,
    ];
    assert_eq!(
        req.request_digest(SignSessionId([1; 32])).unwrap(),
        expected
    );
}

#[test]
fn v1_wallet_cannot_use_a_generation_signer() {
    let mut w = Wallet::new();
    let expected = w.standard();
    let streams = (0..8)
        .map(|i| CoordNonceStreamState {
            stream_id: NonceStreamId([i; 16]),
            index: 0,
            remaining: 0,
        })
        .collect::<Vec<_>>();
    let mut invalid = w.spend(&expected[0], 0, 1).message;
    invalid.device_sign_req.nonces = streams[0];
    let jobs = w.jobs(CoordinatorSigning::OpenNonceStreams(OpenNonceStreams {
        streams,
    }));
    assert_eq!(w.finish(jobs, None), expected);
    w.refuse(&invalid);
}

#[test]
fn obsolete_or_invented_streams_and_invalid_windows_do_not_change_sync() {
    let mut w = Wallet::new();
    let old = w.live;
    let obsolete = w.standard()[0].stream_id;
    w.rotate();
    let initial = w.standard();
    let spend = w.spend(&initial[1], 0, 3);
    w.sign(&spend);
    let expected = w.standard();
    let live = expected[1].stream_id;
    assert_eq!(expected[1].index, 3);
    for count in [0, 30, 91, u32::MAX] {
        assert_eq!(w.sync(wide(w.live, live, count)), expected);
    }
    for stream in [obsolete, NonceStreamId([0; 16])] {
        assert_eq!(w.sync(wide(w.live, stream, 90)), expected);
    }
    assert_eq!(w.sync(wide(old, live, 90)), expected);
    let mut missing = wide(w.live, live, 90);
    missing.generation = None;
    assert_eq!(w.sync(missing), expected);
}

#[test]
fn obsolete_replays_and_unused_old_indexes_stay_refused_after_sync() {
    let mut w = Wallet::new();
    let streams = w.standard();
    let old = w.spend(&streams[0], 0, 1);
    w.sign(&old);
    let pending = w.prompt(&old.message);
    let mut jobs = w.jobs(CoordinatorSigning::SyncNonceStreams(Default::default()));
    w.rotate();
    assert!(w
        .signer
        .poll_generation(&mut jobs, &mut TestDeviceKeyGen)
        .is_err());
    let current = w.sync(SyncNonceStreams {
        generation: Some(w.live),
        wide: None,
    });
    w.reject_ack(pending);
    let skipped = w.spend(&current[0], 0, 1);
    let fresh = w.spend(&current[0], 2, 1);
    w.sign(&fresh);
    for _ in 0..2 {
        w.refuse(&old.message);
        w.refuse(&skipped.message);
        w.standard();
    }
    let next = w.spend(&current[0], 3, 1);
    w.sign(&next);
}

#[test]
fn replay_only_ignores_remaining() {
    let mut w = Wallet::new();
    let streams = w.standard();
    let mut spend = w.spend(&streams[0], 2, 3);
    let shares = w.sign(&spend);
    let after = w.store.snapshot().1;
    assert_eq!(w.sign(&spend), shares);
    spend.message.device_sign_req.nonces.remaining = u32::MAX;
    assert_eq!(w.sign(&spend), shares);
    assert!(w.store.snapshot().1 == after);
    for index in [0, 1, 3, 5, 6, 126, u32::MAX] {
        let mut r = spend.message.clone();
        r.device_sign_req.nonces.index = index;
        w.refuse(&r);
    }
    let mut other = spend.message.clone();
    other.device_sign_req.rootkey = g!(1 * G).normalize();
    w.refuse(&other);
    let mut other = spend.message.clone();
    other.device_sign_req.coord_share_decryption_contrib = "04".repeat(32).parse().unwrap();
    w.refuse(&other);
    let mut other = spend.message.clone();
    other.group_sign_req.agg_nonces.swap(1, 2);
    w.refuse(&other);
}

#[test]
fn a_saved_session_binds_one_stream_until_replaced() {
    let mut w = Wallet::new();
    let streams = w.standard();
    let first = w.spend(&streams[0], 0, 1);
    let mut moved = w.spend(&streams[1], 0, 1);
    moved.message.group_sign_req = first.message.group_sign_req.clone();
    let pending = w.prompt(&moved.message);
    w.sign(&first);
    w.reject_ack(pending);
    w.refuse(&moved.message);
    let second = w.spend(&streams[0], 1, 1);
    w.sign(&second);
    w.refuse(&first.message);
    let mut moved = first;
    moved.message.device_sign_req.nonces.stream_id = streams[1].stream_id;
    assert!(!w.submit(&moved).0);
    assert_ne!(streams[0].nonces[0], streams[1].nonces[0]);
    assert_eq!(w.standard()[1].index, 1);
}

#[test]
fn sync_rebuilds_a_finished_stream_that_moved_during_the_job() {
    let mut w = Wallet::new();
    let streams = w.standard();
    let mut batch = w.jobs(CoordinatorSigning::SyncNonceStreams(Default::default()));
    for _ in 0..31 {
        assert!(w
            .signer
            .poll_generation(&mut batch, &mut TestDeviceKeyGen)
            .unwrap()
            .is_none());
    }
    let spend = w.spend(&streams[0], 0, 3);
    w.sign(&spend);
    let reply = w.finish(batch, None);
    assert_eq!(reply[0].index, 3);
    assert_eq!(reply, w.standard());
    assert_eq!(reply[1..], streams[1..]);
}

#[test]
fn one_stream_per_spend_up_to_ninety_owned_inputs() {
    let mut w = Wallet::new();
    for count in [3, 31, 90] {
        let streams = w.standard();
        let stream = streams[1].stream_id;
        let segments = w.sync(wide(w.live, stream, count));
        assert_eq!(segments[1].nonces.len(), count.max(30) as usize);
        assert_eq!(segments[0], streams[0]);
        assert_eq!(segments[2..], streams[2..]);
        let spend = w.spend(&segments[1], 0, count as usize);
        assert_eq!(w.sign(&spend).len(), count as usize);
        let after = w.standard();
        assert_eq!(after[1].index, streams[1].index + count);
        assert_eq!(after[0], streams[0]);
        assert_eq!(after[2..], streams[2..]);
    }
}

#[test]
fn malformed_requests_never_prompt() {
    let mut w = Wallet::new();
    let streams = w.standard();
    let valid = w.spend(&streams[0], 0, 3).message;
    let mut r = valid.clone();
    r.group_sign_req.parties.clear();
    w.refuse(&r);
    r.group_sign_req.parties.insert(s!(2).public());
    w.refuse(&r);
    let mut r = valid.clone();
    r.group_sign_req.agg_nonces.pop();
    w.refuse(&r);
    let mut r = valid.clone();
    r.group_sign_req.agg_nonces[1] = r.group_sign_req.agg_nonces[0];
    w.refuse(&r);
    for n in [0, 91] {
        let mut r = valid.clone();
        r.group_sign_req.sign_task = transaction(n);
        w.refuse(&r);
    }
    for index in [121, u32::MAX - 33, u32::MAX] {
        let mut r = valid.clone();
        r.device_sign_req.nonces.index = index;
        w.refuse(&r);
    }
}

#[test]
fn only_one_of_two_approvals_for_the_same_index_can_sign() {
    for reverse in [true, false] {
        let mut w = Wallet::new();
        let streams = w.standard();
        let mut sessions = [w.spend(&streams[0], 0, 1), w.spend(&streams[0], 0, 1)];
        if reverse {
            sessions.reverse();
        }
        let pending = w.prompt(&sessions[1].message);
        w.sign(&sessions[0]);
        w.reject_ack(pending);
        w.refuse(&sessions[1].message);
        assert_eq!(w.standard()[0].index, 1);
    }
}

#[test]
fn even_with_enough_unique_aggregates_a_91st_input_is_refused() {
    let mut w = Wallet::new();
    let view = w.standard();
    let wide = w.sync(wide(w.live, view[0].stream_id, 90));
    let mut r = w.spend(&wide[0], 0, 90).message;
    let extra = w.spend(&wide[1], 0, 1);
    r.group_sign_req
        .agg_nonces
        .push(extra.message.group_sign_req.agg_nonces[0]);
    r.group_sign_req.sign_task = transaction(91);
    w.refuse(&r);
}

#[test]
fn approval_cannot_be_relabelled_by_the_caller() {
    let mut w = Wallet::new();
    let view = w.standard();
    let spend = w.spend(&view[0], 0, 3);
    let mut phase = w.prompt(&spend.message);
    phase.session_id = SignSessionId([7; 32]);
    w.reject_ack(phase);
    w.sign(&spend);
}

#[path = "generations/amounts.rs"]
mod amounts;

#[test]
fn seed_debug_is_redacted() {
    let seed = frostsnap_core::device_nonces::ChaChaSeed::from_bytes([42; 32]);
    assert_eq!(format!("{seed:?}"), "ChaChaSeed([REDACTED])");
}

#[path = "generations/refusals.rs"]
mod refusals;

#[path = "generations/queue.rs"]
mod queue;
