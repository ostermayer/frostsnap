use std::sync::{Arc, Mutex};
use tokio::sync::watch;

use super::chain_sync::{ChainStatus, ChainStatusState, ConnProblem, Desired};
use super::server_config::Server;
use crate::settings::ServerMode;
use crate::Sink;

/// The connection's observable lifecycle phase — the single source of truth for status.
/// `ChainStatus` is a pure projection of this plus the config; `state` and `on_backup` are
/// never maintained independently, so they cannot disagree.
///
/// A phase names its server, since the config may move past it at any time.
#[derive(Clone, PartialEq, Eq)]
pub(super) enum ConnPhase {
    /// Not busy with any server.
    Idle,
    Connecting(Server),
    Connected {
        server: Server,
        /// The newest block of a server that is still syncing.
        syncing_at: Option<u32>,
    },
    Disconnected {
        server: Server,
        /// Whose servers were used. The problem is told in the words for that.
        mode: Option<ServerMode>,
        problem: Option<ConnProblem>,
    },
}

impl ConnPhase {
    fn server(&self) -> Option<&Server> {
        match self {
            ConnPhase::Idle => None,
            ConnPhase::Connecting(server)
            | ConnPhase::Connected { server, .. }
            | ConnPhase::Disconnected { server, .. } => Some(server),
        }
    }

    fn problem(&self) -> Option<ConnProblem> {
        match self {
            ConnPhase::Disconnected { problem, .. } => problem.clone(),
            _ => None,
        }
    }

    fn syncing_at(&self) -> Option<u32> {
        match self {
            ConnPhase::Connected { syncing_at, .. } => *syncing_at,
            _ => None,
        }
    }

    /// What this phase means under `desired`. What happened to a server that is no longer wanted
    /// says nothing about the present ones: the loop is about to turn to those.
    fn state(&self, desired: &Desired) -> ChainStatusState {
        match self {
            ConnPhase::Connecting(_) => ChainStatusState::Connecting,
            ConnPhase::Connected { .. } => ChainStatusState::Connected,
            ConnPhase::Disconnected { .. } => ChainStatusState::Disconnected,
            ConnPhase::Idle if desired.should_connect() => ChainStatusState::Connecting,
            ConnPhase::Idle => ChainStatusState::Idle,
        }
    }
}

/// Projects the connection phase + config into `ChainStatus` and emits it to the UI sink.
/// Holds no status replica beyond the current phase — `state`, `on_backup` and the urls are
/// all derived. Emission is deduped: an identical successive status is not re-sent.
pub(super) struct StatusTracker {
    phase: ConnPhase,
    last_emitted: Option<ChainStatus>,
    config_rx: watch::Receiver<Desired>,
    sink: Box<dyn Sink<ChainStatus>>,
}

impl StatusTracker {
    pub(super) fn new(config_rx: watch::Receiver<Desired>) -> Self {
        Self {
            phase: ConnPhase::Idle,
            last_emitted: None,
            config_rx,
            sink: Box::new(()),
        }
    }

    pub(super) fn set_sink(&mut self, new_sink: Box<dyn Sink<ChainStatus>>) {
        self.sink = new_sink;
        // A fresh subscriber must see the current status even if it equals the last one we
        // emitted to the previous sink, so bypass the dedupe here.
        let status = self.project();
        self.last_emitted = Some(status.clone());
        self.sink.send(status);
    }

    fn project(&self) -> ChainStatus {
        let desired = self.config_rx.borrow();
        let config = &desired.config;
        let (primary, backup) = config.slots();
        let is_outdated = match &self.phase {
            ConnPhase::Disconnected { mode, .. } if *mode != config.mode() => true,
            phase => phase.server().is_some_and(|server| !desired.wants(server)),
        };
        let phase = if is_outdated {
            &ConnPhase::Idle
        } else {
            &self.phase
        };
        let own_node = config.mode() == Some(ServerMode::OwnNode);
        ChainStatus {
            mode: config.mode(),
            held: config.held(),
            primary_url: primary.to_string(),
            backup_url: backup.to_string(),
            on_backup: phase.server().is_some_and(|server| server.on_backup),
            state: phase.state(&desired),
            problem: phase.problem(),
            syncing_at: phase.syncing_at().filter(|_| own_node),
        }
    }

