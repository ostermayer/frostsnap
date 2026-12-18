use super::*;
pub(super) struct Pair {
    pub(super) core: FrostCoordinator,
    pub(super) signer: FrostSigner,
    pub(super) id: DeviceId,
    pub(super) rng: StdRng,
}

impl Pair {
    fn announce(id: DeviceId) -> FrostCoordinator {
        let (mut manager, ports) = connection(id);
        let mut core = FrostCoordinator::new();
        for _ in 0..10 {
            manager.poll_with_coordinator(&mut core).unwrap();
        }
        assert!(ports
            .received("usb")
            .iter()
            .any(|b| matches!(b, Some(CoordinatorSendBody::AnnounceAck))));
        assert_eq!(
            core.signer_protocol(id),
            SignerProtocol::OpenFrostGenerations
        );
        core
    }

    pub(super) fn connect() -> Self {
        let mut rng = StdRng::seed_from_u64(23);
        let mut signer = FrostSigner::new_random(&mut rng, GENERATION_SLOTS)
            .with_nonce_mode(NonceMode::SignerGenerations);
        signer.open_generation(&mut rng).unwrap();
        let id = signer.device_id();
        let mut core = Self::announce(id);
        let fingerprint = frostsnap_core::schnorr_fun::frost::Fingerprint {
            bits_per_coeff: 2,
            max_bits_total: 6,
            tag: "test",
        };
        core.keygen_fingerprint = fingerprint;
        signer.keygen_fingerprint = fingerprint;
        Self {
            core,
            signer,
            id,
            rng,
        }
    }

    pub(super) fn reply(&mut self, protocol: &mut NonceReplenishProtocol) -> GenerationNonces {
        let mut messages = protocol.poll_with_coordinator(&mut self.core).unwrap();
        assert_eq!(messages.len(), 1);
        let CoordinatorSendBody::Core(message) = messages.pop().unwrap().message_body else {
            panic!()
        };
        assert!(matches!(
            message,
            CoordinatorToDeviceMessage::Signing(CoordinatorSigning::SyncNonceStreams(_))
        ));
        assert!(self
            .signer
            .recv_coordinator_message(message, &mut self.rng)
            .unwrap()
            .is_empty());
        let mut jobs = self.signer.take_generation_jobs().unwrap();
        (0..200)
            .find_map(|_| {
                self.signer
                    .poll_generation(&mut jobs, &mut TestPrf)
                    .unwrap()
            })
            .unwrap()
    }

    pub(super) fn sync(&mut self) {
        let mut protocol = NonceReplenishProtocol::for_signers(
            &mut self.core,
            [self.id].into(),
            4,
            1,
            &mut self.rng,
            frostsnap_coordinator::Sink::inspect((), check_progress),
        )
        .unwrap();
        let reply = self.reply(&mut protocol);
        assert_eq!(
            protocol
                .recv_generation(&mut self.core, self.id, reply)
                .unwrap(),
            GenerationEffect::Applied
        );
        assert!(protocol.is_complete().is_some());
        assert_eq!(
            self.core.generation(self.id),
            self.signer.nonce_slots().live_generation()
        );
    }

    pub(super) fn keygen(&mut self) {
        let init = BeginKeygen::new(
            vec![self.id],
            1,
            "test".into(),
            KeyPurpose::Test,
            &mut self.rng,
        );
        let mut queue = self
            .core
            .begin_keygen(init, &mut self.rng)
            .unwrap()
            .into_iter()
            .collect::<VecDeque<_>>();
        while let Some(send) = queue.pop_front() {
            self.dispatch(send, &mut queue);
        }
    }

    fn dispatch(&mut self, send: CoordinatorSend, queue: &mut VecDeque<CoordinatorSend>) {
        match send {
            CoordinatorSend::ToDevice { message, .. } => {
                let out = self
                    .signer
                    .recv_coordinator_message(message, &mut self.rng)
                    .unwrap();
                for reply in out {
                    self.keygen_reply(reply, queue);
                }
            }
            CoordinatorSend::ToUser(CoordinatorToUserMessage::KeyGen {
                keygen_id,
                inner:
                    CoordinatorToUserKeyGenMessage::KeyGenAck {
                        all_acks_received: true,
                        ..
                    },
            }) => queue.extend(
                self.core
                    .finalize_keygen(keygen_id, KEY, &mut self.rng)
                    .unwrap(),
            ),
            _ => (),
        }
    }

    fn keygen_reply(&mut self, reply: DeviceSend, queue: &mut VecDeque<CoordinatorSend>) {
        let msg = match reply {
            DeviceSend::ToCoordinator(msg) => *msg,
            DeviceSend::ToUser(msg) => match *msg {
                DeviceToUserMessage::CheckKeyGen { phase, .. } => self
                    .signer
                    .keygen_ack(*phase, &mut TestPrf, &mut self.rng)
                    .unwrap()
                    .into(),
                DeviceToUserMessage::FinalizeKeyGen { .. } => return,
                _ => panic!(),
            },
        };
        queue.extend(self.core.recv_device_message(self.id, msg).unwrap());
    }

    pub(super) fn sign(&mut self, req: RequestDeviceSign) {
        let CoordinatorSend::ToDevice { message, .. } = req.into() else {
            panic!()
        };
        let mut out = self
            .signer
            .recv_coordinator_message(message, &mut self.rng)
            .unwrap();
        let DeviceSend::ToUser(prompt) = out.pop().unwrap() else {
            panic!()
        };
        let DeviceToUserMessage::SignatureRequest { phase } = *prompt else {
            panic!()
        };
        let mut out = self.signer.sign_ack(*phase, &mut TestPrf).unwrap();
        let DeviceSend::ToCoordinator(reply) = out.pop().unwrap() else {
            panic!()
        };
        self.core.recv_device_message(self.id, *reply).unwrap();
    }

    pub(super) fn restart_wallet(&mut self) {
        let mut db = rusqlite::Connection::open_in_memory().unwrap();
        FrostCoordinator::migrate(&mut db).unwrap();
        let update = self.core.take_staged_update().unwrap();
        self.core.persist_update(&mut db, update).unwrap();
        self.core.staged_update_committed();
        self.core = FrostCoordinator::load(&mut db, ()).unwrap();
    }
}

fn check_progress(state: &frostsnap_coordinator::nonce_replenish::NonceReplenishState) {
    assert_eq!(state.total_streams, GENERATION_SLOTS as u32);
    assert_eq!(state.completed_streams, state.total_streams);
}
