use super::*;
use frostsnap_coordinator::persist::Persisted;

#[test]
fn failed_save_retries_the_abandonment_and_snapshot_together() {
    let mut pair = Pair::connect();
    pair.keygen();
    pair.sync();
    let id = pair.id;
    let mut db = rusqlite::Connection::open_in_memory().unwrap();
    let mut saved = Persisted::<FrostCoordinator>::new(&mut db, ()).unwrap();
    let session = persist_session(&mut saved, &mut db, pair);
    let reply = fresh_snapshot();
    let expected = reply.generation;
    db.execute_batch("CREATE TRIGGER fail_save BEFORE INSERT ON fs_generation_state BEGIN SELECT RAISE(ABORT, 'interrupted'); END;").unwrap();
    let result = saved.staged_mutate(&mut db, |c| {
        Ok(c.recv_generation_hello(id, HelloSource::Live, reply)?)
    });
    assert!(result.unwrap_err().to_string().contains("interrupted"));
    assert!(FrostCoordinator::load(&mut db, ())
        .unwrap()
        .get_sign_session(session)
        .is_some());
    db.execute_batch("DROP TRIGGER fail_save").unwrap();
    saved.staged_mutate(&mut db, |_| Ok(())).unwrap();
    let restored = FrostCoordinator::load(&mut db, ()).unwrap();
    assert_eq!(restored.generation(id), Some(expected));
    assert!(restored.get_sign_session(session).is_none());
    assert!(saved.staged_mutations().is_empty());
}

fn fresh_snapshot() -> GenerationNonces {
    let mut pair = Pair::connect();
    pair.signer.open_generation(&mut pair.rng).unwrap();
    let mut protocol = NonceReplenishProtocol::for_signers(
        &mut pair.core,
        [pair.id].into(),
        4,
        1,
        &mut pair.rng,
        (),
    )
    .unwrap();
    pair.reply(&mut protocol)
}

fn persist_session(
    saved: &mut Persisted<FrostCoordinator>,
    db: &mut rusqlite::Connection,
    mut pair: Pair,
) -> frostsnap_core::SignSessionId {
    saved
        .staged_mutate(db, |c| {
            *c = pair.core;
            let access = c
                .iter_access_structures()
                .next()
                .unwrap()
                .access_structure_ref();
            let task = WireSignTask::Test {
                message: "retry".into(),
            };
            Ok(c.start_sign(access, task, &[pair.id].into(), &mut pair.rng)?)
        })
        .unwrap()
}
