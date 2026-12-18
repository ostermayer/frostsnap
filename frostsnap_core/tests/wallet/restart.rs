use super::*;

fn restart(w: &mut Wallet) {
    let config = bincode::config::standard();
    let bytes = bincode::encode_to_vec(w.core.generation_state().unwrap(), config).unwrap();
    let (state, used) = bincode::decode_from_slice(&bytes, config).unwrap();
    assert_eq!(used, bytes.len());
    w.core = FrostCoordinator::new();
    w.core.restore_generation_state(state);
}

#[test]
fn ended_orders_stay_retired_after_restore() {
    let mut w = Wallet::new(1);
    let id = w.id();
    let ended = w.core.sync_nonce_streams(id, 0).unwrap();
    assert!(w.core.end_nonce_sync(&ended));
    let bad = w.core.sync_nonce_streams(id, 0).unwrap();
    let mut malformed = w.snapshot();
    malformed.segments.clear();
    assert!(w.core.recv_nonce_sync(id, &bad, malformed).is_err());
    let flushed = w.core.sync_nonce_streams(id, 0).unwrap();
    w.core.nonce_channel_flushed(id);
    let cancelled = w.core.dispatch_nonce_sync(id, 0).unwrap();
    cancelled.cancel();
    restart(&mut w);
    for ticket in [ended, bad, flushed, cancelled.ticket()] {
        let reply = w.snapshot();
        assert_eq!(
            w.core.recv_nonce_sync(id, &ticket, reply),
            Ok(GenerationEffect::Ignored)
        );
    }
    assert_eq!(w.core.generation(id), None);
}

#[test]
fn offline_sync_counts_until_a_newer_reply_applies() {
    let mut w = Wallet::new(1);
    let id = w.id();
    let saved = w.core.sync_nonce_streams(id, 0).unwrap();
    let first = w.snapshot();
    restart(&mut w);
    let live = w.core.sync_nonce_streams(id, 0).unwrap();
    assert_eq!(
        w.core.recv_nonce_sync(id, &saved, first),
        Ok(GenerationEffect::Applied)
    );
    assert_eq!(
        w.core.check_nonce_sync(id, 0),
        Err(GenerationError::Pending)
    );
    w.rotate();
    let second = w.snapshot();
    let generation = second.generation;
    let msg = DeviceSigning::GenerationNonces(second).into();
    let events = w.core.recv_device_message(id, msg).unwrap();
    assert!(
        matches!(&events[..], [frostsnap_core::coordinator::CoordinatorSend::ToUser(
        frostsnap_core::coordinator::CoordinatorToUserMessage::NonceSyncFinished {
            ticket, effect: GenerationEffect::Applied
        })] if *ticket == live)
    );
    assert_eq!(w.core.generation(id), Some(generation));
}

#[test]
fn retiring_an_offline_ticket_does_not_close_the_live_exchange() {
    let mut w = Wallet::new(1);
    let id = w.id();
    let old = w.core.sync_nonce_streams(id, 0).unwrap();
    restart(&mut w);
    let new = w.core.sync_nonce_streams(id, 0).unwrap();
    assert!(w.core.end_nonce_sync(&old));
    assert_eq!(
        w.core.check_nonce_sync(id, 0),
        Err(GenerationError::Pending)
    );
    restart(&mut w);
    let reply = w.snapshot();
    assert_eq!(
        w.core.recv_nonce_sync(id, &old, reply.clone()),
        Ok(GenerationEffect::Ignored)
    );
    assert_eq!(
        w.core.recv_nonce_sync(id, &new, reply),
        Ok(GenerationEffect::Applied)
    );
}
