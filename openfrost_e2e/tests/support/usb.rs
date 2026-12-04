//! A USB cable made of memory. `PipePorts` lists one serial port for each plugged-in signer, with
//! the USB product string an OpenFROST signer's gadget reports, and the app's `UsbSerialManager`
//! opens it like any other port. The signer's `Session` reads and writes the other end.

use frostsnap_coordinator::frostsnap_comms::{signer_protocol::SIGNER_USB_PRODUCT, BAUDRATE};
use frostsnap_coordinator::serialport::{
    self, ClearBuffer, DataBits, FlowControl, Parity, StopBits,
};
use frostsnap_coordinator::{PortDesc, PortOpenError, Serial, SerialPort};
use signer_core::transport::Transport;
use std::collections::{BTreeMap, VecDeque};
use std::io::{self, Read};
use std::sync::{Arc, Mutex};
use std::time::Duration;

/// pid.codes' test vendor and product. A signer may use any ids, because the app finds it by its
/// product string.
const TEST_VID: u16 = 0x1209;
const TEST_PID: u16 = 0x0001;

#[derive(Default)]
struct Pipe {
    to_app: VecDeque<u8>,
    to_signer: VecDeque<u8>,
}

type SharedPipe = Arc<Mutex<Pipe>>;

/// The serial ports this computer has, each with a signer on the far end.
#[derive(Clone, Default)]
pub struct PipePorts {
    ports: Arc<Mutex<BTreeMap<String, (PortDesc, SharedPipe)>>>,
}

impl PipePorts {
    /// Plugs a signer into a new port named `id` and returns the signer's end of the cable.
    pub fn plug(&self, id: &str) -> SignerEnd {
        let pipe = SharedPipe::default();
        let desc = PortDesc {
            id: id.into(),
            vid: TEST_VID,
            pid: TEST_PID,
            product: Some(SIGNER_USB_PRODUCT.into()),
        };
        self.ports
            .lock()
            .unwrap()
            .insert(id.into(), (desc, pipe.clone()));
        SignerEnd(pipe)
    }
}

impl PipePorts {
    /// Whether any bytes are still on their way, in either direction.
    pub fn in_flight(&self) -> bool {
        let ports = self.ports.lock().unwrap();
        ports.values().any(|(_, pipe)| {
            let pipe = pipe.lock().unwrap();
            !pipe.to_app.is_empty() || !pipe.to_signer.is_empty()
        })
    }
}

impl Serial for PipePorts {
    fn available_ports(&self) -> Vec<PortDesc> {
        let ports = self.ports.lock().unwrap();
        ports.values().map(|(desc, _)| desc.clone()).collect()
    }

    fn open_device_port(&self, id: &str, _baud_rate: u32) -> Result<SerialPort, PortOpenError> {
        let pipe = self.ports.lock().unwrap()[id].1.clone();
        Ok(Box::new(AppEnd {
            name: id.into(),
            pipe,
        }))
    }
}

/// The signer's end of the cable.
pub struct SignerEnd(SharedPipe);

impl Transport for SignerEnd {
    fn read(&mut self, buf: &mut [u8], _timeout: Duration) -> io::Result<usize> {
        self.0.lock().unwrap().to_signer.read(buf)
    }

    fn write_all(&mut self, bytes: &[u8]) -> io::Result<()> {
        self.0.lock().unwrap().to_app.extend(bytes);
        Ok(())
    }
}

/// The app's end of the cable.
struct AppEnd {
    name: String,
    pipe: SharedPipe,
}

impl io::Read for AppEnd {
    fn read(&mut self, buf: &mut [u8]) -> io::Result<usize> {
        self.pipe.lock().unwrap().to_app.read(buf)
    }
}

impl io::Write for AppEnd {
    fn write(&mut self, buf: &[u8]) -> io::Result<usize> {
        self.pipe.lock().unwrap().to_signer.extend(buf);
        Ok(buf.len())
    }

    fn flush(&mut self) -> io::Result<()> {
        Ok(())
    }
}

/// Only `name`, `baud_rate` and `bytes_to_read` matter to the app. The rest configure real
/// hardware, which a pipe doesn't have.
impl serialport::SerialPort for AppEnd {
    fn name(&self) -> Option<String> {
        Some(self.name.clone())
    }
    fn baud_rate(&self) -> serialport::Result<u32> {
        Ok(BAUDRATE)
    }
    fn bytes_to_read(&self) -> serialport::Result<u32> {
        Ok(self.pipe.lock().unwrap().to_app.len() as u32)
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
    fn timeout(&self) -> Duration {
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
    fn set_timeout(&mut self, _: Duration) -> serialport::Result<()> {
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