    fn emit(&mut self) {
        let status = self.project();
        if self.last_emitted.as_ref() == Some(&status) {
            return;
        }
        self.last_emitted = Some(status.clone());
        self.sink.send(status);
    }

    /// Set the connection phase and emit the projected status (deduped). The sole status
    /// mutator: status changes only by moving the connection through its phases.
    pub(super) fn set_phase(&mut self, phase: ConnPhase) {
        self.phase = phase;
        self.emit();
    }

    /// Move the current server, if there is one, into Disconnected.
    pub(super) fn set_disconnected(
        &mut self,
        mode: Option<ServerMode>,
        problem: Option<ConnProblem>,
    ) {
        if let Some(server) = self.phase.server().cloned() {
            self.set_phase(ConnPhase::Disconnected {
                server,
                mode,
                problem,
            });
        }
    }

    /// Say whether the server of the live session is still syncing, and up to which block.
    pub(super) fn set_syncing(&mut self, newest_block: Option<u32>) {
        if let ConnPhase::Connected { syncing_at, .. } = &mut self.phase {
            *syncing_at = newest_block;
            self.emit();
        }
    }

    fn connected_server(&self) -> Option<Server> {
        match &self.phase {
            ConnPhase::Connected { server, .. } => Some(server.clone()),
            _ => None,
        }
    }

    /// Re-project and emit after a config change (phase unchanged); deduped, so a config
    /// change that doesn't alter the displayed status is silent.
    pub(super) fn refresh(&mut self) {
        self.emit();
    }
}

/// The status, shared between the connection loop (which moves the phase) and the client (which
/// installs the sink and changes the urls the status shows).
#[derive(Clone)]
pub(super) struct SharedStatus(Arc<Mutex<StatusTracker>>);

impl SharedStatus {
    pub(super) fn new(config_rx: watch::Receiver<Desired>) -> Self {
        Self(Arc::new(Mutex::new(StatusTracker::new(config_rx))))
    }

    pub(super) fn set_sink(&self, sink: Box<dyn Sink<ChainStatus>>) {
        self.0.lock().unwrap().set_sink(sink);
    }

    pub(super) fn set_phase(&self, phase: ConnPhase) {
        self.0.lock().unwrap().set_phase(phase);
    }

    pub(super) fn set_disconnected(&self, mode: Option<ServerMode>, problem: Option<ConnProblem>) {
        self.0.lock().unwrap().set_disconnected(mode, problem);
    }

    pub(super) fn set_syncing(&self, newest_block: Option<u32>) {
        self.0.lock().unwrap().set_syncing(newest_block);
    }

    pub(super) fn refresh(&self) {
        self.0.lock().unwrap().refresh();
    }

