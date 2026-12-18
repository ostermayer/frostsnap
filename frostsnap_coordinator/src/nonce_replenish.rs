use crate::{Completion, Sink, UiProtocol};

use frostsnap_comms::{CoordinatorSendBody, CoordinatorSendMessage, Destination};
use frostsnap_core::{
    coordinator::{
        generations::*, CoordinatorToUserMessage, FrostCoordinator, NonceReplenishRequest,
    },
    device_nonces::GENERATION_SLOTS,
    message::{
        signing::{CoordinatorSigning, GenerationNonces, OpenNonceStreams},
        CoordinatorToDeviceMessage,
    },
    DeviceId,
};
use std::collections::{BTreeMap, BTreeSet, HashSet, VecDeque};

pub struct NonceReplenishProtocol {
    state: NonceReplenishState,
    pending_messages: BTreeMap<DeviceId, VecDeque<OpenNonceStreams>>,
    planned: BTreeMap<DeviceId, usize>,
    syncs: BTreeMap<DeviceId, SyncHandle>,
    awaiting_response: BTreeSet<DeviceId>,
    completed_streams: u32,
    sink: Box<dyn Sink<NonceReplenishState>>,
}

impl NonceReplenishProtocol {
    pub fn new(
        devices: BTreeSet<DeviceId>,
        nonce_request: NonceReplenishRequest,
        sink: impl Sink<NonceReplenishState> + 'static,
    ) -> Self {
        let mut pending_messages = BTreeMap::new();
        let mut total_streams = 0;

        // Process NonceReplenishRequest into split OpenNonceStream messages
        for (device_id, open_nonce_stream) in nonce_request.into_open_nonce_streams() {
            // split them so we get more fine grained progress
            let split_messages = open_nonce_stream.split();
            total_streams += split_messages.len() as u32;
            pending_messages.insert(device_id, VecDeque::from(split_messages));
        }

        Self {
            state: NonceReplenishState {
                devices: devices.into_iter().collect(),
                completed_streams: 0,
                total_streams,
                abort: false,
            },
            pending_messages,
            planned: BTreeMap::new(),
            syncs: BTreeMap::new(),
            awaiting_response: BTreeSet::new(),
            completed_streams: 0,
            sink: Box::new(sink),
        }
    }

    /// Prepare v1 opens and one complete snapshot per generation signer.
    pub fn for_signers(
        core: &mut FrostCoordinator,
        devices: BTreeSet<DeviceId>,
        desired_streams: usize,
        inputs: usize,
        rng: &mut impl rand_core::RngCore,
        sink: impl Sink<NonceReplenishState> + 'static,
    ) -> Result<Self, GenerationError> {
        if inputs != 0 {
            core.check_signing_input_limit(&devices, inputs)?;
        }
        let legacy = core.maybe_request_nonce_replenishment(&devices, desired_streams, rng);
        let mut protocol = Self::new(devices.clone(), legacy, sink);
        for id in devices {
            if core.signer_protocol(id) == SignerProtocol::OpenFrostGenerations {
                protocol.planned.insert(id, inputs);
                protocol.state.total_streams += GENERATION_SLOTS as u32;
            }
        }
        Ok(protocol)
    }

    /// Use the ticket from this exchange. A refusal belongs to a signing session.
    pub fn recv_generation(
        &mut self,
        core: &mut FrostCoordinator,
        from: DeviceId,
        reply: GenerationNonces,
    ) -> Result<GenerationEffect, GenerationError> {
        if !self.awaiting_response.contains(&from) {
            return Err(GenerationError::InvalidReply);
        }
        let ticket = self.syncs.get(&from).ok_or(GenerationError::InvalidReply)?;
        let effect = core.recv_nonce_sync(from, &ticket.ticket(), reply)?;
        self.finish_sync(from, effect);
        Ok(effect)
    }

    fn finish_sync(&mut self, from: DeviceId, effect: GenerationEffect) {
        self.syncs.remove(&from);
        if matches!(
            effect,
            GenerationEffect::Ignored | GenerationEffect::AppliedNeedsSync
        ) {
            self.awaiting_response.remove(&from);
            self.cancel();
        } else {
            self.complete_streams(from, GENERATION_SLOTS as u32);
        }
    }

