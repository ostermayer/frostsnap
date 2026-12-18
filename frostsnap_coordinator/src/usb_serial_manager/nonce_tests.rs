use super::*;
use frostsnap_core::message::signing::OpenNonceStreams;

#[test]
fn nonce_broadcast_is_revocable_on_a_single_version_port() {
    let mut manager = UsbSerialManager::new(Box::new(crate::DesktopSerial));
    let id = DeviceId([11; 33]);
    let identity = SignerIdentity::Frostsnap(FirmwareVersion::new(Sha256Digest([1; 32])));
    manager.handle_announce("port", id, identity, &mut vec![]);
    let mut msg = CoordinatorSendMessage {
        target_destinations: Destination::All,
        message_body: CoordinatorSendBody::Core(OpenNonceStreams { streams: vec![] }.into()),
    };
    manager.filter_nonce_destinations(&mut msg);
    assert!(matches!(msg.target_destinations, Destination::Particular(ids) if ids == [id].into()));
}
