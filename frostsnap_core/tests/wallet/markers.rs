use super::*;

fn reject_unsolicited(w: &mut Wallet) {
    let msg = DeviceSigning::GenerationNonces(w.snapshot()).into();
    assert!(w.core.recv_device_message(w.id(), msg).is_err());
}

#[test]
fn flushing_a_live_or_ended_exchange_removes_its_marker() {
    for end in [false, true] {
        let mut w = Wallet::new(1);
        let ticket = w.core.sync_nonce_streams(w.id(), 0).unwrap();
        if end {
            assert!(w.core.end_nonce_sync(&ticket));
        }
        w.core.nonce_channel_flushed(w.id());
        reject_unsolicited(&mut w);
    }
}

#[test]
fn an_ended_exchange_can_drain_only_one_frame() {
    let mut w = Wallet::new(1);
    let ticket = w.core.sync_nonce_streams(w.id(), 0).unwrap();
    assert!(w.core.end_nonce_sync(&ticket));
    let msg = DeviceSigning::GenerationNonces(w.snapshot()).into();
    assert!(w.core.recv_device_message(w.id(), msg).unwrap().is_empty());
    reject_unsolicited(&mut w);
}

#[test]
fn an_invalid_live_reply_consumes_the_exchange() {
    let mut w = Wallet::new(1);
    let id = w.id();
    let ticket = w.core.sync_nonce_streams(id, 0).unwrap();
    let mut bad = w.snapshot();
    bad.segments.clear();
    assert!(w.core.recv_nonce_sync(id, &ticket, bad).is_err());
    reject_unsolicited(&mut w);
}

#[test]
fn a_refusal_on_the_explicit_sync_path_consumes_the_exchange() {
    let mut w = Wallet::new(1);
    let id = w.id();
    w.sync(1);
    let ticket = w.core.sync_nonce_streams(id, 0).unwrap();
    let mut bad = w.snapshot();
    bad.refused = Some(w.start(1));
    assert!(w.core.recv_nonce_sync(id, &ticket, bad).is_err());
    reject_unsolicited(&mut w);
}

#[test]
fn an_incomplete_wide_reply_consumes_the_exchange() {
    let mut w = Wallet::new(1);
    let id = w.id();
    w.sync(1);
    w.core.sync_nonce_streams(id, 31).unwrap();
    let msg = DeviceSigning::GenerationNonces(w.snapshot()).into();
    w.core.recv_device_message(id, msg).unwrap();
    reject_unsolicited(&mut w);
}

#[test]
fn a_cancelled_handle_releases_the_slot_on_its_first_reply() {
    let mut w = Wallet::new(1);
    let id = w.id();
    let handle = w.core.dispatch_nonce_sync(id, 0).unwrap();
    handle.cancel();
    let msg = DeviceSigning::GenerationNonces(w.snapshot()).into();
    w.core.recv_device_message(id, msg).unwrap();
    reject_unsolicited(&mut w);
}
