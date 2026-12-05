use frostsnap_coordinator::frostsnap_comms::{
    CoordinatorSendBody, CoordinatorSendMessage, Destination, DeviceSendBody, DeviceSendMessage,
    Downstream, MagicBytes, ReceiveSerial, Sha256Digest, Upstream, BINCODE_CONFIG,
};
use frostsnap_coordinator::frostsnap_core::message::{
    CoordinatorRestoration, CoordinatorToDeviceMessage, HeldShare2,
};
use frostsnap_coordinator::frostsnap_core::schnorr_fun::{
    frost::ShareImage,
    fun::{marker::*, Point, Scalar},
};
use frostsnap_coordinator::frostsnap_core::DeviceId;
use frostsnap_coordinator::serialport::{
    self, ClearBuffer, DataBits, FlowControl, Parity, StopBits,
};
use frostsnap_coordinator::{
    DeviceChange, PortDesc, PortOpenError, Serial, SerialPort, UsbSerialManager,
};
use std::collections::{HashMap, VecDeque};
use std::io;
use std::sync::{Arc, Mutex};

const USB_VID: u16 = 12346;
const USB_PID: u16 = 4097;

#[derive(Default)]
struct PortBuffers {
    to_read: VecDeque<u8>,
    writes: Vec<u8>,
}

struct ScriptedPort {
    name: String,
    buffers: Arc<Mutex<PortBuffers>>,
}

impl io::Read for ScriptedPort {
    fn read(&mut self, buf: &mut [u8]) -> io::Result<usize> {
        self.buffers.lock().unwrap().to_read.read(buf)
    }
}

impl io::Write for ScriptedPort {
    fn write(&mut self, buf: &[u8]) -> io::Result<usize> {
        self.buffers.lock().unwrap().writes.extend_from_slice(buf);
        Ok(buf.len())
    }

    fn flush(&mut self) -> io::Result<()> {
        Ok(())
    }
}

impl serialport::SerialPort for ScriptedPort {
    fn name(&self) -> Option<String> {
        Some(self.name.clone())
    }
    fn baud_rate(&self) -> serialport::Result<u32> {
        Ok(frostsnap_coordinator::frostsnap_comms::BAUDRATE)
    }
    fn bytes_to_read(&self) -> serialport::Result<u32> {
        Ok(self.buffers.lock().unwrap().to_read.len() as u32)
    }
    fn data_bits(&self) -> serialport::Result<DataBits> {
        unimplemented!()
    }
    fn flow_control(&self) -> serialport::Result<FlowControl> {
        unimplemented!()
    }
    fn parity(&self) -> serialport::Result<Parity> {
        unimplemented!()
    }
    fn stop_bits(&self) -> serialport::Result<StopBits> {
        unimplemented!()
    }
    fn timeout(&self) -> std::time::Duration {
        unimplemented!()
    }
    fn set_baud_rate(&mut self, _: u32) -> serialport::Result<()> {
        unimplemented!()
    }
    fn set_data_bits(&mut self, _: DataBits) -> serialport::Result<()> {
        unimplemented!()
    }
    fn set_flow_control(&mut self, _: FlowControl) -> serialport::Result<()> {
        unimplemented!()
    }
    fn set_parity(&mut self, _: Parity) -> serialport::Result<()> {
        unimplemented!()
    }
    fn set_stop_bits(&mut self, _: StopBits) -> serialport::Result<()> {
        unimplemented!()
    }
    fn set_timeout(&mut self, _: std::time::Duration) -> serialport::Result<()> {
        unimplemented!()
    }
    fn write_request_to_send(&mut self, _: bool) -> serialport::Result<()> {
        unimplemented!()
    }
    fn write_data_terminal_ready(&mut self, _: bool) -> serialport::Result<()> {
        unimplemented!()
    }
    fn read_clear_to_send(&mut self) -> serialport::Result<bool> {
        unimplemented!()
    }
    fn read_data_set_ready(&mut self) -> serialport::Result<bool> {
        unimplemented!()
    }
    fn read_ring_indicator(&mut self) -> serialport::Result<bool> {
        unimplemented!()
    }
    fn read_carrier_detect(&mut self) -> serialport::Result<bool> {
        unimplemented!()
    }
    fn bytes_to_write(&self) -> serialport::Result<u32> {
        unimplemented!()
    }
    fn clear(&self, _: ClearBuffer) -> serialport::Result<()> {
        unimplemented!()
    }
    fn try_clone(&self) -> serialport::Result<Box<dyn serialport::SerialPort>> {
        unimplemented!()
    }
    fn set_break(&self) -> serialport::Result<()> {
        unimplemented!()
    }
    fn clear_break(&self) -> serialport::Result<()> {
        unimplemented!()
    }
}

