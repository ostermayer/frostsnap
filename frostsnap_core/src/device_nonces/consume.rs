use super::*;

pub(super) type Session = (PairedSecretShare<EvenY>, PartySignSession);

pub(super) fn save_legacy(
    storage: &mut (impl NonceStreamSlot + ?Sized),
    staged: &SecretNonceSlot,
) -> Result<Vec<SignatureShare>, NoncesUnavailable> {
    storage.write_slot(staged)?;
    let mut saved = storage.read_slot().ok_or(NoncesUnavailable::Storage)?;
    if &saved != staged {
        return Err(NoncesUnavailable::Storage);
    }
    let state = saved
        .signing_state
        .take()
        .ok_or(NoncesUnavailable::Storage)?;
    Ok(state.signature_shares)
}

impl SecretNonceSlot {
    pub(super) fn try_task(&self, count: u32) -> Option<NonceJob> {
        self.are_nonces_available(self.index, count).ok()?;
        Some(self.nonce_task(None, count as usize))
    }

    fn is_replay(&self, id: SignSessionId) -> bool {
        self.signing_state
            .as_ref()
            .is_some_and(|s| s.session_id == id)
    }

    pub(super) fn stage_legacy(
        mut self,
        session_id: SignSessionId,
        index: u32,
        last_used: u32,
        sessions: impl Iterator<Item = Session>,
        prf: &mut impl DeviceSecretDerivation,
    ) -> Result<Self, NoncesUnavailable> {
        if self.is_replay(session_id) {
            return Ok(self);
        }
        self.are_nonces_available(index, 1)?;
        let shares = sign(
            self.nonce_stream_id,
            &mut self.index,
            &mut self.ratchet_prg_seed_material,
            index,
            sessions,
            prf,
        )?;
        self.last_used = last_used;
        if let Some(state) = &mut self.signing_state {
            storage::wipe_shares(&mut state.signature_shares);
        }
        self.signing_state = Some(SigningState {
            session_id,
            signature_shares: shares,
        });
        Ok(self)
    }
}

/// Public windows and signing must advance the very same ratchet. Keep the
/// key and nonce bytes in temporary buffers that are wiped on return.
pub(super) fn advance(
    stream: NonceStreamId,
    index: u32,
    seed: &mut RatchetSeedMaterial,
    prf: &mut impl DeviceSecretDerivation,
) -> Option<binonce::SecretNonce> {
    use zeroize::Zeroizing;
    let key = Zeroizing::new(prf.derive_nonce_seed(stream, index, seed));
    let mut iv = [0u8; 12];
    iv[..core::mem::size_of_val(&index)].copy_from_slice(&index.to_le_bytes());
    let mut cipher = ChaCha20::new((&*key).into(), &iv.into());
    seed.zeroize();
    cipher.apply_keystream(seed);
    let mut bytes = Zeroizing::new([0u8; 64]);
    cipher.apply_keystream(&mut *bytes);
    binonce::SecretNonce::from_bytes(*bytes)
}

struct PendingShares(Vec<SignatureShare>);

impl Drop for PendingShares {
    fn drop(&mut self) {
        storage::wipe_shares(&mut self.0);
    }
}

fn skip_to(
    stream: NonceStreamId,
    current: u32,
    seed: &mut RatchetSeedMaterial,
    first: u32,
    prf: &mut impl DeviceSecretDerivation,
) -> Result<(), NoncesUnavailable> {
    if first < current {
        return Err(NoncesUnavailable::IndexUsed {
            current,
            requested: first,
        });
    }
    for index in current..first {
        advance(stream, index, seed, prf).ok_or(NoncesUnavailable::Entropy)?;
    }
    Ok(())
}

pub(super) fn sign(
    stream: NonceStreamId,
    next: &mut u32,
    seed: &mut RatchetSeedMaterial,
    first: u32,
    sessions: impl Iterator<Item = Session>,
    prf: &mut impl DeviceSecretDerivation,
) -> Result<Vec<SignatureShare>, NoncesUnavailable> {
    skip_to(stream, *next, seed, first, prf)?;
    *next = first;
    let mut shares = PendingShares(Vec::with_capacity(sessions.size_hint().0));
    for (key, session) in sessions {
        let index = *next;
        *next = index
            .checked_add(1)
            .filter(|end| *end < u32::MAX)
            .ok_or(NoncesUnavailable::Overflow)?;
        let nonce = advance(stream, index, seed, prf).ok_or(NoncesUnavailable::Entropy)?;
        shares.0.push(session.sign(&key, nonce));
    }
    if shares.0.is_empty() {
        return Err(NoncesUnavailable::Empty);
    }
    Ok(core::mem::take(&mut shares.0))
}
