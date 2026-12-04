use frostsnap_comms::{CoordinatorSendBody, CoordinatorSendMessage};
use frostsnap_core::{
    coordinator::{restoration, CoordinatorToUserMessage},
    message::{CoordinatorRestoration, CoordinatorToDeviceMessage},
    DeviceId, EnterPhysicalId,
};

use crate::{DeviceMode, Sink, UiProtocol};

pub struct EnterPhysicalBackup {
    sink: Box<dyn Sink<EnterPhysicalBackupState>>,
    enter_physical_id: EnterPhysicalId,
    chosen_device: DeviceId,
    sent_req: bool,
    connected: bool,
    entered: Option<restoration::PhysicalBackupPhase>,
    saved: bool,
    finished: bool,
    unplugged: bool,
    cancel_sent: bool,
    abort: Option<String>,
}

impl EnterPhysicalBackup {
    pub fn new(sink: impl Sink<EnterPhysicalBackupState>, chosen_device: DeviceId) -> Self {
        let enter_physical_id = EnterPhysicalId::new(&mut rand::thread_rng());
        Self {
            sink: Box::new(sink),
            enter_physical_id,
            chosen_device,
            sent_req: false,
            connected: false,
            entered: None,
            saved: false,
            finished: false,
            unplugged: false,
            cancel_sent: false,
            abort: None,
        }
    }

    pub fn enter_physical_id(&self) -> EnterPhysicalId {
        self.enter_physical_id
    }

    /// Ends the entry once the backup it entered is saved or consolidated. The save or
    /// consolidation waits for the device's reply on a protocol of its own above this one, which
    /// takes the reply, so this entry never sees it.
    pub fn finish(&mut self) {
        self.finished = true;
    }

    pub fn emit_state(&self) {
        self.sink.send(EnterPhysicalBackupState {
            device_id: self.chosen_device,
            entered: self.entered,
            saved: self.saved,
            abort: self.abort.clone(),
        })
    }
}

impl UiProtocol for EnterPhysicalBackup {
    fn cancel(&mut self) {
        self.abort = Some("entering backup canceled".into());
    }

    fn is_complete(&self) -> Option<crate::Completion> {
        if self.saved || self.finished {
            Some(crate::Completion::Success)
        } else if self.abort.is_some() {
            Some(crate::Completion::Abort {
                // Only the chosen device takes part, and only once it was asked for the backup.
                // An unplug or reconnect already drops the entry on the device. A Cancel sent to
                // every device would end what they do for other flows.
                send_cancel_to_all_devices: self.sent_req && !self.unplugged,
            })
        } else {
            None
        }
    }

    fn disconnected(&mut self, id: DeviceId) {
        if id == self.chosen_device {
            self.connected = false;
            self.unplugged = true;
            self.abort = Some("device was unplugged".into());
        }
        self.emit_state();
    }

    fn poll(&mut self) -> Vec<frostsnap_comms::CoordinatorSendMessage> {
        if self.saved || self.finished {
            return vec![];
        }
        if self.abort.is_some() {
            // A request queued before an unplug can still reach the device once it's back, even
            // before the app hears it's back, and nothing else would cancel it, since the abort
            // cancels no other device. A Cancel to a device that stays away goes nowhere.
            if self.sent_req && self.unplugged && !self.cancel_sent {
                self.cancel_sent = true;
                return vec![CoordinatorSendMessage::to(
                    self.chosen_device,
                    CoordinatorSendBody::Cancel,
                )];
            }
            return vec![];
        }
        if !self.sent_req && self.connected {
            self.sent_req = true;
            return vec![CoordinatorSendMessage::to(
                self.chosen_device,
                CoordinatorSendBody::Core(CoordinatorToDeviceMessage::Restoration(
                    CoordinatorRestoration::EnterPhysicalBackup {
                        enter_physical_id: self.enter_physical_id,
                    },
                )),
            )];
        }

        vec![]
    }

    fn as_any(&self) -> &dyn std::any::Any {
        self
    }

    fn as_mut_any(&mut self) -> &mut dyn std::any::Any {
        self
    }

    fn connected(&mut self, id: DeviceId, _state: DeviceMode) {
        if id == self.chosen_device {
            self.connected = true;
        }
        self.emit_state();
    }

    fn process_to_user_message(&mut self, message: CoordinatorToUserMessage) -> bool {
        match message {
            CoordinatorToUserMessage::Restoration(
                restoration::ToUserRestoration::PhysicalBackupEntered(physical_backup_phase),
            ) if physical_backup_phase.from == self.chosen_device
                && physical_backup_phase.backup.enter_physical_id == self.enter_physical_id =>
            {
                self.entered = Some(*physical_backup_phase);
                self.emit_state();
                true
            }
            CoordinatorToUserMessage::Restoration(
                restoration::ToUserRestoration::PhysicalBackupSaved { device_id, .. },
            ) if device_id == self.chosen_device => {
                self.saved = true;
                self.emit_state();
                true
            }
            _ => false,
        }
    }
}

