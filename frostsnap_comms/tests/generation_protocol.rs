use frostsnap_comms::{signer_protocol::*, DeviceSendBody, WireDeviceSendBody, BINCODE_CONFIG};

#[test]
fn openfrost_is_not_upstream_version_two() {
    let protocol = SignerProtocolVersion(0x4f02);
    assert!(SUPPORTED_SIGNER_PROTOCOLS.contains(&protocol));
    assert!(protocol.features().unwrap().nonce_generations);
    assert!(!SIGNER_PROTOCOL_V1.features().unwrap().nonce_generations);
    for unsupported in [2, 0x4f00, 0x4f01, 0x4fff] {
        assert!(SignerProtocolVersion(unsupported).features().is_none());
    }
}

#[test]
fn announcement_encodes_the_extension_number_and_checks_its_fields() {
    let mut announcement = SignerAnnouncement {
        protocol: SignerProtocolVersion(0x4f02),
        maker: "Acme".into(),
        model: "S1".into(),
        software_version: "0.1.0".into(),
    };
    announcement.validate().unwrap();
    let wire = WireDeviceSendBody::from(DeviceSendBody::AnnounceSigner(announcement.clone()));
    let expected = b"\x07\x12\x0a\xfb\x02\x4f\x04Acme\x02S1\x050.1.0";
    assert_eq!(
        bincode::encode_to_vec(&wire, BINCODE_CONFIG).unwrap(),
        expected
    );
    let (decoded, n): (WireDeviceSendBody, _) =
        bincode::decode_from_slice(expected, BINCODE_CONFIG).unwrap();
    assert_eq!(n, expected.len());
    assert_eq!(decoded, wire);
    announcement.model = " Bad".into();
    assert!(announcement.validate().is_err());
}

#[test]
fn reject_unsupported_announcements() {
    let announcement = SignerAnnouncement {
        protocol: SignerProtocolVersion(2),
        maker: "Acme".into(),
        model: "S1".into(),
        software_version: "1".into(),
    };
    assert!(announcement.validate().is_err());
}
