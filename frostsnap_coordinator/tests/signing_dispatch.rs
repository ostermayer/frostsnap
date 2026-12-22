#[allow(dead_code)]
mod fake_ports;

use fake_ports::{FakeDevice, FakePorts};
use frostsnap_coordinator::frostsnap_comms::signer_protocol::{
    SignerAnnouncement, SignerProtocolVersion, SIGNER_PROTOCOL_OPENFROST_GENERATIONS,
    SIGNER_PROTOCOL_V1,
};
use frostsnap_coordinator::frostsnap_comms::{CoordinatorSendBody, DeviceName, DeviceSendBody};
use frostsnap_coordinator::frostsnap_core::coordinator::{
    keys::KeyMutation, signing::SigningMutation, CompleteKey, CoordinatorToUserMessage,
    CoordinatorToUserSigningMessage, FrostCoordinator, Mutation, StagedMutation,
};
use frostsnap_coordinator::frostsnap_core::device::KeyPurpose;
use frostsnap_coordinator::frostsnap_core::message::{
    signing::CoordinatorSigning, CoordinatorToDeviceMessage,
};
use frostsnap_coordinator::frostsnap_core::nonce_stream::{NonceStreamId, NonceStreamSegment};
use frostsnap_coordinator::frostsnap_core::schnorr_fun::{
    binonce::Nonce,
    frost::SharedKey,
    fun::{g, marker::Normal, s, Point, G},
};
use frostsnap_coordinator::frostsnap_core::tweak::Xpub;
use frostsnap_coordinator::frostsnap_core::{
    AccessStructureId, AccessStructureKind, AccessStructureRef, Ciphertext, DeviceId, MasterAppkey,
    SignSessionId, SymmetricKey, WireSignTask,
};
use frostsnap_coordinator::persist::{Persist, Persisted};
use frostsnap_coordinator::signing::SigningDispatcher;
use frostsnap_coordinator::{DeviceChange, DeviceMode, PortDesc, UiProtocol, UsbSerialManager};
use rand::{rngs::StdRng, SeedableRng};
use rusqlite::Connection;
use std::collections::{BTreeSet, VecDeque};

fn signer_port(id: &str) -> PortDesc {
    PortDesc {
        id: id.into(),
        vid: 0x1209,
        pid: 0x0001,
        product: Some("FROST Signer".into()),
    }
}

fn acme(protocol: SignerProtocolVersion) -> SignerAnnouncement {
    SignerAnnouncement {
        protocol,
        maker: "Acme".into(),
        model: "S1".into(),
        software_version: "0.1.0".into(),
    }
}

fn poll(manager: &mut UsbSerialManager) -> Vec<DeviceChange> {
    (0..10).flat_map(|_| manager.poll_ports()).collect()
}

fn mutation_count(db: &Connection) -> i64 {
    db.query_row("SELECT COUNT(*) FROM fs_coordinator_mutations", [], |row| {
        row.get(0)
    })
    .unwrap()
}

fn setup_v1_signing_session(
    signer_id: DeviceId,
    encryption_key: SymmetricKey,
) -> (
    Connection,
    Persisted<FrostCoordinator>,
    SignSessionId,
    frostsnap_coordinator::frostsnap_core::KeyId,
) {
    let mut rng = StdRng::seed_from_u64(42);
    let mut db = Connection::open_in_memory().unwrap();
    let mut coord = Persisted::<FrostCoordinator>::new(&mut db, ()).unwrap();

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
    let encrypted_rootkey = Ciphertext::encrypt(encryption_key, &rootkey, &mut rng);

    let nonces: VecDeque<Nonce> = (0..4)
        .map(|_| {
            Nonce([
                Point::<Normal>::random(&mut rng),
                Point::<Normal>::random(&mut rng),
            ])
        })
        .collect();
    let nonce_segment = NonceStreamSegment {
        stream_id: NonceStreamId([9; 16]),
        nonces,
        index: 0,
    };

    let setup_mutations = [
        (
            Mutation::Keygen(KeyMutation::NewKey {
                key_name: "v1-key".into(),
                purpose: KeyPurpose::Test,
                complete_key: CompleteKey {
                    master_appkey,
                    encrypted_rootkey,
                    access_structures: Default::default(),
                },
            }),
            Some(key_id),
        ),
        (
            Mutation::Keygen(KeyMutation::NewAccessStructure {
                shared_key: app_shared_key,
                kind: AccessStructureKind::Master,
            }),
            Some(key_id),
        ),
        (
            Mutation::Keygen(KeyMutation::NewShare {
                access_structure_ref,
                device_id: signer_id,
                share_index: s!(1).public(),
            }),
            Some(key_id),
        ),
        (
            Mutation::Signing(SigningMutation::NewNonces {
                device_id: signer_id,
                nonce_segment,
            }),
            None,
        ),
    ];

    let mut staged = VecDeque::new();
    for (mutation, tied_to_key) in setup_mutations {
        let _ = coord.MUTATE_NO_PERSIST().apply_mutation(mutation.clone());
        staged.push_back(StagedMutation {
            mutation,
            tied_to_key,
        });
    }
    coord.as_ref().persist_update(&mut db, staged).unwrap();

    let session_id = coord
        .staged_mutate(&mut db, |core| {
            Ok(core.start_sign(
                access_structure_ref,
                WireSignTask::Test {
                    message: "sign me".into(),
                },
                &BTreeSet::from([signer_id]),
                &mut rng,
            )?)
        })
        .unwrap();

    (db, coord, session_id, key_id)
}

