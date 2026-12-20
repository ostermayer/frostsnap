use super::*;
use sha2::{Digest, Sha256};

const SHARE_TAG: &[u8] = b"openfrost/finished-shares";

fn shares_digest<'a>(
    session: SignSessionId,
    from: DeviceId,
    shares: impl Iterator<Item = &'a SignatureShare>,
) -> [u8; 32] {
    let mut digest = Sha256::new()
        .chain_update(SHARE_TAG)
        .chain_update(session.0)
        .chain_update(from.0);
    for share in shares {
        digest.update(share.to_bytes());
    }
    digest.finalize().into()
}

impl FrostCoordinator {
    pub(in crate::coordinator) fn close_reservations(
        &mut self,
        session: SignSessionId,
        finished: bool,
    ) {
        let active = self.active_signing_sessions.get(&session);
        for (&id, view) in &mut self.nonce_cache.generations.devices {
            if finished {
                view.sign_orders.remove(&session);
                if let Some(record) = view.reservations.get_mut(&session) {
                    // Closing discards the individual shares. Save a fixed-size
                    // comparison for late replies until the wallet forgets them.
                    record.digest = active.map(|s| {
                        let shares = s
                            .progress
                            .iter()
                            .filter_map(|p| p.signature_shares.get(&id));
                        shares_digest(session, id, shares)
                    });
                }
            } else {
                view.reservations.remove(&session);
                view.prune_orders();
            }
        }
    }

    pub(in crate::coordinator) fn check_share_replay(
        &self,
        session: SignSessionId,
        from: DeviceId,
        shares: &[SignatureShare],
        segment: Option<&NonceStreamSegment>,
    ) -> Result<bool, GenerationError> {
        let init = if let Some(active) = self.active_signing_sessions.get(&session) {
            if !active.repeats_shares(from, shares) {
                return Ok(false);
            }
            self.share_sender(active, from)
                .ok_or(GenerationError::InvalidReply)?;
            &active.init
        } else {
            let done = self
                .finished_signing_sessions
                .get(&session)
                .ok_or(GenerationError::InvalidReply)?;
            if !self.repeats_finished_shares(session, done, from, shares) {
                return Err(GenerationError::InvalidReply);
            }
            &done.init
        };
        init.checked_replenishment(from, segment)?;
        Ok(true)
    }

    fn repeats_finished_shares(
        &self,
        session: SignSessionId,
        done: &FinishedSignSession,
        from: DeviceId,
        shares: &[SignatureShare],
    ) -> bool {
        if !done.init.nonces.contains_key(&from) || shares.len() != done.signatures.len() {
            return false;
        }
        self.view(from)
            .ok()
            .and_then(|view| view.reservations.get(&session))
            .and_then(|record| record.digest)
            .is_some_and(|digest| digest == shares_digest(session, from, shares.iter()))
    }
}
