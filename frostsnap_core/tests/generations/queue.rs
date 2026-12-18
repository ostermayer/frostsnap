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

#[test]
fn pending_sync_does_not_block_an_open_or_second_sync() {
    let mut w = Wallet::new();
    let windows = w.standard();
    let first = wide(w.live, windows[0].stream_id, 31);
    let second = wide(w.live, windows[1].stream_id, 32);
    queue(&mut w, CoordinatorSigning::SyncNonceStreams(first));
    queue(&mut w, CoordinatorSigning::SyncNonceStreams(second));
    queue(
        &mut w,
        CoordinatorSigning::OpenNonceStreams(OpenNonceStreams { streams: vec![] }),
    );
    assert_eq!(next(&mut w, None)[0].nonces.len(), 31);
    assert_eq!(next(&mut w, None)[1].nonces.len(), 32);
    assert_eq!(next(&mut w, None), windows);
    assert!(w.signer.take_generation_jobs().is_none());
}

#[test]
fn an_open_while_a_snapshot_waits_gets_a_full_reply() {
    let mut w = Wallet::new();
    let windows = w.standard();
    queue(
        &mut w,
        CoordinatorSigning::SyncNonceStreams(Default::default()),
    );
    queue(
        &mut w,
        CoordinatorSigning::OpenNonceStreams(OpenNonceStreams { streams: vec![] }),
    );
    assert_eq!(next(&mut w, None), windows);
    assert_eq!(next(&mut w, None), windows);
}

#[test]
fn a_refusal_survives_failed_readback_until_reopening() {
    use storage::Fault;
    let mut w = Wallet::new();
    let windows = w.standard();
    let request = w.spend(&windows[0], 0, 1);
    let phase = w.prompt(&request.message);
    let refused = refuse(&mut w, &windows[1]);
    queue(
        &mut w,
        CoordinatorSigning::SyncNonceStreams(Default::default()),
    );
    w.store.inject(Fault::DropWrite);
    assert!(w.signer.sign_ack(phase, &mut TestDeviceKeyGen).is_err());
    assert!(w.signer.take_generation_jobs().is_none());
    w.store.inject(Fault::None);
    w.rotate();
    let reply = next(&mut w, Some(refused));
    assert!(w.signer.take_generation_jobs().is_none());
    assert_eq!(reply, w.standard());
}

#[test]
fn excess_syncs_preserve_the_oldest_requests_and_the_latest_window() {
    let mut w = Wallet::new();
    let stream = w.standard()[0].stream_id;
    let first = 31;
    let last = first + GENERATION_SLOTS as u32;
    for count in first..=last {
        let request = wide(w.live, stream, count);
        queue(&mut w, CoordinatorSigning::SyncNonceStreams(request));
    }
    for count in (first..last - 1).chain([last]) {
        assert_eq!(next(&mut w, None)[0].nonces.len(), count as usize);
    }
    assert!(w.signer.take_generation_jobs().is_none());
}
