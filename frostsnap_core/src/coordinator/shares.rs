use super::*;

impl FrostCoordinator {
    // A restored copy may hold a party's share without owning the nonce
    // selected for it. Check both identities before staging or replaying.
    pub(super) fn share_sender(
        &self,
        active: &ActiveSignSession,
        from: DeviceId,
    ) -> Option<ShareIndex> {
        active.init.nonces.get(&from)?;
        let key = self.keys.get(&active.key_id)?;
        let request = &active.init.group_request;
        let access = key
            .complete_key
            .access_structures
            .get(&request.access_structure_id)?;
        let indexes = &access.device_to_share_index;
        let index = *indexes.get(&from)?;
        if !request.parties.contains(&index) {
            return None;
        }
        for progress in &active.progress {
            for other in progress.received_from() {
                if other != from && *indexes.get(&other)? == index {
                    return None;
                }
            }
        }
        Some(index)
    }
}

impl ActiveSignSession {
    pub(super) fn repeats_shares(&self, from: DeviceId, shares: &[SignatureShare]) -> bool {
        !shares.is_empty()
            && shares.len() == self.progress.len()
            && self
                .progress
                .iter()
                .zip(shares)
                .all(|(item, share)| item.signature_shares.get(&from) == Some(share))
    }

    // Older logs could contain two devices with the same index. Check the
    // entire selection again before combining even if every device replied.
    pub(super) fn combine_shares(
        &self,
        access: &CoordAccessStructure,
    ) -> Option<Vec<EncodedSignature>> {
        let parties = &self.init.group_request.parties;
        let mut indexes = BTreeSet::new();
        for id in self.init.nonces.keys() {
            if !indexes.insert(*access.device_to_share_index.get(id)?) {
                return None;
            }
        }
        if &indexes != parties || self.progress.is_empty() {
            return None;
        }
        self.progress
            .iter()
            .map(|item| {
                if !item.signature_shares.keys().eq(self.init.nonces.keys())
                    || !item.sign_session.parties().iter().eq(parties.iter())
                {
                    return None;
                }
                item.combine_verified()
            })
            .collect()
    }
}

impl SignSessionProgress {
    fn combine_verified(&self) -> Option<EncodedSignature> {
        let signature = self
            .sign_session
            .combine_signature_shares(self.signature_shares.values().copied());
        let verifier = Schnorr::<sha2::Sha256, _>::verify_only();
        self.verify_final_signature(&verifier, &signature)
            .then(|| EncodedSignature::new(signature))
    }
}
