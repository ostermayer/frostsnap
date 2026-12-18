use super::*;
use frostsnap_coordinator::{signing::SigningDispatcher, DeviceMode};
use frostsnap_core::SignSessionId;

fn signing() -> (Pair, SigningDispatcher) {
    let mut p = Pair::connect();
    p.keygen();
    p.sync();
    let access = p
        .core
        .iter_access_structures()
        .next()
        .unwrap()
        .access_structure_ref();
    let task = WireSignTask::Test {
        message: "sign".into(),
    };
    let session = p
        .core
        .start_sign(access, task, &[p.id].into(), &mut p.rng)
        .unwrap();
    let dispatcher = SigningDispatcher::new([p.id].into(), access.key_id, session, ());
    (p, dispatcher)
}

#[test]
fn disconnected_dispatch_never_spends_a_reservation() {
    let (mut p, mut dispatcher) = signing();
    dispatcher.connected(p.id, DeviceMode::Ready);
    dispatcher.disconnected(p.id);
    let before = p.core.clone();
    let mut wire = vec![];
    let mut send = |session, id| {
        wire.push(p.core.request_device_sign(session, id, KEY)?);
        Ok(())
    };
    assert!(dispatcher
        .dispatch_sign_request(dispatcher.session_id, p.id, &mut send)
        .is_err());
    assert!(dispatcher.poll().is_empty());
    assert!(before == p.core);
    assert!(wire.is_empty());
    dispatcher.connected(p.id, DeviceMode::Ready);
    dispatcher
        .dispatch_sign_request(dispatcher.session_id, p.id, |session, id| {
            wire.push(p.core.request_device_sign(session, id, KEY)?);
            Ok(())
        })
        .unwrap();
    assert_eq!(wire.len(), 1);
    assert_eq!(
        p.core.sync_nonce_streams(p.id, 0),
        Err(GenerationError::Pending)
    );
}

#[test]
fn invalid_request_is_fallible() {
    let (mut p, _) = signing();
    let id = SignSessionId([0; SignSessionId::LEN]);
    assert!(p.core.request_device_sign(id, p.id, KEY).is_err());
}
