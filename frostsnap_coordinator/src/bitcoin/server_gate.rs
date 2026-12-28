//! The one way to open a connection to a server.
//!
//! Every connection, from the session to a one-off test, holds a [`Lease`] from before it dials
//! until after its socket is closed. A lease is given only for a server that the settings allow
//! at that moment. When the settings change, the leases they no longer allow are withdrawn, which
//! cancels the work behind them, and the caller can wait until all of it has ended.
use super::{
    chain_sync::Desired,
    conn_loop::CONNECT_TIMEOUT,
    server_config::{ElectrumConfig, OwnNode, Server},
    tofu::{connection::Conn, trusted_certs::TrustedCertificates, verifier::TofuError},
};
use bdk_chain::bitcoin::BlockHash;
use std::collections::BTreeMap;
use std::future::Future;
use std::sync::{Arc, Condvar, Mutex};
use tokio::sync::watch;
use tokio_util::sync::CancellationToken;

/// What a lease was given for, which decides the settings changes it outlives.
enum Purpose {
    /// To use the server: the session or a broadcast. Lasts while that server may be used.
    Use(Server),
    /// To test a server. A test belongs to the settings it was started under.
    Test,
}

impl Purpose {
    fn is_allowed_by(&self, desired: &Desired) -> bool {
        match self {
            Purpose::Use(server) => desired.wants(server),
            Purpose::Test => false,
        }
    }
}

#[derive(Default)]
struct Leases {
    next_id: u64,
    held: BTreeMap<u64, (Purpose, CancellationToken)>,
}

#[derive(Default)]
struct Registry {
    leases: Mutex<Leases>,
    returned: Condvar,
}

#[derive(Clone)]
pub(super) struct Gate {
    desired: watch::Receiver<Desired>,
    registry: Arc<Registry>,
}

impl Gate {
    pub(super) fn new(desired: watch::Receiver<Desired>) -> Self {
        Self {
            desired,
            registry: Arc::default(),
        }
    }

    /// A lease to use `server`, or `None` if the settings don't want it now.
    pub(super) fn to_use(&self, server: &Server) -> Option<Lease> {
        // Borrowed until the lease is registered, so that a settings change either comes first
        // and is seen here, or comes later and sees the lease.
        let desired = self.desired.borrow();
        desired
            .wants(server)
            .then(|| self.lease(server.url.clone(), Purpose::Use(server.clone())))
    }

    /// A lease to test `url`, or `None` if the settings don't pass `allowed`.
    pub(super) fn to_test(
        &self,
        url: &str,
        allowed: impl FnOnce(&ElectrumConfig) -> bool,
    ) -> Option<Lease> {
        let desired = self.desired.borrow();
        allowed(&desired.config).then(|| self.lease(url.to_string(), Purpose::Test))
    }

    /// Leases to test each of `nodes`, all under the same settings: a change waits until they are
    /// given, and then withdraws them all.
    pub(super) fn to_test_all(
        &self,
        nodes: impl IntoIterator<Item = OwnNode>,
    ) -> Vec<(OwnNode, Lease)> {
        let _unchanged = self.desired.borrow();
        let with_lease = |node: OwnNode| {
            let lease = self.lease(node.url().to_string(), Purpose::Test);
            (node, lease)
        };
        nodes.into_iter().map(with_lease).collect()
    }

    fn lease(&self, url: String, purpose: Purpose) -> Lease {
        let withdrawn = CancellationToken::new();
        let mut leases = self.registry.leases.lock().unwrap();
        let id = leases.next_id;
        leases.next_id += 1;
        leases.held.insert(id, (purpose, withdrawn.clone()));
        Lease {
            id,
            url,
            withdrawn,
            registry: self.registry.clone(),
        }
    }

    /// Withdraw what `desired` no longer allows. Must be called while `desired` is being changed.
    /// A withdrawn lease stays withdrawn, even if the settings change back.
    pub(super) fn withdraw_disallowed(&self, desired: &Desired) {
        for (purpose, withdrawn) in self.registry.leases.lock().unwrap().held.values() {
            if !purpose.is_allowed_by(desired) {
                withdrawn.cancel();
            }
        }
    }