#[derive(Debug, Clone)]
pub struct EnterPhysicalBackupState {
    pub device_id: DeviceId,
    pub entered: Option<restoration::PhysicalBackupPhase>,
    pub saved: bool,
    pub abort: Option<String>,
}

#[cfg(test)]
mod test {
    use super::*;
    use crate::Completion;

    const CHOSEN: DeviceId = DeviceId([1; 33]);

    /// An entry that has asked its device for the backup.
    fn entry() -> EnterPhysicalBackup {
        let mut entry = EnterPhysicalBackup::new((), CHOSEN);
        entry.connected(CHOSEN, DeviceMode::Blank);
        assert_eq!(entry.poll().len(), 1);
        entry
    }

    /// Only the chosen device takes part in an entry, so once it's unplugged no other device has
    /// anything of the entry's to cancel. A Cancel to every device would end whatever they were
    /// doing for another flow.
    #[test]
    fn unplugging_the_device_cancels_no_other_device() {
        let mut entry = entry();
        entry.disconnected(CHOSEN);
        assert!(matches!(
            entry.is_complete(),
            Some(Completion::Abort {
                send_cancel_to_all_devices: false
            })
        ));
    }

    /// A device can go and come back within one poll of the worker, as when it reappears on
    /// another port. Its reconnect has already dropped the entry, so there's still nothing to
    /// cancel on other devices.
    #[test]
    fn a_device_back_in_the_same_poll_still_cancels_no_other_device() {
        let mut entry = entry();
        entry.disconnected(CHOSEN);
        entry.connected(CHOSEN, DeviceMode::Blank);
        assert!(matches!(
            entry.is_complete(),
            Some(Completion::Abort {
                send_cancel_to_all_devices: false
            })
        ));
    }

    /// A device that goes and comes back before the entry asked it is never asked.
    #[test]
    fn a_device_back_before_the_request_is_never_asked() {
        let mut entry = EnterPhysicalBackup::new((), CHOSEN);
        entry.connected(CHOSEN, DeviceMode::Blank);
        entry.disconnected(CHOSEN);
        entry.connected(CHOSEN, DeviceMode::Blank);
        assert!(entry.poll().is_empty());
    }

    /// A request queued before the unplug can reach the device once it's back, even before the
    /// app hears it's back, so the device gets a Cancel of its own, once.
    #[test]
    fn an_unplug_after_the_request_sends_the_device_its_own_cancel() {
        for back in [false, true] {
            let mut entry = entry();
            entry.disconnected(CHOSEN);
            if back {
                entry.connected(CHOSEN, DeviceMode::Blank);
            }
            let cancels = entry.poll();
            assert_eq!(cancels.len(), 1);
            assert!(matches!(
                cancels[0].message_body,
                CoordinatorSendBody::Cancel
            ));
            assert!(matches!(
                cancels[0].target_destinations,
                frostsnap_comms::Destination::Particular(ref ids) if ids == &[CHOSEN].into()
            ));
            assert!(entry.poll().is_empty());
        }
    }

    /// An entry cancelled before it asked its device has nothing on any device to cancel.
    #[test]
    fn a_cancel_before_the_request_cancels_no_device() {
        let mut entry = EnterPhysicalBackup::new((), CHOSEN);
        entry.cancel();
        assert!(matches!(
            entry.is_complete(),
            Some(Completion::Abort {
                send_cancel_to_all_devices: false
            })
        ));
    }

    /// A cancel while the device is still there must still reach the device.
    #[test]
    fn a_cancel_with_the_device_there_cancels_the_devices() {
        let mut entry = entry();
        entry.cancel();
        assert!(matches!(
            entry.is_complete(),
            Some(Completion::Abort {
                send_cancel_to_all_devices: true
            })
        ));
    }

    /// The save's waiter takes the device's confirmation, so the coordinator ends the entry
    /// itself. A later unplug doesn't turn the finished entry into an abort.
    #[test]
    fn a_finished_entry_completes_and_stays_complete() {
        let mut entry = entry();
        entry.finish();
        assert!(matches!(entry.is_complete(), Some(Completion::Success)));
        entry.disconnected(CHOSEN);
        entry.connected(CHOSEN, DeviceMode::Blank);
        assert!(matches!(entry.is_complete(), Some(Completion::Success)));
        assert!(entry.poll().is_empty(), "the saved device needs no Cancel");
    }
}
