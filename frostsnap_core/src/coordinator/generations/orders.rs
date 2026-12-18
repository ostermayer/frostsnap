use super::*;

impl DeviceView {
    // A verified share settles its own stream even when a later reply
    // has already advanced the cutoff for generation snapshots.
    pub(super) fn advance_order(&mut self, order: u64) {
        self.applied = self.applied.max(order);
        self.prune_orders();
    }

    pub(super) fn prune_orders(&mut self) {
        // Keep stale prefixes while a later send can still count. Dropping
        // the prefix would give a delayed reply the later send's order.
        self.sign_orders.retain(|session, orders| {
            self.reservations.contains_key(session)
                || orders.back().is_some_and(|order| *order > self.applied)
        });
    }

    pub(super) fn oldest_send(&self, session: SignSessionId) -> Option<u64> {
        self.sign_orders.get(&session)?.front().copied()
    }

    pub(super) fn retire_send(&mut self, session: SignSessionId, order: u64) {
        // Applying the snapshot may already have pruned an abandoned session.
        if let Some(orders) = self.sign_orders.get_mut(&session) {
            if orders.front() == Some(&order) {
                orders.pop_front();
            }
            if orders.is_empty() {
                self.sign_orders.remove(&session);
            }
        }
    }

    pub(super) fn mark_sent(
        &mut self,
        session: SignSessionId,
        request: &RequestSign,
    ) -> Result<bool, GenerationError> {
        let invalid = GenerationError::InvalidRequest;
        let reservation = self.reservations.get(&session).ok_or(invalid)?;
        if Some(reservation.generation) != self.current() {
            return Err(invalid);
        }
        let req = &request.device_sign_req;
        let digest = req.request_digest(session).map_err(|_| invalid)?;
        let first = reservation.sent_digest.is_none();
        match reservation.sent_digest {
            Some(saved) if saved != digest => return Err(invalid),
            Some(_) => {}
            None => self.check_reservation(request)?,
        }
        let order = self.issue()?;
        self.reservations
            .get_mut(&session)
            .ok_or(invalid)?
            .sent_digest = Some(digest);
        self.sign_orders
            .entry(session)
            .or_default()
            .push_back(order);
        Ok(first)
    }

    fn check_reservation(&self, request: &RequestSign) -> Result<(), GenerationError> {
        let nonce = &request.device_sign_req.nonces;
        let stream = self
            .streams
            .get(&nonce.stream_id)
            .ok_or(GenerationError::InvalidRequest)?;
        if stream.index != nonce.index
            || request.group_sign_req.n_signatures() > usable_count(stream)
        {
            return Err(GenerationError::InvalidWindow);
        }
        Ok(())
    }
}
