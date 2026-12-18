use super::*;
use crate::message::signing::CoordinatorSigning;
use std::sync::{
    atomic::{AtomicBool, Ordering},
    Arc,
};

/// The transport owns a handle so cancellation also reaches the generic
/// receive path. It must drain the old frame before reusing the channel.
#[derive(Clone, Debug, bincode::Encode, bincode::Decode)]
pub struct SyncHandle {
    ticket: NonceSync,
    original: NonceSync,
    cancelled: Arc<AtomicBool>,
}

impl PartialEq for SyncHandle {
    fn eq(&self, other: &Self) -> bool {
        self.ticket == other.ticket
            && self.original == other.original
            && self.cancelled() == other.cancelled()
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

impl DeviceView {
    pub(super) fn restore_syncs(&mut self) {
        self.syncs
            .retain(|order, sync| *order > self.applied && !sync.cancelled());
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
        let ticket = NonceSync {
            device,
            request,
            order,
        };
        let handle = SyncHandle {
            ticket,
            original: ticket,
            cancelled: Arc::default(),
        };
        self.track_sync(handle.clone())?;
        Ok(handle)
    }

    fn track_sync(&mut self, handle: SyncHandle) -> Result<(), GenerationError> {
        let ticket = handle.ticket;
        self.view_mut(ticket.device)?
            .syncs
            .insert(ticket.order, handle.clone());
        self.sync_exchanges.insert(ticket.device, Some(handle));
        Ok(())
    }

    /// End this particular exchange on cancellation, failure or transport loss.
    /// A delayed cancellation cannot close a newer exchange. On a channel with
    /// unlabelled replies, drain or discard the old frames before sending again.
    /// File imports must always use their own saved ticket.
    pub fn end_nonce_sync(&mut self, ticket: &NonceSync) -> bool {
        let Ok(view) = self.view_mut(ticket.device) else {
            return false;
        };
        let Some(current) = view
            .syncs
            .values()
            .find(|h| h.ticket == *ticket || h.original == *ticket)
            .map(|h| h.ticket)
        else {
            return false;
        };
        view.syncs.remove(&current.order);
        if self.release_live(&current) {
            // Only explicit termination can leave an unlabelled reply to drain.
            self.sync_exchanges.insert(current.device, None);
        }
        true
    }

    fn release_live(&mut self, ticket: &NonceSync) -> bool {
        if let Some(Some(live)) = self.sync_exchanges.get(&ticket.device) {
            if live.ticket == *ticket {
                self.sync_exchanges.remove(&ticket.device);
                return true;
            }
        }
        false
    }

    /// Only after the old channel has been flushed or destroyed. Until then
    /// even a cancelled exchange owns the next unlabelled reply.
    pub fn nonce_channel_flushed(&mut self, device: DeviceId) {
        if let Some(Some(live)) = self.sync_exchanges.remove(&device) {
            if let Ok(view) = self.view_mut(device) {
                view.syncs.remove(&live.ticket.order);
            }
        }
    }

    pub(in crate::coordinator) fn generation_reply(
        &mut self,
        from: DeviceId,
        reply: GenerationNonces,
    ) -> Result<Vec<CoordinatorSend>, GenerationError> {
        let event = if reply.refused.is_some() {
            let effect = self.recv_generation_refusal(from, reply)?;
            (effect != GenerationEffect::Ignored).then_some(CoordinatorSend::ToUser(
                CoordinatorToUserMessage::ReplenishedNonces { device_id: from },
            ))
        } else {
            match self.sync_exchanges.get(&from) {
                Some(Some(live)) => Some(self.sync_reply(live.clone(), reply)?),
                Some(None) => {
                    self.sync_exchanges.remove(&from);
                    return Ok(Vec::new());
                }
                None => return Err(GenerationError::InvalidReply),
            }
        };
        Ok(self
            .take_abandonments()
            .map(CoordinatorSend::ToUser)
            .chain(event)
            .collect())
    }

    fn sync_reply(
        &mut self,
        live: SyncHandle,
        reply: GenerationNonces,
    ) -> Result<CoordinatorSend, GenerationError> {
        let id = live.ticket.device;
        let rotated = live.ticket.request.generation != Some(reply.generation);
        let effect = match self.recv_nonce_sync(id, &live.ticket, reply) {
            Err(GenerationError::NeedsSync) => {
                if rotated {
                    if let Some(retry) = self.retry_wide(live.clone()) {
                        return Ok(retry);
                    }
                }
                // The snapshot already took effect. Return its events even
                // when the new generation cannot supply a retry window.
                GenerationEffect::AppliedNeedsSync
            }
            other => other?,
        };
        Ok(CoordinatorSend::ToUser(
            CoordinatorToUserMessage::NonceSyncFinished {
                ticket: live.original,
                effect,
            },
        ))
    }

    fn retry_wide(&mut self, mut live: SyncHandle) -> Option<CoordinatorSend> {
        let id = live.ticket.device;
        let wide = live.ticket.request.wide?;
        // Give the retry its own order but retain the original cancellation
        // handle and completion ticket for the transport.
        live.ticket = self.sync_nonce_streams(id, wide.count as usize).ok()?;
        let next = live.ticket.request;
        self.track_sync(live).ok()?;
        Some(CoordinatorSend::ToDevice {
            destinations: [id].into(),
            message: CoordinatorToDeviceMessage::Signing(CoordinatorSigning::SyncNonceStreams(
                next,
            )),
        })
    }

    // Match the entire wallet-issued ticket. An older offline response
    // may count while the live transport is waiting on a newer order.
    fn close_sync_attempt(&mut self, ticket: &NonceSync) -> bool {
        let Ok(view) = self.view_mut(ticket.device) else {
            return false;
        };
        let Some(saved) = view.syncs.get(&ticket.order) else {
            return false;
        };
        if saved.ticket != *ticket {
            return false;
        }
        let cancelled = saved.cancelled();
        view.syncs.remove(&ticket.order);
        self.release_live(ticket);
        !cancelled
    }

    /// An offline import supplies its saved wallet ticket even after restart.
    /// A valid rotated snapshot is installed even when it returns NeedsSync.
    /// Dispatch another sync for the same input count against the new generation.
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
        if !self.close_sync_attempt(ticket) {
            return Ok(GenerationEffect::Ignored);
        }
        if reply.refused.is_some() {
            return Err(GenerationError::InvalidReply);
        }
        let covered = self.covers_window(ticket, &reply);
        let effect = self.apply_generation(from, ticket.order, ticket.request, reply)?;
        if effect != GenerationEffect::Ignored && !covered {
            return Err(GenerationError::NeedsSync);
        }
        Ok(effect)
    }

    // A sent request can reserve the stream while this sync is in flight.
    // The cache then keeps its old view, so inspect the reply itself.
    fn covers_window(&self, ticket: &NonceSync, reply: &GenerationNonces) -> bool {
        ticket.request.wide.is_none_or(|wide| {
            ticket.request.generation == Some(reply.generation)
                && !self
                    .pending_streams(ticket.device)
                    .contains(&wide.stream_id)
                && reply.segments.iter().any(|s| {
                    s.stream_id == wide.stream_id && usable_count(s) >= wide.count as usize
                })
        })
    }
}
