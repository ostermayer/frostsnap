//! One place with a computer running the app and the signers plugged into it. The app is
//! `frostsnap_core`'s coordinator. Its Frostsnap devices are reached in memory, as the core tests
//! reach their devices. An OpenFROST signer is `signer_core`'s `Session`, reached over USB through the
//! app's own `UsbSerialManager`.

use super::frostsnap::FrostsnapDevices;
use super::usb::{PipePorts, SignerEnd};
use super::user::ConfirmingUser;
use frostsnap_coordinator::frostsnap_comms::DeviceName;
use frostsnap_coordinator::{AppMessageBody, DeviceChange, UsbSender, UsbSerialManager};
use frostsnap_core::coordinator::remote_keygen::RemoteKeygenPayload;
use frostsnap_core::coordinator::{
    BeginKeygen, BroadcastPayload, CoordinatorSend, CoordinatorToUserKeyGenMessage,
    CoordinatorToUserMessage, CoordinatorToUserSigningMessage, FrostCoordinator,
    ParticipantSignatureShares,
};
use frostsnap_core::message::{CoordinatorToDeviceMessage, DeviceToCoordinatorMessage};
use frostsnap_core::schnorr_fun::fun::{KeyPair, Scalar};
use frostsnap_core::test::TEST_ENCRYPTION_KEY;
use frostsnap_core::{DeviceId, KeygenId, SignSessionId};
use rand_chacha::rand_core::{RngCore, SeedableRng};
use rand_chacha::ChaCha20Rng;
use signer_core::flows::Flows;
use signer_core::session::Session;
use signer_core::signer::Signer;
use signer_core::storage::StateDir;
use std::collections::{BTreeMap, BTreeSet, VecDeque};
use std::path::Path;

/// How many quiet rounds in a row mean nothing more is coming.
const QUIET_ROUNDS: usize = 20;
/// The most rounds a wait may take before the test gives up.
const MAX_ROUNDS: usize = 20_000;
/// Nonce streams per device, as the app asks for.
pub const NONCE_STREAMS: usize = 4;
const DEVICE_PASSWORD: &str = "device password";

enum Work {
    ToFrostsnap(DeviceId, CoordinatorToDeviceMessage),
    ToUser(CoordinatorToUserMessage),
}

pub struct Site {
    pub coordinator: FrostCoordinator,
    pub keypair: KeyPair,
    pub nostr_keys: nostr_sdk::Keys,
    frostsnaps: FrostsnapDevices,
    ports: PipePorts,
    usb: UsbSerialManager,
    usb_sender: UsbSender,
    signers: Vec<Session<SignerEnd, ConfirmingUser>>,
    /// The names this app gives the signers that ask for one.
    names_to_give: BTreeMap<DeviceId, String>,
    pub usb_changes: Vec<DeviceChange>,
    work: VecDeque<Work>,
    /// Keygen messages for the other coordinators, which the test carries over Nostr.
    pub broadcasts: Vec<(KeygenId, DeviceId, RemoteKeygenPayload)>,
    pub shares: Vec<(SignSessionId, ParticipantSignatureShares)>,
    pub finalized: BTreeSet<KeygenId>,
    rng: ChaCha20Rng,
}

impl Site {
    pub fn new(seed: u64) -> Self {
        let nostr_keys = nostr_sdk::Keys::generate();
        // The coordinator's keygen identity is its Nostr key, as in the app.
        let secret = Scalar::from_bytes(nostr_keys.secret_key().secret_bytes())
            .and_then(|scalar| scalar.non_zero())
            .expect("a Nostr secret key is a valid non-zero scalar");
        let mut rng = ChaCha20Rng::seed_from_u64(seed);
        let ports = PipePorts::default();
        let usb = UsbSerialManager::new(Box::new(ports.clone()));
        Site {
            coordinator: FrostCoordinator::new(),
            keypair: KeyPair::new_xonly(secret).into(),
            nostr_keys,
            frostsnaps: FrostsnapDevices::new(rng.next_u64()),
            usb_sender: usb.usb_sender(),
            usb,
            ports,
            signers: vec![],
            names_to_give: BTreeMap::new(),
            usb_changes: vec![],
            work: VecDeque::new(),
            broadcasts: vec![],
            shares: vec![],
            finalized: BTreeSet::new(),
            rng,
        }
    }

    pub fn add_frostsnap(&mut self) -> DeviceId {
        self.frostsnaps.add()
    }

    /// Starts an OpenFROST signer in a new state directory under `parent` and plugs it in. The
    /// app names it `name` when it asks, as the user would type in the app.
    pub fn plug_openfrost_signer(
        &mut self,
        parent: &Path,
        name: &str,
    ) -> (DeviceId, ConfirmingUser) {
        let state = StateDir::create(&parent.join(name), DEVICE_PASSWORD).unwrap();
        let user = ConfirmingUser::default();
        let flows = Flows::new(Signer::open(state).unwrap(), user.clone());
        let cable = self.ports.plug(name);
        let session = Session::new(cable, flows, signer_core::identity::announcement());
        let id = session.device_id();
        self.names_to_give.insert(id, name.into());
        self.signers.push(session);
        (id, user)
    }

    /// Every device this app can reach.
    pub fn local_devices(&self) -> BTreeSet<DeviceId> {
        let usb = self.signers.iter().map(|session| session.device_id());
        self.frostsnaps.ids().chain(usb).collect()
    }

