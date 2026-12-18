use super::*;

#[test]
fn cancelling_does_not_suppress_legacy_opens() {
    let mut p = Pair::connect();
    let legacy = DeviceId([8; 33]);
    let mut protocol = NonceReplenishProtocol::for_signers(
        &mut p.core,
        [p.id, legacy].into(),
        4,
        1,
        &mut p.rng,
        (),
    )
    .unwrap();
    protocol.cancel();
    let mut sent = protocol.poll_with_coordinator(&mut p.core).unwrap();
    assert_eq!(sent.len(), 1);
    check_target(sent.pop().unwrap(), legacy, p.id);
}
