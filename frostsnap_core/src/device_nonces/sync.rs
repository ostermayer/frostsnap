use super::*;
use crate::device::NONCE_BATCH_SIZE;
use crate::message::signing::{GenerationNonces, SyncNonceStreams, WideWindow};
use alloc::collections::BTreeSet;
#[cfg(not(target_has_atomic = "ptr"))]
use alloc::rc::Rc as Shared;
#[cfg(target_has_atomic = "ptr")]
use alloc::sync::Arc as Shared;

pub const MAX_GENERATION_ITEMS: u32 = 90;

/// A v2 batch can only leave the signer through the final live-slot check.
///
/// ```compile_fail
/// fn legacy(jobs: frostsnap_core::device_nonces::GenerationJobs) {
///     jobs.into_segments();
/// }
/// ```
#[derive(Debug, PartialEq)]
pub struct GenerationJobs {
    batch: NonceJobBatch,
    ticket: Ticket,
}

// A handle must identify exactly one in-flight reply, even on reopening
// the same generation. Only the signer and its caller share this token.
#[derive(Debug, Clone, Default)]
struct Ticket(Shared<()>);

impl PartialEq for Ticket {
    fn eq(&self, other: &Self) -> bool {
        Shared::ptr_eq(&self.0, &other.0)
    }
}

#[derive(Debug, PartialEq)]
pub(super) struct Active {
    ticket: Ticket,
    sync: PendingSync,
}

#[derive(Debug, Clone, Copy, PartialEq)]
pub(super) struct PendingSync {
    generation: GenerationId,
    wide: Option<WideWindow>,
    refused: Option<SignSessionId>,
}

impl GenerationSlot {
    pub(super) fn window(&self, wide: Option<WideWindow>) -> NonceJob {
        let count = wide
            .filter(|w| w.stream_id == self.nonce_stream_id)
            .map_or(NONCE_BATCH_SIZE, |w| w.count);
        let end = self.index.checked_add(count).filter(|end| *end < u32::MAX);
        NonceJob {
            stream_id: self.nonce_stream_id,
            index: self.index,
            skip_to: self.index,
            seed_material: self.ratchet_prg_seed_material,
            target_index: end.unwrap_or(self.index),
            nonces: Vec::with_capacity(count as usize),
        }
    }
}

impl<S: NonceStreamSlot> AbSlots<S> {
    pub(crate) fn live_slots(&mut self) -> Result<Vec<GenerationSlot>, NoncesUnavailable> {
        let invalid = NoncesUnavailable::InvalidGeneration;
        let generation = self.live.ok_or(invalid.clone())?;
        self.checked_slots(generation)
    }

    pub(super) fn checked_slots(
        &mut self,
        generation: GenerationId,
    ) -> Result<Vec<GenerationSlot>, NoncesUnavailable> {
        let invalid = NoncesUnavailable::InvalidGeneration;
        let mut ids = BTreeSet::new();
        let mut live = Vec::with_capacity(GENERATION_SLOTS);
        for cell in &mut self.slots {
            let Some(SlotVersion::V1(slot)) = cell.read_slot_versioned() else {
                return Err(invalid);
            };
            if slot.generation != generation || !ids.insert(slot.nonce_stream_id) {
                return Err(invalid);
            }
            live.push(slot);
        }
        if live.len() != GENERATION_SLOTS {
            return Err(invalid);
        }
        Ok(live)
    }

    fn window_jobs(
        &mut self,
        wide: Option<WideWindow>,
    ) -> Result<Vec<NonceJob>, NoncesUnavailable> {
        Ok(self
            .live_slots()?
            .iter()
            .map(|slot| slot.window(wide))
            .collect())
    }

    pub(crate) fn sync_jobs(
        &mut self,
        req: SyncNonceStreams,
        refused: Option<SignSessionId>,
    ) -> Result<(), NoncesUnavailable> {
        if let Some(session) = refused {
            if self.refusals.len() == GENERATION_SLOTS {
                return Err(NoncesUnavailable::PendingGeneration);
            }
            self.refusals.push_back(session);
            return Ok(());
        }
        let generation = self.live.ok_or(NoncesUnavailable::InvalidGeneration)?;
        let wide = req.wide.filter(|w| {
            req.generation == self.live
                && (NONCE_BATCH_SIZE + 1..=MAX_GENERATION_ITEMS).contains(&w.count)
        });
        if self.pending.len() == GENERATION_SLOTS {
            return Err(NoncesUnavailable::PendingGeneration);
        }
        self.live_slots()?;
        self.pending.push_back(PendingSync {
            generation,
            wide,
            refused,
        });
        Ok(())
    }

    pub(crate) fn take_generation_jobs(&mut self) -> Option<GenerationJobs> {
        let generation = self.live?;
        if self.active.is_none() {
            let sync = self.next_reply(generation)?;
            self.active = Some(Active {
                ticket: Ticket::default(),
                sync,
            });
        }
        let active = self.active.as_ref()?;
        if Shared::strong_count(&active.ticket.0) != 1 {
            return None;
        }
        Some(GenerationJobs {
            batch: NonceJobBatch::new(Vec::new()),
            ticket: active.ticket.clone(),
        })
    }

    fn next_reply(&mut self, generation: GenerationId) -> Option<PendingSync> {
        // Keep the entry until the caller receives the complete reply.
        // Alternate when both queues have work to prevent starvation.
        if self.refusals.is_empty() || (self.sync_due && !self.pending.is_empty()) {
            self.sync_due = false;
            self.pending.front().copied()
        } else {
            self.sync_due = !self.pending.is_empty();
            Some(PendingSync {
                generation,
                wide: None,
                refused: self.refusals.front().copied(),
            })
        }
    }

    fn finish_reply(&mut self, sync: PendingSync, batch: &mut NonceJobBatch) -> GenerationNonces {
        self.active = None;
        if sync.refused.is_some() {
            self.refusals.pop_front();
        } else {
            self.pending.pop_front();
        }
        let tasks = core::mem::take(&mut batch.tasks);
        GenerationNonces {
            generation: sync.generation,
            refused: sync.refused,
            segments: tasks.into_iter().map(NonceJob::into_segment).collect(),
        }
    }

    pub(crate) fn poll_generation(
        &mut self,
        jobs: &mut GenerationJobs,
        prf: &mut impl DeviceSecretDerivation,
    ) -> Result<Option<GenerationNonces>, NoncesUnavailable> {
        let batch = &mut jobs.batch;
        let sync = self
            .active
            .as_ref()
            .filter(|a| a.ticket == jobs.ticket && Some(a.sync.generation) == self.live)
            .ok_or(NoncesUnavailable::InvalidGeneration)?
            .sync;
        if batch.tasks.is_empty() {
            batch.tasks = self.window_jobs(sync.wide)?;
        }
        if !batch.do_work(prf) {
            return Ok(None);
        }
        let live = self.live_slots()?;
        if batch.refresh(&live, sync.wide) {
            return Ok(None);
        }
        Ok(Some(self.finish_reply(sync, batch)))
    }
}

impl NonceJobBatch {
    fn refresh(&mut self, live: &[GenerationSlot], wide: Option<WideWindow>) -> bool {
        for (i, (task, slot)) in self.tasks.iter_mut().zip(live).enumerate() {
            if task.skip_to != slot.index || task.stream_id != slot.nonce_stream_id {
                *task = slot.window(wide);
                self.current_task_index = self.current_task_index.min(i);
            }
        }
        self.current_task_index < self.tasks.len()
    }
}
