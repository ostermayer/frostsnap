use frostsnap_core::{
    device_nonces::{
        AbSlots, GenerationSlot, NonceStreamSlot, NoncesUnavailable, SecretNonceSlot, SigningState,
        SlotVersion,
    },
    nonce_stream::NonceStreamId,
    SignSessionId, Versioned,
};
use rand::{rngs::StdRng, CryptoRng, RngCore, SeedableRng};
use std::{cell::RefCell, collections::BTreeSet, rc::Rc};

#[derive(Clone, Debug, Default)]
struct Storage {
    slots: Vec<SlotVersion>,
    fail_at: Option<usize>,
}
#[derive(Debug)]
struct Recorder(usize, Rc<RefCell<Storage>>);

impl NonceStreamSlot for Recorder {
    fn read_slot_versioned(&mut self) -> Option<SlotVersion> {
        self.1.borrow().slots.get(self.0).cloned()
    }
    fn write_slot_versioned(&mut self, value: &SlotVersion) -> Result<(), NoncesUnavailable> {
        let mut storage = self.1.borrow_mut();
        if storage.fail_at == Some(self.0) {
            return Err(NoncesUnavailable::Storage);
        }
        if self.0 == storage.slots.len() {
            storage.slots.push(value.clone());
        } else {
            storage.slots[self.0] = value.clone();
        }
        Ok(())
    }
}

fn setup() -> (AbSlots<Recorder>, Rc<RefCell<Storage>>) {
    let cells = Rc::new(RefCell::new(Storage::default()));
    let slots = AbSlots::new((0..4).map(|i| Recorder(i, cells.clone())).collect());
    (slots, cells)
}

fn legacy() -> SecretNonceSlot {
    SecretNonceSlot {
        index: 3,
        nonce_stream_id: NonceStreamId([22; 16]),
        ratchet_prg_seed_material: [44; 32],
        last_used: 2,
        signing_state: Some(SigningState {
            session_id: SignSessionId([1; 32]),
            signature_shares: vec![schnorr_fun::fun::s!(1).public().mark_zero()],
        }),
    }
}

#[test]
fn legacy_saved_shares_keep_their_bytes() {
    let cfg = bincode::config::standard();
    let raw = bincode::encode_to_vec(Versioned::V0(legacy()), cfg).unwrap();
    let (slot, n): (SlotVersion, _) = bincode::decode_from_slice(&raw, cfg).unwrap();
    assert_eq!(n, raw.len());
    assert_eq!(slot, SlotVersion::V0(legacy()));
    assert_eq!(raw, bincode::encode_to_vec(slot, cfg).unwrap());
}

#[test]
fn generations_replace_every_id_and_seed() {
    let (mut slots, cells) = setup();
    cells.borrow_mut().slots = vec![SlotVersion::V0(legacy()); 4];
    let mut ids = BTreeSet::from([NonceStreamId([22; 16])]);
    let mut seeds = BTreeSet::from([[44; 32]]);
    let mut rng = Draws::new();
    assert_eq!(slots.live_generation(), None);
    for _ in 0..3 {
        rng.sizes.clear();
        let id = slots.open_generation(&mut rng).unwrap();
        assert_eq!(rng.sizes, [16, 16, 32, 16, 32, 16, 32, 16, 32]);
        assert_eq!(slots.live_generation(), Some(id));
        for slot in &cells.borrow().slots {
            let SlotVersion::V1(slot) = slot else {
                panic!()
            };
            assert_fresh(slot, &mut ids, &mut seeds);
            assert_eq!(slot.generation, id);
        }
    }
}

fn assert_fresh(
    slot: &GenerationSlot,
    ids: &mut BTreeSet<NonceStreamId>,
    seeds: &mut BTreeSet<[u8; 32]>,
) {
    assert!(ids.insert(slot.nonce_stream_id));
    assert!(seeds.insert(slot.ratchet_prg_seed_material));
    assert!(slot.signing_state.is_none());
    assert_eq!(slot.index, 0);
}

struct Draws {
    rng: StdRng,
    sizes: Vec<usize>,
    fail: bool,
}
impl Draws {
    fn new() -> Self {
        Self {
            rng: StdRng::seed_from_u64(1),
            sizes: vec![],
            fail: false,
        }
    }
}
impl CryptoRng for Draws {}
impl RngCore for Draws {
    fn try_fill_bytes(&mut self, dst: &mut [u8]) -> Result<(), rand::Error> {
        self.sizes.push(dst.len());
        if self.fail {
            return Err(rand::Error::new("no entropy"));
        }
        self.rng.try_fill_bytes(dst)
    }
    fn next_u32(&mut self) -> u32 {
        panic!("independent fallible draws only")
    }
    fn next_u64(&mut self) -> u64 {
        panic!("independent fallible draws only")
    }
    fn fill_bytes(&mut self, _: &mut [u8]) {
        panic!("infallible draw")
    }
}

#[test]
fn opening_fails_closed_on_entropy_or_partial_writes() {
    let (mut slots, cells) = setup();
    let mut rng = Draws::new();
    slots.open_generation(&mut rng).unwrap();
    rng.fail = true;
    assert!(slots.open_generation(&mut rng).is_err());
    assert!(slots.live_generation().is_none());
    rng.fail = false;
    cells.borrow_mut().fail_at = Some(2);
    assert!(slots.open_generation(&mut rng).is_err());
    assert!(slots.live_generation().is_none());
}

#[test]
fn legacy_open_propagates_a_storage_failure() {
    let (mut slots, cells) = setup();
    cells.borrow_mut().fail_at = Some(0);
    assert!(slots
        .get_or_create(NonceStreamId([1; 16]), &mut Draws::new())
        .is_err());
}

#[path = "generations/continuity.rs"]
mod continuity;

#[test]
fn legacy_debug_redaction() {
    let slot = legacy();
    let saved = slot.signing_state.as_ref().unwrap();
    assert_eq!(format!("{saved:?}"), "SigningState(..)");
    assert_eq!(format!("{slot:?}"), "SecretNonceSlot(..)");
}

#[test]
fn signer_debug_redaction() {
    let signer = frostsnap_core::device::FrostSigner::new_random(&mut Draws::new().rng, 4);
    let debug = format!("{signer:?}");
    assert!(!debug.contains("keypair"));
    assert!(!debug.contains("nonce_slots"));
}

#[test]
fn cipher_zeroizes_on_drop() {
    fn require_wipe<T: zeroize::ZeroizeOnDrop>() {}
    require_wipe::<chacha20::ChaCha20>();
}

#[test]
fn detached_legacy_signing_state_owns_its_share_wipe() {
    use zeroize::Zeroize;
    fn require_wipe<T: zeroize::ZeroizeOnDrop>() {}
    require_wipe::<SigningState>();
    let mut saved = legacy().signing_state.take().unwrap();
    saved.zeroize();
    assert_eq!(
        saved.signature_shares,
        [schnorr_fun::frost::SignatureShare::zero()]
    );
}
