use super::*;

/// Keep this ticket in the wallet's exchange record. Only the request goes on the wire.
#[derive(Clone, Copy, Debug, PartialEq, bincode::Encode, bincode::Decode)]
pub struct NonceSync {
    device: DeviceId,
    order: u64,
    request: SyncNonceStreams,
}

impl NonceSync {
    pub fn device_id(&self) -> DeviceId {
        self.device
    }

    pub fn request(&self) -> SyncNonceStreams {
        self.request
    }
}

pub(super) fn window_fits(index: u32, count: u32) -> bool {
    index.saturating_add(count) < u32::MAX
}

pub(super) fn valid_window(segment: &NonceStreamSegment, count: u32) -> bool {
    if window_fits(segment.index, count) {
        segment.nonces.len() == count as usize
    } else {
        segment.nonces.is_empty()
    }
}

impl DeviceView {
    fn validate(
        &self,
        reply: &GenerationNonces,
        request: SyncNonceStreams,
    ) -> Result<(), GenerationError> {
        let same = self.current() == Some(reply.generation);
        let wide = request
            .wide
            .filter(|_| request.generation == Some(reply.generation));
        let mut streams = BTreeSet::new();
        if reply.segments.len() != GENERATION_SLOTS {
            return Err(GenerationError::InvalidReply);
        }
        for segment in &reply.segments {
            let id = segment.stream_id;
            let count = wide
                .filter(|w| w.stream_id == id)
                .map_or(NONCE_BATCH_SIZE, |w| w.count);
            if !streams.insert(id)
                || (same && !self.streams.contains_key(&id))
                || !valid_window(segment, count)
            {
                return Err(GenerationError::InvalidWindow);
            }
        }
        if wide.is_some_and(|w| !streams.contains(&w.stream_id)) {
            return Err(GenerationError::InvalidWindow);
        }
        Ok(())
    }

    fn wide_window(
        &self,
        count: usize,
        used: &BTreeSet<NonceStreamId>,
    ) -> Result<Option<WideWindow>, GenerationError> {
        if count > MAX_GENERATION_ITEMS as usize {
            return Err(GenerationError::TooManyInputs);
        }
        let count = count as u32;
        if count <= NONCE_BATCH_SIZE {
            return Ok(None);
        }
        let stream_id = self
            .streams
            .iter()
            .find(|(id, segment)| {
                !used.contains(id) && window_fits(segment.index, count + NONCE_BATCH_SIZE)
            })
            .map(|(&id, _)| id)
            .ok_or(GenerationError::NeedsSync)?;
        Ok(Some(WideWindow { stream_id, count }))
    }
}

impl FrostCoordinator {
    /// A normal sync needs no previous generation. For more than a batch,
    /// first learn the stream ids, then request one wide window.
    pub fn sync_nonce_streams(
        &mut self,
        device: DeviceId,
        count: usize,
    ) -> Result<NonceSync, GenerationError> {
        let view = self.view(device)?;
        if !self.pending_streams(device).is_empty() {
            return Err(GenerationError::Pending);
        }
        let request = SyncNonceStreams {
            generation: view.current(),
            wide: view.wide_window(count, &self.all_used_nonce_streams())?,
        };
        let order = self.view_mut(device)?.issue()?;
        Ok(NonceSync {
            device,
            request,
            order,
        })
    }

    pub fn recv_nonce_sync(
        &mut self,
        from: DeviceId,
        ticket: &NonceSync,
        reply: GenerationNonces,
    ) -> Result<GenerationEffect, GenerationError> {
        if ticket.device != from || reply.refused.is_some() {
            return Err(GenerationError::InvalidReply);
        }
        self.apply_generation(from, ticket.order, ticket.request, reply)
    }

    pub fn recv_generation_hello(
        &mut self,
        from: DeviceId,
        source: HelloSource,
        reply: GenerationNonces,
    ) -> Result<GenerationEffect, GenerationError> {
        let view = self.view(from)?;
        if source == HelloSource::File && view.current().is_some() {
            return Ok(GenerationEffect::Ignored);
        }
        if reply.refused.is_some() {
            return Err(GenerationError::InvalidReply);
        }
        if source == HelloSource::File {
            view.validate(&reply, SyncNonceStreams::default())?;
            return self.install_snapshot(from, view.applied, reply);
        }
        let order = self.view_mut(from)?.issue()?;
        self.apply_generation(from, order, SyncNonceStreams::default(), reply)
    }

    pub(super) fn apply_generation(
        &mut self,
        from: DeviceId,
        order: u64,
        request: SyncNonceStreams,
        reply: GenerationNonces,
    ) -> Result<GenerationEffect, GenerationError> {
        let view = self.view(from)?;
        if order <= view.applied {
            return Ok(GenerationEffect::Ignored);
        }
        if order > view.issued {
            return Err(GenerationError::InvalidReply);
        }
        view.validate(&reply, request)?;
        if view.current() != Some(reply.generation) {
            self.abandon_device_sessions(from);
        } else {
            self.cancel_displaced_reservations(from, &reply);
        }
        if let Some(session) = reply.refused {
            self.cancel_sign_session(session);
        }
        self.install_snapshot(from, order, reply)
    }

    fn install_snapshot(
        &mut self,
        from: DeviceId,
        order: u64,
        reply: GenerationNonces,
    ) -> Result<GenerationEffect, GenerationError> {
        let pending = self.pending_streams(from);
        let view = self.view_mut(from)?;
        let effect = view.replace(reply.generation);
        view.applied = order;
        for segment in reply.segments {
            if !pending.contains(&segment.stream_id) {
                view.streams.insert(segment.stream_id, segment);
            }
        }
        if effect == GenerationEffect::TwoCopies {
            self.generation_warnings.push(from);
        }
        Ok(effect)
    }

    // An unsent request has not consumed its reservation. A sync may have
    // moved past it or replaced a wide window with a shorter one.
    fn cancel_displaced_reservations(&mut self, from: DeviceId, reply: &GenerationNonces) {
        let displaced: Vec<_> = self
            .active_signing_sessions
            .iter()
            .filter_map(|(&session, state)| {
                let reserved = state.init.nonces.get(&from)?;
                if state.sent_req_to_device.contains(&from) {
                    return None;
                }
                let new = reply
                    .segments
                    .iter()
                    .find(|s| s.stream_id == reserved.stream_id)?;
                let old = self.view(from).ok()?.streams.get(&reserved.stream_id)?;
                let count = state.progress.len();
                let intact = new.index == reserved.index
                    && new.nonces.len() >= count
                    && new
                        .nonces
                        .iter()
                        .take(count)
                        .eq(old.nonces.iter().take(count));
                (!intact).then_some(session)
            })
            .collect();
        for session in displaced {
            self.cancel_sign_session(session);
        }
    }
}