    /// Wait until every connection whose lease was withdrawn is closed.
    pub(super) fn wait_for_withdrawn(&self) {
        let leases = self.registry.leases.lock().unwrap();
        let _leases = self
            .registry
            .returned
            .wait_while(leases, |leases| {
                let mut held = leases.held.values();
                held.any(|(_, withdrawn)| withdrawn.is_cancelled())
            })
            .unwrap();
    }
}

/// The right to have a connection to one server. Drop it only after the connection.
pub(super) struct Lease {
    id: u64,
    url: String,
    withdrawn: CancellationToken,
    registry: Arc<Registry>,
}

impl Lease {
    pub(super) async fn connect(
        &self,
        genesis_hash: BlockHash,
        certificates: &TrustedCertificates,
    ) -> Result<Conn, TofuError> {
        Conn::new(genesis_hash, &self.url, CONNECT_TIMEOUT, certificates).await
    }

    pub(super) async fn withdrawn(&self) {
        self.withdrawn.cancelled().await
    }

    /// Run `work` to its end, or drop it as soon as the lease is withdrawn and return `None`.
    pub(super) async fn unless_withdrawn<T>(&self, work: impl Future<Output = T>) -> Option<T> {
        tokio::select! {
            biased;
            _ = self.withdrawn() => None,
            out = work => Some(out),
        }
    }
}

impl Drop for Lease {
    fn drop(&mut self) {
        self.registry.leases.lock().unwrap().held.remove(&self.id);
        self.registry.returned.notify_all();
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::bitcoin::server_config::PublicServers;
    use crate::settings::ElectrumEnabled;
    use std::time::Duration;

    fn desired(primary: &str) -> Desired {
        let mut desired = Desired::new(ElectrumConfig::Public {
            enabled: ElectrumEnabled::PrimaryOnly,
            primary: primary.into(),
            backup: "tcp://b:1".into(),
        });
        desired.started = true;
        desired
    }

    fn server(on_backup: bool, url: &str) -> Server {
        Server {
            on_backup,
            url: url.into(),
        }
    }

    #[test]
    fn only_a_server_the_settings_want_now_gets_a_lease() {
        let (tx, rx) = watch::channel(desired("tcp://p:1"));
        let gate = Gate::new(rx);
        let primary = server(false, "tcp://p:1");
        assert!(gate.to_use(&primary).is_some());
        assert!(gate.to_use(&server(true, "tcp://b:1")).is_none());

        tx.send_replace(desired("tcp://p:2"));
        assert!(gate.to_use(&primary).is_none(), "the settings moved past");

        tx.send_modify(|desired| desired.started = false);
        assert!(gate.to_use(&server(false, "tcp://p:2")).is_none());
    }

    /// A change of settings that comes while the nodes are gone through waits, and then withdraws
    /// all the leases. None is given after it.
    #[test]
    fn a_change_never_comes_between_the_leases_of_one_search() {
        let (tx, rx) = watch::channel(desired("tcp://p:1"));
        let gate = Gate::new(rx);
        let node = |url| PublicServers::for_test(&[]).own_node(url).unwrap();
        std::thread::scope(|scope| {
            let change = || tx.send_modify(|desired| gate.withdraw_disallowed(desired));
            let nodes = ["tcp://a:1", "tcp://b:1"].into_iter().map(|url| {
                if url == "tcp://b:1" {
                    scope.spawn(change);
                    std::thread::sleep(Duration::from_millis(100));
                }
                node(url)
            });
            let leases = gate.to_test_all(nodes);
            std::thread::sleep(Duration::from_millis(100));
            let withdrawn = leases.iter().map(|(_, l)| l.withdrawn.is_cancelled());
            assert_eq!(withdrawn.collect::<Vec<_>>(), [true, true]);
        });
    }

    #[test]
    fn a_withdrawn_lease_stays_withdrawn_when_the_settings_change_back() {
        let gate = Gate::new(watch::channel(desired("tcp://p:1")).1);
        let kept = gate.to_use(&server(false, "tcp://p:1")).unwrap();
        gate.withdraw_disallowed(&desired("tcp://p:1"));
        assert!(!kept.withdrawn.is_cancelled());

        gate.withdraw_disallowed(&desired("tcp://p:2"));
        gate.withdraw_disallowed(&desired("tcp://p:1"));
        assert!(kept.withdrawn.is_cancelled());
    }
}
