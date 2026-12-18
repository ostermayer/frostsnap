use super::*;
use crate::device::NONCE_BATCH_SIZE;
use crate::message::signing::{GenerationNonces, SyncNonceStreams, WideWindow};
use alloc::collections::BTreeSet;

pub const MAX_GENERATION_ITEMS: u32 = 90;

#[derive(Debug, Clone, Copy)]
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

    pub(crate) fn sync_jobs(
        &mut self,
        req: SyncNonceStreams,
        refused: Option<SignSessionId>,
    ) -> Result<NonceJobBatch, NoncesUnavailable> {
        let generation = self.live.ok_or(NoncesUnavailable::InvalidGeneration)?;
        let wide = req.wide.filter(|w| {
            req.generation == self.live
                && (NONCE_BATCH_SIZE + 1..=MAX_GENERATION_ITEMS).contains(&w.count)
        });
        let tasks = self.live_slots()?.iter().map(|s| s.window(wide)).collect();
        Ok(NonceJobBatch {
            tasks,
            current_task_index: 0,
            sync: Some(PendingSync {
                generation,
                wide,
                refused,
            }),
        })
    }

    pub(crate) fn poll_generation(
        &mut self,
        batch: &mut NonceJobBatch,
        prf: &mut impl DeviceSecretDerivation,
    ) -> Result<Option<GenerationNonces>, NoncesUnavailable> {
        let sync = batch.sync.ok_or(NoncesUnavailable::InvalidGeneration)?;
        if self.live != Some(sync.generation) {
            batch.tasks.clear();
            batch.sync = None;
            return Err(NoncesUnavailable::InvalidGeneration);
        }
        if !batch.do_work(prf) {
            return Ok(None);
        }
        let live = self.live_slots()?;
        if batch.refresh(&live, sync.wide) {
            return Ok(None);
        }
        batch.sync = None;
        let tasks = core::mem::take(&mut batch.tasks);
        Ok(Some(GenerationNonces {
            generation: sync.generation,
            refused: sync.refused,
            segments: tasks.into_iter().map(NonceJob::into_segment).collect(),
        }))
    }
}

impl NonceJobBatch {
    /// Generation jobs need a final read of the live slots before publication.
    pub fn is_generation(&self) -> bool {
        self.sync.is_some()
    }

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