    fn complete_streams(&mut self, id: DeviceId, count: u32) {
        if self.awaiting_response.remove(&id) {
            self.completed_streams += count;
            self.state.completed_streams = self.completed_streams;
            self.emit_state();
        }
    }

    /// Dispatch generation requests here, with the coordinator locked until
    /// handoff. Plain UiProtocol::poll only drains the legacy queue.
    pub fn poll_with_coordinator(
        &mut self,
        core: &mut FrostCoordinator,
    ) -> Result<Vec<CoordinatorSendMessage>, GenerationError> {
        if self.state.abort {
            return Ok(self.poll());
        }
        for (&id, &inputs) in &self.planned {
            core.check_nonce_sync(id, inputs)?;
        }
        let mut messages = Vec::new();
        for (id, inputs) in core::mem::take(&mut self.planned) {
            let handle = core.dispatch_nonce_sync(id, inputs)?;
            let request = CoordinatorSigning::SyncNonceStreams(handle.ticket().request());
            let body = CoordinatorSendBody::Core(CoordinatorToDeviceMessage::Signing(request));
            messages.push(CoordinatorSendMessage::to(id, body));
            self.syncs.insert(id, handle);
            self.awaiting_response.insert(id);
        }
        messages.extend(self.poll());
        Ok(messages)
    }

    pub fn emit_state(&self) {
        self.sink.send(self.state.clone());
    }
}

impl Drop for NonceReplenishProtocol {
    fn drop(&mut self) {
        for handle in self.syncs.values() {
            handle.cancel();
        }
    }
}

impl UiProtocol for NonceReplenishProtocol {
    fn cancel(&mut self) {
        for handle in self.syncs.values() {
            handle.cancel();
        }
        self.state.abort = true;
        self.emit_state();
    }

    fn is_complete(&self) -> Option<Completion> {
        if self.state.is_finished() {
            Some(Completion::Success)
        } else if self.state.abort {
            Some(Completion::Abort {
                send_cancel_to_all_devices: true,
            })
        } else {
            None
        }
    }

    fn disconnected(&mut self, id: DeviceId) {
        if self.state.devices.contains(&id) {
            self.cancel();
        }
    }

    fn process_to_user_message(&mut self, message: CoordinatorToUserMessage) -> bool {
        if let CoordinatorToUserMessage::NonceSyncFinished { ticket, effect } = message {
            let id = ticket.device_id();
            if self.syncs.get(&id).map(SyncHandle::ticket) != Some(ticket) {
                return false;
            }
            self.finish_sync(id, effect);
            return true;
        }
        if let CoordinatorToUserMessage::ReplenishedNonces { device_id } = message {
            if self.syncs.contains_key(&device_id) {
                return false;
            }
            self.complete_streams(device_id, 1);
            true
        } else {
            false
        }
    }

    fn poll(&mut self) -> Vec<CoordinatorSendMessage> {
        let mut messages = Vec::new();
        for (device_id, queue) in &mut self.pending_messages {
            if !self.awaiting_response.contains(device_id) {
                if let Some(open_nonce_stream) = queue.pop_front() {
                    let msg = CoordinatorSendMessage {
                        target_destinations: Destination::from([*device_id]),
                        message_body: CoordinatorSendBody::Core(open_nonce_stream.into()),
                    };
                    messages.push(msg);
                    self.awaiting_response.insert(*device_id);
                }
            }
        }

        messages
    }

    fn as_any(&self) -> &dyn std::any::Any {
        self
    }

    fn as_mut_any(&mut self) -> &mut dyn std::any::Any {
        self
    }
}

#[derive(Clone, Debug)]
pub struct NonceReplenishState {
    pub devices: HashSet<DeviceId>,
    pub completed_streams: u32,
    pub total_streams: u32,
    pub abort: bool,
}

impl NonceReplenishState {
    pub fn is_finished(&self) -> bool {
        self.completed_streams >= self.total_streams
    }
}
