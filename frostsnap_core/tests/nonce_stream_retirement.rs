//! Device firmware from before #694 was fixed answers a nonce stream it's behind on with nonces from
//! its own index. The coordinator never takes back nonces below a stream's index, so once sign
//! requests the device never signed have used a stream up, that firmware can't refill it. The
//! coordinator retires such a stream and opens a fresh one in its place.

use common::{RunWith, TestDeviceKeyGen, TestSlot, TEST_ENCRYPTION_KEY};
use env::TestEnv;
use frostsnap_core::device::KeyPurpose;
use frostsnap_core::device_nonces::{MemoryNonceSlot, NonceJob, NonceStreamSlot, SecretNonceSlot};
use frostsnap_core::message::{signing::DeviceSigning, DeviceSend, DeviceToCoordinatorMessage};
use frostsnap_core::nonce_stream::{CoordNonceStreamState, NonceStreamId};
use frostsnap_core::{DeviceId, Versioned};
use rand_chacha::rand_core::SeedableRng;
use rand_chacha::ChaCha20Rng;
use std::collections::BTreeSet;

mod common;
mod env;

const NONCE_STREAMS: usize = 4;
const NONCE_SLOTS: usize = 8;
const NONCE_BATCH_SIZE: u32 = 10;
/// Enough lost sign requests to use up every stream.
const ALL_THE_NONCES: u32 = NONCE_STREAMS as u32 * NONCE_BATCH_SIZE;

/// A nonce slot that answers the coordinator as firmware from before #694 was fixed does: from its
/// own index, even when it's behind the coordinator's.
#[derive(Clone, Debug, Default, PartialEq)]
struct OldFirmwareSlot(MemoryNonceSlot);

impl NonceStreamSlot for OldFirmwareSlot {
    fn read_slot_versioned(&mut self) -> Option<Versioned<SecretNonceSlot>> {
        self.0.read_slot_versioned()
    }

    fn write_slot_versioned(&mut self, value: Versioned<&SecretNonceSlot>) {
        self.0.write_slot_versioned(value)
    }

    fn reconcile_coord_nonce_stream_state(
        &mut self,
        state: CoordNonceStreamState,
        nonce_batch_size: u32,
    ) -> Option<NonceJob> {
        let value = self.read_slot()?;
        let our_index = value.index;
        if our_index > state.index || state.remaining < nonce_batch_size {
            Some(value.nonce_task(None, nonce_batch_size as usize))
        } else if our_index == state.index {
            None
        } else {
            Some(value.nonce_task(None, (state.index - our_index) as usize))
        }
    }
}

#[test]
fn old_firmware_can_still_sign_after_lost_requests_use_up_every_stream() {
    let (mut env, mut rng) = (TestEnv::default(), ChaCha20Rng::from_seed([42u8; 32]));
    let (mut run, device_id) = start::<OldFirmwareSlot>(&mut env, &mut rng);
    let opened = streams_with_nonces(&run, device_id);

    lose_sign_requests(&mut run, device_id, ALL_THE_NONCES, &mut rng);
    assert_eq!(streams_with_nonces(&run, device_id), BTreeSet::new());

    // The first reconnect finds the device can't refill its streams, the next opens fresh ones.
    // Retiring them is saved, so it survives a restart in between.
    reconnect(&mut run, &mut env, &mut rng);
    run.restart_coordinator();
    reconnect(&mut run, &mut env, &mut rng);
    let fresh = streams_with_nonces(&run, device_id);
    assert_eq!(fresh.len(), NONCE_STREAMS);
    assert!(
        fresh.is_disjoint(&opened),
        "the used up streams were replaced"
    );

    let signed = run.sign_test_message("after", &mut env, &mut rng);
    assert!(env.signatures.contains_key(&signed));
    assert_eq!(run.nonces_asked_in_more_than_one_session(), []);
}

#[test]
fn a_retired_stream_is_never_used_again_even_after_a_rollback() {
    let (mut env, mut rng) = (TestEnv::default(), ChaCha20Rng::from_seed([42u8; 32]));
    let (mut run, device_id) = start::<OldFirmwareSlot>(&mut env, &mut rng);

    let first = run.sign_test_message("before the snapshot", &mut env, &mut rng);
    let (_, stream_id, _, _) = *run
        .nonces_asked()
        .iter()
        .find(|(.., session_id)| *session_id == first)
        .unwrap();
    let snapshot = run.device(device_id).nonce_slots().clone();
    for i in 0..NONCE_BATCH_SIZE {
        run.sign_test_message(&format!("lost to the rollback {i}"), &mut env, &mut rng);
    }
    lose_sign_requests(&mut run, device_id, NONCE_BATCH_SIZE, &mut rng);

    *run.device(device_id).nonce_slots() = snapshot;
    reconnect(&mut run, &mut env, &mut rng);
    reconnect(&mut run, &mut env, &mut rng);
    let retired_at = run.nonces_asked().len();

    // The rolled back device offers the stream's nonces again, as a late answer would.
    let offer = old_firmware_offer(&mut run, device_id, stream_id);
    run.extend_from_device(device_id, [offer]);
    run.run_until_finished(&mut env, &mut rng).unwrap();
    assert!(!streams_with_nonces(&run, device_id).contains(&stream_id));

    for i in 0..ALL_THE_NONCES {
        run.sign_test_message(&format!("after the rollback {i}"), &mut env, &mut rng);
    }
    let asked_after = &run.nonces_asked()[retired_at..];
    assert!(asked_after.iter().all(|asked| asked.1 != stream_id));
    assert_eq!(run.nonces_asked_in_more_than_one_session(), []);
}

