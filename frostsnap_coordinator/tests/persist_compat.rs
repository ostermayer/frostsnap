use bdk_chain::rusqlite_impl::migrate_schema;
use frostsnap_coordinator::persist::{Persist, Persisted};
use frostsnap_core::{
    coordinator::{
        generations::{HelloSource, SignerProtocol},
        keys::KeyMutation,
        CompleteKey, FrostCoordinator, Mutation, StagedMutation,
    },
    device::{KeyPurpose, NONCE_BATCH_SIZE},
    device_nonces::GENERATION_SLOTS,
    message::signing::GenerationNonces,
    nonce_stream::{GenerationId, NonceStreamId, NonceStreamSegment},
    schnorr_fun::{
        binonce::Nonce,
        frost::SharedKey,
        fun::{g, marker::Normal, s, Point, G},
    },
    tweak::Xpub,
    AccessStructureId, AccessStructureKind, AccessStructureRef, Ciphertext, DeviceId, MasterAppkey,
    SymmetricKey, WireSignTask,
};
use rand::{rngs::StdRng, SeedableRng};
use rusqlite::Connection;
use std::collections::{BTreeSet, VecDeque};

const OPT_IN_SCHEMA_NAME: &str = "frostsnap_coordinator";
const OPT_IN_MIGRATIONS: &[&str] = &[
    "CREATE TABLE IF NOT EXISTS fs_coordinator_mutations (
       id INTEGER PRIMARY KEY AUTOINCREMENT,
       mutation BLOB NOT NULL,
       tied_to_key TEXT,
       tied_to_restoration TEXT,
       version INTEGER NOT NULL
     )",
    "CREATE TABLE fs_generation_state (
        id INTEGER PRIMARY KEY CHECK (id = 1),
        state BLOB NOT NULL
     )",
];

fn migrate_opt_in_db(conn: &mut Connection) {
    let tx = conn.transaction().unwrap();
    migrate_schema(&tx, OPT_IN_SCHEMA_NAME, OPT_IN_MIGRATIONS).unwrap();
    tx.commit().unwrap();
}

fn sample_generation_hello(generation: u8) -> GenerationNonces {
    let mut rng = StdRng::seed_from_u64(u64::from(generation) + 1);
    GenerationNonces {
        generation: GenerationId([generation; 16]),
        refused: None,
        segments: (0..GENERATION_SLOTS)
            .map(|i| {
                let nonces = (0..NONCE_BATCH_SIZE)
                    .map(|_| {
                        Nonce([
                            Point::<Normal>::random(&mut rng),
                            Point::<Normal>::random(&mut rng),
                        ])
                    })
                    .collect();
                NonceStreamSegment {
                    stream_id: NonceStreamId([i as u8; 16]),
                    nonces,
                    index: 0,
                }
            })
            .collect(),
    }
}

fn setup_key_on_coordinator(
    core: &mut FrostCoordinator,
    db: &mut Connection,
    device_id: DeviceId,
    encryption_key: SymmetricKey,
    rng: &mut StdRng,
) -> AccessStructureRef {
    let root_poly = vec![g!(42 * G).normalize().mark_zero()];
    let root_shared_key = SharedKey::from_poly(root_poly).non_zero().unwrap();
    let rootkey = root_shared_key.public_key();
    let app_shared_key = Xpub::from_rootkey(root_shared_key).rootkey_to_master_appkey();
    let access_structure_id =
        AccessStructureId::from_app_poly(app_shared_key.key.point_polynomial());
    let master_appkey = MasterAppkey::from_xpub_unchecked(&app_shared_key);
    let key_id = master_appkey.key_id();
    let access_structure_ref = AccessStructureRef {
        key_id,
        access_structure_id,
    };
    let encrypted_rootkey = Ciphertext::encrypt(encryption_key, &rootkey, rng);

    let mutations = [
        Mutation::Keygen(KeyMutation::NewKey {
            key_name: "test-key".into(),
            purpose: KeyPurpose::Test,
            complete_key: CompleteKey {
                master_appkey,
                encrypted_rootkey,
                access_structures: Default::default(),
            },
        }),
        Mutation::Keygen(KeyMutation::NewAccessStructure {
            shared_key: app_shared_key,
            kind: AccessStructureKind::Master,
        }),
        Mutation::Keygen(KeyMutation::NewShare {
            access_structure_ref,
            device_id,
            share_index: s!(1).public(),
        }),
    ];

    let mut staged = VecDeque::new();
    for mutation in mutations {
        let _ = core.apply_mutation(mutation.clone());
        staged.push_back(StagedMutation {
            mutation,
            tied_to_key: Some(key_id),
        });
    }
    core.persist_update(db, staged).unwrap();
    access_structure_ref
}

