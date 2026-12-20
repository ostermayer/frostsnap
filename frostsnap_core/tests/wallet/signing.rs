use super::*;
use common::TEST_ENCRYPTION_KEY;
use frostsnap_core::{
    message::{signing::CoordinatorSigning, DeviceToCoordinatorMessage::Signing, RequestSign},
    SignSessionId,
};

fn sign(w: &mut Wallet, count: usize) -> SignSessionId {
    let id = w.id();
    let session = w.start(count);
    let request = w.request(session);
    let reply = w.answer(request);
    w.core.recv_device_message(id, reply).unwrap();
    assert_eq!(
        w.core.finished_signing_sessions()[&session]
            .signatures
            .len(),
        count
    );
    session
}

#[test]
fn a_stale_hello_bootstraps_then_a_refusal_retires_the_session() {
    let mut w = Wallet::new(1);
    let id = w.id();
    let stale = w.snapshot();
    w.rotate();
    assert_eq!(
        w.hello(HelloSource::File, stale.clone()),
        GenerationEffect::Applied
    );
    let old = w.start(1);
    let request = w.request(old);
    let answer = w.answer(request);
    let Signing(DeviceSigning::GenerationNonces(reply)) = &answer else {
        panic!()
    };
    assert_eq!(reply.refused, Some(old));
    let live = reply.generation;
    w.core.recv_device_message(id, answer).unwrap();
    assert!(w.core.get_sign_session(old).is_none());
    assert_eq!(w.hello(HelloSource::File, stale), GenerationEffect::Ignored);
    assert_eq!(w.core.generation(id), Some(live));
    assert_ne!(sign(&mut w, 1), old);
}

#[test]
fn replay_has_the_same_digest_shares_and_single_replenishment() {
    let mut w = Wallet::new(1);
    let id = w.id();
    w.sync(3);
    let session = w.start(3);
    let req = w.request(session);
    let replay = w.request(session);
    let digest = |r: &RequestSign| r.device_sign_req.request_digest(session).unwrap();
    assert_eq!(digest(&req), digest(&replay));
    let first = w.answer(req);
    let second = w.answer(replay);
    let bytes = |a| bincode::encode_to_vec(a, bincode::config::standard()).unwrap();
    assert_eq!(bytes(&first), bytes(&second));
    w.core.recv_device_message(id, second).unwrap();
    let before = w.core.clone();
    let events = w.core.recv_device_message(id, first).unwrap();
    assert!(events.is_empty() && w.core == before);
    assert_eq!(
        w.core.finished_signing_sessions()[&session]
            .signatures
            .len(),
        3
    );
    assert!(w.core.nonces_available(id).values().all(|&n| n == 30));
    let next = w.start(1);
    assert_eq!(w.request(next).device_sign_req.nonces.index, 3);
}

#[test]
fn the_later_signing_reply_wins_over_a_delayed_sync() {
    let mut w = Wallet::new(1);
    let id = w.id();
    w.sync(1);
    let sync = w.core.sync_nonce_streams(id, 1).unwrap();
    let stale = w.snapshot();
    sign(&mut w, 1);
    assert_eq!(
        w.core.recv_nonce_sync(id, &sync, stale).unwrap(),
        GenerationEffect::Ignored
    );
    let second = w.start(1);
    assert_eq!(w.request(second).device_sign_req.nonces.index, 1);
}

#[test]
fn invalid_share_or_replenishment_never_changes_the_reservation() {
    let mut w = Wallet::new(1);
    let id = w.id();
    w.sync(1);
    let session = w.start(1);
    let request = w.request(session);
    let other = w.start(1);
    let other_request = w.request(other);
    let mut wrong = w.answer(other_request.clone());
    let Signing(DeviceSigning::SignatureShare { session_id, .. }) = &mut wrong else {
        panic!()
    };
    *session_id = session;
    assert!(w.core.recv_device_message(id, wrong).is_err());
    let correct = w.answer(request);
    let mut wrong = correct.clone();
    let Signing(DeviceSigning::SignatureShare {
        replenish_nonces: Some(segment),
        ..
    }) = &mut wrong
    else {
        panic!()
    };
    segment.stream_id = other_request.device_sign_req.nonces.stream_id;
    assert!(w.core.recv_device_message(id, wrong).is_err());
    w.core.recv_device_message(id, correct).unwrap();
    assert!(w.core.finished_signing_sessions().contains_key(&session));
    assert!(!w.core.finished_signing_sessions().contains_key(&other));
}

fn answer_second(w: &mut Wallet, session: SignSessionId) {
    let second = *w.signers.keys().last().unwrap();
    let req = w
        .core
        .request_device_sign(session, second, TEST_ENCRYPTION_KEY)
        .unwrap();
    let answer = w.deliver(
        second,
        CoordinatorSigning::RequestSign(Box::new(req.request_sign)),
    );
    w.core.recv_device_message(second, answer.into()).unwrap();
}

