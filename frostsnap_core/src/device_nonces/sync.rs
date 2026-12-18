use super::*;
use crate::device::NONCE_BATCH_SIZE;
use crate::message::signing::{GenerationNonces, SyncNonceStreams, WideWindow};
use alloc::collections::BTreeSet;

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
    sync: Option<PendingSync>,
}

#[derive(Debug, Clone, Copy, PartialEq)]
struct PendingSync {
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
            // The request or approval just checked live slots. Queue only
            // the public id and read the slots afresh when polling.
            if self.refusals.len() == GENERATION_SLOTS {
                self.refusals.pop_front();
            }
            self.refusals.push_back(session);
            return Ok(());
        }
        if self.pending.is_some() {
            return Err(NoncesUnavailable::PendingGeneration);
        }
        let generation = self.live.ok_or(NoncesUnavailable::InvalidGeneration)?;
        let wide = req.wide.filter(|w| {
            req.generation == self.live
                && (NONCE_BATCH_SIZE + 1..=MAX_GENERATION_ITEMS).contains(&w.count)
        });
        // Validate now but defer copying seeds until the first poll.
        self.live_slots()?;
        self.pending = Some(alloc::boxed::Box::new(GenerationJobs {
            batch: NonceJobBatch::new(Vec::new()),
            sync: Some(PendingSync {
                generation,
                wide,
                refused,
            }),
        }));
        Ok(())
    }

    pub(crate) fn take_generation_jobs(&mut self) -> Option<GenerationJobs> {
        // Alternate whenever both queues have work. A flood of invalid
        // requests cannot keep an already queued sync from completing.
        if self.sync_due && self.pending.is_some() {
            self.sync_due = false;
            return self.take_sync();
        }
        if let Some(session) = self.refusals.pop_front() {
            self.sync_due = self.pending.is_some();
            return Some(GenerationJobs {
                batch: NonceJobBatch::new(Vec::new()),
                sync: Some(PendingSync {
                    generation: self.live?,
                    wide: None,
                    refused: Some(session),
                }),
            });
        }
        self.take_sync()
    }

    fn take_sync(&mut self) -> Option<GenerationJobs> {
        let jobs = self.pending.take()?;
        (jobs.sync?.generation == self.live?).then_some(*jobs)
    }

    pub(crate) fn poll_generation(
        &mut self,
        jobs: &mut GenerationJobs,
        prf: &mut impl DeviceSecretDerivation,
    ) -> Result<Option<GenerationNonces>, NoncesUnavailable> {
        let batch = &mut jobs.batch;
        let sync = jobs.sync.ok_or(NoncesUnavailable::InvalidGeneration)?;
        if self.live != Some(sync.generation) {
            batch.tasks.clear();
            jobs.sync = None;
            return Err(NoncesUnavailable::InvalidGeneration);
        }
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
        jobs.sync = None;
        let tasks = core::mem::take(&mut batch.tasks);
        Ok(Some(GenerationNonces {
            generation: sync.generation,
            refused: sync.refused,
            segments: tasks.into_iter().map(NonceJob::into_segment).collect(),
        }))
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
