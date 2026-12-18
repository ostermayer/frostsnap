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
