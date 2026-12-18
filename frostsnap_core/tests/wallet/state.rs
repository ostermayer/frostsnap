use super::*;

const MARKER: u8 = 0xff;
const VERSION: u8 = 1;

#[test]
fn state_format_round_trips_the_version_and_outstanding_tickets() {
    let mut w = Wallet::new(1);
    w.sync(1);
    w.core.sync_nonce_streams(w.id(), 31).unwrap();
    let state = w.core.generation_state().unwrap();
    let config = bincode::config::standard();
    let bytes = bincode::encode_to_vec(state, config).unwrap();
    assert_eq!(bytes[..2], [MARKER, VERSION]);
    let (loaded, used) = bincode::decode_from_slice::<GenerationState, _>(&bytes, config).unwrap();
    assert_eq!(used, bytes.len());
    assert_eq!(&loaded, state);
}

#[test]
fn state_format_rejects_unversioned_device_maps() {
    let config = bincode::config::standard();
    for bytes in [&[0][..], &[1, 2, 3]] {
        let err = bincode::decode_from_slice::<GenerationState, _>(bytes, config).unwrap_err();
        assert!(err.to_string().contains("unversioned generation state"));
    }
}

#[test]
fn state_format_rejects_other_versions_before_reading_the_map() {
    let config = bincode::config::standard();
    for version in [0, VERSION + 1, u8::MAX] {
        let bytes = [MARKER, version];
        let expected = format!("unsupported generation state version {version}");
        let err = bincode::decode_from_slice::<GenerationState, _>(&bytes, config).unwrap_err();
        assert!(err.to_string().contains(&expected));
        let err =
            bincode::borrow_decode_from_slice::<GenerationState, _>(&bytes, config).unwrap_err();
        assert!(err.to_string().contains(&expected));
    }
}
