use super::*;
use frostsnap_core::{
    coordinator::{keys::KeyMutation, Mutation, StartSignError},
    DeviceId,
};

fn duplicate(w: &mut Wallet, id: DeviceId) {
    let access = w.core.iter_access_structures().next().unwrap();
    let access_structure_ref = access.access_structure_ref();
    let share_index = access.device_to_share_indicies()[&w.id()];
    w.core.mutate(Mutation::Keygen(KeyMutation::NewShare {
        access_structure_ref,
        device_id: id,
        share_index,
    }));
}

#[test]
fn threshold_counts_distinct_share_indexes() {
    let mut w = Wallet::new(2);
    w.sync(1);
    let id = *w.signers.keys().next_back().unwrap();
    duplicate(&mut w, id);
    let before = w.core.clone();
    assert!(matches!(
        w.try_start(1),
        Err(StartSignError::NotEnoughDevicesSelected {
            selected: 1,
            threshold: 2
        })
    ));
    assert_eq!(w.core, before);
}

#[test]
fn reject_a_repeated_index_even_if_the_threshold_is_met() {
    let mut w = Wallet::new(2);
    w.sync(1);
    let copy = DeviceId([9; 33]);
    duplicate(&mut w, copy);
    w.core
        .record_signer_protocol(copy, SignerProtocol::OpenFrostGenerations)
        .unwrap();
    w.rotate();
    let extra = w.snapshot();
    w.core
        .recv_generation_hello(copy, HelloSource::Live, extra)
        .unwrap();
    let access = w.core.iter_access_structures().next().unwrap();
    let devices = access.devices().collect();
    let key = access.access_structure_ref();
    let before = w.core.clone();
    let result = w.core.start_sign(key, w.task(1), &devices, &mut w.rng);
    assert!(matches!(result, Err(StartSignError::DuplicateShareIndex)));
    assert_eq!(w.core, before);
}
