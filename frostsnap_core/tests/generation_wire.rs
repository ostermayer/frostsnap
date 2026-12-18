use bincode::{config::standard, decode_from_slice, encode_to_vec, Decode, Encode};
use frostsnap_core::{
    message::signing::*,
    nonce_stream::{GenerationId, NonceStreamId, NonceStreamSegment},
    SignSessionId,
};

fn vector<T: Encode + Decode<()>>(msg: T, expected: &[u8]) {
    assert_eq!(encode_to_vec(msg, standard()).unwrap(), expected);
    let (decoded, n): (T, _) = decode_from_slice(expected, standard()).unwrap();
    assert_eq!(n, expected.len());
    assert_eq!(encode_to_vec(decoded, standard()).unwrap(), expected);
}

#[test]
fn sync_with_and_without_a_generation() {
    vector(
        CoordinatorSigning::SyncNonceStreams(SyncNonceStreams {
            generation: None,
            wide: None,
        }),
        &[2, 0, 0],
    );
    let mut bytes = vec![2, 1];
    bytes.extend([1; 16]);
    bytes.push(1);
    bytes.extend([2; 16]);
    bytes.push(90);
    let wide = WideWindow {
        stream_id: NonceStreamId([2; 16]),
        count: 90,
    };
    vector(
        CoordinatorSigning::SyncNonceStreams(SyncNonceStreams {
            generation: Some(GenerationId([1; 16])),
            wide: Some(wide),
        }),
        &bytes,
    );
}

#[test]
fn refusal_names_the_session_after_the_segments() {
    let mut bytes = vec![2];
    bytes.extend([1; 16]);
    bytes.push(1);
    bytes.extend([2; 16]);
    bytes.extend([0, 252, 255, 255, 255, 255, 1]);
    bytes.extend([3; 32]);
    let segment = NonceStreamSegment {
        stream_id: NonceStreamId([2; 16]),
        nonces: Default::default(),
        index: u32::MAX,
    };
    vector(
        DeviceSigning::GenerationNonces(GenerationNonces {
            generation: GenerationId([1; 16]),
            segments: vec![segment],
            refused: Some(SignSessionId([3; 32])),
        }),
        &bytes,
    );
}

#[test]
fn original_discriminants_are_frozen() {
    vector(
        CoordinatorSigning::OpenNonceStreams(OpenNonceStreams { streams: vec![] }),
        &[1, 0],
    );
    vector(DeviceSigning::NonceResponse { segments: vec![] }, &[0, 0]);
}
