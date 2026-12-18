use super::*;
use crate::device::NONCE_BATCH_SIZE;
use crate::message::DeviceSignReq;
use sha2::{Digest, Sha256};

/// The last input must also fit within this distance of the next unused index.
pub const MAX_NONCE_SKIP: u32 = 120;
const REQUEST_TAG: &[u8] = b"openfrost/request-digest";

impl DeviceSignReq {
    /// Bind an approval to the device-specific part omitted by the group session id.
    pub fn request_digest(
        &self,
        session: SignSessionId,
    ) -> Result<[u8; 32], bincode::error::EncodeError> {
        let mut canonical = self.clone();
        canonical.nonces.remaining = 0;
        let mut bytes = bincode::encode_to_vec(canonical, bincode::config::standard())?;
        let digest = Sha256::new()
            .chain_update(REQUEST_TAG)
            .chain_update(session.0)
            .chain_update(&bytes)
            .finalize();
        bytes.zeroize();
        Ok(digest.into())
    }
}

#[derive(Debug, Clone, Copy, PartialEq)]
pub(crate) struct Binding {
    pub generation: GenerationId,
    pub digest: [u8; 32],
}

pub(crate) struct Permit {
    slot: GenerationSlot,
    position: usize,
    session: SignSessionId,
    digest: [u8; 32],
    first: u32,
    count: u32,
    pub replay: bool,
}

impl Binding {
    fn is_replay(
        self,
        live: &[GenerationSlot],
        session: SignSessionId,
        state: CoordNonceStreamState,
        count: u32,
    ) -> Option<bool> {
        let mut replay = false;
        for slot in live {
            let Some(saved) = slot
                .signing_state
                .as_ref()
                .filter(|s| s.session_id == session)
            else {
                continue;
            };
            if slot.nonce_stream_id != state.stream_id
                || self.digest != saved.request_digest
                || saved.signature_shares.len() != count as usize
                || state.index.checked_add(count) != Some(slot.index)
            {
                return None;
            }
            replay = true;
        }
        Some(replay)
    }

    pub(crate) fn authorize(
        self,
        mut live: Vec<GenerationSlot>,
        session: SignSessionId,
        state: CoordNonceStreamState,
        count: u32,
    ) -> Option<Permit> {
        let position = live.iter().position(|s| {
            s.generation == self.generation && s.nonce_stream_id == state.stream_id
        })?;
        let next = live[position].index;
        if !in_bounds(next, state.index, count) {
            return None;
        }
        let replay = self.is_replay(&live, session, state, count)?;
        if !replay && state.index < next {
            return None;
        }
        Some(Permit {
            slot: live.swap_remove(position),
            position,
            session,
            digest: self.digest,
            first: state.index,
            count,
            replay,
        })
    }
}

fn in_bounds(next: u32, first: u32, count: u32) -> bool {
    if !(1..=MAX_GENERATION_ITEMS).contains(&count) {
        return false;
    }
    let Some(end) = first.checked_add(count) else {
        return false;
    };
    (end - 1).saturating_sub(next) <= MAX_NONCE_SKIP
        && end.saturating_add(NONCE_BATCH_SIZE) < u32::MAX
}

impl Permit {
    fn stage(
        mut self,
        sessions: impl Iterator<Item = consume::Session>,
        prf: &mut impl DeviceSecretDerivation,
    ) -> Result<GenerationSlot, NoncesUnavailable> {
        let shares = consume::sign(
            self.slot.nonce_stream_id,
            &mut self.slot.index,
            &mut self.slot.ratchet_prg_seed_material,
            self.first,
            sessions,
            prf,
        )?;
        self.slot.signing_state = Some(GenerationSigningState {
            session_id: self.session,
            request_digest: self.digest,
            signature_shares: shares,
        });
        if self.slot.index - self.first != self.count {
            return Err(NoncesUnavailable::Storage);
        }
        Ok(self.slot)
    }
}

impl<S: NonceStreamSlot> AbSlots<S> {
    pub(crate) fn sign_generation(
        &mut self,
        permit: Permit,
        sessions: impl Iterator<Item = consume::Session>,
        prf: &mut impl DeviceSecretDerivation,
    ) -> Result<(Vec<SignatureShare>, Option<NonceJob>), NoncesUnavailable> {
        let position = permit.position;
        let mut slot = if permit.replay {
            permit.slot
        } else {
            let staged = SlotVersion::V1(permit.stage(sessions, prf)?);
            self.write_and_verify(position, staged)?
        };
        let state = slot
            .signing_state
            .as_mut()
            .ok_or(NoncesUnavailable::Storage)?;
        let shares = core::mem::take(&mut state.signature_shares);
        Ok((shares, Some(slot.window(None))))
    }

    fn write_and_verify(
        &mut self,
        position: usize,
        staged: SlotVersion,
    ) -> Result<GenerationSlot, NoncesUnavailable> {
        let cell = self
            .slots
            .get_mut(position)
            .ok_or(NoncesUnavailable::Storage)?;
        cell.write_slot_versioned(&staged)?;
        // Err leaves the previous slot intact. After Ok we cannot trust either
        // state until the read-back confirms every staged byte.
        let saved = cell.read_slot_versioned();
        if saved.as_ref() != Some(&staged) {
            self.live = None;
            self.pending = None;
            return Err(NoncesUnavailable::Storage);
        }
        let Some(SlotVersion::V1(slot)) = saved else {
            self.live = None;
            self.pending = None;
            return Err(NoncesUnavailable::Storage);
        };
        Ok(slot)
    }
}

#[cfg(test)]
#[path = "readback.rs"]
mod readback;
