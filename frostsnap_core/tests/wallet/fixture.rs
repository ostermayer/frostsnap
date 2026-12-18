use super::*;
use common::{Run, TestDeviceKeyGen, TEST_ENCRYPTION_KEY};
use frostsnap_core::{
    bitcoin_transaction::{LocalSpk, TransactionTemplate},
    device::{DeviceToUserMessage, FrostSigner, KeyPurpose, NonceMode, NONCE_BATCH_SIZE},
    device_nonces::GENERATION_SLOTS,
    message::{
        signing::*, CoordinatorToDeviceMessage, DeviceSend, DeviceToCoordinatorMessage, RequestSign,
    },
    tweak::{BitcoinBip32Path, NormalIndex},
    DeviceId, SignSessionId, WireSignTask,
};
use rand::{rngs::StdRng, SeedableRng};
use std::collections::BTreeMap;

struct Env;
impl common::Env for Env {}

pub struct Wallet {
    pub core: FrostCoordinator,
    pub rng: StdRng,
    pub signers: BTreeMap<DeviceId, FrostSigner>,
}

impl Wallet {
    pub fn new(n: usize) -> Self {
        let mut rng = StdRng::seed_from_u64(23);
        let mut run = Run::generate_with_nonce_slots_and_batch_size(
            n,
            &mut rng,
            GENERATION_SLOTS,
            NONCE_BATCH_SIZE,
        );
        run.keygen(
            n as u16,
            KeyPurpose::Bitcoin(bitcoin::Network::Regtest),
            &mut Env,
            &mut rng,
        );
        run.check_mutations();
        let mut core = run.coordinator.clone();
        let mut signers = BTreeMap::new();
        for (&id, device) in &run.devices {
            let mut signer = device.clone().with_nonce_mode(NonceMode::SignerGenerations);
            signer.open_generation(&mut rng).unwrap();
            signers.insert(id, signer);
            core.record_signer_protocol(id, SignerProtocol::OpenFrostGenerations)
                .unwrap();
        }
        Self { core, signers, rng }
    }

    pub fn id(&self) -> DeviceId {
        *self.signers.keys().next().unwrap()
    }

    pub fn rotate(&mut self) {
        let id = self.id();
        self.signers
            .get_mut(&id)
            .unwrap()
            .open_generation(&mut self.rng)
            .unwrap();
    }

    pub fn snapshot(&mut self) -> GenerationNonces {
        self.read(self.id(), SyncNonceStreams::default())
    }

    pub fn read(&mut self, id: DeviceId, req: SyncNonceStreams) -> GenerationNonces {
        match self.deliver(id, CoordinatorSigning::SyncNonceStreams(req)) {
            DeviceSigning::GenerationNonces(reply) => reply,
            _ => panic!("expected a snapshot"),
        }
    }

    pub fn sync(&mut self, count: usize) {
        for id in self.signers.keys().copied().collect::<Vec<_>>() {
            let ticket = self.core.sync_nonce_streams(id, count).unwrap();
            let reply = self.read(id, ticket.request());
            assert_eq!(
                self.core.recv_nonce_sync(id, &ticket, reply).unwrap(),
                GenerationEffect::Applied
            );
        }
    }

    pub fn hello(&mut self, source: HelloSource, reply: GenerationNonces) -> GenerationEffect {
        self.core
            .recv_generation_hello(self.id(), source, reply)
            .unwrap()
    }

    pub fn deliver(&mut self, id: DeviceId, msg: CoordinatorSigning) -> DeviceSigning {
        let signer = self.signers.get_mut(&id).unwrap();
        let mut out = signer
            .recv_coordinator_message(CoordinatorToDeviceMessage::Signing(msg), &mut self.rng)
            .unwrap();
        if let Some(jobs) = signer.take_generation_jobs() {
            assert!(out.is_empty());
            return Self::finish_jobs(signer, jobs);
        }
        let DeviceSend::ToUser(prompt) = out.pop().unwrap() else {
            panic!()
        };
        Self::finish(signer, *prompt)
    }

    fn finish_jobs(
        signer: &mut FrostSigner,
        mut jobs: frostsnap_core::device_nonces::GenerationJobs,
    ) -> DeviceSigning {
        for _ in 0..200 {
            if let Some(reply) = signer
                .poll_generation(&mut jobs, &mut TestDeviceKeyGen)
                .unwrap()
            {
                return DeviceSigning::GenerationNonces(reply);
            }
        }
        panic!("nonce generation stalled")
    }

    fn finish(signer: &mut FrostSigner, prompt: DeviceToUserMessage) -> DeviceSigning {
        match prompt {
            DeviceToUserMessage::SignatureRequest { phase } => {
                let mut out = signer.sign_ack(*phase, &mut TestDeviceKeyGen).unwrap();
                let DeviceSend::ToCoordinator(msg) = out.pop().unwrap() else {
                    panic!()
                };
                let DeviceToCoordinatorMessage::Signing(msg) = *msg else {
                    panic!()
                };
                msg
            }
            _ => panic!(),
        }
    }

    pub fn task(&self, n: usize) -> WireSignTask {
        let master_appkey = self
            .core
            .iter_access_structures()
            .next()
            .unwrap()
            .master_appkey();
        let mut tx = TransactionTemplate::new();
        for i in 0..n {
            let owner = LocalSpk {
                master_appkey,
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

    pub fn try_start(
        &mut self,
        n: usize,
    ) -> Result<SignSessionId, frostsnap_core::coordinator::StartSignError> {
        let access = self
            .core
            .iter_access_structures()
            .next()
            .unwrap()
            .access_structure_ref();
        self.core.start_sign(
            access,
            self.task(n),
            &self.signers.keys().copied().collect(),
            &mut self.rng,
        )
    }

    pub fn start(&mut self, n: usize) -> SignSessionId {
        self.try_start(n).unwrap()
    }

    pub fn request(&mut self, session: SignSessionId) -> RequestSign {
        self.core
            .request_device_sign(session, self.id(), TEST_ENCRYPTION_KEY)
            .unwrap()
            .request_sign
    }

    pub fn answer(&mut self, request: RequestSign) -> DeviceToCoordinatorMessage {
        self.deliver(
            self.id(),
            CoordinatorSigning::RequestSign(Box::new(request)),
        )
        .into()
    }
}
