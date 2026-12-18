mod common;
use common::TestDeviceKeyGen;
use frostsnap_core::{
    device_nonces::{MemoryNonceSlot, NonceStreamSlot, SecretNonceSlot},
    nonce_stream::{CoordNonceStreamState, NonceStreamId},
    SignSessionId,
};

fn rejects_empty(slot: &mut impl NonceStreamSlot, id: u8) {
    let state = CoordNonceStreamState {
        stream_id: NonceStreamId([id; 16]),
        index: 0,
        remaining: 0,
    };
    assert!(slot
        .sign_guaranteeing_nonces_destroyed(
            SignSessionId([1; 32]),
            state,
            1,
            [],
            &mut TestDeviceKeyGen,
            30,
        )
        .is_err());
}

#[test]
fn missing_slot_returns_an_error() {
    rejects_empty(&mut MemoryNonceSlot::default(), 1);
}

fn initialized() -> MemoryNonceSlot {
    let mut slot = MemoryNonceSlot::default();
    slot.write_slot(&SecretNonceSlot {
        index: 0,
        nonce_stream_id: NonceStreamId([1; 16]),
        ratchet_prg_seed_material: [2; 32],
        last_used: 0,
        signing_state: None,
    })
    .unwrap();
    slot
}

#[test]
fn stream_mismatch_returns_an_error() {
    rejects_empty(&mut initialized(), 2);
}

#[test]
fn empty_session_returns_an_error() {
    rejects_empty(&mut initialized(), 1);
}