#[test]
fn old_firmware_keeps_its_streams_through_a_few_lost_requests() {
    let (mut env, mut rng) = (TestEnv::default(), ChaCha20Rng::from_seed([42u8; 32]));
    let (mut run, device_id) = start::<OldFirmwareSlot>(&mut env, &mut rng);
    let opened = streams_with_nonces(&run, device_id);

    for round in 0..3 {
        lose_sign_requests(&mut run, device_id, NONCE_BATCH_SIZE / 2, &mut rng);
        reconnect(&mut run, &mut env, &mut rng);
        run.sign_test_message(&format!("round {round}"), &mut env, &mut rng);
    }

    assert_eq!(streams_with_nonces(&run, device_id), opened);
    assert_eq!(run.nonces_asked_in_more_than_one_session(), []);
}

#[test]
fn new_firmware_refills_used_up_streams_instead_of_retiring_them() {
    let (mut env, mut rng) = (TestEnv::default(), ChaCha20Rng::from_seed([42u8; 32]));
    let (mut run, device_id) = start::<MemoryNonceSlot>(&mut env, &mut rng);
    let opened = run.coordinator.nonces_available(device_id);

    lose_sign_requests(&mut run, device_id, ALL_THE_NONCES, &mut rng);
    reconnect(&mut run, &mut env, &mut rng);

    assert_eq!(run.coordinator.nonces_available(device_id), opened);
    let signed = run.sign_test_message("after", &mut env, &mut rng);
    assert!(env.signatures.contains_key(&signed));
    assert_eq!(run.nonces_asked_in_more_than_one_session(), []);
}

/// One device, whose nonce slots are of type `S`, with a key and its nonce streams open.
fn start<S: TestSlot>(env: &mut TestEnv, rng: &mut ChaCha20Rng) -> (RunWith<S>, DeviceId) {
    let mut run = RunWith::<S>::generate_with_nonce_slots_and_batch_size(
        1,
        rng,
        NONCE_SLOTS,
        NONCE_BATCH_SIZE,
    );
    run.keygen(1, KeyPurpose::Test, env, rng);
    reconnect(&mut run, env, rng);
    let device_id = *run.device_set().iter().next().unwrap();
    (run, device_id)
}

/// The device connects, and the coordinator opens and tops up its nonce streams.
fn reconnect<S: TestSlot>(run: &mut RunWith<S>, env: &mut TestEnv, rng: &mut ChaCha20Rng) {
    let devices = run.device_set();
    let request = run
        .coordinator
        .maybe_request_nonce_replenishment(&devices, NONCE_STREAMS, rng);
    run.extend(request);
    run.run_until_finished(env, rng).unwrap();
}

/// Asks the device to sign `n` times, but the requests never reach it, as when they're lost or the
/// device declines them.
fn lose_sign_requests<S: TestSlot>(
    run: &mut RunWith<S>,
    device_id: DeviceId,
    n: u32,
    rng: &mut ChaCha20Rng,
) {
    for i in 0..n {
        let session_id = run.start_sign_test_message(&format!("lost {i}"), rng);
        let _lost = run
            .coordinator
            .request_device_sign(session_id, device_id, TEST_ENCRYPTION_KEY);
        run.coordinator.cancel_sign_session(session_id);
    }
}

fn streams_with_nonces<S: TestSlot>(
    run: &RunWith<S>,
    device_id: DeviceId,
) -> BTreeSet<NonceStreamId> {
    run.coordinator
        .nonces_available(device_id)
        .into_keys()
        .collect()
}

/// A batch of the stream's nonces from the device's own index, as old firmware offers them.
fn old_firmware_offer<S: TestSlot>(
    run: &mut RunWith<S>,
    device_id: DeviceId,
    stream_id: NonceStreamId,
) -> DeviceSend {
    let slot = run
        .device(device_id)
        .nonce_slots()
        .get(stream_id)
        .and_then(|slot| slot.read_slot())
        .unwrap();
    let mut job = slot.nonce_task(None, (3 * NONCE_BATCH_SIZE) as usize);
    job.run_until_finished(&mut TestDeviceKeyGen);
    DeviceSend::ToCoordinator(Box::new(DeviceToCoordinatorMessage::Signing(
        DeviceSigning::NonceResponse {
            segments: vec![job.into_segment()],
        },
    )))
}
