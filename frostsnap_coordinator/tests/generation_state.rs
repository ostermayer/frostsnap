use frostsnap_coordinator::persist::{Persist, Persisted};
use frostsnap_core::{
    coordinator::{generations::*, FrostCoordinator},
    device_nonces::GENERATION_SLOTS,
    message::signing::GenerationNonces,
    nonce_stream::{GenerationId, NonceStreamId, NonceStreamSegment},
    DeviceId,
};
use rusqlite::Connection;

fn hello(generation: u8) -> GenerationNonces {
    GenerationNonces {
        generation: GenerationId([generation; 16]),
        refused: None,
        segments: (0..GENERATION_SLOTS)
            .map(|i| NonceStreamSegment {
                stream_id: NonceStreamId([i as u8; 16]),
                nonces: Default::default(),
                index: u32::MAX - 1,
            })
            .collect(),
    }
}

#[test]
fn announcements_and_request_order_survive_a_restart_without_legacy_mutations() {
    let id = DeviceId([7; 33]);
    let mut db = Connection::open_in_memory().unwrap();
    let mut core = Persisted::<FrostCoordinator>::new(&mut db, ()).unwrap();
    let ticket = core
        .staged_mutate(&mut db, |c| {
            c.record_signer_protocol(id, SignerProtocol::OpenFrostGenerations)?;
            c.recv_generation_hello(id, HelloSource::File, hello(1))?;
            let ticket = c.sync_nonce_streams(id, 1)?;
            c.recv_generation_hello(id, HelloSource::Live, hello(2))?;
            Ok(ticket)
        })
        .unwrap();
    let mut loaded = FrostCoordinator::load(&mut db, ()).unwrap();
    assert_eq!(
        loaded.signer_protocol(id),
        SignerProtocol::OpenFrostGenerations
    );
    assert_eq!(loaded.generation(id), Some(hello(2).generation));
    assert_eq!(
        loaded.recv_nonce_sync(id, &ticket, hello(1)).unwrap(),
        GenerationEffect::Ignored
    );
    assert_eq!(
        loaded
            .recv_generation_hello(id, HelloSource::Live, hello(1))
            .unwrap(),
        GenerationEffect::TwoCopies
    );
}

#[test]
fn an_older_wallet_database_needs_no_generation_record() {
    let mut db = Connection::open_in_memory().unwrap();
    let core = Persisted::<FrostCoordinator>::new(&mut db, ()).unwrap();
    assert!(core.generation_state().is_none());
    assert_eq!(
        core.signer_protocol(DeviceId::default()),
        SignerProtocol::V1
    );
}
