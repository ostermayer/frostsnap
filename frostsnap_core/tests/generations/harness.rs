use super::*;
use frostsnap_core::{
    bitcoin_transaction::{LocalSpk, TransactionTemplate},
    device::{keys::KeyMutation::*, EncryptedSecretShare, KeyPurpose, Mutation, SaveShareMutation},
    tweak::{BitcoinBip32Path, NormalIndex, Xpub},
    AccessStructureKind, AccessStructureRef, CoordShareDecryptionContrib, DeviceId, MasterAppkey,
    WireSignTask,
};
use schnorr_fun::frost::{CoordinatorSignSession, SecretShare, SharedKey, SignatureShare};
use std::collections::BTreeMap;

#[path = "fixture.rs"]
mod fixture;
pub use fixture::transaction;
use fixture::*;
type Label = (DeviceId, GenerationId, NonceStreamId, u32);
type Bytes = [u8; 66];
const MAX_SYNC_POLLS: usize = 180 + 4;

#[derive(Default)]
struct Commitments {
    published: BTreeMap<Label, Bytes>,
    labels: BTreeMap<Bytes, Label>,
    used: BTreeMap<Bytes, SignSessionId>,
}

impl Commitments {
    fn record(&mut self, device: DeviceId, generation: GenerationId, segment: &NonceStreamSegment) {
        for (i, nonce) in segment.nonces.iter().enumerate() {
            let label = (
                device,
                generation,
                segment.stream_id,
                segment.index + i as u32,
            );
            let bytes = nonce.to_bytes();
            if let Some(previous) = self.published.insert(label, bytes) {
                assert_eq!(previous, bytes);
            }
            if let Some(previous) = self.labels.insert(bytes, label) {
                assert_eq!(previous, label);
            }
        }
    }

    fn verify(&mut self, request: &Spend, id: SignSessionId, shares: &[SignatureShare]) -> bool {
        assert_eq!(id, request.message.group_sign_req.session_id());
        assert_eq!(shares.len(), request.sessions.len());
        let first = request.message.device_sign_req.nonces;
        let mut accepted = true;
        for (i, (share, (session, key, reserved))) in
            shares.iter().zip(&request.sessions).enumerate()
        {
            let label = (
                request.device,
                request.generation,
                first.stream_id,
                first.index + i as u32,
            );
            let bytes = self.published[&label];
            if let Some(previous) = self.used.insert(bytes, id) {
                assert_eq!(previous, id);
            }
            let valid = session
                .verify_signature_share(key.verification_share(s!(1).public()), *share)
                .is_ok();
            assert_eq!(valid, bytes == *reserved);
            accepted &= valid;
        }
        accepted
    }
}

pub struct Spend {
    pub message: RequestSign,
    device: DeviceId,
    generation: GenerationId,
    sessions: Vec<(CoordinatorSignSession, SharedKey<EvenY>, Bytes)>,
}

pub struct Wallet {
    pub signer: FrostSigner<storage::Cell>,
    pub store: storage::Store,
    pub rng: StdRng,
    commitments: Commitments,
    pub live: GenerationId,
}

impl Wallet {
    pub fn new() -> Self {
        let mut rng = StdRng::seed_from_u64(23);
        let store = storage::Store::default();
        let keypair = schnorr_fun::fun::KeyPair::new(s!(7));
        let mut signer =
            FrostSigner::new(keypair, store.slots()).with_nonce_mode(NonceMode::SignerGenerations);
        install_key(&mut signer, &mut rng);
        let live = signer.open_generation(&mut rng).unwrap();
        Self {
            signer,
            store,
            rng,
            live,
            commitments: Commitments::default(),
        }
    }

    pub fn rotate(&mut self) {
        self.live = self.signer.open_generation(&mut self.rng).unwrap();
    }

    pub fn spend(&mut self, segment: &NonceStreamSegment, offset: usize, n: usize) -> Spend {
        let task = transaction(n);
        let device = self.signer.device_id();
        let sessions = self.reserve(&task, segment, offset);
        let group_sign_req = GroupSignReq {
            parties: [s!(1).public()].into(),
            agg_nonces: sessions.iter().map(|(s, _, _)| s.agg_binonce()).collect(),
            sign_task: task,
            access_structure_id: AccessStructureRef::from_root_shared_key(&root())
                .access_structure_id,
        };
        let device_sign_req = DeviceSignReq {
            nonces: CoordNonceStreamState {
                stream_id: segment.stream_id,
                index: segment.index + offset as u32,
                remaining: segment.nonces.len() as u32,
            },
            rootkey: root().public_key(),
            coord_share_decryption_contrib: contribution(device),
        };
        Spend {
            message: RequestSign {
                group_sign_req,
                device_sign_req,
            },
            device,
            generation: self.live,
            sessions,
        }
    }

    fn reserve(
        &mut self,
        task: &WireSignTask,
        segment: &NonceStreamSegment,
        offset: usize,
    ) -> Vec<(CoordinatorSignSession, SharedKey<EvenY>, Bytes)> {
        let master = MasterAppkey::derive_from_rootkey(root().public_key());
        let items = task.clone().check(master, PURPOSE).unwrap().sign_items();
        let app = Xpub::from_rootkey(root()).rootkey_to_master_appkey();
        let frost = schnorr_fun::frost::new_without_nonce_generation::<sha2::Sha256>();
        items
            .iter()
            .enumerate()
            .map(|(i, item)| {
                let key = item.app_tweak.derive_xonly_key(&app);
                let nonce = segment.nonces[offset + i];
                let session = frost.randomized_coordinator_sign_session(
                    &key,
                    BTreeMap::from([(s!(1).public(), nonce)]),
                    item.schnorr_fun_message(),
                    &mut self.rng,
                );
                (session, key, nonce.to_bytes())
            })
            .collect()
    }