    /// Joins the keygen the lobby resolved, with every device this app can reach.
    pub fn begin_remote_keygen(&mut self, begin: BeginKeygen, coordinator_ids: &[DeviceId]) {
        let local = self.local_devices();
        let sends = self.coordinator.begin_remote_keygen(
            begin,
            coordinator_ids,
            &local,
            self.keypair,
            &mut self.rng,
        );
        self.route(sends.expect("the keygen begins"));
    }

    pub fn route(&mut self, sends: impl IntoIterator<Item = impl Into<CoordinatorSend>>) {
        for send in sends {
            match send.into() {
                CoordinatorSend::ToDevice {
                    message,
                    destinations,
                } => self.send_to_devices(message, destinations),
                CoordinatorSend::ToUser(message) => self.work.push_back(Work::ToUser(message)),
                CoordinatorSend::Broadcast {
                    channel,
                    from,
                    payload: BroadcastPayload::RemoteKeygen(payload),
                } => self.broadcasts.push((channel, from, payload)),
            }
        }
    }

    fn send_to_devices(&mut self, message: CoordinatorToDeviceMessage, to: BTreeSet<DeviceId>) {
        let (in_memory, over_usb): (BTreeSet<_>, BTreeSet<_>) =
            to.into_iter().partition(|id| self.frostsnaps.contains(id));
        for id in in_memory {
            self.work.push_back(Work::ToFrostsnap(id, message.clone()));
        }
        if !over_usb.is_empty() {
            self.usb_sender.send_from_core([CoordinatorSend::ToDevice {
                message,
                destinations: over_usb,
            }]);
        }
    }

    /// Runs everything until nothing has happened for a while.
    pub fn settle(&mut self) {
        let mut quiet = 0;
        for _ in 0..MAX_ROUNDS {
            if self.round() {
                quiet = 0;
            } else {
                quiet += 1;
                if quiet == QUIET_ROUNDS {
                    return;
                }
            }
        }
        panic!("the site never went quiet");
    }

    /// Runs everything until `done` holds.
    pub fn run_until(&mut self, what: &str, mut done: impl FnMut(&Site) -> bool) {
        for _ in 0..MAX_ROUNDS {
            if done(self) {
                return;
            }
            self.round();
        }
        panic!("gave up waiting until {what}");
    }

    /// One round: the work queue to the end, then one poll of USB and one step of each signer.
    /// It says whether anything happened or is still on the wire.
    fn round(&mut self) -> bool {
        let mut busy = !self.work.is_empty();
        while let Some(work) = self.work.pop_front() {
            self.do_work(work);
        }
        let changes = self.usb.poll_ports();
        busy |= !changes.is_empty();
        for change in changes {
            self.on_usb_change(change);
        }
        for session in &mut self.signers {
            session.step().expect("the signer's session keeps running");
        }
        busy || self.ports.in_flight()
    }

    fn do_work(&mut self, work: Work) {
        match work {
            Work::ToFrostsnap(id, message) => {
                for reply in self.frostsnaps.deliver(id, message) {
                    self.take_device_message(id, reply);
                }
            }
            Work::ToUser(message) => self.app_user(message),
        }
    }

    fn take_device_message(&mut self, id: DeviceId, message: DeviceToCoordinatorMessage) {
        let sends = self.coordinator.recv_device_message(id, message);
        self.route(sends.expect("the app takes the device's message"));
    }

    /// The person at the app finishes a keygen once every device has acked it, and keeps the
    /// signature shares that come in.
    fn app_user(&mut self, message: CoordinatorToUserMessage) {
        match message {
            CoordinatorToUserMessage::KeyGen {
                keygen_id,
                inner:
                    CoordinatorToUserKeyGenMessage::KeyGenAck {
                        all_acks_received: true,
                        ..
                    },
            } => {
                let finalize =
                    self.coordinator
                        .finalize_keygen(keygen_id, TEST_ENCRYPTION_KEY, &mut self.rng);
                self.route(finalize.expect("the keygen finalizes"));
                self.finalized.insert(keygen_id);
            }
            CoordinatorToUserMessage::Signing(CoordinatorToUserSigningMessage::GotShare {
                session_id,
                shares,
                ..
            }) => self.shares.push((session_id, shares)),
            _ => {}
        }
    }

    /// The app's side of USB, as its coordinator loop handles each change.
    fn on_usb_change(&mut self, change: DeviceChange) {
        match &change {
            DeviceChange::NeedsName { id } => {
                let name = DeviceName::try_from(self.names_to_give[id].as_str()).unwrap();
                self.usb_sender.update_name_preview(*id, name);
            }
            DeviceChange::NameChange { id, name } => {
                self.usb.accept_device_name(*id, name.clone());
            }
            DeviceChange::AppMessage(message) => {
                if let AppMessageBody::Core(core) = &message.body {
                    self.take_device_message(message.from, (**core).clone());
                }
            }
            _ => {}
        }
        self.usb_changes.push(change);
    }

    /// Asks every local device for nonces and waits until each has `NONCE_STREAMS` nonce streams
    /// ready.
    pub fn replenish_nonces(&mut self) {
        let devices = self.local_devices();
        let request = self.coordinator.maybe_request_nonce_replenishment(
            &devices,
            NONCE_STREAMS,
            &mut self.rng,
        );
        self.route(request);
        self.run_until("every device has nonces", |site| {
            devices.iter().all(|id| {
                let streams = site.coordinator.nonces_available(*id);
                streams.len() >= NONCE_STREAMS && streams.values().all(|n| *n > 0)
            })
        });
    }

    pub fn rng(&mut self) -> &mut ChaCha20Rng {
        &mut self.rng
    }
}
