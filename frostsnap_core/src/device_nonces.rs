use crate::nonce_stream::GenerationId;
use crate::{
    device::DeviceSecretDerivation,
    nonce_stream::{CoordNonceStreamState, NonceStreamId, NonceStreamSegment},
    SignSessionId,
};
use alloc::vec::Vec;
use zeroize::Zeroize;
mod storage;
pub use storage::{GenerationSigningState, GenerationSlot, SlotVersion, GENERATION_SLOTS};
mod consume;
use chacha20::{
    cipher::{KeyIvInit, StreamCipher},
    ChaCha20,
};
use rand_core::RngCore;
use schnorr_fun::{
    binonce,
    frost::{NonceKeyPair, PairedSecretShare, PartySignSession, SignatureShare},
    fun::prelude::*,
};

/// A job that generates nonces incrementally, can be polled for work
#[derive(Clone)]
pub struct NonceJob {
    pub stream_id: NonceStreamId,
    seed_material: RatchetSeedMaterial,
    index: u32,
    target_index: u32,
    nonces: Vec<binonce::Nonce>,
    skip_to: u32,
}

impl core::fmt::Debug for NonceJob {
    fn fmt(&self, f: &mut core::fmt::Formatter<'_>) -> core::fmt::Result {
        f.debug_struct("NonceJob")
            .field("stream", &self.stream_id)
            .finish_non_exhaustive()
    }
}

impl NonceJob {
    /// Do one unit of work - generate a single binonce
    pub fn do_work(&mut self, device_hmac: &mut impl DeviceSecretDerivation) -> bool {
        if self.index >= self.target_index {
            return true;
        }

        let current_index = self.index;

        // Derive actual nonce seed from material AND eFuse HMAC
        let actual_seed_bytes =
            device_hmac.derive_nonce_seed(self.stream_id, current_index, &self.seed_material);
        let actual_seed = ChaChaSeed::from_bytes(actual_seed_bytes);

        let mut chacha_nonce = [0u8; 12];
        chacha_nonce[0..core::mem::size_of_val(&current_index)]
            .copy_from_slice(current_index.to_le_bytes().as_ref());
        let mut chacha = ChaCha20::new(actual_seed.as_bytes().into(), &chacha_nonce.into());

        // Generate the next seed material (ratchet forward)
        let mut next_seed_material = [0u8; 32];
        chacha.apply_keystream(&mut next_seed_material);

        let mut secret_nonce_bytes = [0u8; 64];
        chacha.apply_keystream(&mut secret_nonce_bytes);
        let secret_nonce = binonce::SecretNonce::from_bytes(secret_nonce_bytes)
            .expect("computationally unreachable");

        // Update state for next iteration
        self.seed_material = next_seed_material;
        self.index += 1;

        // NOTE: This guard means that some do_work calls will go much faster
        // than others but that's ok. The point of do_work is create an upper
        // bound on how much work can be done at a time.
        if current_index >= self.skip_to {
            self.nonces
                .push(NonceKeyPair::from_secret(secret_nonce).public());
        }

        self.index >= self.target_index
    }

    /// Run the task synchronously until completion
    pub fn run_until_finished(&mut self, device_hmac: &mut impl DeviceSecretDerivation) {
        while !self.do_work(device_hmac) {}
    }

    /// Convert completed task into a NonceStreamSegment
    pub fn into_segment(mut self) -> NonceStreamSegment {
        assert!(
            self.index >= self.target_index,
            "into_segment called on unfinished NonceJob (generated {}/{} nonces)",
            self.index - self.skip_to,
            self.target_index - self.skip_to
        );
        NonceStreamSegment {
            stream_id: self.stream_id,
            index: self.skip_to,
            nonces: core::mem::take(&mut self.nonces).into(),
        }
    }
}

/// A batch of nonce generation jobs that will produce a single NonceResponse
#[derive(Clone, Debug)]
pub struct NonceJobBatch {
    tasks: Vec<NonceJob>,
    current_task_index: usize,
}

impl NonceJobBatch {
    pub fn new(tasks: Vec<NonceJob>) -> Self {
        Self {
            tasks,
            current_task_index: 0,
        }
    }

    /// Do one unit of work - generate a single nonce from the current task
    pub fn do_work(&mut self, device_hmac: &mut impl DeviceSecretDerivation) -> bool {
        if let Some(task) = self.tasks.get_mut(self.current_task_index) {
            if task.do_work(device_hmac) {
                // Current task finished, move to next
                self.current_task_index += 1;
            }
        }
        // Return true when ALL tasks are complete
        self.current_task_index >= self.tasks.len()
    }

