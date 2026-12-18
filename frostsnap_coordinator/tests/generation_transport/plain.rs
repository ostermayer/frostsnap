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
