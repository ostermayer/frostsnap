//! Frostsnap devices as `frostsnap_core`'s own tests run them: a `FrostSigner` in memory, held by
//! a person who confirms whatever it shows.

use frostsnap_core::device::{DeviceToUserMessage, FrostSigner};
use frostsnap_core::message::signing::DeviceSigning;
use frostsnap_core::message::{CoordinatorToDeviceMessage, DeviceSend, DeviceToCoordinatorMessage};
use frostsnap_core::test::TestDeviceKeyGen;
use frostsnap_core::DeviceId;
use rand_chacha::{rand_core::SeedableRng, ChaCha20Rng};
use std::collections::{BTreeMap, VecDeque};

/// Nonce slots per device, as the core tests give their devices.
const NONCE_SLOTS: usize = 8;

pub struct FrostsnapDevices {
    devices: BTreeMap<DeviceId, FrostSigner>,
    rng: ChaCha20Rng,
}

impl FrostsnapDevices {
    pub fn new(seed: u64) -> Self {
        FrostsnapDevices {
            devices: BTreeMap::new(),
            rng: ChaCha20Rng::seed_from_u64(seed),
        }
    }

    pub fn add(&mut self) -> DeviceId {
        let device = FrostSigner::new_random(&mut self.rng, NONCE_SLOTS);
        let id = device.device_id();
        self.devices.insert(id, device);
        id
    }

    pub fn ids(&self) -> impl Iterator<Item = DeviceId> + '_ {
        self.devices.keys().copied()
    }

    pub fn contains(&self, id: &DeviceId) -> bool {
        self.devices.contains_key(id)
    }

    /// Gives `message` to device `id`, lets its user answer, and returns what the device then
    /// sends the app.
    pub fn deliver(
        &mut self,
        id: DeviceId,
        message: CoordinatorToDeviceMessage,
    ) -> Vec<DeviceToCoordinatorMessage> {
        let device = self.devices.get_mut(&id).unwrap();
        let sends = device.recv_coordinator_message(message, &mut self.rng);
        let mut pending = VecDeque::from(sends.expect("the Frostsnap device takes the message"));
        let mut to_app = Vec::new();
        while let Some(send) = pending.pop_front() {
            match send {
                DeviceSend::ToCoordinator(message) => to_app.push(*message),
                DeviceSend::ToUser(message) => pending.extend(self.user(id, *message)),
            }
        }
        to_app
    }

    fn user(&mut self, id: DeviceId, message: DeviceToUserMessage) -> Vec<DeviceSend> {
        let device = self.devices.get_mut(&id).unwrap();
        match message {
            DeviceToUserMessage::CheckKeyGen { phase } => device
                .keygen_ack(*phase, &mut TestDeviceKeyGen, &mut self.rng)
                .unwrap()
                .into_iter()
                .collect(),
            DeviceToUserMessage::SignatureRequest { phase } => {
                device.sign_ack(*phase, &mut TestDeviceKeyGen).unwrap()
            }
            DeviceToUserMessage::NonceJobs(mut batch) => {
                batch.run_until_finished(&mut TestDeviceKeyGen);
                let response = DeviceSigning::NonceResponse {
                    segments: batch.into_segments(),
                };
                vec![DeviceSend::ToCoordinator(Box::new(
                    DeviceToCoordinatorMessage::Signing(response),
                ))]
            }
            _ => vec![],
        }
    }
}
