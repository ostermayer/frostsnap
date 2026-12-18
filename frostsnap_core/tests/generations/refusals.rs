use super::*;

#[test]
fn multiple_refusals_keep_their_own_session_ids() {
    let mut w = Wallet::new();
    let windows = w.standard();
    let mut expected = vec![];
    for window in &windows[..2] {
        let mut request = w.spend(window, 0, 1).message;
        expected.push(request.group_sign_req.session_id());
        request.device_sign_req.nonces.stream_id = NonceStreamId([0; 16]);
        let msg = CoordinatorSigning::RequestSign(Box::new(request));
        let out = w
            .signer
            .recv_coordinator_message(CoordinatorToDeviceMessage::Signing(msg), &mut w.rng)
            .unwrap();
        assert!(out.is_empty());
    }
    assert_ne!(expected[0], expected[1]);
    for session in expected {
        let job = w.signer.take_generation_jobs().unwrap();
        assert_eq!(w.finish(job, Some(session)), windows);
    }
    assert!(w.signer.take_generation_jobs().is_none());
}