/// Mirrors `FfiCoordinator::request_device_sign`: verify session identity and dispatcher
/// readiness before mutating and persisting `FrostCoordinator`.
fn guarded_request_device_sign(
    coordinator: &mut Persisted<FrostCoordinator>,
    db: &mut Connection,
    signing: &mut SigningDispatcher,
    device_id: DeviceId,
    session_id: SignSessionId,
    encryption_key: SymmetricKey,
) -> anyhow::Result<()> {
    signing.ensure_ready_to_sign(session_id, device_id)?;
    let sign_req = coordinator.staged_mutate(db, |coordinator| {
        Ok(coordinator.request_device_sign(session_id, device_id, encryption_key)?)
    })?;
    signing.send_sign_request(sign_req);
    Ok(())
}

/// A delayed signing callback completing after a v1 signer reannounces as v2 (0x4f02) and is
/// refused must fail without consuming nonces or persisting `SentSignReq`.
#[test]
fn delayed_sign_request_after_v2_refusal_errors_without_mutating_core() {
    let mut rng = StdRng::seed_from_u64(7);
    let signer_id = DeviceId::new(Point::random(&mut rng));
    let encryption_key = SymmetricKey([3; 32]);
    let (mut db, mut coord, session_id, key_id) =
        setup_v1_signing_session(signer_id, encryption_key);

    let ports = FakePorts::default();
    let bob = DeviceName::try_from("Bob").unwrap();
    ports.plug(
        signer_port("signer"),
        vec![FakeDevice {
            id: signer_id,
            says_first: vec![DeviceSendBody::AnnounceSigner(acme(SIGNER_PROTOCOL_V1))],
            says_after_ack: vec![DeviceSendBody::SetName { name: bob.clone() }],
        }],
    );
    let mut manager = UsbSerialManager::new(Box::new(ports.clone()));
    poll(&mut manager);
    manager.accept_device_name(signer_id, bob.to_string());
    let changes = poll(&mut manager);
    assert!(changes
        .iter()
        .any(|c| matches!(c, DeviceChange::Registered { id, .. } if *id == signer_id)));

    let mut dispatcher =
        SigningDispatcher::new(BTreeSet::from([signer_id]), key_id, session_id, ());
    dispatcher.connected(signer_id, DeviceMode::Ready);
    assert!(dispatcher.connected_but_need_request.contains(&signer_id));

    let mutations_before = mutation_count(&db);

    // While the wallet-key prompt is pending, the signer reannounces as OpenFROST generations.
    ports.say(
        "signer",
        signer_id,
        DeviceSendBody::AnnounceSigner(acme(SIGNER_PROTOCOL_OPENFROST_GENERATIONS)),
    );
    let changes = poll(&mut manager);
    let mut saw_disconnect = false;
    for change in changes {
        if let DeviceChange::Disconnected { id } = change {
            assert_eq!(id, signer_id);
            dispatcher.disconnected(id);
            saw_disconnect = true;
        }
    }
    assert!(saw_disconnect);

    let err = guarded_request_device_sign(
        &mut coord,
        &mut db,
        &mut dispatcher,
        signer_id,
        session_id,
        encryption_key,
    )
    .expect_err("delayed signing callback after v2 refusal must return an error");
    assert!(
        err.to_string().to_lowercase().contains("ready"),
        "unexpected error: {err}"
    );

    assert_eq!(
        mutation_count(&db),
        mutations_before,
        "core must not persist nonce consumption or SentSignReq"
    );
    assert!(dispatcher.poll().is_empty());

    let reloaded = FrostCoordinator::load(&mut db, ()).unwrap();
    let session = &reloaded.active_signing_sessions_by_ssid()[&session_id];
    assert!(
        !session.sent_req_to_device.contains(&signer_id),
        "reloaded session must not record SentSignReq"
    );
}