#[test]
fn one_signer_moving_abandons_the_whole_multisigner_session() {
    let mut w = Wallet::new(2);
    w.sync(1);
    let first = w.id();
    let second = *w.signers.keys().last().unwrap();
    let old = w.start(1);
    for id in [first, second] {
        assert_eq!(w.core.session_generation(old, id), w.core.generation(id));
    }
    answer_second(&mut w, old);
    w.rotate();
    let req = w.request(old);
    let refusal = w.answer(req);
    w.core.recv_device_message(first, refusal).unwrap();
    assert!(w.core.get_sign_session(old).is_none());
    let new = w.start(1);
    let req = w.request(new);
    let answer = w.answer(req);
    w.core.recv_device_message(first, answer).unwrap();
    assert!(!w.core.finished_signing_sessions().contains_key(&new));
    answer_second(&mut w, new);
    assert!(w.core.finished_signing_sessions().contains_key(&new));
}

#[test]
fn a_wide_sync_precedes_a_large_spend_and_only_one_stream_widens() {
    let mut w = Wallet::new(1);
    let id = w.id();
    w.sync(1);
    for count in [31, 90] {
        assert!(w.try_start(count).is_err());
        w.sync(count);
        let windows = w.core.nonces_available(id);
        assert_eq!(windows.values().filter(|&&n| n == count as u32).count(), 1);
        assert_eq!(windows.values().filter(|&&n| n == 30).count(), 3);
        sign(&mut w, count);
        assert!(w.core.nonces_available(id).values().all(|&n| n == 30));
    }
    assert!(w.core.sync_nonce_streams(id, 91).is_err());
    assert!(w.try_start(91).unwrap_err().to_string().contains("90"));
}

#[test]
fn no_reservation_too_close_to_the_end_of_a_stream() {
    let mut w = Wallet::new(1);
    let mut reply = w.snapshot();
    for s in &mut reply.segments {
        s.index = u32::MAX - 31;
    }
    w.hello(HelloSource::Live, reply);
    assert!(w.try_start(1).is_err());
}

fn exhaust(w: &mut Wallet) -> RequestSign {
    let mut requests = Vec::new();
    for i in 0..30 {
        let session = w.start(1);
        let request = w.request(session);
        assert_eq!(request.device_sign_req.nonces.index, i);
        requests.push(request);
        w.core.cancel_sign_session(session);
    }
    let first = requests.remove(0);
    let stream = first.device_sign_req.nonces.stream_id;
    assert!(!w.core.nonces_available(w.id()).contains_key(&stream));
    w.sync(1);
    assert_eq!(w.core.nonces_available(w.id())[&stream], 30);
    first
}

fn compete(w: &mut Wallet, old_first: bool, abandoned: RequestSign, current: RequestSign) {
    let id = w.id();
    let (winner, loser) = if old_first {
        (abandoned, current)
    } else {
        (current, abandoned)
    };
    let signed = w.answer(winner);
    let refused = w.answer(loser);
    assert!(matches!(
        signed,
        Signing(DeviceSigning::SignatureShare { .. })
    ));
    assert!(matches!(
        refused,
        Signing(DeviceSigning::GenerationNonces(_))
    ));
    let (late, expected) = if old_first {
        (signed, refused)
    } else {
        (refused, signed)
    };
    assert!(w.core.recv_device_message(id, late).is_err());
    w.core.recv_device_message(id, expected).unwrap();
}

#[test]
fn one_of_two_competing_sessions_signs_after_abandon_and_resync() {
    for old_first in [true, false] {
        let mut w = Wallet::new(1);
        w.sync(1);
        let abandoned = exhaust(&mut w);
        let new = w.start(1);
        let current = w.request(new);
        assert_eq!(
            abandoned.device_sign_req.nonces,
            current.device_sign_req.nonces
        );
        assert_ne!(abandoned.group_sign_req.session_id(), new);
        compete(&mut w, old_first, abandoned, current);
        assert_eq!(
            w.core.finished_signing_sessions().contains_key(&new),
            !old_first
        );
        assert!(!w.core.active_signing_sessions_by_ssid().contains_key(&new));
        sign(&mut w, 1);
    }
}

#[test]
fn completed_session_keeps_its_generation_until_forgotten() {
    let mut w = Wallet::new(1);
    let id = w.id();
    w.sync(1);
    let old = w.core.generation(id).unwrap();
    let session = sign(&mut w, 1);
    w.rotate();
    w.sync(1);
    assert_ne!(w.core.generation(id), Some(old));
    assert_eq!(w.core.session_generation(session, id), Some(old));
    w.core.forget_finished_sign_session(session).unwrap();
    assert_eq!(w.core.session_generation(session, id), None);

    let session = sign(&mut w, 1);
    let key = w.core.finished_signing_sessions()[&session].key_id;
    w.core.delete_key(key);
    assert_eq!(w.core.session_generation(session, id), None);
    assert!(w.core.generation(id).is_some());
}

#[test]
fn only_resend_to_a_signer_still_owing_a_share() {
    let mut w = Wallet::new(2);
    w.sync(1);
    let second = *w.signers.keys().last().unwrap();
    let session = w.start(1);
    answer_second(&mut w, session);
    let before = w.core.clone();
    assert!(w
        .core
        .try_request_device_sign(session, second, TEST_ENCRYPTION_KEY)
        .is_err());
    assert_eq!(w.core, before);
}

#[test]
fn an_unavailable_index_never_drains_a_window() {
    let mut w = Wallet::new(1);
    let mut window = w.snapshot().segments.remove(0);
    let saved = window.clone();
    assert!(!window.delete_up_to(u32::MAX));
    assert_eq!(window, saved);
}
