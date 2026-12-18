use crate::{
    nonce_stream::{CoordNonceStreamState, GenerationId, NonceStreamId, NonceStreamSegment},
    Kind, SignSessionId,
};
use alloc::{boxed::Box, vec::Vec};
use frostsnap_macros::Kind as KindDerive;
use schnorr_fun::frost::SignatureShare;

/// A request to open one or more nonce streams
#[derive(Clone, Debug, bincode::Encode, bincode::Decode)]
pub struct OpenNonceStreams {
    pub streams: Vec<CoordNonceStreamState>,
}

impl OpenNonceStreams {
    /// Split into individual OpenNonceStreams messages, each with one stream
    pub fn split(self) -> Vec<OpenNonceStreams> {
        self.streams
            .into_iter()
            .map(|stream| OpenNonceStreams {
                streams: vec![stream],
            })
            .collect()
    }
}

/// Coordinator to device signing messages
#[derive(Clone, Debug, bincode::Encode, bincode::Decode, KindDerive)]
pub enum CoordinatorSigning {
    RequestSign(Box<super::RequestSign>),
    OpenNonceStreams(OpenNonceStreams),
    SyncNonceStreams(SyncNonceStreams),
}

/// Device to coordinator signing messages  
#[derive(Clone, Debug, bincode::Encode, bincode::Decode, KindDerive)]
pub enum DeviceSigning {
    NonceResponse {
        segments: Vec<NonceStreamSegment>,
    },
    SignatureShare {
        session_id: SignSessionId,
        signature_shares: Vec<SignatureShare>,
        replenish_nonces: Option<NonceStreamSegment>,
    },
    GenerationNonces(GenerationNonces),
}

/// The generation is a hint for sizing one window. It cannot select a stream to open.
#[derive(Clone, Copy, Debug, Default, PartialEq, bincode::Encode, bincode::Decode)]
pub struct SyncNonceStreams {
    pub generation: Option<GenerationId>,
    pub wide: Option<WideWindow>,
}

#[derive(Clone, Copy, Debug, PartialEq, bincode::Encode, bincode::Decode)]
pub struct WideWindow {
    pub stream_id: NonceStreamId,
    pub count: u32,
}

/// A complete snapshot in slot order, including a refused session when applicable.
#[derive(Clone, Debug, PartialEq, bincode::Encode, bincode::Decode)]
pub struct GenerationNonces {
    pub generation: GenerationId,
    pub segments: Vec<NonceStreamSegment>,
    pub refused: Option<SignSessionId>,
}

impl From<DeviceSigning> for super::DeviceToCoordinatorMessage {
    fn from(value: DeviceSigning) -> Self {
        Self::Signing(value)
    }
}
