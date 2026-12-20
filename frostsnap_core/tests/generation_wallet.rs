mod common;
mod env;
#[path = "wallet/fixture.rs"]
mod fixture;
use fixture::*;
use frostsnap_core::{
    coordinator::{generations::*, FrostCoordinator},
    message::signing::DeviceSigning,
    nonce_stream::GenerationId,
};

#[test]
fn legacy_wallet_rejects_generation_hello_and_v2_never_opens() {
    let mut w = Wallet::new(1);
    let id = w.id();
    let hello = w.snapshot();
    assert!(FrostCoordinator::new()
        .recv_generation_hello(id, HelloSource::Live, hello.clone())
        .is_err());
    assert!(w
        .core
        .recv_device_message(
            id,
            DeviceSigning::NonceResponse {
                segments: hello.segments
            }
            .into()
        )
        .is_err());
    let mut rng = w.rng.clone();
    let requests = w
        .core
        .maybe_request_nonce_replenishment(&[id].into(), 4, &mut rng);
    assert_eq!(requests.into_iter().count(), 0);
    assert_eq!(
        rand::RngCore::next_u64(&mut rng),
        rand::RngCore::next_u64(&mut w.rng)
    );
}

#[test]
fn only_a_countable_reply_can_replace_a_generation() {
    let mut w = Wallet::new(1);
    let id = w.id();
    let first = w.core.sync_nonce_streams(id, 1).unwrap();
    let old = w.snapshot();
    w.rotate();
    assert_eq!(
        w.core.sync_nonce_streams(id, 1),
        Err(GenerationError::Pending)
    );
    let new = w.snapshot();
    w.hello(HelloSource::Live, new.clone());
    assert_eq!(
        w.core.recv_nonce_sync(id, &first, old.clone()).unwrap(),
        GenerationEffect::Ignored
    );
    let second = w.core.sync_nonce_streams(id, 1).unwrap();
    assert_eq!(
        w.core.recv_nonce_sync(id, &second, new.clone()).unwrap(),
        GenerationEffect::Applied
    );
    assert_eq!(
        w.core.recv_nonce_sync(id, &first, old.clone()).unwrap(),
        GenerationEffect::Ignored
    );
    assert_eq!(w.core.generation(id), Some(new.generation));
}

#[test]
fn a_live_hello_can_replace_a_held_generation_and_a_file_cannot() {
    let mut w = Wallet::new(1);
    let id = w.id();
    let old = w.snapshot();
    w.rotate();
    let second = w.core.sync_nonce_streams(id, 1).unwrap();
    let new = w.snapshot();
    w.core.recv_nonce_sync(id, &second, new.clone()).unwrap();
    assert_eq!(
        w.hello(HelloSource::File, old.clone()),
        GenerationEffect::Ignored
    );
    assert_eq!(w.core.generation(id), Some(new.generation));
    assert_eq!(
        w.hello(HelloSource::Live, old.clone()),
        GenerationEffect::Applied
    );
    assert_eq!(
        w.core.recv_nonce_sync(id, &second, new.clone()).unwrap(),
        GenerationEffect::Ignored
    );
}

#[test]
fn switching_back_to_either_copy_always_warns() {
    let mut w = Wallet::new(1);
    let old = w.snapshot();
    w.hello(HelloSource::Live, old.clone());
    w.rotate();
    let new = w.snapshot();
    w.hello(HelloSource::Live, new.clone());
    for reply in [old, new] {
        assert_eq!(
            w.hello(HelloSource::Live, reply),
            GenerationEffect::TwoCopies
        );
    }
    assert_eq!(
        TWO_COPIES_WARNING,
        "Two copies of this signer may be in use. Keep one and erase the other."
    );
}

#[test]
fn history_tracks_the_sixteen_most_recent_distinct_generations() {
    let mut w = Wallet::new(1);
    let mut sample = w.snapshot();
    for i in 0..=16 {
        sample.generation = GenerationId([i; 16]);
        assert_eq!(
            w.hello(HelloSource::Live, sample.clone()),
            GenerationEffect::Applied
        );
    }
    for (i, expected) in [
        (1, GenerationEffect::TwoCopies),
        (1, GenerationEffect::Applied),
        (0, GenerationEffect::Applied),
    ] {
        sample.generation = GenerationId([i; 16]);
        assert_eq!(w.hello(HelloSource::Live, sample.clone()), expected);
    }
}

