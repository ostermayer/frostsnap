use super::*;
use core::fmt;

/// Four default windows fit the offline envelope even when one grows to 90.
pub const GENERATION_SLOTS: usize = 4;

/// V0 has the same discriminant and body as Versioned::V0(SecretNonceSlot).
/// Only nonce slots have a second version. Other versioned data stays unchanged.
#[derive(Clone, Debug, PartialEq, bincode::Encode, bincode::Decode)]
pub enum SlotVersion {
    V0(SecretNonceSlot),
    V1(GenerationSlot),
}

#[derive(Clone, PartialEq, bincode::Encode, bincode::Decode)]
pub struct GenerationSlot {
    pub generation: GenerationId,
    pub nonce_stream_id: NonceStreamId,
    pub index: u32,
    pub ratchet_prg_seed_material: RatchetSeedMaterial,
    pub signing_state: Option<GenerationSigningState>,
}

#[derive(Clone, PartialEq, bincode::Encode, bincode::Decode)]
pub struct GenerationSigningState {
    pub session_id: SignSessionId,
    pub request_digest: [u8; 32],
    pub signature_shares: Vec<SignatureShare>,
}

impl fmt::Debug for GenerationSlot {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.write_str("GenerationSlot(..)")
    }
}

impl Drop for GenerationSlot {
    fn drop(&mut self) {
        self.ratchet_prg_seed_material.zeroize();
    }
}

impl Drop for GenerationSigningState {
    fn drop(&mut self) {
        wipe_shares(&mut self.signature_shares);
    }
}

impl fmt::Debug for SecretNonceSlot {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.write_str("SecretNonceSlot(..)")
    }
}

impl fmt::Debug for SigningState {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.write_str("SigningState(..)")
    }
}

impl Drop for SecretNonceSlot {
    fn drop(&mut self) {
        self.ratchet_prg_seed_material.zeroize();
    }
}

impl Zeroize for SigningState {
    fn zeroize(&mut self) {
        wipe_shares(&mut self.signature_shares);
    }
}

impl zeroize::ZeroizeOnDrop for SigningState {}

impl Drop for SigningState {
    fn drop(&mut self) {
        self.zeroize();
    }
}

impl Drop for NonceJob {
    fn drop(&mut self) {
        self.seed_material.zeroize();
    }
}

pub(super) fn wipe_shares(shares: &mut [SignatureShare]) {
    for share in shares {
        // SAFETY: the mutable reference is aligned, live and exclusive.
        // A zero scalar is a valid signature share and the scalar is Copy.
        unsafe { core::ptr::write_volatile(share, SignatureShare::zero()) };
    }
    core::sync::atomic::compiler_fence(core::sync::atomic::Ordering::SeqCst);
}

fn draw(rng: &mut impl RngCore, bytes: &mut [u8]) -> Result<(), NoncesUnavailable> {
    rng.try_fill_bytes(bytes)
        .map_err(|_| NoncesUnavailable::Entropy)
}

impl GenerationSlot {
    fn fresh(generation: GenerationId, rng: &mut impl RngCore) -> Result<Self, NoncesUnavailable> {
        let mut slot = Self {
            generation,
            index: 0,
            nonce_stream_id: NonceStreamId([0; 16]),
            ratchet_prg_seed_material: [0; 32],
            signing_state: None,
        };
        draw(rng, &mut slot.nonce_stream_id.0)?;
        draw(rng, &mut slot.ratchet_prg_seed_material)?;
        Ok(slot)
    }
}

// A copy can inspect or persist the same slots. It cannot sign from them.
impl<S: Clone> Clone for AbSlots<S> {
    fn clone(&self) -> Self {
        Self {
            slots: self.slots.clone(),
            live: None,
            active: None,
            pending: Default::default(),
            refusals: Default::default(),
            sync_due: false,
            last_used: self.last_used,
        }
    }
}

/// Keep this single-use value in the running process across a lock.
/// Never serialize it or rebuild it from a generation id on disk.
pub struct GenerationContinuity(GenerationId);

impl GenerationContinuity {
    pub fn generation(&self) -> GenerationId {
        self.0
    }
}

impl<S: NonceStreamSlot> AbSlots<S> {
    /// Hand off authority to the process-wide session before dropping unlocked state.
    pub fn suspend_generation(&mut self) -> Option<GenerationContinuity> {
        self.active = None;
        self.pending.clear();
        self.refusals.clear();
        self.sync_due = false;
        self.live.take().map(GenerationContinuity)
    }

    /// Call only after matching the digest of the sealed bytes last committed
    /// by this process. A matching id alone cannot distinguish a rollback.
    pub fn resume_generation(
        &mut self,
        continuity: GenerationContinuity,
    ) -> Result<(), NoncesUnavailable> {
        self.invalidate_generation();
        self.checked_slots(continuity.0)?;
        self.live = Some(continuity.0);
        Ok(())
    }

    /// Revoke authority on an uncertain commit. The caller must discard queued work.
    pub fn invalidate_generation(&mut self) {
        self.active = None;
        self.pending.clear();
        self.refusals.clear();
        self.sync_due = false;
        self.live = None;
    }

    pub fn live_generation(&self) -> Option<GenerationId> {
        self.live
    }

    fn prepare_rotation(&mut self) -> Option<GenerationId> {
        self.active = None;
        self.pending.clear();
        self.sync_due = false;
        // A refusal names a session, so a replacement generation can
        // answer it. Drop the old work but keep the ids until delivery.
        self.live.take()
    }

    /// Stage inside the caller's atomic transaction. Discard this in-memory
    /// authority if commit fails. Loading slots alone never grants authority.
    pub fn open_generation(
        &mut self,
        rng: &mut (impl RngCore + rand_core::CryptoRng),
    ) -> Result<GenerationId, NoncesUnavailable> {
        let previous = self.prepare_rotation();
        if self.slots.len() != GENERATION_SLOTS {
            return Err(NoncesUnavailable::InvalidGeneration);
        }
        let mut id = GenerationId([0; 16]);
        draw(rng, &mut id.0)?;
        if Some(id) == previous {
            return Err(NoncesUnavailable::Entropy);
        }
        let fresh = self.fresh_slots(id, rng)?;
        for (storage, new) in self.slots.iter_mut().zip(&fresh) {
            storage.write_slot_versioned(new)?;
        }
        for (storage, expected) in self.slots.iter_mut().zip(&fresh) {
            if storage.read_slot_versioned().as_ref() != Some(expected) {
                return Err(NoncesUnavailable::Storage);
            }
        }
        self.live = Some(id);
        Ok(id)
    }

    fn fresh_slots(
        &mut self,
        id: GenerationId,
        rng: &mut impl RngCore,
    ) -> Result<Vec<SlotVersion>, NoncesUnavailable> {
        let mut ids = alloc::collections::BTreeSet::new();
        for cell in &mut self.slots {
            match cell.read_slot_versioned() {
                Some(SlotVersion::V0(s)) => {
                    ids.insert(s.nonce_stream_id);
                }
                Some(SlotVersion::V1(s)) => {
                    if s.generation == id {
                        return Err(NoncesUnavailable::Entropy);
                    }
                    ids.insert(s.nonce_stream_id);
                }
                None => (),
            }
        }
        let mut slots = Vec::with_capacity(GENERATION_SLOTS);
        for _ in 0..GENERATION_SLOTS {
            let slot = GenerationSlot::fresh(id, rng)?;
            if !ids.insert(slot.nonce_stream_id) {
                return Err(NoncesUnavailable::Entropy);
            }
            slots.push(SlotVersion::V1(slot));
        }
        Ok(slots)
    }
}
