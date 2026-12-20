use super::*;
use crate::device_nonces::MAX_NONCE_SKIP;
use rand_core::SeedableRng;
use zeroize::Zeroizing;

impl FrostCoordinator {
    /// Check a coin selection before building a transaction or reserving change.
    pub fn check_signing_inputs(
        &self,
        devices: &BTreeSet<DeviceId>,
        count: usize,
    ) -> Result<(), GenerationError> {
        self.check_signing_input_limit(devices, count)?;
        let reserved = self.all_used_nonce_streams();
        for device in devices {
            if let Ok(view) = self.view(*device) {
                let fits = view
                    .streams
                    .iter()
                    .any(|(id, segment)| !reserved.contains(id) && usable_count(segment) >= count);
                if !fits {
                    return Err(GenerationError::NeedsSync);
                }
            }
        }
        Ok(())
    }

    /// Before requesting a sync only the input count needs to be valid.
    pub fn check_signing_input_limit(
        &self,
        devices: &BTreeSet<DeviceId>,
        count: usize,
    ) -> Result<(), GenerationError> {
        if devices.iter().any(|id| self.view(*id).is_ok()) {
            if count == 0 {
                return Err(GenerationError::InvalidWindow);
            }
            if count > MAX_GENERATION_ITEMS as usize {
                return Err(GenerationError::TooManyInputs);
            }
        }
        Ok(())
    }

    pub(in crate::coordinator) fn check_generation_task(
        &self,
        devices: &BTreeSet<DeviceId>,
        task: &crate::CheckedSignTask,
    ) -> Result<bool, StartSignError> {
        let enabled = devices.iter().any(|id| self.view(*id).is_ok());
        if enabled {
            if let crate::SignTask::BitcoinTransaction {
                tx_template: tx, ..
            } = &task.inner
            {
                self.check_signing_inputs(devices, tx.iter_our_inputs().count())
                    .map_err(StartSignError::Generation)?;
            }
        }
        Ok(enabled)
    }

    fn prepare_device_request(
        &self,
        session: SignSessionId,
        device: DeviceId,
        encryption_key: SymmetricKey,
    ) -> Result<(RequestSign, SigningMutation), GenerationError> {
        let invalid = GenerationError::InvalidRequest;
        let state = self.active_signing_sessions.get(&session).ok_or(invalid)?;
        let nonces = *state.init.nonces.get(&device).ok_or(invalid)?;
        if self.view(device).is_ok() && state.received_from().any(|id| id == device) {
            return Err(invalid);
        }
        let consume = state.consume_nonces(device).ok_or(invalid)?;
        let key = &self.keys.get(&state.key_id).ok_or(invalid)?.complete_key;
        let group_sign_req = state.init.group_request.clone();
        let access = group_sign_req.access_structure_id;
        let (rootkey, coord_share_decryption_contrib) = key
            .coord_share_decryption_contrib(access, device, encryption_key)
            .ok_or(invalid)?;
        let device_sign_req = DeviceSignReq {
            nonces,
            rootkey,
            coord_share_decryption_contrib,
        };
        let request = RequestSign {
            group_sign_req,
            device_sign_req,
        };
        Ok((request, consume))
    }

    /// Call at each send. Exact resends reuse the first send's nonce
    /// reservation and reply order.
    pub fn try_request_device_sign(
        &mut self,
        session_id: SignSessionId,
        device_id: DeviceId,
        encryption_key: SymmetricKey,
    ) -> Result<RequestDeviceSign, GenerationError> {
        let (request_sign, consume) =
            self.prepare_device_request(session_id, device_id, encryption_key)?;
        if let Ok(view) = self.view_mut(device_id) {
            if !view.mark_sent(session_id, &request_sign)? {
                return Ok(RequestDeviceSign {
                    device_id,
                    request_sign,
                });
            }
        }
        // Stage consumption first. The v1 SentSignReq replay also consumes the
        // reservation, which would otherwise suppress the key-independent log entry.
        self.mutate(Mutation::Signing(consume));
        self.mutate(Mutation::Signing(SigningMutation::SentSignReq {
            device_id,
            session_id,
        }));
        Ok(RequestDeviceSign {
            device_id,
            request_sign,
        })
    }

    fn sent_order(&self, device: DeviceId, session: SignSessionId) -> Result<u64, GenerationError> {
        let view = self.view(device)?;
        let invalid = GenerationError::InvalidReply;
        let reservation = view.reservations.get(&session).ok_or(invalid)?;
        if Some(reservation.generation) != view.current()
            || !self.active_signing_sessions.contains_key(&session)
        {
            return Err(invalid);
        }
        view.sign_orders.get(&session).copied().ok_or(invalid)
    }