/// Reopening a database persisted by the opt-in v2 coordinator with an active generation signing
/// session must fail with a compatibility error rather than silently reloading it as v1 state.
#[test]
fn v1_coordinator_refuses_database_with_generation_snapshot() {
    let mut db = Connection::open_in_memory().unwrap();
    migrate_opt_in_db(&mut db);

    let mut rng = StdRng::seed_from_u64(99);
    let device_id = DeviceId([7; 33]);
    let encryption_key = SymmetricKey([11; 32]);

    let mut core = FrostCoordinator::new();
    let access_structure_ref =
        setup_key_on_coordinator(&mut core, &mut db, device_id, encryption_key, &mut rng);

    core.record_signer_protocol(device_id, SignerProtocol::OpenFrostGenerations)
        .unwrap();
    core.recv_generation_hello(device_id, HelloSource::Live, sample_generation_hello(1))
        .unwrap();
    let _session_id = core
        .start_sign(
            access_structure_ref,
            WireSignTask::Test {
                message: "hello v2".into(),
            },
            &BTreeSet::from([device_id]),
            &mut rng,
        )
        .unwrap();

    // Persist staged NewSigningSession and the generation snapshot exactly as 0736052 did.
    let staged = core.take_staged_mutations();
    assert!(!staged.is_empty());
    core.persist_update(&mut db, staged).unwrap();
    let gen_state = core
        .generation_state()
        .expect("v2 coordinator populated generation state");
    let bytes = bincode::encode_to_vec(gen_state, bincode::config::standard()).unwrap();
    db.execute(
        "INSERT OR REPLACE INTO fs_generation_state (id, state) VALUES (1, ?1)",
        [bytes],
    )
    .unwrap();

    let load_err = match FrostCoordinator::load(&mut db, ()) {
        Ok(_) => panic!("v1 loader must refuse a database with fs_generation_state rows"),
        Err(err) => err,
    };
    let msg = load_err.to_string().to_lowercase();
    assert!(
        msg.contains("generation") || msg.contains("v2"),
        "expected clear compatibility error, got: {load_err}"
    );

    let new_err = match Persisted::<FrostCoordinator>::new(&mut db, ()) {
        Ok(_) => panic!("Persisted::new must refuse a database with fs_generation_state rows"),
        Err(err) => err,
    };
    let msg = new_err.to_string().to_lowercase();
    assert!(
        msg.contains("generation") || msg.contains("v2"),
        "expected clear compatibility error, got: {new_err}"
    );
}

/// Databases without `fs_generation_state`, or where `fs_generation_state` exists from the opt-in
/// schema migration but holds no rows, continue to load normally as v1.
#[test]
fn v1_coordinator_accepts_database_with_empty_or_absent_generation_table() {
    // 1. Standard v1 database (table absent).
    let mut v1_db = Connection::open_in_memory().unwrap();
    let loaded = Persisted::<FrostCoordinator>::new(&mut v1_db, ()).unwrap();
    assert!(loaded.generation_state().is_none());

    // 2. Database migrated by 0736052 where fs_generation_state exists but has no rows.
    let mut empty_v2_table_db = Connection::open_in_memory().unwrap();
    migrate_opt_in_db(&mut empty_v2_table_db);
    let loaded = Persisted::<FrostCoordinator>::new(&mut empty_v2_table_db, ()).unwrap();
    assert!(loaded.generation_state().is_none());
    let loaded_direct = FrostCoordinator::load(&mut empty_v2_table_db, ()).unwrap();
    assert!(loaded_direct.generation_state().is_none());
}
