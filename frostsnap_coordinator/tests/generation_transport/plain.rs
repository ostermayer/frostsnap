use super::*;

#[test]
fn plain_sync_needs_no_spend() {
    let mut p = Pair::connect();
    let mut protocol =
        NonceReplenishProtocol::for_signers(&mut p.core, [p.id].into(), 4, 0, &mut p.rng, ())
            .unwrap();
    let reply = p.reply(&mut protocol);
    assert_eq!(
        protocol.recv_generation(&mut p.core, p.id, reply).unwrap(),
        GenerationEffect::Applied
    );
    assert!(p.core.check_signing_inputs(&[p.id].into(), 0).is_err());
}

fn plain(p: &mut Pair) -> NonceReplenishProtocol {
    NonceReplenishProtocol::for_signers(&mut p.core, [p.id].into(), 4, 0, &mut p.rng, ()).unwrap()
}

#[test]
fn ignored_snapshot_aborts_instead_of_crediting_windows() {
    let mut p = Pair::connect();
    let mut protocol = plain(&mut p);
    let reply = p.reply(&mut protocol);
    p.core
        .recv_generation_hello(p.id, HelloSource::Live, reply.clone())
        .unwrap();
    assert_eq!(
        protocol.recv_generation(&mut p.core, p.id, reply).unwrap(),
        GenerationEffect::Ignored
    );
    assert!(matches!(
        protocol.is_complete(),
        Some(frostsnap_coordinator::Completion::Abort { .. })
    ));
}

#[test]
fn drain_a_cancelled_reply_before_reusing_the_channel() {
    let mut p = Pair::connect();
    let mut protocol = plain(&mut p);
    let reply = p.reply(&mut protocol);
    protocol.cancel();
    assert_eq!(
        p.core.sync_nonce_streams(p.id, 0),
        Err(GenerationError::Pending)
    );
    assert_eq!(
        protocol.recv_generation(&mut p.core, p.id, reply).unwrap(),
        GenerationEffect::Ignored
    );
    assert!(p.core.generation(p.id).is_none());
    p.sync();
}

#[test]
fn generic_receive_credits_only_the_matching_exchange() {
    let mut p = Pair::connect();
    let mut protocol = plain(&mut p);
    let reply = p.reply(&mut protocol);
    let expected = reply.generation;
    let msg = DeviceSigning::GenerationNonces(reply);
    let out = p
        .core
        .recv_device_message(p.id, msg.clone().into())
        .unwrap();
    assert_eq!(p.core.generation(p.id), Some(expected));
    assert_eq!(out.len(), 1);
    for event in out {
        let CoordinatorSend::ToUser(event) = event else {
            panic!()
        };
        assert!(protocol.process_to_user_message(event));
    }
    assert!(matches!(
        protocol.is_complete(),
        Some(frostsnap_coordinator::Completion::Success)
    ));
    assert!(p.core.recv_device_message(p.id, msg.into()).is_err());
}

#[test]
fn generic_receive_drains_a_cancelled_exchange_without_applying() {
    let mut p = Pair::connect();
    let mut protocol = plain(&mut p);
    let reply = p.reply(&mut protocol);
    protocol.cancel();
    let msg = DeviceSigning::GenerationNonces(reply);
    let out = p.core.recv_device_message(p.id, msg.into()).unwrap();
    for event in out {
        let CoordinatorSend::ToUser(event) = event else {
            panic!()
        };
        assert!(protocol.process_to_user_message(event));
    }
    assert!(p.core.generation(p.id).is_none());
    assert!(matches!(
        protocol.is_complete(),
        Some(frostsnap_coordinator::Completion::Abort { .. })
    ));
    p.sync();
}

#[test]
fn check_for_intervening_signatures_at_dispatch() {
    let mut p = Pair::connect();
    p.keygen();
    p.sync();
    let before = p.core.clone();
    let mut protocol = plain(&mut p);
    assert!(before == p.core);
    let (session, _) = start(&mut p);
    assert!(protocol.poll().is_empty());
    assert!(matches!(
        protocol.poll_with_coordinator(&mut p.core),
        Err(GenerationError::Pending)
    ));
    p.core.cancel_sign_session(session);
    let reply = p.reply(&mut protocol);
    assert_eq!(
        protocol.recv_generation(&mut p.core, p.id, reply).unwrap(),
        GenerationEffect::Applied
    );
}

#[test]
fn an_applied_short_window_does_not_credit_a_wide_request() {
    let mut p = Pair::connect();
    p.sync();
    let mut protocol =
        NonceReplenishProtocol::for_signers(&mut p.core, [p.id].into(), 4, 31, &mut p.rng, ())
            .unwrap();
    let mut reply = p.reply(&mut protocol);
    for segment in &mut reply.segments {
        segment.nonces.truncate(30);
    }
    let msg = DeviceSigning::GenerationNonces(reply);
    let events = p.core.recv_device_message(p.id, msg.into()).unwrap();
    for event in events {
        let CoordinatorSend::ToUser(event) = event else {
            panic!()
        };
        assert!(protocol.process_to_user_message(event));
    }
    assert!(matches!(
        protocol.is_complete(),
        Some(frostsnap_coordinator::Completion::Abort { .. })
    ));
}
