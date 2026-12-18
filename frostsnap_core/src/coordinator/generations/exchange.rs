use super::*;
use std::sync::{
    atomic::{AtomicBool, Ordering},
    Arc,
};

/// The transport owns a handle so cancellation also reaches the generic
/// receive path. It must drain the old frame before reusing the channel.
#[derive(Clone, Debug)]
pub struct SyncHandle {
    ticket: NonceSync,
    cancelled: Arc<AtomicBool>,
}

impl PartialEq for SyncHandle {
    fn eq(&self, other: &Self) -> bool {
        self.ticket == other.ticket && self.cancelled() == other.cancelled()
    }
}

impl SyncHandle {
    pub fn ticket(&self) -> NonceSync {
        self.ticket
    }

    pub fn cancel(&self) {
        self.cancelled.store(true, Ordering::Release);
    }

    fn cancelled(&self) -> bool {
        self.cancelled.load(Ordering::Acquire)
    }
}

impl FrostCoordinator {
    /// Issue at transport handoff. Only one unlabelled reply may be outstanding.
    pub fn dispatch_nonce_sync(
        &mut self,
        device: DeviceId,
        count: usize,
    ) -> Result<SyncHandle, GenerationError> {
        let request = self.check_nonce_sync(device, count)?;
        let order = self.view_mut(device)?.issue()?;
        let handle = SyncHandle {
            ticket: NonceSync {
                device,
                request,
                order,
            },
            cancelled: Arc::default(),
        };
        self.sync_exchanges.insert(device, Some(handle.clone()));
        Ok(handle)
    }

    /// End this particular exchange on cancellation, failure or transport loss.
    /// A delayed cancellation cannot close a newer exchange. On a channel with
    /// unlabelled replies, drain or discard the old frames before sending again.
    /// File imports must always use their own saved ticket.
    pub fn end_nonce_sync(&mut self, ticket: &NonceSync) -> bool {
        let Some(exchange) = self.sync_exchanges.get_mut(&ticket.device) else {
            return false;
        };
        if exchange.as_ref().map(SyncHandle::ticket) != Some(*ticket) {
            return false;
        }
        *exchange = None;
        true
    }

    /// Only after the old channel has been flushed or destroyed. Until then
    /// even a cancelled exchange owns the next unlabelled reply.
    pub fn nonce_channel_flushed(&mut self, device: DeviceId) {
        if let Some(exchange) = self.sync_exchanges.get_mut(&device) {
            *exchange = None;
        }
    }

    pub(in crate::coordinator) fn generation_reply(
        &mut self,
        from: DeviceId,
        reply: GenerationNonces,
    ) -> Result<Vec<CoordinatorSend>, GenerationError> {
        let event = if reply.refused.is_some() {
            let effect = self.recv_generation_refusal(from, reply)?;
            (effect != GenerationEffect::Ignored)
                .then_some(CoordinatorToUserMessage::ReplenishedNonces { device_id: from })
        } else {
            let ticket = match self.sync_exchanges.get(&from) {
                Some(Some(live)) => live.ticket,
                Some(None) => return Ok(Vec::new()),
                None => return Err(GenerationError::InvalidReply),
            };
            let effect = self.recv_nonce_sync(from, &ticket, reply)?;
            Some(CoordinatorToUserMessage::NonceSyncFinished { ticket, effect })
        };
        Ok(self
            .take_abandonments()
            .chain(event)
            .map(CoordinatorSend::ToUser)
            .collect())
    }

    /// An offline import supplies its saved wallet ticket even after restart.
    /// Never pair a file with a ticket inferred from the device id.
    pub fn recv_nonce_sync(
        &mut self,
        from: DeviceId,
        ticket: &NonceSync,
        reply: GenerationNonces,
    ) -> Result<GenerationEffect, GenerationError> {
        if ticket.device != from {
            return Err(GenerationError::InvalidReply);
        }
        match self.sync_exchanges.get(&from) {
            Some(None) => return Ok(GenerationEffect::Ignored),
            Some(Some(live)) if live.ticket != *ticket => return Ok(GenerationEffect::Ignored),
            Some(Some(live)) if live.cancelled() => {
                self.end_nonce_sync(ticket);
                return Ok(GenerationEffect::Ignored);
            }
            _ => {}
        }
        // Close before validation. A bad reply finishes this attempt too.
        self.end_nonce_sync(ticket);
        if reply.refused.is_some() {
            return Err(GenerationError::InvalidReply);
        }
        let effect = self.apply_generation(from, ticket.order, ticket.request, reply)?;
        self.sync_exchanges.remove(&from);
        Ok(effect)
    }
}