#[derive(Clone, Default)]
struct ScriptedSerial {
    ports: Arc<Mutex<HashMap<String, Arc<Mutex<PortBuffers>>>>>,
}

impl ScriptedSerial {
    fn attach(&self, name: &str, frames: &[ReceiveSerial<Downstream>]) -> Arc<Mutex<PortBuffers>> {
        let buffers = Arc::new(Mutex::new(PortBuffers::default()));
        push_frames(&buffers, frames);
        self.ports
            .lock()
            .unwrap()
            .insert(name.into(), buffers.clone());
        buffers
    }

    fn detach(&self, name: &str) {
        self.ports.lock().unwrap().remove(name);
    }
}

impl Serial for ScriptedSerial {
    fn available_ports(&self) -> Vec<PortDesc> {
        self.ports
            .lock()
            .unwrap()
            .keys()
            .map(|id| PortDesc {
                id: id.clone(),
                vid: USB_VID,
                pid: USB_PID,
            })
            .collect()
    }

    fn open_device_port(&self, id: &str, _: u32) -> Result<SerialPort, PortOpenError> {
        let buffers = self
            .ports
            .lock()
            .unwrap()
            .get(id)
            .cloned()
            .ok_or(PortOpenError::DeviceBusy)?;
        Ok(Box::new(ScriptedPort {
            name: id.into(),
            buffers,
        }))
    }
}

fn push_frames(buffers: &Mutex<PortBuffers>, frames: &[ReceiveSerial<Downstream>]) {
    let mut encoded = vec![];
    for frame in frames {
        bincode::encode_into_std_write(frame, &mut encoded, BINCODE_CONFIG).unwrap();
    }
    buffers.lock().unwrap().to_read.extend(encoded);
}

fn announce(device_id: DeviceId) -> ReceiveSerial<Downstream> {
    ReceiveSerial::Message(
        DeviceSendMessage {
            from: device_id,
            body: DeviceSendBody::Announce {
                firmware_digest: Sha256Digest([0u8; 32]),
            },
        }
        .into(),
    )
}

fn save_message(device_id: DeviceId) -> CoordinatorSendMessage {
    let mut rng = rand::thread_rng();
    CoordinatorSendMessage::to(
        device_id,
        CoordinatorSendBody::Core(CoordinatorToDeviceMessage::Restoration(
            CoordinatorRestoration::SavePhysicalBackup2(Box::new(HeldShare2 {
                access_structure_ref: None,
                share_image: ShareImage {
                    index: Scalar::<Secret, NonZero>::one().public(),
                    image: Point::random(&mut rng).mark_zero(),
                },
                threshold: Some(2),
                key_name: Some("w".into()),
                purpose: None,
                needs_consolidation: true,
            })),
        )),
    )
}

fn received(buffers: &Mutex<PortBuffers>) -> Vec<(Destination, String)> {
    let guard = buffers.lock().unwrap();
    let mut unread = guard.writes.as_slice();
    let mut out = vec![];
    while !unread.is_empty() {
        let (frame, used): (ReceiveSerial<Upstream>, usize) =
            bincode::decode_from_slice(unread, BINCODE_CONFIG).unwrap();
        unread = &unread[used..];
        if let ReceiveSerial::Message(message) = frame {
            let label = match message.message_body.decode().unwrap() {
                CoordinatorSendBody::AnnounceAck => "ack",
                CoordinatorSendBody::Cancel => "cancel",
                CoordinatorSendBody::Core(CoordinatorToDeviceMessage::Restoration(
                    CoordinatorRestoration::SavePhysicalBackup2(_),
                )) => "save",
                _ => "other",
            };
            out.push((message.target_destinations, label.into()));
        }
    }
    out
}

