use super::*;
use frostsnap_core::device_nonces::GENERATION_SLOTS;

fn queue(w: &mut Wallet, message: CoordinatorSigning) {
    let out = w
        .signer
        .recv_coordinator_message(CoordinatorToDeviceMessage::Signing(message), &mut w.rng)
        .unwrap();
    assert!(out.is_empty());
}

fn refuse(w: &mut Wallet, window: &NonceStreamSegment) -> SignSessionId {
    let mut req = w.spend(window, 0, 1).message;
    let id = req.group_sign_req.session_id();
    req.device_sign_req.nonces.stream_id = NonceStreamId([0; 16]);
    queue(w, CoordinatorSigning::RequestSign(Box::new(req)));
    id
}

fn next(w: &mut Wallet, refused: Option<SignSessionId>) -> Vec<NonceStreamSegment> {
    let job = w.signer.take_generation_jobs().unwrap();
    w.finish(job, refused)
}

#[test]
fn keep_only_the_newest_bounded_set_of_refusals() {
    let mut w = Wallet::new();
    let windows = w.standard();
    let ids: Vec<_> = (0..GENERATION_SLOTS * 3)
        .map(|_| refuse(&mut w, &windows[0]))
        .collect();
    for &id in &ids[ids.len() - GENERATION_SLOTS..] {
        assert_eq!(next(&mut w, Some(id)), windows);
    }
    assert!(w.signer.take_generation_jobs().is_none());
}

#[test]
fn a_queued_sync_gets_a_turn_amid_refusals() {
    let mut w = Wallet::new();
    let windows = w.standard();
    queue(
        &mut w,
        CoordinatorSigning::SyncNonceStreams(Default::default()),
    );
    let first = refuse(&mut w, &windows[0]);
    assert_eq!(next(&mut w, Some(first)), windows);
    let second = refuse(&mut w, &windows[0]);
    assert_eq!(next(&mut w, None), windows);
    assert_eq!(next(&mut w, Some(second)), windows);
}