#[test]
fn signing_dispatcher_rejects_wrong_session_canceled_finished_or_already_signed() {
    let mut rng = StdRng::seed_from_u64(8);
    let signer_id = DeviceId::new(Point::random(&mut rng));
    let key_id = frostsnap_coordinator::frostsnap_core::KeyId([1; 32]);
    let session_id = SignSessionId([2; SignSessionId::LEN]);
    let other_session = SignSessionId([9; SignSessionId::LEN]);

    // Wrong session ID.
    let mut dispatcher =
        SigningDispatcher::new(BTreeSet::from([signer_id]), key_id, session_id, ());
    dispatcher.connected(signer_id, DeviceMode::Ready);
    assert!(dispatcher
        .ensure_ready_to_sign(other_session, signer_id)
        .is_err());

    // Canceled dispatcher clears readiness and stays rejected even on reconnect.
    dispatcher.cancel();
    assert!(!dispatcher.connected_but_need_request.contains(&signer_id));
    assert!(dispatcher
        .ensure_ready_to_sign(session_id, signer_id)
        .is_err());
    dispatcher.connected(signer_id, DeviceMode::Ready);
    assert!(dispatcher
        .ensure_ready_to_sign(session_id, signer_id)
        .is_err());

    // Already got share from device.
    let mut dispatcher =
        SigningDispatcher::new(BTreeSet::from([signer_id]), key_id, session_id, ());
    dispatcher.connected(signer_id, DeviceMode::Ready);
    assert!(
        dispatcher.process_to_user_message(CoordinatorToUserMessage::Signing(
            CoordinatorToUserSigningMessage::GotShare {
                from: signer_id,
                session_id,
            }
        ))
    );
    assert!(dispatcher
        .ensure_ready_to_sign(session_id, signer_id)
        .is_err());

    // Already finished.
    let mut dispatcher =
        SigningDispatcher::new(BTreeSet::from([signer_id]), key_id, session_id, ());
    dispatcher.connected(signer_id, DeviceMode::Ready);
    assert!(
        dispatcher.process_to_user_message(CoordinatorToUserMessage::Signing(
            CoordinatorToUserSigningMessage::Signed {
                signatures: vec![],
                session_id,
            }
        ))
    );
    assert!(dispatcher
        .ensure_ready_to_sign(session_id, signer_id)
        .is_err());
}

#[test]
fn signing_dispatcher_sends_request_for_ready_v1_signer() {
    let mut rng = StdRng::seed_from_u64(9);
    let signer_id = DeviceId::new(Point::random(&mut rng));
    let encryption_key = SymmetricKey([5; 32]);
    let (mut db, mut coord, session_id, key_id) =
        setup_v1_signing_session(signer_id, encryption_key);

    let mut dispatcher =
        SigningDispatcher::new(BTreeSet::from([signer_id]), key_id, session_id, ());
    dispatcher.connected(signer_id, DeviceMode::Ready);

    guarded_request_device_sign(
        &mut coord,
        &mut db,
        &mut dispatcher,
        signer_id,
        session_id,
        encryption_key,
    )
    .unwrap();

    let queued = dispatcher.poll();
    assert_eq!(queued.len(), 1);
    assert!(matches!(
        queued[0].message_body,
        CoordinatorSendBody::Core(CoordinatorToDeviceMessage::Signing(
            CoordinatorSigning::RequestSign(_)
        ))
    ));
    assert!(!dispatcher.connected_but_need_request.contains(&signer_id));

    // A duplicate delayed callback for the same signer now fails without re-mutating core.
    let mutations_after = mutation_count(&db);
    assert!(guarded_request_device_sign(
        &mut coord,
        &mut db,
        &mut dispatcher,
        signer_id,
        session_id,
        encryption_key,
    )
    .is_err());
    assert_eq!(mutation_count(&db), mutations_after);
}
