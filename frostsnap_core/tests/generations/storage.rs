use super::*;
use frostsnap_core::device_nonces::{
    AbSlots, NonceStreamSlot, NoncesUnavailable, SlotVersion, GENERATION_SLOTS,
};
use std::{cell::RefCell, collections::BTreeSet, rc::Rc};

#[derive(Debug, Clone, Copy, Default)]
pub enum Fault {
    #[default]
    None,
    Fail,
    DropWrite,
}

#[derive(Debug, Default)]
struct Storage {
    slots: [Option<SlotVersion>; GENERATION_SLOTS],
    writes: usize,
    fault: Fault,
    generations: BTreeSet<GenerationId>,
    streams: BTreeSet<NonceStreamId>,
    seeds: BTreeSet<[u8; 32]>,
}

#[derive(Debug, Default, Clone)]
pub struct Store(Rc<RefCell<Storage>>);

#[derive(Debug)]
pub struct Cell(usize, Store);

impl Store {
    pub fn slots(&self) -> AbSlots<Cell> {
        AbSlots::new(
            (0..GENERATION_SLOTS)
                .map(|i| Cell(i, self.clone()))
                .collect(),
        )
    }

    pub fn snapshot(&self) -> (usize, [Option<SlotVersion>; GENERATION_SLOTS]) {
        let s = self.0.borrow();
        (s.writes, s.slots.clone())
    }

    pub fn inject(&self, fault: Fault) {
        self.0.borrow_mut().fault = fault;
    }

    pub fn set_index(&self, idx: usize, index: u32) {
        let mut store = self.0.borrow_mut();
        let Some(SlotVersion::V1(slot)) = &mut store.slots[idx] else {
            panic!()
        };
        slot.index = index;
    }
}

impl NonceStreamSlot for Cell {
    fn read_slot_versioned(&mut self) -> Option<SlotVersion> {
        self.1 .0.borrow().slots[self.0].clone()
    }
    fn write_slot_versioned(&mut self, value: &SlotVersion) -> Result<(), NoncesUnavailable> {
        let mut s = self.1 .0.borrow_mut();
        s.writes += 1;
        match s.fault {
            Fault::Fail => return Err(NoncesUnavailable::Storage),
            Fault::DropWrite => return Ok(()),
            Fault::None => (),
        }
        let SlotVersion::V1(slot) = value else {
            panic!("generation signer wrote v0")
        };
        if slot.index == 0 {
            if self.0 == 0 {
                assert!(s.generations.insert(slot.generation));
            }
            assert!(s.streams.insert(slot.nonce_stream_id));
            assert!(s.seeds.insert(slot.ratchet_prg_seed_material));
        }
        s.slots[self.0] = Some(value.clone());
        Ok(())
    }
}

#[test]
fn failed_generation_write_or_readback_blocks_all_work() {
    for failure in [Fault::Fail, Fault::DropWrite] {
        let mut w = Wallet::new();
        w.store.inject(failure);
        assert!(w.signer.open_generation(&mut w.rng).is_err());
        let req = CoordinatorSigning::SyncNonceStreams(Default::default());
        assert!(w
            .signer
            .recv_coordinator_message(CoordinatorToDeviceMessage::Signing(req), &mut w.rng)
            .is_err());
    }
}

#[test]
fn failed_signing_write_or_readback_withholds_every_share() {
    for failure in [Fault::Fail, Fault::DropWrite] {
        let mut w = Wallet::new();
        let view = w.standard();
        let spend = w.spend(&view[0], 0, 3);
        let phase = w.prompt(&spend.message);
        w.store.inject(failure);
        assert!(w.signer.sign_ack(phase, &mut TestDeviceKeyGen).is_err());
        if matches!(failure, Fault::DropWrite) {
            assert!(w.signer.nonce_slots().live_generation().is_none());
        } else {
            assert_eq!(w.signer.nonce_slots().live_generation(), Some(w.live));
            w.store.inject(Fault::None);
            assert_eq!(w.sign(&spend).len(), 3);
        }
    }
}

#[test]
fn exact_replay_never_writes_the_slot() {
    let mut w = Wallet::new();
    let view = w.standard();
    let spend = w.spend(&view[0], 0, 3);
    let shares = w.sign(&spend);
    let before = w.store.snapshot();
    assert_eq!(w.sign(&spend), shares);
    assert_eq!(w.store.snapshot(), before);
    w.store.inject(Fault::Fail);
    assert_eq!(w.sign(&spend), shares);
}

#[test]
fn signing_stages_the_whole_spend_once() {
    let mut w = Wallet::new();
    let view = w.standard();
    let spend = w.spend(&view[0], 0, 3);
    let id = spend.message.group_sign_req.session_id();
    let before = w.store.snapshot().0;
    let shares = w.sign(&spend);
    let (writes, slots) = w.store.snapshot();
    assert_eq!(writes, before + 1);
    let Some(SlotVersion::V1(slot)) = &slots[0] else {
        panic!()
    };
    assert_eq!(slot.index, 3);
    let state = slot.signing_state.as_ref().unwrap();
    assert_eq!(
        state.request_digest,
        spend.message.device_sign_req.request_digest(id).unwrap()
    );
    assert_eq!(state.session_id, id);
    assert_eq!(state.signature_shares, shares);
    let raw = bincode::encode_to_vec(&slots, bincode::config::standard()).unwrap();
    let (decoded, len) = bincode::decode_from_slice::<[Option<SlotVersion>; 4], _>(
        &raw,
        bincode::config::standard(),
    )
    .unwrap();
    assert_eq!(len, raw.len());
    assert!(decoded == slots);
}

