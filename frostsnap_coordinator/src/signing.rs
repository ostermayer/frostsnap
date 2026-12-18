use frostsnap_comms::CoordinatorSendMessage;
use frostsnap_core::{
    coordinator::{ActiveSignSession, CoordinatorToUserMessage, CoordinatorToUserSigningMessage},
    message::EncodedSignature,
    DeviceId, KeyId, SignSessionId,
};
use std::collections::BTreeSet;
use tracing::{event, Level};

use crate::{Completion, DeviceMode, UiProtocol};

/// Keeps track of when
pub struct SigningDispatcher {
    pub key_id: KeyId,
    pub session_id: SignSessionId,
    pub finished_signatures: Option<Vec<EncodedSignature>>,
    pub targets: BTreeSet<DeviceId>,
    pub got_signatures: BTreeSet<DeviceId>,
    pub sink: Box<dyn crate::Sink<SigningState>>,
    pub aborted: Option<String>,
    pub connected_but_need_request: BTreeSet<DeviceId>,
    pub outbox_to_devices: Vec<CoordinatorSendMessage>,
}

impl SigningDispatcher {
    pub fn new(
        targets: BTreeSet<DeviceId>,
        key_id: KeyId,
        session_id: SignSessionId,
        sink: impl crate::Sink<SigningState>,
    ) -> Self {
        Self {
            targets,
            key_id,
            session_id,
            got_signatures: Default::default(),
            finished_signatures: Default::default(),
            sink: Box::new(sink),
            aborted: None,
            connected_but_need_request: Default::default(),
            outbox_to_devices: Default::default(),
        }
    }

    pub fn restore_signing_session(
        active_sign_session: &ActiveSignSession,
        sink: impl crate::Sink<SigningState>,
    ) -> Self {
        Self {
            key_id: active_sign_session.key_id,
            session_id: active_sign_session.session_id(),
            got_signatures: active_sign_session.received_from().collect(),
            targets: active_sign_session.init.nonces.keys().cloned().collect(),
            finished_signatures: None,
            sink: Box::new(sink),
            aborted: None,
            connected_but_need_request: Default::default(),
            outbox_to_devices: Default::default(),
        }
    }

    fn abort(&mut self, reason: &str) {
        self.aborted = Some(reason.into());
        self.connected_but_need_request.clear();
        self.outbox_to_devices.clear();
        self.emit_state();
    }

    pub fn set_signature_received(&mut self, from: DeviceId) {
        self.got_signatures.insert(from);
    }

    pub fn emit_state(&mut self) {
        let state = SigningState {
            session_id: self.session_id,
            got_shares: self.got_signatures.iter().cloned().collect(),
            needed_from: self.targets.iter().cloned().collect(),
            finished_signatures: self.finished_signatures.clone(),
            aborted: self.aborted.clone(),
            connected_but_need_request: self.connected_but_need_request.iter().cloned().collect(),
        };
        self.sink.send(state);
    }

    /// Invoke the transport only while this dispatcher is ready for the device.
    /// Create and persist the request inside the callback, at handoff.
    pub fn dispatch_sign_request(
        &mut self,
        session: SignSessionId,
        device: DeviceId,
        handoff: impl FnOnce(SignSessionId, DeviceId) -> anyhow::Result<()>,
    ) -> anyhow::Result<()> {
        anyhow::ensure!(
            self.session_id == session
                && self.aborted.is_none()
                && self.finished_signatures.is_none()
                && !self.got_signatures.contains(&device)
                && self.connected_but_need_request.contains(&device),
            "Signer is not ready for this session"
        );
        handoff(session, device)?;
        self.connected_but_need_request.remove(&device);
        self.emit_state();
        Ok(())
    }
}

impl UiProtocol for SigningDispatcher {
    fn process_to_user_message(&mut self, message: CoordinatorToUserMessage) -> bool {
        if self.aborted.is_some() {
            return false;
        }
        use CoordinatorToUserSigningMessage::{GotShare, Signed};
        match message {
            CoordinatorToUserMessage::SigningAbandoned { session_id }
                if session_id == self.session_id =>
            {
                self.abort("Signer declined. Start a new signing round.");
            }
            CoordinatorToUserMessage::Signing(GotShare { from, session_id })
                if session_id == self.session_id =>
            {
                if self.got_signatures.insert(from) {
                    self.emit_state();
                }
            }
            CoordinatorToUserMessage::Signing(Signed {
                signatures,
                session_id,
            }) if session_id == self.session_id => {
                self.finished_signatures = Some(signatures);
                event!(Level::INFO, "received signatures from all devices");
                self.emit_state();
            }
            _ => return false,
        }
        true
    }

    fn disconnected(&mut self, device_id: DeviceId) {
        self.connected_but_need_request.remove(&device_id);
        self.emit_state();
    }

    fn connected(&mut self, device_id: DeviceId, state: DeviceMode) {
        if self.aborted.is_none()
            && !self.got_signatures.contains(&device_id)
            && self.targets.contains(&device_id)
            && state == DeviceMode::Ready
        {
            self.connected_but_need_request.insert(device_id);
            self.emit_state();
        }
    }

    fn is_complete(&self) -> Option<Completion> {
        if self.finished_signatures.is_some() {
            Some(Completion::Success)
        } else if self.aborted.is_some() {
            Some(Completion::Abort {
                send_cancel_to_all_devices: true,
            })
        } else {
            None
        }
    }

    fn poll(&mut self) -> Vec<CoordinatorSendMessage> {
        core::mem::take(&mut self.outbox_to_devices)
    }

    fn cancel(&mut self) {
        self.abort("Signing canceled");
    }

    fn as_any(&self) -> &dyn std::any::Any {
        self
    }

    fn as_mut_any(&mut self) -> &mut dyn std::any::Any {
        self
    }
}

#[derive(Clone, Debug)]
pub struct SigningState {
    pub session_id: SignSessionId,
    pub got_shares: Vec<DeviceId>,
    pub needed_from: Vec<DeviceId>,
    pub finished_signatures: Option<Vec<EncodedSignature>>,
    pub aborted: Option<String>,
    pub connected_but_need_request: Vec<DeviceId>,
}
