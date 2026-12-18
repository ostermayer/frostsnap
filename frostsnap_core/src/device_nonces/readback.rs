use super::*;

struct StaleCell(GenerationSlot);

impl NonceStreamSlot for StaleCell {
    fn read_slot_versioned(&mut self) -> Option<SlotVersion> {
        Some(SlotVersion::V1(self.0.clone()))
    }

    fn write_slot_versioned(&mut self, _: &SlotVersion) -> Result<(), NoncesUnavailable> {
        Ok(())
    }
}

fn queued() -> AbSlots<StaleCell> {
    let id = GenerationId([7; 16]);
    let cells = (0..GENERATION_SLOTS)
        .map(|i| {
            StaleCell(GenerationSlot {
                generation: id,
                nonce_stream_id: NonceStreamId([i as u8; 16]),
                index: 0,
                ratchet_prg_seed_material: [i as u8; 32],
                signing_state: None,
            })
        })
        .collect();
    let mut slots = AbSlots::new(cells);
    slots.live = Some(id);
    slots.sync_jobs(Default::default(), None).unwrap();
    slots
}

fn fail_readback(slots: &mut AbSlots<StaleCell>) {
    let mut staged = slots.slots[0].0.clone();
    staged.index += 1;
    assert!(slots.write_and_verify(0, SlotVersion::V1(staged)).is_err());
    assert!(slots.live_generation().is_none());
    assert!(slots.pending.is_empty());
    assert!(slots.active.is_none());
}

#[test]
fn failed_readback_drops_the_pending_nonce_jobs_immediately() {
    let mut slots = queued();
    assert!(!slots.pending.is_empty());
    fail_readback(&mut slots);
}

struct TestPrf;

impl crate::device::DevicePrf for TestPrf {
    fn prf(&mut self, _: &[&[u8]]) -> [u8; 32] {
        [7; 32]
    }
}

#[test]
fn failed_readback_revokes_a_partly_polled_batch_before_the_caller_returns() {
    let mut slots = queued();
    let mut jobs = slots.take_generation_jobs().unwrap();
    assert!(slots
        .poll_generation(&mut jobs, &mut TestPrf)
        .unwrap()
        .is_none());
    assert_eq!(
        slots.active.as_ref().unwrap().seed_job_count(),
        GENERATION_SLOTS
    );
    fail_readback(&mut slots);
    assert_eq!(core::mem::size_of_val(&jobs), core::mem::size_of::<usize>());
    assert!(slots.poll_generation(&mut jobs, &mut TestPrf).is_err());
}
