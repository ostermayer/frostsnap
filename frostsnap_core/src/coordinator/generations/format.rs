use super::GenerationState;
use bincode::{
    de::Decoder,
    enc::Encoder,
    error::{DecodeError, EncodeError},
    Decode, Encode,
};

// Older snapshots start with a device count. Standard bincode reserves
// 0xff in a variable-length integer, so no such count starts with it.
const VERSION_MARKER: u8 = u8::MAX;
const STATE_VERSION: u8 = 1;

impl Encode for GenerationState {
    fn encode<E: Encoder>(&self, encoder: &mut E) -> Result<(), EncodeError> {
        VERSION_MARKER.encode(encoder)?;
        STATE_VERSION.encode(encoder)?;
        self.devices.encode(encoder)
    }
}

impl<Context> Decode<Context> for GenerationState {
    fn decode<D: Decoder<Context = Context>>(decoder: &mut D) -> Result<Self, DecodeError> {
        if u8::decode(decoder)? != VERSION_MARKER {
            return Err(DecodeError::Other("unversioned generation state"));
        }
        let version = u8::decode(decoder)?;
        if version != STATE_VERSION {
            return Err(DecodeError::OtherString(format!(
                "unsupported generation state version {version}"
            )));
        }
        Ok(Self {
            devices: Decode::decode(decoder)?,
        })
    }
}

bincode::impl_borrow_decode!(GenerationState);