    /// The server a session is live on. The settings may no longer want it: the
    /// [gate](super::server_gate) decides whether it may still be used.
    pub(super) fn connected_server(&self) -> Option<Server> {
        self.0.lock().unwrap().connected_server()
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::bitcoin::chain_sync::{ElectrumConfig, ProblemKind};
    use crate::bitcoin::server_config::PublicServers;
    use crate::settings::ElectrumEnabled;

    struct Recorder(Arc<Mutex<Vec<ChainStatus>>>);
    impl Sink<ChainStatus> for Recorder {
        fn send(&self, status: ChainStatus) {
            self.0.lock().unwrap().push(status);
        }
    }

    fn public(primary: &str) -> ElectrumConfig {
        ElectrumConfig::Public {
            enabled: ElectrumEnabled::All,
            primary: primary.into(),
            backup: "tcp://b:1".into(),
        }
    }

    fn tracker(log: Arc<Mutex<Vec<ChainStatus>>>) -> (StatusTracker, watch::Sender<Desired>) {
        let mut desired = Desired::new(public("tcp://p:1"));
        desired.started = true;
        let (tx, rx) = watch::channel(desired);
        let mut tracker = StatusTracker::new(rx);
        tracker.set_sink(Box::new(Recorder(log))); // emits the initial status
        (tracker, tx)
    }

    fn server(on_backup: bool) -> Server {
        Server {
            on_backup,
            url: if on_backup { "tcp://b:1" } else { "tcp://p:1" }.into(),
        }
    }

    fn connected(on_backup: bool) -> ConnPhase {
        ConnPhase::Connected {
            server: server(on_backup),
            syncing_at: None,
        }
    }

    /// `ChainStatus` is a total projection of the phase (+ config urls): every phase maps to
    /// the right `state` + `on_backup`, and the urls always come from the config.
    #[test]
    fn projects_phase_to_status() {
        let log = Arc::new(Mutex::new(Vec::new()));
        let (mut t, tx) = tracker(log.clone());

        t.set_phase(ConnPhase::Connecting(server(true)));
        t.set_phase(connected(false));
        t.set_phase(ConnPhase::Disconnected {
            server: server(true),
            mode: Some(ServerMode::Public),
            problem: None,
        });
        t.set_phase(ConnPhase::Idle);
        tx.send_modify(|desired| desired.started = false);
        t.refresh();

        let log = log.lock().unwrap();
        let observed: Vec<_> = log.iter().map(|s| (s.state, s.on_backup)).collect();
        assert_eq!(
            observed,
            vec![
                (ChainStatusState::Connecting, false), // initial, from set_sink
                (ChainStatusState::Connecting, true),
                (ChainStatusState::Connected, false),
                (ChainStatusState::Disconnected, true),
                (ChainStatusState::Connecting, false),
                (ChainStatusState::Idle, false),
            ]
        );
        assert_eq!(log[1].primary_url, "tcp://p:1");
        assert_eq!(log[1].backup_url, "tcp://b:1");
    }

    #[test]
    fn disconnect_keeps_the_current_server_identity() {
        let log = Arc::new(Mutex::new(Vec::new()));
        let (mut t, _tx) = tracker(log.clone());

        for on_backup in [false, true] {
            t.set_phase(connected(on_backup));
            let refused = ConnProblem {
                kind: ProblemKind::Unreachable,
                text: "refused".into(),
            };
            t.set_disconnected(Some(ServerMode::Public), Some(refused.clone()));
            let status = log.lock().unwrap().last().unwrap().clone();
            assert_eq!(status.state, ChainStatusState::Disconnected);
            assert_eq!(status.on_backup, on_backup);
            assert_eq!(status.problem, Some(refused));
        }
    }

    /// The same server can be used in either mode, but what is said about it differs.
    #[test]
    fn what_was_said_in_one_mode_is_not_shown_in_the_other() {
        let own_node = || ElectrumConfig::OwnNode {
            node: PublicServers::for_test(&[]).own_node("tcp://p:1").unwrap(),
            enabled: true,
        };
        let log = Arc::new(Mutex::new(Vec::new()));
        let (mut t, tx) = tracker(log.clone());
        let last = || log.lock().unwrap().last().unwrap().clone();

        tx.send_modify(|desired| desired.config = own_node());
        t.set_phase(connected(false));
        t.set_syncing(Some(7));
        assert_eq!(last().syncing_at, Some(7));
        tx.send_modify(|desired| desired.config = public("tcp://p:1"));
        t.refresh();
        assert_eq!(last().state, ChainStatusState::Connected);
        assert_eq!(last().syncing_at, None);

        let problem = Some(ConnProblem {
            kind: ProblemKind::Unreachable,
            text: "as said of a public server".into(),
        });
        t.set_disconnected(Some(ServerMode::Public), problem.clone());
        assert_eq!(last().problem, problem);
        tx.send_modify(|desired| desired.config = own_node());
        t.refresh();
        assert_eq!(last().state, ChainStatusState::Connecting);
        assert_eq!(last().problem, None);
    }

    /// Identical successive statuses are not re-emitted; a config-url change re-emits.
    #[test]
    fn dedupes_identical_status() {
        let log = Arc::new(Mutex::new(Vec::new()));
        let (mut t, tx) = tracker(log.clone());
        let base = log.lock().unwrap().len(); // 1: the initial status

        t.set_phase(connected(false));
        t.set_phase(connected(false)); // identical → no emit
        assert_eq!(log.lock().unwrap().len(), base + 1);

        t.refresh(); // no url change → no emit
        assert_eq!(log.lock().unwrap().len(), base + 1);

        tx.send_modify(|d| d.config = public("tcp://p:2"));
        t.refresh(); // urls changed → emit
        assert_eq!(log.lock().unwrap().len(), base + 2);
        assert_eq!(log.lock().unwrap().last().unwrap().primary_url, "tcp://p:2");
    }
}
