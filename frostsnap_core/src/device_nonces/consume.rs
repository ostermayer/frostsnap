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

    pub(super) fn stage_legacy(
        mut self,
        session_id: SignSessionId,
        index: u32,
        last_used: u32,
        sessions: impl Iterator<Item = Session>,
        prf: &mut impl DeviceSecretDerivation,
    ) -> Result<Self, NoncesUnavailable> {
        if self
            .signing_state
            .as_ref()
            .is_some_and(|state| state.session_id == session_id)
        {
            return Ok(self);
        }
        let (next, seed, shares) = self.consume(index, sessions, prf)?;
        self.index = next;
        self.ratchet_prg_seed_material.zeroize();
        self.ratchet_prg_seed_material = seed;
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

    pub(super) fn consume(
        &self,
        first: u32,
        sessions: impl Iterator<Item = Session>,
        prf: &mut impl DeviceSecretDerivation,
    ) -> Result<(u32, RatchetSeedMaterial, Vec<SignatureShare>), NoncesUnavailable> {
        self.are_nonces_available(first, 1)?;
        let mut nonces = self
            .iter_secret_nonces(prf)
            .skip((first - self.index) as usize);
        let mut shares = Vec::new();
        let mut next = None;
        for (key, session) in sessions {
            let (index, nonce, seed) = nonces.next().ok_or(NoncesUnavailable::Overflow)?;
            next = Some((
                index.checked_add(1).ok_or(NoncesUnavailable::Overflow)?,
                seed,
            ));
            shares.push(session.sign(&key, nonce));
        }
        let (index, seed) = next.ok_or(NoncesUnavailable::Empty)?;
        Ok((index, seed, shares))
    }
}
