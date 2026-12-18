use super::*;
pub(super) const PURPOSE: KeyPurpose = KeyPurpose::Bitcoin(bitcoin::Network::Regtest);
pub(super) const MAX_MESSAGE: usize = 32 * 1024;
pub(super) fn root() -> SharedKey {
    SharedKey::from_poly(vec![g!(42 * G).normalize().mark_zero()])
        .non_zero()
        .unwrap()
}

pub(super) fn contribution(device: DeviceId) -> CoordShareDecryptionContrib {
    CoordShareDecryptionContrib::for_master_share(device, s!(1).public(), &root())
}

pub(super) fn install_key(signer: &mut FrostSigner<storage::Cell>, rng: &mut StdRng) {
    let reference = AccessStructureRef::from_root_shared_key(&root());
    let encrypted_secret_share = EncryptedSecretShare::encrypt(
        SecretShare {
            index: s!(1).public(),
            share: s!(42).mark_zero(),
        },
        reference,
        contribution(signer.device_id()),
        &mut TestDeviceKeyGen,
        rng,
    );
    signer.mutate(Mutation::Keygen(NewKey {
        key_id: reference.key_id,
        key_name: "test".into(),
        purpose: PURPOSE,
    }));
    signer.mutate(Mutation::Keygen(NewAccessStructure {
        access_structure_ref: reference,
        threshold: 1,
        kind: AccessStructureKind::Master,
    }));
    signer.mutate(Mutation::Keygen(SaveShare(Box::new(SaveShareMutation {
        access_structure_ref: reference,
        encrypted_secret_share,
    }))));
}

pub fn transaction(n: usize) -> WireSignTask {
    let mut tx = TransactionTemplate::new();
    for i in 0..n {
        let owner = LocalSpk {
            master_appkey: MasterAppkey::derive_from_rootkey(root().public_key()),
            bip32_path: BitcoinBip32Path::external(NormalIndex::new(i as u32).unwrap()),
        };
        tx.push_imaginary_owned_input(owner, bitcoin::Amount::from_sat(1000));
    }
    tx.push_foreign_output(bitcoin::TxOut {
        value: bitcoin::Amount::from_sat(500),
        script_pubkey: bitcoin::ScriptBuf::new(),
    });
    WireSignTask::BitcoinTransaction(tx)
}

#[test]
fn consolidation_requires_a_fresh_generation() {
    use frostsnap_core::device::{restoration::ConsolidatePhase, CompleteSecretShare};
    let mut w = Wallet::new();
    let phase = ConsolidatePhase {
        complete_share: CompleteSecretShare {
            access_structure_ref: AccessStructureRef::from_root_shared_key(&root()),
            key_name: "test".into(),
            purpose: PURPOSE,
            threshold: 1,
            secret_share: SecretShare {
                index: s!(1).public(),
                share: s!(42).mark_zero(),
            },
        },
        coord_contrib: contribution(w.signer.device_id()),
    };
    let mut jobs = w.jobs(CoordinatorSigning::SyncNonceStreams(Default::default()));
    let _ = w
        .signer
        .finish_consolidation(&mut TestDeviceKeyGen, phase, &mut w.rng);
    assert!(w
        .signer
        .poll_generation(&mut jobs, &mut TestDeviceKeyGen)
        .is_err());
    assert!(w.signer.nonce_slots().live_generation().is_none());
    w.rotate();
    w.standard();
}