fn labels(buffers: &Mutex<PortBuffers>) -> Vec<String> {
    received(buffers)
        .into_iter()
        .map(|(_, label)| label)
        .collect()
}

/// A save queued right as the device resets and announces on a new port in the same poll must
/// never reach the new boot, which has no entered backup and would panic.
#[test]
fn a_save_queued_before_a_reset_in_the_same_poll_never_reaches_the_new_boot() {
    let device_id = DeviceId::new(Point::random(&mut rand::thread_rng()));
    let serial = ScriptedSerial::default();
    let boot1 = serial.attach(
        "port-1",
        &[
            ReceiveSerial::MagicBytes(MagicBytes::default()),
            announce(device_id),
        ],
    );
    let mut manager = UsbSerialManager::new(Box::new(serial.clone()));
    let changes: Vec<_> = (0..3).flat_map(|_| manager.poll_ports()).collect();
    assert!(changes
        .iter()
        .any(|c| matches!(c, DeviceChange::Connected { id, .. } if *id == device_id)));
    assert_eq!(labels(&boot1), ["ack"]);

    // Queue the save for boot 1, then replace the port with boot 2 before the next poll.
    manager.usb_sender().send(save_message(device_id));
    serial.detach("port-1");
    let boot2 = serial.attach(
        "port-2",
        &[
            ReceiveSerial::MagicBytes(MagicBytes::default()),
            announce(device_id),
        ],
    );

    for _ in 0..5 {
        manager.poll_ports();
    }

    assert_eq!(
        labels(&boot2),
        ["ack"],
        "boot 2 received a message queued for boot 1"
    );
}

/// A message already moved onto a port's send queue must never reach a later boot of the same
/// device after it resets and re-announces on that port.
#[test]
fn a_message_on_the_port_queue_never_reaches_a_later_boot() {
    let device_id = DeviceId::new(Point::random(&mut rand::thread_rng()));
    let serial = ScriptedSerial::default();
    let port = serial.attach(
        "port-1",
        &[
            ReceiveSerial::MagicBytes(MagicBytes::default()),
            announce(device_id),
        ],
    );
    let mut manager = UsbSerialManager::new(Box::new(serial));
    for _ in 0..3 {
        manager.poll_ports();
    }
    assert_eq!(labels(&port), ["ack"]);

    let sender = manager.usb_sender();
    sender.send_cancel(device_id);
    sender.send(save_message(device_id));
    // One poll sends the cancel and leaves the save waiting on the port's send queue.
    manager.poll_ports();
    assert_eq!(labels(&port), ["ack", "cancel"]);

    // The device resets and announces again on the same port before the save goes out.
    push_frames(&port, &[announce(device_id)]);
    for _ in 0..5 {
        manager.poll_ports();
    }

    assert_eq!(
        labels(&port),
        ["ack", "cancel", "ack"],
        "the re-announced device received a save queued for its earlier boot"
    );
}

