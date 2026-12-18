use super::*;
use common::{Run, TEST_ENCRYPTION_KEY};
use frostsnap_core::{
    coordinator::{signing::SigningMutation, Mutation},
    device::KeyPurpose,
    nonce_stream::NonceStreamSegment,
    DeviceId, WireSignTask,
};
use rand::{rngs::StdRng, SeedableRng};

struct Env;
impl common::Env for Env {}

fn deliver(c: &mut FrostCoordinator, from: DeviceId, segment: NonceStreamSegment) {
    let reply = DeviceSigning::NonceResponse {
        segments: vec![segment],
    };
    c.recv_device_message(from, reply.into()).unwrap();
}

fn legacy_wallet() -> (FrostCoordinator, DeviceId, StdRng) {
    let mut rng = StdRng::seed_from_u64(23);
    let run = Run::start_after_keygen(1, 1, &mut Env, &mut rng, KeyPurpose::Test);
    let id = *run.devices.keys().next().unwrap();
    (run.coordinator.clone(), id, rng)
}

#[test]
fn late_v1_response_does_not_undo_consumption_of_a_reserved_window() {
    let (mut c, id, mut rng) = legacy_wallet();
    let earlier = Wallet::new(1).snapshot().segments.remove(0);
    let mut current = earlier.clone();
    current.index = 2 * earlier.nonces.len() as u32;
    let endpoint = current.index + 1;
    deliver(&mut c, id, current);
    let key = c
        .iter_access_structures()
        .next()
        .unwrap()
        .access_structure_ref();
    let task = WireSignTask::Test {
        message: "late".into(),
    };
    let session = c.start_sign(key, task, &[id].into(), &mut rng).unwrap();
    deliver(&mut c, id, earlier);
    let request = c
        .request_device_sign(session, id, TEST_ENCRYPTION_KEY)
        .unwrap();
    assert_eq!(
        request.request_sign.device_sign_req.nonces.index + 1,
        endpoint
    );
    c.cancel_sign_session(session);
    assert!(c.nonces_available(id).is_empty());
    assert_consumed(&c, endpoint);
}

fn assert_consumed(c: &FrostCoordinator, endpoint: u32) {
    assert!(c.staged_mutations().iter().any(|m| matches!(
        m.mutation, Mutation::Signing(SigningMutation::ConsumeNonces { up_to_but_not_including, .. })
        if up_to_but_not_including == endpoint
    )));
}