#[test]
fn only_complete_windows_leave_and_the_last_item_must_fit() {
    let mut w = Wallet::new();
    w.store.set_index(0, u32::MAX - 33);
    let view = w.standard();
    let spend = w.spend(&view[0], 0, 3);
    w.refuse(&spend.message);
    let too_wide = w.sync(wide(w.live, view[0].stream_id, 90));
    assert!(too_wide[0].nonces.is_empty());
    let ok = w.spend(&view[0], 0, 2);
    w.sign(&ok);
    assert_eq!(w.standard()[0].index, u32::MAX - 31);
    w.store.set_index(0, u32::MAX - 30);
    let almost = w.sync(Default::default());
    assert!(almost[0].nonces.is_empty());
    assert_eq!(almost[1..], view[1..]);
}

#[test]
fn last_requested_index_respects_skip_limit() {
    let mut w = Wallet::new();
    let view = w.standard();
    let mut r = w.spend(&view[0], 0, 3).message;
    r.device_sign_req.nonces.index = 118;
    w.prompt(&r);
    r.device_sign_req.nonces.index = 119;
    w.refuse(&r);
}

#[test]
fn no_zero_component_of_an_aggregate_nonce_is_allowed() {
    let mut w = Wallet::new();
    let view = w.standard();
    let mut r = w.spend(&view[0], 0, 3).message;
    for offset in [0, 33] {
        let mut bytes = view[0].nonces[0].to_bytes();
        bytes[offset..offset + 33].fill(0);
        r.group_sign_req.agg_nonces[0] =
            schnorr_fun::binonce::Nonce::<Zero>::from_bytes(bytes).unwrap();
        w.refuse(&r);
    }
}

#[test]
fn a_generation_job_never_enters_the_legacy_prompt_queue() {
    let mut w = Wallet::new();
    let req = CoordinatorSigning::SyncNonceStreams(Default::default());
    let out = w
        .signer
        .recv_coordinator_message(CoordinatorToDeviceMessage::Signing(req), &mut w.rng)
        .unwrap();
    assert!(
        out.is_empty(),
        "a v1 caller could send an empty NonceResponse"
    );
}

#[test]
fn queued_generation_jobs_do_not_survive_rotation() {
    let mut w = Wallet::new();
    let req = CoordinatorSigning::SyncNonceStreams(Default::default());
    let req = CoordinatorToDeviceMessage::Signing(req);
    w.signer
        .recv_coordinator_message(req.clone(), &mut w.rng)
        .unwrap();
    w.signer
        .recv_coordinator_message(req.clone(), &mut w.rng)
        .unwrap();
    let first = w.signer.take_generation_jobs().unwrap();
    w.finish(first, None);
    let batch = w.signer.take_generation_jobs().unwrap();
    assert!(w.signer.take_generation_jobs().is_none());
    w.finish(batch, None);
    w.signer.recv_coordinator_message(req, &mut w.rng).unwrap();
    w.rotate();
    assert!(w.signer.take_generation_jobs().is_none());
}

#[test]
fn refusal_precedes_an_already_queued_sync() {
    let mut w = Wallet::new();
    let windows = w.standard();
    let mut req = w.spend(&windows[0], 0, 1).message;
    req.device_sign_req.nonces.stream_id = NonceStreamId([0; 16]);
    let id = req.group_sign_req.session_id();
    let sync = CoordinatorSigning::SyncNonceStreams(Default::default());
    w.signer
        .recv_coordinator_message(CoordinatorToDeviceMessage::Signing(sync), &mut w.rng)
        .unwrap();
    let refusal = w.jobs(CoordinatorSigning::RequestSign(Box::new(req)));
    assert_eq!(w.finish(refusal, Some(id)), windows);
    let queued = w.signer.take_generation_jobs().unwrap();
    assert_eq!(w.finish(queued, None), windows);
}

#[test]
fn signer_continuity_requires_generation_mode_and_matching_slots() {
    let mut w = Wallet::new();
    let token = w.signer.suspend_generation().unwrap();
    assert!(w.signer.suspend_generation().is_none());
    assert_eq!(token.generation(), w.live);
    w.signer.resume_generation(token).unwrap();
    w.standard();
    let token = w.signer.suspend_generation().unwrap();
    w.rotate();
    assert!(w.signer.resume_generation(token).is_err());
    w.rotate();
    let token = w.signer.suspend_generation().unwrap();
    let mut legacy = w.signer.with_nonce_mode(NonceMode::CoordinatorNamed);
    assert!(legacy.resume_generation(token).is_err());
    assert!(legacy.suspend_generation().is_none());
}
