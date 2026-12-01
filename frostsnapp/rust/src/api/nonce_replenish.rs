use crate::{frb_generated::StreamSink, sink_wrap::SinkWrap};
use flutter_rust_bridge::frb;
pub use frostsnap_coordinator::nonce_replenish::NonceReplenishState;
use frostsnap_core::DeviceId;

#[frb(mirror(NonceReplenishState), unignore)]
pub struct _NonceReplenishState {
    pub devices: Vec<DeviceId>,
    pub ready: Vec<DeviceId>,
    pub working: Vec<DeviceId>,
    pub unplugged: Vec<DeviceId>,
    pub short: Vec<DeviceId>,
    pub held: Vec<DeviceId>,
    pub not_responding: Vec<DeviceId>,
    pub unnamed: Vec<DeviceId>,
    pub abort: bool,
}

#[frb(external)]
impl NonceReplenishState {
    #[frb(sync)]
    pub fn is_finished(&self) -> bool {}
}

impl super::coordinator::Coordinator {
    /// The devices that have to top up before they can sign something that takes `nonces`.
    #[frb(sync)]
    pub fn devices_to_prepare(&self, devices: Vec<DeviceId>, nonces: u32) -> Vec<DeviceId> {
        self.0
            .devices_to_prepare(devices.into_iter().collect(), nonces)
    }

    /// Tops up `devices` until each can sign something that takes `nonces`.
    pub fn prepare_devices(
        &self,
        devices: Vec<DeviceId>,
        nonces: u32,
        event_stream: StreamSink<NonceReplenishState>,
    ) {
        self.0.prepare_devices(
            devices.into_iter().collect(),
            nonces,
            SinkWrap(event_stream),
        )
    }
}
