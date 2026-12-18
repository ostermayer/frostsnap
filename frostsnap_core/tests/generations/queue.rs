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
fn full_refusal_queue_refuses_new_work_without_evicting_ids() {
    let mut w = Wallet::new();
    let windows = w.standard();
    let ids: Vec<_> = (0..GENERATION_SLOTS)
        .map(|_| refuse(&mut w, &windows[0]))
        .collect();
    let mut req = w.spend(&windows[0], 0, 1).message;
    req.device_sign_req.nonces.stream_id = NonceStreamId([0; 16]);
    reject_full(&mut w, CoordinatorSigning::RequestSign(Box::new(req)));
    for id in ids {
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
fn full_sync_queue_refuses_new_work_and_preserves_accepted_windows() {
    let mut w = Wallet::new();
    let stream = w.standard()[0].stream_id;
    let first = 31;
    let last = first + GENERATION_SLOTS as u32;
    for count in first..last {
        let request = wide(w.live, stream, count);
        queue(&mut w, CoordinatorSigning::SyncNonceStreams(request));
    }
    let extra = wide(w.live, stream, last);
    reject_full(&mut w, CoordinatorSigning::SyncNonceStreams(extra));
    for count in first..last {
        assert_eq!(next(&mut w, None)[0].nonces.len(), count as usize);
    }
    assert!(w.signer.take_generation_jobs().is_none());
}

fn reject_full(w: &mut Wallet, message: CoordinatorSigning) {
    let msg = CoordinatorToDeviceMessage::Signing(message);
    let err = w
        .signer
        .recv_coordinator_message(msg, &mut w.rng)
        .unwrap_err();
    assert!(err.to_string().contains("pending generation jobs"));
}

#[test]
fn taken_refusal_survives_readback_failure_and_reopens_once() {
    use storage::Fault;
    let mut w = Wallet::new();
    let windows = w.standard();
    let request = w.spend(&windows[0], 0, 1);
    let phase = w.prompt(&request.message);
    let refused = refuse(&mut w, &windows[1]);
    let mut work = w.signer.take_generation_jobs().unwrap();
    assert!(w
        .signer
        .poll_generation(&mut work, &mut TestDeviceKeyGen)
        .unwrap()
        .is_none());
    w.store.inject(Fault::DropWrite);
    assert!(w.signer.sign_ack(phase, &mut TestDeviceKeyGen).is_err());
    w.store.inject(Fault::None);
    w.rotate();
    let new = w.signer.take_generation_jobs().expect("retained refusal");
    assert!(w
        .signer
        .poll_generation(&mut work, &mut TestDeviceKeyGen)
        .is_err());
    let reply = w.finish(new, Some(refused));
    assert!(w.signer.take_generation_jobs().is_none());
    assert_eq!(reply, w.standard());
}

#[test]
fn dropping_a_handle_does_not_drop_the_accepted_request() {
    let mut w = Wallet::new();
    let windows = w.standard();
    let id = refuse(&mut w, &windows[0]);
    let work = w.signer.take_generation_jobs().unwrap();
    assert!(w.signer.take_generation_jobs().is_none());
    drop(work);
    assert_eq!(next(&mut w, Some(id)), windows);
    assert!(w.signer.take_generation_jobs().is_none());
}
