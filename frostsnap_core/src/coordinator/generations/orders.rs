use super::*;

impl DeviceView {
    // A verified share settles its own stream even when a later reply
    // has already advanced the cutoff for generation snapshots.
    pub(super) fn advance_order(&mut self, order: u64) {
        self.applied = self.applied.max(order);
        self.prune_orders();
    }

    pub(super) fn prune_orders(&mut self) {
        // A late refusal can still update this signer after a different
        // signer caused the session to be abandoned.
        self.sign_orders.retain(|session, order| {
            self.reservations.contains_key(session) || *order > self.applied
        });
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
        if let Some(saved) = reservation.sent_digest {
            // The reply cannot distinguish an exact resend from the first send.
            return (saved == digest).then_some(false).ok_or(invalid);
        }
        self.check_reservation(request)?;
        let order = self.issue()?;
        self.reservations
            .get_mut(&session)
            .ok_or(invalid)?
            .sent_digest = Some(digest);
        self.sign_orders.insert(session, order);
        Ok(true)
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
