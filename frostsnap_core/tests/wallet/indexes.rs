use super::*;
use frostsnap_core::{
    coordinator::{keys::KeyMutation, signing::SigningMutation, Mutation, StartSignError},
    message::DeviceToCoordinatorMessage,
    DeviceId, SignSessionId,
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

const COPY: DeviceId = DeviceId([9; 33]);

fn with_copy() -> (Wallet, SignSessionId, DeviceToCoordinatorMessage) {
    let mut w = Wallet::new(2);
    w.sync(1);
    duplicate(&mut w, COPY);
    let session = w.start(1);
    let req = w.request(session);
    let share = w.answer(req);
    assert_eq!(w.core.signer_protocol(COPY), SignerProtocol::V1);
    (w, session, share)
}

#[test]
fn unselected_legacy_device_cannot_submit_a_selected_share() {
    let (mut w, _, share) = with_copy();
    let before = w.core.clone();
    assert!(w.core.recv_device_message(COPY, share).is_err());
    assert_eq!(w.core, before);
}

#[test]
fn unselected_copy_cannot_complete_a_session_by_repeating_a_share() {
    let (mut w, _, share) = with_copy();
    w.core.recv_device_message(w.id(), share.clone()).unwrap();
    let before = w.core.clone();
    assert!(w.core.recv_device_message(COPY, share).is_err());
    assert_eq!(w.core, before);
}

fn replay_selection_with_copy(w: &mut Wallet, id: SignSessionId) {
    let mut old = w.core.active_signing_sessions_by_ssid()[&id].clone();
    old.init.nonces.insert(COPY, old.init.nonces[&w.id()]);
    w.core.cancel_sign_session(id);
    w.core
        .apply_mutation(Mutation::Signing(SigningMutation::NewSigningSession(old)))
        .unwrap();
}

#[test]
fn even_a_selected_copy_cannot_supply_an_index_twice() {
    let (mut w, id, share) = with_copy();
    w.core.recv_device_message(w.id(), share.clone()).unwrap();
    replay_selection_with_copy(&mut w, id);
    let before = w.core.clone();
    assert!(w.core.recv_device_message(COPY, share).is_err());
    assert_eq!(w.core, before);
}

#[test]
fn replayed_duplicate_indexes_never_complete_or_panic() {
    let (mut w, id, share) = with_copy();
    w.core.recv_device_message(w.id(), share.clone()).unwrap();
    replay_selection_with_copy(&mut w, id);
    let DeviceToCoordinatorMessage::Signing(DeviceSigning::SignatureShare {
        signature_shares, ..
    }) = share
    else {
        panic!()
    };
    let applied = w.core.apply_mutation(Mutation::Signing(
        SigningMutation::GotSignatureSharesFromDevice {
            session_id: id,
            device_id: COPY,
            signature_shares,
        },
    ));
    assert!(applied.is_none());
    assert!(w.core.complete_sign_session(id).is_none());
    assert!(w.core.finished_signing_sessions().is_empty());
}
