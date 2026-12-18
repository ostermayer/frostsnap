use super::*;
use crate::nonce_stream::GenerationId;
use crate::SignTask;
use alloc::collections::BTreeSet;
use device_nonces::{Binding, GenerationJobs, NoncesUnavailable, Permit, MAX_GENERATION_ITEMS};
use signing::{CoordinatorSigning, GenerationNonces, SyncNonceStreams};

#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub enum NonceMode {
    #[default]
    CoordinatorNamed,
    SignerGenerations,
}

impl<S: NonceStreamSlot + core::fmt::Debug> FrostSigner<S> {
    pub fn with_nonce_mode(mut self, mode: NonceMode) -> Self {
        self.nonce_mode = mode;
        self
    }

    /// Drop queued work and hand the running process sole authority across a lock.
    pub fn suspend_generation(&mut self) -> Option<device_nonces::GenerationContinuity> {
        if self.nonce_mode != NonceMode::SignerGenerations {
            return None;
        }
        self.nonce_slots.suspend_generation()
    }

    /// Resume only after verifying the sealed bytes against the digest last
    /// committed by this process. Discard old jobs and never resume a restore.
    pub fn resume_generation(
        &mut self,
        continuity: device_nonces::GenerationContinuity,
    ) -> Result<(), NoncesUnavailable> {
        if self.nonce_mode != NonceMode::SignerGenerations {
            return Err(NoncesUnavailable::InvalidGeneration);
        }
        self.nonce_slots.resume_generation(continuity)
    }

    /// Stage this in a transaction. Commit it and discard old jobs before serving messages.
    /// After a failed read-back, drain any retained refusals from the new generation.
    pub fn open_generation(
        &mut self,
        rng: &mut (impl rand_core::RngCore + rand_core::CryptoRng),
    ) -> Result<GenerationId, NoncesUnavailable> {
        if self.nonce_mode != NonceMode::SignerGenerations {
            return Err(NoncesUnavailable::InvalidGeneration);
        }
        self.nonce_slots.open_generation(rng)
    }

    /// After receiving a v2 signing message or approving a prompt, take any
    /// queued replies before dispatching another message. A refusal can
    /// interrupt a queued sync. Subsequent replies alternate. These return
    /// an empty immediate outbox. Only poll_generation can finish the reply.
    /// Finish one handle at a time. Dropping it makes the request available
    /// again. A full queue rejects new work until a reply completes.
    pub fn take_generation_jobs(&mut self) -> Option<GenerationJobs> {
        self.nonce_slots.take_generation_jobs()
    }

    /// Do at most one binonce of work. Only publish the returned snapshot.
    pub fn poll_generation(
        &mut self,
        jobs: &mut GenerationJobs,
        prf: &mut impl DeviceSecretDerivation,
    ) -> Result<Option<GenerationNonces>, NoncesUnavailable> {
        if self.nonce_mode != NonceMode::SignerGenerations {
            return Err(NoncesUnavailable::InvalidGeneration);
        }
        self.nonce_slots.poll_generation(jobs, prf)
    }

    fn generation_jobs(
        &mut self,
        req: SyncNonceStreams,
        refused: Option<SignSessionId>,
    ) -> Result<Vec<DeviceSend>, NoncesUnavailable> {
        self.nonce_slots.sync_jobs(req, refused)?;
        Ok(Vec::new())
    }

    pub(super) fn generation_message(
        &mut self,
        msg: CoordinatorSigning,
    ) -> Result<Vec<DeviceSend>, NoncesUnavailable> {
        match msg {
            CoordinatorSigning::OpenNonceStreams(_) => {
                self.generation_jobs(Default::default(), None)
            }
            CoordinatorSigning::SyncNonceStreams(req) => self.generation_jobs(req, None),
            CoordinatorSigning::RequestSign(req) => {
                let id = req.group_sign_req.session_id();
                let live = self.nonce_slots.live_slots()?;
                let Some(phase) = self.prepare_generation(*req, id, &live) else {
                    return self.generation_jobs(Default::default(), Some(id));
                };
                if self.authorize_generation(&phase, live).is_none() {
                    return self.generation_jobs(Default::default(), Some(id));
                }
                let prompt = DeviceToUserMessage::SignatureRequest {
                    phase: Box::new(phase),
                };
                Ok(vec![DeviceSend::ToUser(Box::new(prompt))])
            }
        }
    }