    pub fn receive(&mut self, msg: CoordinatorSigning) -> DeviceToUserMessage {
        let before = self.store.snapshot();
        let mut sends = self
            .signer
            .recv_coordinator_message(CoordinatorToDeviceMessage::Signing(msg), &mut self.rng)
            .unwrap();
        assert!(self.store.snapshot() == before);
        assert_eq!(sends.len(), 1);
        let DeviceSend::ToUser(msg) = sends.pop().unwrap() else {
            panic!()
        };
        *msg
    }

    pub fn jobs(&mut self, msg: CoordinatorSigning) -> GenerationJobs {
        let before = self.store.snapshot();
        let out = self
            .signer
            .recv_coordinator_message(CoordinatorToDeviceMessage::Signing(msg), &mut self.rng)
            .unwrap();
        assert!(out.is_empty());
        assert!(self.store.snapshot() == before);
        self.signer.take_generation_jobs().unwrap()
    }

    pub fn finish(
        &mut self,
        mut jobs: GenerationJobs,
        refused: Option<SignSessionId>,
    ) -> Vec<NonceStreamSegment> {
        let before = self.store.snapshot();
        let reply = (0..MAX_SYNC_POLLS)
            .find_map(|_| {
                self.signer
                    .poll_generation(&mut jobs, &mut TestDeviceKeyGen)
                    .unwrap()
            })
            .expect("sync completes in bounded work");
        assert!(self.store.snapshot() == before);
        assert_eq!(reply.generation, self.live);
        assert_eq!(reply.refused, refused);
        assert_eq!(reply.segments.len(), 4);
        let wire = DeviceSigning::GenerationNonces(reply.clone());
        assert!(
            bincode::encode_to_vec(wire, bincode::config::standard())
                .unwrap()
                .len()
                < MAX_MESSAGE
        );
        for segment in &reply.segments {
            self.commitments
                .record(self.signer.device_id(), self.live, segment);
        }
        reply.segments
    }

    pub fn sync(&mut self, req: SyncNonceStreams) -> Vec<NonceStreamSegment> {
        let jobs = self.jobs(CoordinatorSigning::SyncNonceStreams(req));
        self.finish(jobs, None)
    }

    pub fn standard(&mut self) -> Vec<NonceStreamSegment> {
        let segments = self.sync(SyncNonceStreams::default());
        assert!(segments.iter().all(|s| s.nonces.len() == 30));
        segments
    }

    pub fn refuse(&mut self, r: &RequestSign) {
        let jobs = self.jobs(CoordinatorSigning::RequestSign(Box::new(r.clone())));
        let result = self.finish(jobs, Some(r.group_sign_req.session_id()));
        assert_eq!(result, self.standard());
    }

    pub fn prompt(&mut self, r: &RequestSign) -> SignPhase1 {
        let msg = CoordinatorSigning::RequestSign(Box::new(r.clone()));
        let DeviceToUserMessage::SignatureRequest { phase } = self.receive(msg) else {
            panic!("no prompt")
        };
        *phase
    }

    pub fn sign(&mut self, r: &Spend) -> Vec<SignatureShare> {
        let (accepted, shares) = self.submit(r);
        assert!(accepted);
        shares
    }

    pub fn submit(&mut self, r: &Spend) -> (bool, Vec<SignatureShare>) {
        let phase = self.prompt(&r.message);
        let mut sends = self.signer.sign_ack(phase, &mut TestDeviceKeyGen).unwrap();
        assert_eq!(sends.len(), 1);
        let DeviceSend::ToCoordinator(msg) = sends.pop().unwrap() else {
            panic!()
        };
        let wire = bincode::encode_to_vec(&*msg, bincode::config::standard()).unwrap();
        assert!(wire.len() < MAX_MESSAGE);
        let DeviceToCoordinatorMessage::Signing(DeviceSigning::SignatureShare {
            session_id,
            signature_shares,
            replenish_nonces: Some(segment),
        }) = *msg
        else {
            panic!()
        };
        let start = r.message.device_sign_req.nonces;
        assert_eq!(segment.stream_id, start.stream_id);
        assert_eq!(segment.index, start.index + signature_shares.len() as u32);
        assert_eq!(segment.nonces.len(), 30);
        self.commitments
            .record(self.signer.device_id(), self.live, &segment);
        (
            self.commitments.verify(r, session_id, &signature_shares),
            signature_shares,
        )
    }

    pub fn reject_ack(&mut self, phase: SignPhase1) {
        let before = self.store.snapshot();
        let session = phase.session_id;
        let replies = self.signer.sign_ack(phase, &mut TestDeviceKeyGen).unwrap();
        assert!(self.store.snapshot() == before);
        assert!(replies.is_empty());
        let batch = self.signer.take_generation_jobs().unwrap();
        self.finish(batch, Some(session));
    }
}
