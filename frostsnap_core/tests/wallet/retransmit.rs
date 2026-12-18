use super::*;
use common::TEST_ENCRYPTION_KEY;
use frostsnap_core::{
    message::signing::{CoordinatorSigning, GenerationNonces},
    DeviceId, SignSessionId,
};

fn send(w: &mut Wallet, id: DeviceId, session: SignSessionId) -> CoordinatorSigning {
    let req = w
        .core
        .request_device_sign(session, id, TEST_ENCRYPTION_KEY)
        .unwrap();
    CoordinatorSigning::RequestSign(Box::new(req.request_sign))
}

fn rotate_and_refuse(w: &mut Wallet, id: DeviceId, req: CoordinatorSigning) -> GenerationNonces {
    w.signers
        .get_mut(&id)
        .unwrap()
        .open_generation(&mut w.rng)
        .unwrap();
    let DeviceSigning::GenerationNonces(reply) = w.deliver(id, req) else {
        panic!("expected refusal");
    };
    assert!(reply.refused.is_some());
    reply
}

#[test]
fn delayed_first_refusal_does_not_supersede_the_next_session() {
    let mut w = Wallet::new(2);
    w.sync(1);
    let a = w.id();
    let b = *w.signers.keys().next_back().unwrap();
    let x = w.start(1);
    let y = w.start(1);
    let ax = send(&mut w, a, x);
    let bx = send(&mut w, b, x);
    let by = send(&mut w, b, y);
    let rx = rotate_and_refuse(&mut w, b, bx);
    let ry = rotate_and_refuse(&mut w, b, by);
    let second = ry.generation;
    send(&mut w, b, x);
    let abandon = rotate_and_refuse(&mut w, a, ax);
    w.core.recv_generation_refusal(a, abandon).unwrap();
    assert!(w.core.get_sign_session(x).is_none());
    assert!(w.core.get_sign_session(y).is_none());
    assert_eq!(
        w.core.recv_generation_refusal(b, rx),
        Ok(GenerationEffect::Applied)
    );
    assert_eq!(
        w.core.recv_generation_refusal(b, ry),
        Ok(GenerationEffect::Applied)
    );
    assert_eq!(w.core.generation(b), Some(second));
}

#[test]
fn a_delayed_refusal_cannot_borrow_an_order_after_a_live_hello() {
    let mut w = Wallet::new(2);
    w.sync(1);
    let id = w.id();
    let session = w.start(1);
    let request = w.request(session);
    w.request(session);
    let share = w.answer(request);
    let mut delayed = w.snapshot();
    delayed.refused = Some(session);
    let hello = w.snapshot();
    w.hello(HelloSource::Live, hello);
    w.request(session);
    w.core.recv_device_message(id, share).unwrap();
    assert_eq!(
        w.core.recv_generation_refusal(id, delayed.clone()),
        Ok(GenerationEffect::Ignored)
    );
    assert!(w.core.get_sign_session(session).is_some());
    assert_eq!(
        w.core.recv_generation_refusal(id, delayed),
        Ok(GenerationEffect::Applied)
    );
    assert!(w.core.get_sign_session(session).is_none());
}