    fn share_received(&self, session: SignSessionId, from: DeviceId) -> bool {
        // A finished session retains its selection. Completion required a
        // verified share from each of those devices.
        self.active_signing_sessions
            .get(&session)
            .is_some_and(|s| s.received_from().any(|id| id == from))
            || self
                .finished_signing_sessions
                .get(&session)
                .is_some_and(|s| s.init.nonces.contains_key(&from))
    }

    pub fn recv_generation_refusal(
        &mut self,
        from: DeviceId,
        reply: GenerationNonces,
    ) -> Result<GenerationEffect, GenerationError> {
        let session = reply.refused.ok_or(GenerationError::InvalidReply)?;
        // Abandonment releases reservations on every device. Another
        // signer's outstanding reply can still teach us its generation.
        let settled = self.share_received(session, from);
        let view = self.view(from)?;
        let Some(&order) = view.sign_orders.get(&session) else {
            if settled {
                view.validate(&reply, SyncNonceStreams::default())?;
                return Ok(GenerationEffect::Ignored);
            }
            return Err(GenerationError::InvalidReply);
        };
        let effect = self.apply_generation(from, order, SyncNonceStreams::default(), reply)?;
        if effect == GenerationEffect::Ignored && !settled {
            self.abandon_generation_session(session);
        }
        Ok(effect)
    }

    // Only called after every share verified against this session's reserved nonces.
    pub(in crate::coordinator) fn accept_replenishment(
        &mut self,
        from: DeviceId,
        session: SignSessionId,
        segment: Option<&NonceStreamSegment>,
    ) -> Result<(), GenerationError> {
        let order = self.sent_order(from, session)?;
        let active = &self.active_signing_sessions[&session];
        if active.received_from().any(|id| id == from) {
            return Err(GenerationError::InvalidReply);
        }
        let segment = active.init.checked_replenishment(from, segment)?;
        let view = self.view_mut(from)?;
        view.streams.insert(segment.stream_id, segment.clone());
        view.advance_order(order);
        Ok(())
    }
}

impl StartSign {
    // A late replay still refers to this reservation, even after a later
    // session has advanced the stream or the signer has rotated generations.
    pub(super) fn checked_replenishment<'a>(
        &self,
        from: DeviceId,
        segment: Option<&'a NonceStreamSegment>,
    ) -> Result<&'a NonceStreamSegment, GenerationError> {
        let invalid = GenerationError::InvalidWindow;
        let segment = segment.ok_or(invalid)?;
        let reserved = self
            .nonces
            .get(&from)
            .ok_or(GenerationError::InvalidReply)?;
        let count = u32::try_from(self.group_request.n_signatures()).map_err(|_| invalid)?;
        if segment.stream_id != reserved.stream_id
            || reserved.index.checked_add(count) != Some(segment.index)
            || !sync::valid_window(segment, NONCE_BATCH_SIZE)
        {
            return Err(invalid);
        }
        Ok(segment)
    }
}

// A complete generation window is shorter than the skip bound. Sending or
// abandoning requests can only shrink its unused suffix.
pub(crate) fn usable_count(segment: &NonceStreamSegment) -> usize {
    let capacity = (u32::MAX - NONCE_BATCH_SIZE - 1).saturating_sub(segment.index);
    segment
        .nonces
        .len()
        .min(capacity.min(MAX_NONCE_SKIP + 1) as usize)
}

pub(in crate::coordinator) fn check_aggregates(
    request: &GroupSignReq,
) -> Result<(), StartSignError> {
    let mut seen = BTreeSet::new();
    for nonce in &request.agg_nonces {
        let bytes = nonce.to_bytes();
        if bytes
            .chunks_exact(bytes.len() / 2)
            .any(|p| p.iter().all(|&b| b == 0))
            || !seen.insert(bytes)
        {
            return Err(StartSignError::Generation(GenerationError::InvalidRequest));
        }
    }
    Ok(())
}

// schnorr_fun takes an infallible RngCore. Seed it before making any
// reservations, so an entropy error cannot leave a half-created session.
pub(in crate::coordinator) fn signing_rng(
    rng: &mut impl rand_core::RngCore,
) -> Result<rand_chacha::ChaCha20Rng, StartSignError> {
    let mut seed = Zeroizing::new([0u8; 32]);
    rng.try_fill_bytes(&mut *seed)
        .map_err(|_| StartSignError::Generation(GenerationError::Entropy))?;
    Ok(rand_chacha::ChaCha20Rng::from_seed(*seed))
}
