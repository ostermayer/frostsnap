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

    pub(in crate::coordinator) fn repeats_finished_shares(
        &self,
        session: SignSessionId,
        from: DeviceId,
        shares: &[SignatureShare],
    ) -> bool {
        let Some(done) = self.finished_signing_sessions.get(&session) else {
            return false;
        };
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
