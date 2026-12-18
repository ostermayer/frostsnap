//! Wallet state for Signer Protocol, OpenFROST generations.
//!
//! A sync response has no request id. Keep the wallet-issued ticket with the
//! exchange, and supply it when importing the reply. Never take a ticket or
//! the live/file distinction from the signer.

use super::*;
use crate::device_nonces::{GENERATION_SLOTS, MAX_GENERATION_ITEMS};
use crate::message::signing::{GenerationNonces, SyncNonceStreams, WideWindow};
use crate::nonce_stream::{GenerationId, NonceStreamSegment};

mod exchange;
pub use exchange::SyncHandle;
mod format;
mod orders;
mod signing;
mod sync;
pub(crate) use signing::usable_count;
pub(super) use signing::{check_aggregates, signing_rng};
pub use sync::NonceSync;

const HISTORY: usize = 16;
pub const TWO_COPIES_WARNING: &str =
    "Two copies of this signer may be in use. Keep one and erase the other.";

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum SignerProtocol {
    V1,
    OpenFrostGenerations,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum HelloSource {
    Live,
    File,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum GenerationEffect {
    Ignored,
    Applied,
    /// The snapshot counted but the requested wide window was unavailable.
    AppliedNeedsSync,
    TwoCopies,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum GenerationError {
    WrongProtocol,
    Pending,
    InvalidWindow,
    InvalidReply,
    NeedsSync,
    TooManyInputs,
    Exhausted,
    InvalidRequest,
    Entropy,
}

impl fmt::Display for GenerationError {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            Self::WrongProtocol => f.write_str("Signer protocol mismatch"),
            Self::Pending => f.write_str("Finish or abandon pending requests before syncing"),
            Self::InvalidWindow => f.write_str("Invalid nonce window"),
            Self::InvalidReply => f.write_str("Unexpected generation reply"),
            Self::NeedsSync => f.write_str("Sync the signer's nonce streams first"),
            Self::TooManyInputs => write!(
                f,
                "This signer can sign at most {MAX_GENERATION_ITEMS} inputs per request"
            ),
            Self::InvalidRequest => f.write_str("Invalid generation signing request"),
            Self::Entropy => f.write_str("Unable to randomize the signing session"),
            Self::Exhausted => f.write_str("The request counter is exhausted"),
        }
    }
}

impl std::error::Error for GenerationError {}

/// Trusted local state. Store atomically with the v1 mutation log. A separate
/// record keeps the encoding and exhaustive matches of the v1 log intact.
/// The decoder rejects unversioned snapshots and unknown format versions.
#[derive(Clone, Debug, Default, PartialEq)]
pub struct GenerationState {
    pub(crate) devices: BTreeMap<DeviceId, DeviceView>,
}

#[derive(Clone, Debug, Default, PartialEq, bincode::Encode, bincode::Decode)]
pub(crate) struct DeviceView {
    recent: VecDeque<GenerationId>,
    pub(crate) streams: BTreeMap<NonceStreamId, NonceStreamSegment>,
    issued: u64,
    syncs: BTreeMap<u64, SyncHandle>,
    applied: u64,
    reservations: BTreeMap<SignSessionId, Reservation>,
    sign_orders: BTreeMap<SignSessionId, VecDeque<u64>>,
}

#[derive(Clone, Debug, PartialEq, bincode::Encode, bincode::Decode)]
struct Reservation {
    generation: GenerationId,
    sent_digest: Option<[u8; 32]>,
}

impl DeviceView {
    fn issue(&mut self) -> Result<u64, GenerationError> {
        self.issued = self
            .issued
            .checked_add(1)
            .ok_or(GenerationError::Exhausted)?;
        Ok(self.issued)
    }

    fn current(&self) -> Option<GenerationId> {
        self.recent.back().copied()
    }

    fn replace(&mut self, generation: GenerationId) -> GenerationEffect {
        if self.current() == Some(generation) {
            return GenerationEffect::Applied;
        }
        let returning = self.recent.contains(&generation);
        self.recent.retain(|g| *g != generation);
        self.recent.push_back(generation);
        if self.recent.len() > HISTORY {
            self.recent.pop_front();
        }
        self.streams.clear();
        if returning {
            GenerationEffect::TwoCopies
        } else {
            GenerationEffect::Applied
        }
    }
}

impl FrostCoordinator {
    /// Drain after processing replies. Each accepted return to a replaced
    /// generation produces one warning, including refusals and live hellos.
    pub fn take_generation_warnings(
        &mut self,
    ) -> impl Iterator<Item = (DeviceId, &'static str)> + '_ {
        self.generation_warnings
            .drain(..)
            .map(|id| (id, TWO_COPIES_WARNING))
    }

    pub fn generation_state(&self) -> Option<&GenerationState> {
        let state = &self.nonce_cache.generations;
        (!state.devices.is_empty()).then_some(state)
    }

    /// Call once after replaying the v1 log, before processing any messages.
    pub fn restore_generation_state(&mut self, mut state: GenerationState) {
        self.sync_exchanges.clear();
        for (id, view) in &mut state.devices {
            view.restore_syncs();
            self.nonce_cache.drop_legacy_streams(*id);
        }
        self.nonce_cache.generations = state;
        self.prune_reservations();
    }

    pub fn signer_protocol(&self, id: DeviceId) -> SignerProtocol {
        if self.nonce_cache.generations.devices.contains_key(&id) {
            SignerProtocol::OpenFrostGenerations
        } else {
            SignerProtocol::V1
        }
    }

    /// Call before registration or acknowledgement. Reject a v1 announcement
    /// for an id with v2 history, including a return to Frostsnap firmware.
    /// A downgrade would reactivate coordinator-named streams.
    pub fn record_signer_protocol(
        &mut self,
        id: DeviceId,
        protocol: SignerProtocol,
    ) -> Result<(), GenerationError> {
        if self.signer_protocol(id) == protocol {
            return Ok(());
        }
        if protocol == SignerProtocol::V1 {
            return Err(GenerationError::WrongProtocol);
        }
        self.abandon_device_sessions(id);
        self.nonce_cache.drop_legacy_streams(id);
        self.nonce_cache.generations.devices.entry(id).or_default();
        Ok(())
    }

    pub fn generation(&self, id: DeviceId) -> Option<GenerationId> {
        self.view(id).ok()?.current()
    }

    /// Available for live and completed sessions until abandoned or forgotten.
    pub fn session_generation(&self, session: SignSessionId, id: DeviceId) -> Option<GenerationId> {
        Some(self.view(id).ok()?.reservations.get(&session)?.generation)
    }

    fn view(&self, id: DeviceId) -> Result<&DeviceView, GenerationError> {
        self.nonce_cache
            .generations
            .devices
            .get(&id)
            .ok_or(GenerationError::WrongProtocol)
    }

    fn view_mut(&mut self, id: DeviceId) -> Result<&mut DeviceView, GenerationError> {
        self.nonce_cache
            .generations
            .devices
            .get_mut(&id)
            .ok_or(GenerationError::WrongProtocol)
    }

    fn abandon_generation_session(&mut self, session: SignSessionId) {
        if self.active_signing_sessions.contains_key(&session) {
            self.cancel_sign_session(session);
            self.abandonments.push(session);
        }
    }

    /// Forward these events after explicit hello, sync or refusal handling.
    /// The generic receive path already returns them with its other events.
    pub fn take_abandonments(&mut self) -> impl Iterator<Item = CoordinatorToUserMessage> + '_ {
        self.abandonments
            .drain(..)
            .map(|session_id| CoordinatorToUserMessage::SigningAbandoned { session_id })
    }

    fn abandon_device_sessions(&mut self, id: DeviceId) {
        let sessions: Vec<_> = self
            .active_signing_sessions
            .iter()
            .filter(|(_, s)| s.init.nonces.contains_key(&id))
            .map(|(&session, _)| session)
            .collect();
        for session in sessions {
            self.abandon_generation_session(session);
        }
    }

    fn pending_streams(&self, id: DeviceId) -> BTreeSet<NonceStreamId> {
        self.active_signing_sessions
            .values()
            .filter(|s| s.sent_req_to_device.contains(&id) && !s.received_from().any(|d| d == id))
            .filter_map(|s| Some(s.init.nonces.get(&id)?.stream_id))
            .collect()
    }

    pub(super) fn reserve_generations(
        &mut self,
        session: SignSessionId,
        devices: &BTreeSet<DeviceId>,
    ) {
        for &id in devices {
            if let Ok(view) = self.view_mut(id) {
                if let Some(generation) = view.current() {
                    view.reservations.insert(
                        session,
                        Reservation {
                            generation,
                            sent_digest: None,
                        },
                    );
                }
            }
        }
    }

    pub(super) fn close_reservations(&mut self, session: SignSessionId, finished: bool) {
        for view in self.nonce_cache.generations.devices.values_mut() {
            if finished {
                view.sign_orders.remove(&session);
                if let Some(record) = view.reservations.get_mut(&session) {
                    record.sent_digest = None;
                }
            } else {
                view.reservations.remove(&session);
                view.prune_orders();
            }
        }
    }

    pub(super) fn prune_reservations(&mut self) {
        for view in self.nonce_cache.generations.devices.values_mut() {
            view.reservations.retain(|id, _| {
                self.active_signing_sessions.contains_key(id)
                    || self.finished_signing_sessions.contains_key(id)
            });
            view.prune_orders();
        }
    }
}