    /// Run all tasks synchronously until completion
    pub fn run_until_finished(&mut self, device_hmac: &mut impl DeviceSecretDerivation) {
        while !self.do_work(device_hmac) {}
    }

    /// Convert completed batch into NonceStreamSegments
    pub fn into_segments(self) -> Vec<NonceStreamSegment> {
        assert!(
            self.current_task_index >= self.tasks.len(),
            "into_segments called on unfinished NonceJobBatch ({}/{} tasks complete)",
            self.current_task_index,
            self.tasks.len()
        );
        self.tasks.into_iter().map(|t| t.into_segment()).collect()
    }
}

/// Raw seed material that gets ratcheted forward and stored between uses.
/// This is passed through HMAC to derive the actual ChaChaSeed.
pub type RatchetSeedMaterial = [u8; 32];

#[derive(bincode::Encode, bincode::Decode, Copy, Clone, Debug, PartialEq)]
pub struct ChaChaSeed([u8; 32]);

impl ChaChaSeed {
    pub fn new(rng: &mut impl RngCore) -> Self {
        let mut seed = [0u8; 32];
        rng.fill_bytes(&mut seed);
        Self(seed)
    }

    /// Only for deserialization or when we ratchet up
    pub fn from_bytes(bytes: [u8; 32]) -> Self {
        Self(bytes)
    }

    pub fn as_bytes(&self) -> &[u8; 32] {
        &self.0
    }
}

#[derive(Clone, Debug, PartialEq, bincode::Encode, bincode::Decode)]
pub struct SecretNonceSlot {
    pub index: u32,
    pub nonce_stream_id: NonceStreamId,
    pub ratchet_prg_seed_material: RatchetSeedMaterial,
    /// for clearing slots based on least recently used
    pub last_used: u32,
    pub signing_state: Option<SigningState>,
}

#[derive(Clone, Debug, PartialEq, bincode::Encode, bincode::Decode)]
pub struct SigningState {
    pub session_id: SignSessionId,
    pub signature_shares: Vec<SignatureShare>,
}

pub trait NonceStreamSlot {
    fn read_slot_versioned(&mut self) -> Option<SlotVersion>;
    fn write_slot_versioned(&mut self, value: &SlotVersion) -> Result<(), NoncesUnavailable>;

    fn read_slot(&mut self) -> Option<SecretNonceSlot> {
        match self.read_slot_versioned()? {
            SlotVersion::V0(slot) => Some(slot),
            SlotVersion::V1(_) => None,
        }
    }

    fn write_slot(&mut self, value: &SecretNonceSlot) -> Result<(), NoncesUnavailable> {
        self.write_slot_versioned(&SlotVersion::V0(value.clone()))
    }

    fn initialize(
        &mut self,
        stream_id: NonceStreamId,
        last_used: u32,
        rng: &mut impl RngCore,
    ) -> Result<(), NoncesUnavailable> {
        let mut value = SecretNonceSlot {
            index: 0,
            nonce_stream_id: stream_id,
            ratchet_prg_seed_material: [0; 32],
            last_used,
            signing_state: None,
        };
        rng.try_fill_bytes(&mut value.ratchet_prg_seed_material)
            .map_err(|_| NoncesUnavailable::Entropy)?;
        self.write_slot(&value)
    }

    fn reconcile_coord_nonce_stream_state(
        &mut self,
        state: CoordNonceStreamState,
        nonce_batch_size: u32,
    ) -> Option<NonceJob> {
        let value = self.read_slot()?;
        let our_index = value.index;
        if our_index > state.index || state.remaining < nonce_batch_size {
            value.try_task(nonce_batch_size)
        } else if our_index == state.index {
            None
        } else {
            value.try_task(state.index - our_index)
        }
    }

    fn nonce_stream_id(&mut self) -> Option<NonceStreamId> {
        self.read_slot().map(|value| value.nonce_stream_id)
    }

