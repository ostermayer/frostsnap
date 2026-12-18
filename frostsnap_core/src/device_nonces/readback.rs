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

#[test]
fn failed_readback_drops_the_pending_nonce_jobs_immediately() {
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
    assert!(!slots.pending.is_empty());
    let mut staged = slots.slots[0].0.clone();
    staged.index += 1;
    assert!(slots.write_and_verify(0, SlotVersion::V1(staged)).is_err());
    assert!(slots.live_generation().is_none());
    assert!(slots.pending.is_empty());
}