#[test]
fn incomplete_or_unrequested_windows_never_advance_the_reply_order() {
    let mut w = Wallet::new(1);
    let id = w.id();
    let good = w.snapshot();
    let mut bad = good.clone();
    bad.segments.pop();
    let ticket = w.core.sync_nonce_streams(id, 1).unwrap();
    assert!(w.core.recv_nonce_sync(id, &ticket, bad).is_err());
    assert!(w.core.generation(id).is_none());
    let mut bad = good.clone();
    bad.segments[0] = bad.segments[1].clone();
    let ticket = w.core.sync_nonce_streams(id, 1).unwrap();
    assert!(w.core.recv_nonce_sync(id, &ticket, bad).is_err());
    assert!(w.core.generation(id).is_none());
    let mut bad = good.clone();
    let extra = bad.segments[0].nonces[0];
    bad.segments[0].nonces.push_back(extra);
    let ticket = w.core.sync_nonce_streams(id, 1).unwrap();
    assert!(w.core.recv_nonce_sync(id, &ticket, bad).is_err());
    assert!(w.core.generation(id).is_none());
    let first = w.core.sync_nonce_streams(id, 1).unwrap();
    assert_eq!(
        w.core.recv_nonce_sync(id, &first, good).unwrap(),
        GenerationEffect::Applied
    );
}

#[test]
fn a_pending_stream_keeps_its_view_until_settled() {
    let mut w = Wallet::new(1);
    let id = w.id();
    w.sync(1);
    let ticket = w.core.sync_nonce_streams(id, 1).unwrap();
    let reply = w.snapshot();
    let session = w.start(1);
    let request = w.request(session);
    let stream = request.device_sign_req.nonces.stream_id;
    assert_eq!(
        w.core.session_generation(session, id),
        w.core.generation(id)
    );
    assert!(w.core.sync_nonce_streams(id, 1).is_err());
    w.core.recv_nonce_sync(id, &ticket, reply).unwrap();
    w.core.cancel_sign_session(session);
    assert_eq!(w.core.nonces_available(id)[&stream], 29);
    w.sync(1);
    assert_eq!(w.core.nonces_available(id)[&stream], 30);
}

#[test]
fn generation_change_retires_sent_and_unsent_sessions() {
    let mut w = Wallet::new(1);
    let id = w.id();
    w.sync(1);
    let old = w.core.nonces_available(id);
    let sent = w.start(1);
    let unsent = w.start(1);
    let request = w.request(sent);
    let late = w.answer(request);
    w.rotate();
    let hello = w.snapshot();
    w.hello(HelloSource::Live, hello);
    assert!(w.core.get_sign_session(sent).is_none());
    assert!(w.core.get_sign_session(unsent).is_none());
    check_abandoned(&mut w.core, [sent, unsent]);
    assert!(w.core.recv_device_message(id, late).is_err());
    let fresh = w.core.nonces_available(id);
    assert_eq!(fresh.len(), 4);
    assert!(fresh.keys().all(|k| !old.contains_key(k)));
}

#[path = "wallet/signing.rs"]
mod signing;

#[path = "wallet/order.rs"]
mod order;

#[test]
fn warnings_reach_the_wallet_through_hello_sync_and_refusal() {
    let mut w = Wallet::new(1);
    let id = w.id();
    let old = w.snapshot();
    w.hello(HelloSource::Live, old.clone());
    w.rotate();
    let new = w.snapshot();
    w.hello(HelloSource::Live, new.clone());
    assert!(w.core.take_generation_warnings().next().is_none());
    w.hello(HelloSource::Live, old.clone());
    let ticket = w.core.sync_nonce_streams(id, 1).unwrap();
    w.core.recv_nonce_sync(id, &ticket, new).unwrap();
    w.hello(HelloSource::Live, old);
    let session = w.start(1);
    let req = w.request(session);
    let refusal = w.answer(req);
    w.core.recv_device_message(id, refusal).unwrap();
    assert_eq!(
        w.core.take_generation_warnings().collect::<Vec<_>>(),
        [(id, TWO_COPIES_WARNING); 4]
    );
    assert!(w.core.take_generation_warnings().next().is_none());
}

fn check_abandoned(core: &mut FrostCoordinator, expected: [frostsnap_core::SignSessionId; 2]) {
    let sessions = core
        .take_abandonments()
        .map(|event| {
            let frostsnap_core::coordinator::CoordinatorToUserMessage::SigningAbandoned {
                session_id,
            } = event
            else {
                panic!()
            };
            session_id
        })
        .collect::<std::collections::BTreeSet<_>>();
    assert_eq!(sessions, expected.into());
}

#[path = "wallet/exchanges.rs"]
mod exchanges;

#[path = "wallet/wide.rs"]
mod wide;

#[path = "wallet/legacy.rs"]
mod legacy;

#[path = "wallet/restart.rs"]
mod restart;

#[path = "wallet/indexes.rs"]
mod indexes;

#[path = "wallet/replay.rs"]
mod replay;

#[path = "wallet/retransmit.rs"]
mod retransmit;

#[path = "wallet/markers.rs"]
mod markers;

#[path = "wallet/state.rs"]
mod state;