    fn sign_guaranteeing_nonces_destroyed(
        &mut self,
        session_id: SignSessionId,
        coord_nonce_state: CoordNonceStreamState,
        last_used: u32,
        sessions: impl IntoIterator<Item = (PairedSecretShare<EvenY>, PartySignSession)>,
        device_hmac: &mut impl DeviceSecretDerivation,
        nonce_batch_size: u32,
    ) -> Result<(Vec<SignatureShare>, Option<NonceJob>), NoncesUnavailable> {
        let slot = self.read_slot().ok_or(NoncesUnavailable::Missing)?;
        let mut sessions = sessions.into_iter().peekable();
        if slot.nonce_stream_id != coord_nonce_state.stream_id {
            return Err(NoncesUnavailable::WrongStream);
        }
        if sessions.peek().is_none() {
            return Err(NoncesUnavailable::Empty);
        }
        let staged = slot.stage_legacy(
            session_id,
            coord_nonce_state.index,
            last_used,
            sessions,
            device_hmac,
        )?;
        let shares = consume::save_legacy(self, &staged)?;
        let job = self.reconcile_coord_nonce_stream_state(coord_nonce_state, nonce_batch_size);
        Ok((shares, job))
    }
}

#[derive(Clone, Debug, PartialEq)]
pub struct AbSlots<S> {
    slots: Vec<S>,
    live: Option<GenerationId>,
    last_used: u32,
}

impl<S: NonceStreamSlot> AbSlots<S> {
    pub fn new(mut slots: Vec<S>) -> Self {
        let last_used = slots
            .iter_mut()
            .filter_map(|slot| slot.read_slot().map(|v| v.last_used))
            .max()
            .unwrap_or(0);
        Self {
            slots,
            live: None,
            last_used,
        }
    }

    pub fn sign_guaranteeing_nonces_destroyed(
        &mut self,
        session_id: SignSessionId,
        coord_nonce_state: CoordNonceStreamState,
        sessions: impl IntoIterator<Item = (PairedSecretShare<EvenY>, PartySignSession)>,
        device_hmac: &mut impl DeviceSecretDerivation,
        nonce_batch_size: u32,
    ) -> Result<(Vec<SignatureShare>, Option<NonceJob>), NoncesUnavailable> {
        let last_used = self
            .last_used
            .checked_add(1)
            .ok_or(NoncesUnavailable::Overflow)?;
        let slot = self
            .get(coord_nonce_state.stream_id)
            .ok_or(NoncesUnavailable::Missing)?;
        let out = slot.sign_guaranteeing_nonces_destroyed(
            session_id,
            coord_nonce_state,
            last_used,
            sessions,
            device_hmac,
            nonce_batch_size,
        )?;
        self.last_used = last_used;
        Ok(out)
    }

    pub fn get_or_create(
        &mut self,
        stream_id: NonceStreamId,
        rng: &mut impl RngCore,
    ) -> Result<&mut S, NoncesUnavailable> {
        if self.live.is_some() {
            return Err(NoncesUnavailable::WrongStream);
        }
        let last_used = self
            .last_used
            .checked_add(1)
            .ok_or(NoncesUnavailable::Overflow)?;
        let index = self.legacy_slot_index(stream_id)?;
        let cell = self
            .slots
            .get_mut(index)
            .ok_or(NoncesUnavailable::Missing)?;
        if cell.nonce_stream_id() != Some(stream_id) {
            cell.initialize(stream_id, last_used, rng)?;
        }
        self.last_used = last_used;
        Ok(cell)
    }

    fn legacy_slot_index(&mut self, stream_id: NonceStreamId) -> Result<usize, NoncesUnavailable> {
        let mut oldest = (u32::MAX, 0);
        for (i, slot) in self.slots.iter_mut().enumerate() {
            match slot.read_slot_versioned() {
                Some(SlotVersion::V0(s)) if s.nonce_stream_id == stream_id => {
                    return Ok(i);
                }
                Some(SlotVersion::V0(s)) => oldest = oldest.min((s.last_used, i)),
                Some(SlotVersion::V1(_)) => return Err(NoncesUnavailable::WrongStream),
                None => {
                    oldest = (0, i);
                    break;
                }
            }
        }
        Ok(oldest.1)
    }

    pub fn get(&mut self, stream_id: NonceStreamId) -> Option<&mut S> {
        //XXX: clippy is wrong about this
        #[allow(clippy::manual_find)]
        for slot in &mut self.slots {
            if slot.nonce_stream_id() == Some(stream_id) {
                return Some(slot);
            }
        }
        None
    }

    pub fn all_stream_ids(&mut self) -> impl Iterator<Item = NonceStreamId> + '_ {
        self.slots
            .iter_mut()
            .filter_map(|slot| slot.nonce_stream_id())
    }

    pub fn total_slots(&self) -> usize {
        self.slots.len()
    }
}

