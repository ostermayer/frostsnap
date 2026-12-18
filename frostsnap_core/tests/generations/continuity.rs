use super::*;
use frostsnap_core::device::{FrostSigner, NonceMode};
use frostsnap_core::nonce_stream::GenerationId;

fn reload(cells: &Rc<RefCell<Storage>>) -> AbSlots<Recorder> {
    AbSlots::new((0..4).map(|i| Recorder(i, cells.clone())).collect())
}

#[test]
fn only_the_running_signer_has_live_authority() {
    let mut rng = StdRng::seed_from_u64(23);
    let mut signer =
        FrostSigner::new_random(&mut rng, 4).with_nonce_mode(NonceMode::SignerGenerations);
    let id = signer.open_generation(&mut rng).unwrap();
    let mut copy = signer.clone();
    assert_eq!(signer.nonce_slots().live_generation(), Some(id));
    assert_eq!(copy.nonce_slots().live_generation(), None);
    assert_eq!(signer.nonce_slots().clone().live_generation(), None);
}

#[test]
fn unlock_resumes_only_the_same_complete_generation() {
    let (mut slots, cells) = setup();
    let id = slots.open_generation(&mut Draws::new()).unwrap();
    let continuity = slots.suspend_generation().unwrap();
    assert_eq!(continuity.generation(), id);
    assert_eq!(slots.live_generation(), None);
    let mut loaded = reload(&cells);
    assert_eq!(loaded.live_generation(), None);
    loaded.resume_generation(continuity).unwrap();
    assert_eq!(loaded.live_generation(), Some(id));
    loaded.invalidate_generation();
    assert_eq!(loaded.live_generation(), None);
    assert!(loaded.suspend_generation().is_none());
}

fn corrupt(cells: &Rc<RefCell<Storage>>, fault: u8) {
    let mut data = cells.borrow_mut();
    match fault {
        0 => {
            for cell in &mut data.slots {
                let SlotVersion::V1(slot) = cell else {
                    panic!()
                };
                slot.generation = GenerationId([0; 16]);
            }
        }
        1 => data.slots[1] = SlotVersion::V0(legacy()),
        2 => data.slots[1] = data.slots[0].clone(),
        3 => {
            data.slots.pop();
        }
        _ => {
            let SlotVersion::V1(slot) = &mut data.slots[3] else {
                panic!()
            };
            slot.generation = GenerationId([0; 16]);
        }
    }
}

#[test]
fn a_wrong_id_a_mixed_slot_a_duplicate_or_a_missing_slot_cannot_resume() {
    for fault in 0..5 {
        let (mut slots, cells) = setup();
        slots.open_generation(&mut Draws::new()).unwrap();
        let continuity = slots.suspend_generation().unwrap();
        corrupt(&cells, fault);
        let mut loaded = reload(&cells);
        assert!(loaded.resume_generation(continuity).is_err());
        assert_eq!(loaded.live_generation(), None);
    }
}