/// A broadcast queued while two devices share a daisy-chained port must never reach a device that
/// resets in the same poll.
#[test]
fn a_broadcast_queued_before_a_reset_never_reaches_the_new_boot() {
    let mut rng = rand::thread_rng();
    let upstream = DeviceId::new(Point::random(&mut rng));
    let downstream = DeviceId::new(Point::random(&mut rng));
    let serial = ScriptedSerial::default();
    let port = serial.attach(
        "port-1",
        &[
            ReceiveSerial::MagicBytes(MagicBytes::default()),
            announce(upstream),
            announce(downstream),
        ],
    );
    let mut manager = UsbSerialManager::new(Box::new(serial));
    for _ in 0..5 {
        manager.poll_ports();
    }
    assert_eq!(labels(&port), ["ack", "ack"]);

    // Queue Cancel to all devices while downstream resets in the same poll.
    manager.usb_sender().send_cancel_all();
    push_frames(&port, &[announce(downstream)]);
    for _ in 0..5 {
        manager.poll_ports();
    }

    let cancels: Vec<_> = received(&port)
        .into_iter()
        .filter(|(_, label)| label == "cancel")
        .collect();
    assert_eq!(cancels.len(), 1);
    assert!(
        matches!(
            &cancels[0].0,
            Destination::Particular(ids) if ids == &[upstream].into()
        ),
        "broadcast cancel targeted the re-announced device: {:?}",
        cancels[0].0
    );
}

/// A save queued in the gap after `poll_ports` reads boot 2's announce, before the worker locks
/// `ui_stack` and applies the change, must still never reach boot 2.
#[test]
fn a_save_queued_before_the_worker_publishes_a_reset_never_reaches_the_new_boot() {
    let device_id = DeviceId::new(Point::random(&mut rand::thread_rng()));
    let serial = ScriptedSerial::default();
    let boot1 = serial.attach(
        "port-1",
        &[
            ReceiveSerial::MagicBytes(MagicBytes::default()),
            announce(device_id),
        ],
    );
    let mut manager = UsbSerialManager::new(Box::new(serial.clone()));
    for _ in 0..3 {
        manager.poll_ports();
    }
    assert_eq!(labels(&boot1), ["ack"]);

    serial.detach("port-1");
    let boot2 = serial.attach(
        "port-2",
        &[
            ReceiveSerial::MagicBytes(MagicBytes::default()),
            announce(device_id),
        ],
    );
    let changes = manager.poll_ports_without_publishing_boots();
    assert!(changes
        .iter()
        .any(|c| matches!(c, DeviceChange::Connected { id, .. } if *id == device_id)));

    // Queued before the worker delivers the disconnect and publishes boot 2.
    manager.usb_sender().send(save_message(device_id));

    for change in &changes {
        manager.apply_boot_change(change);
    }
    // A message queued after boot 2 is published reaches boot 2 normally.
    manager.usb_sender().send_cancel(device_id);

    for _ in 0..5 {
        manager.poll_ports();
    }

    assert_eq!(labels(&boot2), ["ack", "cancel"]);
}

/// When a downstream device disconnects on a daisy-chained port, messages already on that port's
/// send queue for the downstream device must not wait there and reach its next boot.
#[test]
fn a_downstream_disconnect_drops_queued_messages_before_reconnect() {
    let mut rng = rand::thread_rng();
    let upstream = DeviceId::new(Point::random(&mut rng));
    let downstream = DeviceId::new(Point::random(&mut rng));
    let serial = ScriptedSerial::default();
    let port = serial.attach(
        "port-1",
        &[
            ReceiveSerial::MagicBytes(MagicBytes::default()),
            announce(upstream),
            announce(downstream),
        ],
    );
    let mut manager = UsbSerialManager::new(Box::new(serial));
    for _ in 0..5 {
        manager.poll_ports();
    }
    assert_eq!(labels(&port), ["ack", "ack"]);

    let sender = manager.usb_sender();
    sender.send_cancel(upstream);
    sender.send(save_message(downstream));
    // First poll sends the cancel to upstream, leaving the save on the port's send queue.
    manager.poll_ports();
    assert_eq!(labels(&port), ["ack", "ack", "cancel"]);

    let disconnect_downstream = ReceiveSerial::Message(
        DeviceSendMessage {
            from: upstream,
            body: DeviceSendBody::DisconnectDownstream,
        }
        .into(),
    );
    push_frames(&port, &[disconnect_downstream, announce(downstream)]);
    for _ in 0..5 {
        manager.poll_ports();
    }

    assert_eq!(
        labels(&port),
        ["ack", "ack", "cancel", "ack"],
        "downstream boot 2 received a save queued before DisconnectDownstream"
    );
}