impl SecretNonceSlot {
    fn iter_secret_nonces<'a>(
        &'a self,
        device_hmac: &'a mut impl DeviceSecretDerivation,
    ) -> impl Iterator<Item = (u32, binonce::SecretNonce, RatchetSeedMaterial)> + 'a {
        let mut seed_material = self.ratchet_prg_seed_material;
        let mut index = self.index;

        core::iter::from_fn(move || {
            if index == u32::MAX {
                return None;
            }

            let current_index = index;

            // Derive actual nonce seed from material AND eFuse HMAC
            let actual_seed_bytes =
                device_hmac.derive_nonce_seed(self.nonce_stream_id, current_index, &seed_material);
            let actual_seed = ChaChaSeed::from_bytes(actual_seed_bytes);

            let mut chacha_nonce = [0u8; 12];
            chacha_nonce[0..core::mem::size_of_val(&current_index)]
                .copy_from_slice(current_index.to_le_bytes().as_ref());
            let mut chacha = ChaCha20::new(actual_seed.as_bytes().into(), &chacha_nonce.into());

            // Generate the next seed material (ratchet forward)
            let mut next_seed_material = [0u8; 32];
            chacha.apply_keystream(&mut next_seed_material);

            let mut secret_nonce_bytes = [0u8; 64];
            chacha.apply_keystream(&mut secret_nonce_bytes);
            let secret_nonce = binonce::SecretNonce::from_bytes(secret_nonce_bytes)
                .expect("computationally unreachable");

            seed_material = next_seed_material;
            index += 1;

            Some((current_index, secret_nonce, next_seed_material))
        })
    }

    pub fn are_nonces_available(&self, index: u32, n: u32) -> Result<(), NoncesUnavailable> {
        let current = self.index;
        let requested = index;
        if requested < current {
            return Err(NoncesUnavailable::IndexUsed { current, requested });
        }
        if index.saturating_add(n) == u32::MAX {
            return Err(NoncesUnavailable::Overflow);
        }
        Ok(())
    }

    pub fn nonce_task(&self, start: Option<u32>, length: usize) -> NonceJob {
        let start = start.unwrap_or(self.index);
        if start < self.index {
            panic!("can't iterate erased nonces");
        }
        let last = start.saturating_add(length.try_into().expect("length not too big"));
        if last == u32::MAX {
            panic!("cannot have an index at u32::MAX");
        }

        NonceJob {
            stream_id: self.nonce_stream_id,
            seed_material: self.ratchet_prg_seed_material,
            // Start from the slot's current index, not the requested start
            // The task will skip forward as needed
            index: self.index,
            target_index: last,
            nonces: Vec::with_capacity(length),
            skip_to: start,
        }
    }
}

#[derive(Clone, Debug, PartialEq, Default)]
pub struct MemoryNonceSlot {
    inner: Option<SlotVersion>,
}

impl NonceStreamSlot for MemoryNonceSlot {
    fn read_slot_versioned(&mut self) -> Option<SlotVersion> {
        self.inner.clone()
    }

    fn write_slot_versioned(&mut self, value: &SlotVersion) -> Result<(), NoncesUnavailable> {
        self.inner = Some(value.clone());
        Ok(())
    }
}

#[derive(Clone, Debug)]
pub enum NoncesUnavailable {
    Storage,
    Entropy,
    Missing,
    WrongStream,
    Empty,
    InvalidGeneration,

    IndexUsed { current: u32, requested: u32 },
    Overflow,
}

impl core::fmt::Display for NoncesUnavailable {
    fn fmt(&self, f: &mut core::fmt::Formatter<'_>) -> core::fmt::Result {
        match self {
            NoncesUnavailable::IndexUsed { current, requested } => {
                write!(
                    f,
                    "Attempt to reuse nonces! Current index: {current}. Requested: {requested}."
                )
            }
            Self::Storage => f.write_str("nonce slot write or verification failed"),
            Self::Entropy => f.write_str("nonce entropy unavailable"),
            Self::Missing => f.write_str("missing nonce slot"),
            Self::WrongStream => f.write_str("nonce stream mismatch"),
            Self::Empty => f.write_str("empty signing request"),
            Self::InvalidGeneration => f.write_str("no complete live generation"),
            NoncesUnavailable::Overflow => {
                write!(f, "nonces were requested beyond the final index")
            }
        }
    }
}

#[cfg(feature = "std")]
impl std::error::Error for NoncesUnavailable {}