    fn prepare_generation(
        &self,
        req: RequestSign,
        session_id: SignSessionId,
        live: &[device_nonces::GenerationSlot],
    ) -> Option<SignPhase1> {
        let device = req.device_sign_req;
        let slot = live
            .iter()
            .find(|s| s.nonce_stream_id == device.nonces.stream_id)?;
        let key = self.keys.get(&KeyId::from_rootkey(device.rootkey))?;
        check_request_size(&req.group_sign_req, device.rootkey)?;
        let group = req.group_sign_req.check(device.rootkey, key.purpose).ok()?;
        let encrypted_secret_share = held_share(key, &group)?;
        let binding = Binding {
            generation: slot.generation,
            digest: device.request_digest(session_id).ok()?,
        };
        Some(SignPhase1 {
            group_sign_req: group,
            device_sign_req: device,
            session_id,
            encrypted_secret_share,
            binding: Some(binding),
        })
    }

    fn authorize_generation(
        &self,
        phase: &SignPhase1,
        live: Vec<device_nonces::GenerationSlot>,
    ) -> Option<Permit> {
        let binding = phase.binding?;
        let device = &phase.device_sign_req;
        if !live.iter().any(|s| {
            s.generation == binding.generation && s.nonce_stream_id == device.nonces.stream_id
        }) {
            return None;
        }
        let key = self.keys.get(&KeyId::from_rootkey(device.rootkey))?;
        let group = &phase.group_sign_req;
        if held_share(key, group)? != phase.encrypted_secret_share {
            return None;
        }
        let count = check_items(group)?;
        if binding.digest != device.request_digest(phase.session_id).ok()? {
            return None;
        }
        binding.authorize(live, phase.session_id, device.nonces, count)
    }

    pub(super) fn check_approval(
        &mut self,
        phase: &SignPhase1,
    ) -> Result<Option<Permit>, ActionError> {
        let live = self.nonce_slots.live_slots().map_err(storage_error)?;
        Ok(self.authorize_generation(phase, live))
    }

    pub(super) fn refuse_approval(
        &mut self,
        session: SignSessionId,
    ) -> Result<Vec<DeviceSend>, ActionError> {
        self.generation_jobs(Default::default(), Some(session))
            .map_err(storage_error)
    }
}

fn storage_error(e: NoncesUnavailable) -> ActionError {
    ActionError::StateInconsistent(e.to_string())
}

fn held_share(
    key: &KeyData,
    group: &GroupSignReq<CheckedSignTask>,
) -> Option<EncryptedSecretShare> {
    let access = key.access_structures.get(&group.access_structure_id)?;
    if group.parties.is_empty() || group.parties.len() < usize::from(access.threshold) {
        return None;
    }
    group
        .parties
        .iter()
        .find_map(|party| access.shares.get(party).copied())
}

// Count only the inputs this key signs. Reject oversized requests before
// checking the transaction, deriving scripts or calculating its fee.
fn check_request_size(group: &GroupSignReq, rootkey: schnorr_fun::fun::Point) -> Option<()> {
    let count = group.agg_nonces.len();
    if !(1..=MAX_GENERATION_ITEMS as usize).contains(&count) {
        return None;
    }
    if let crate::WireSignTask::BitcoinTransaction(tx) = &group.sign_task {
        let key = crate::MasterAppkey::derive_from_rootkey(rootkey);
        let owned = tx
            .inputs()
            .iter()
            .filter(|i| i.owner().local_owner_key() == Some(key))
            .take(count + 1)
            .count();
        if owned != count {
            return None;
        }
    }
    Some(())
}

fn check_items(group: &GroupSignReq<CheckedSignTask>) -> Option<u32> {
    let count = match &group.sign_task.inner {
        SignTask::BitcoinTransaction { tx_template, .. } => tx_template.iter_our_inputs().count(),
        SignTask::Test { .. } | SignTask::Nostr { .. } => 1,
    };
    if !(1..=MAX_GENERATION_ITEMS as usize).contains(&count) || count != group.agg_nonces.len() {
        return None;
    }
    let mut seen = BTreeSet::new();
    for nonce in &group.agg_nonces {
        let bytes = nonce.to_bytes();
        if bytes
            .chunks_exact(bytes.len() / 2)
            .any(|point| point.iter().all(|b| *b == 0))
            || !seen.insert(bytes)
        {
            return None;
        }
    }
    Some(count as u32)
}
