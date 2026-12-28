//! With "my own node" chosen, nothing may connect to another server.
//!
//! Local listeners stand in for the public servers, which count every connection they accept.
//! The tests go through the same calls as the app: a database, the settings loaded from it, and a
//! client with a running connection loop.
use super::chain_sync::test::{
    empty_transaction, live_loop_after, start_servers, LiveLoop, Servers,
};
use super::chain_sync::{ChainStatusState, ConnectionResult, ProblemKind};
use super::conn_loop::tests::{read_request, signet_genesis_header_hex};
use super::node_check::NodeCheck;
use super::server_config::{ElectrumConfig, HeldReason, PublicServers};
use crate::persist::{Persist, Persisted};
use crate::settings::{ElectrumEnabled, Mutation, ServerMode, Settings};
use anyhow::Result;
use bdk_chain::bitcoin::{consensus::encode::serialize_hex, constants::genesis_block, Network};
use frostsnap_core::{schnorr_fun::fun::Point, tweak::BitcoinAccountKeychain, MasterAppkey};
use std::io::{BufRead, BufReader, Write};
use std::net::TcpStream;
use std::panic::{catch_unwind, AssertUnwindSafe};
use std::sync::atomic::{AtomicBool, AtomicUsize, Ordering};
use std::sync::{Arc, Mutex};
use std::time::{Duration, Instant, SystemTime, UNIX_EPOCH};
use tokio::io::AsyncWriteExt;
use tokio::net::{TcpListener, TcpSocket};

const NETWORK: Network = Network::Signet;
/// Far below every timeout, so work that ends within it was cancelled.
const PROMPTLY: Duration = Duration::from_millis(700);
/// For a connection that should not be there to show up.
const A_MOMENT: Duration = Duration::from_millis(100);
/// For what must happen, however busy the machine is.
const PATIENTLY: Duration = Duration::from_secs(4);
/// The request line of [`Server::mark`], which the app never sends.
const MARK: &str = "mark";

enum Answer {
    Result(String),
    Error(&'static str),
    Silence,
    HangUp,
}

/// A local server. `answer` gets the number of the connection, from 0, and the request.
#[derive(Clone)]
struct Server {
    url: String,
    accepted: Arc<AtomicUsize>,
    open: Arc<AtomicUsize>,
    requests: Arc<Mutex<Vec<String>>>,
    /// Keeps the port of a server that is down from being given to anyone else.
    _reserved: Option<Arc<TcpSocket>>,
}

impl Server {
    async fn spawn(answer: impl Fn(usize, &str) -> Answer + Send + Sync + 'static) -> Self {
        let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
        let server = Self {
            url: format!("tcp://{}", listener.local_addr().unwrap()),
            accepted: Arc::default(),
            open: Arc::default(),
            requests: Arc::default(),
            _reserved: None,
        };
        let answer = Arc::new(answer);
        let shared = server.clone();
        tokio::spawn(async move {
            while let Ok((sock, _)) = listener.accept().await {
                let number = shared.accepted.fetch_add(1, Ordering::SeqCst);
                shared.open.fetch_add(1, Ordering::SeqCst);
                let (shared, answer) = (shared.clone(), answer.clone());
                tokio::spawn(async move {
                    // `read_request` reads byte by byte, which is too slow on a busy machine
                    // without a buffer: the end of the connection would be seen late.
                    let mut sock = tokio::io::BufReader::new(sock);
                    while let Some((request, id)) = read_request(&mut sock).await {
                        if request == MARK {
                            let reply = format!("{number}\n");
                            let _ = sock.get_mut().write_all(reply.as_bytes()).await;
                            continue;
                        }
                        let body = match answer(number, &request) {
                            Answer::Result(result) => format!("\"result\":{result}"),
                            Answer::Error(message) => {
                                format!("\"error\":{{\"code\":1,\"message\":\"{message}\"}}")
                            }
                            Answer::Silence => String::new(),
                            Answer::HangUp => break,
                        };
                        shared.requests.lock().unwrap().push(request);
                        if !body.is_empty() {
                            let line = format!("{{\"jsonrpc\":\"2.0\",\"id\":{id},{body}}}\n");
                            let _ = sock.get_mut().write_all(line.as_bytes()).await;
                        }
                    }
                    shared.open.fetch_sub(1, Ordering::SeqCst);
                });
            }
        });
        server
    }

    /// Answers the network check, refuses broadcasts and says nothing else.
    async fn quiet() -> Self {
        Self::spawn(|_, request| match request {
            _ if request.contains("transaction.broadcast") => Answer::Error("refused"),
            _ => genesis_or(request, Answer::Silence),
        })
        .await
    }

    /// Accepts connections and never says anything.
    async fn stalled() -> Self {
        Self::spawn(|_, _| Answer::Silence).await
    }

    /// Nothing listens at its url, and nothing else can while this server is kept.
    async fn down() -> Self {
        let socket = TcpSocket::new_v4().unwrap();
        socket.bind("127.0.0.1:0".parse().unwrap()).unwrap();
        Self {
            url: format!("tcp://{}", socket.local_addr().unwrap()),
            accepted: Arc::default(),
            open: Arc::default(),
            requests: Arc::default(),
            _reserved: Some(Arc::new(socket)),
        }
    }

    fn accepted(&self) -> usize {
        self.accepted.load(Ordering::SeqCst)
    }

    fn open(&self) -> usize {
        self.open.load(Ordering::SeqCst)
    }

    /// Connect, and return how many connected before. Connections are accepted in the order in
    /// which they were made, so this tells what came before this moment from what came after,
    /// however late the server is.
    fn mark(&self) -> usize {
        let address = self.url.strip_prefix("tcp://").unwrap();
        let mut mark = TcpStream::connect_timeout(&address.parse().unwrap(), PATIENTLY).unwrap();
        mark.set_read_timeout(Some(PATIENTLY)).unwrap();
        mark.write_all(format!("{MARK}\n").as_bytes()).unwrap();
        let mut number = String::new();
        BufReader::new(mark)
            .read_line(&mut number)
            .expect("the server never answered the mark");
        number.trim_end().parse().unwrap()
    }

    fn wait_until(&self, what: &str, pred: impl Fn(&Self) -> bool) {
        assert!(self.becomes(PATIENTLY, pred), "never {what}");
    }

    fn becomes(&self, within: Duration, pred: impl Fn(&Self) -> bool) -> bool {
        let deadline = Instant::now() + within;
        while !pred(self) {
            if Instant::now() > deadline {
                return false;
            }
            std::thread::sleep(Duration::from_millis(5));
        }
        true
    }

    fn requests(&self, method: &str) -> usize {
        let requests = self.requests.lock().unwrap();
        requests.iter().filter(|r| r.contains(method)).count()
    }
}

fn genesis_or(request: &str, otherwise: Answer) -> Answer {
    if request.contains("blockchain.block.header\"") {
        Answer::Result(format!("\"{}\"", signet_genesis_header_hex()))
    } else {
        otherwise
    }
}

type Rows<'a> = &'a [(&'a str, &'a str)];

struct App {
    live: LiveLoop,
    settings: Mutex<Persisted<Settings>>,
    db: Mutex<rusqlite::Connection>,
    public: PublicServers,
}

impl App {
    /// Start the app on a database with `rows`. `public` are the known public servers.
    fn start(rows: Rows, public: &[&Server]) -> Self {
        let mut db = rusqlite::Connection::open_in_memory().unwrap();
        Settings::migrate(&mut db).unwrap();
        for (key, value) in rows {
            db.execute(
                "INSERT INTO fs_app_global_settings (key, value) VALUES (?1, ?2)",
                [key, value],
            )
            .unwrap();
        }
        let urls: Vec<&str> = public.iter().map(|server| server.url.as_str()).collect();
        let public = PublicServers::for_test(&urls);
        let settings = Persisted::<Settings>::new(&mut db, public.clone()).unwrap();
        Self {
            live: live_loop_after(settings.electrum_config(NETWORK), |_| {}),
            settings: Mutex::new(settings),
            db: Mutex::new(db),
            public,
        }
    }

    fn change(
        &self,
        change: impl FnOnce(&mut Settings, &mut Vec<Mutation>) -> Result<()>,
    ) -> Result<()> {
        self.live
            .client
            .change_servers(NETWORK, &self.settings, &self.db, change)
    }

    /// Switch to the user's own node, which must be quick whatever is going on.
    fn use_own_node(&self, node: &Server) {
        let start = Instant::now();
        self.change(|settings, update| settings.use_own_node(NETWORK, &node.url, update))
            .unwrap();
        assert!(start.elapsed() < PROMPTLY, "took {:?}", start.elapsed());
    }

    fn turn_connections_off(&self) -> Result<()> {
        self.change(|settings, update| {
            settings.set_electrum_enabled(NETWORK, ElectrumEnabled::None, update)
        })
    }

    /// What the next start of the app would load.
    fn config_after_restart(&self) -> ElectrumConfig {
        let mut db = self.db.lock().unwrap();
        Persisted::<Settings>::new(&mut *db, self.public.clone())
            .unwrap()
            .electrum_config(NETWORK)
    }

    /// Do everything in the app that wants a server, starting with opening a wallet.
    fn use_the_wallet(&self, probe: &[&Server]) {
        let client = &self.live.client;
        self.open_a_wallet();
        client.reconnect();
        let _ = client.connect_to(true);
        let _ = client.connect_to(false);
        for server in probe {
            let result = client.probe_electrum_server(&server.url).unwrap();
            assert!(matches!(result, ConnectionResult::Failed(_)), "{result:?}");
        }
        let _ = self.live.broadcast_within(Duration::from_secs(2));
        // Not waited for: it may take the whole fee timeout.
        let client = client.clone();
        let _ = in_background(move || client.estimate_fee([1]));
    }

    fn open_a_wallet(&self) {
        let key = MasterAppkey::derive_from_rootkey(Point::random(&mut rand::thread_rng()));
        let keychain = (key, BitcoinAccountKeychain::external());
        self.live.client.monitor_keychain(keychain, 0, vec![]);
    }

    fn wait_connected(&self, server: &Server) {
        self.live
            .wait_for(Duration::from_secs(2), "Connected", |status| {
                status.state == ChainStatusState::Connected
                    && [&status.primary_url, &status.backup_url][status.on_backup as usize]
                        == &server.url
            });
    }
}

/// Ends the workers of a thread scope when dropped, also when the test fails. The scope waits for
/// them, so without this a failed test would hang.
struct StopWorkers<'a> {
    app: &'a App,
    stop: &'a AtomicBool,
}

impl Drop for StopWorkers<'_> {
    fn drop(&mut self) {
        self.stop.store(true, Ordering::SeqCst);
        // Ends the fee requests, which nobody answers.
        let turn_off = || self.app.turn_connections_off();
        if std::thread::panicking() {
            // A second panic would abort the process and hide the first.
            let _ = catch_unwind(AssertUnwindSafe(turn_off));
        } else {
            turn_off().unwrap();
        }
    }
}

/// Rows of the settings table for `NETWORK`.
fn servers<'a>(primary: &'a Server, backup: &'a Server) -> Vec<(&'a str, &'a str)> {
    vec![
        ("electrum_server_signet", primary.url.as_str()),
        ("backup_electrum_server_signet", backup.url.as_str()),
    ]
}

fn quiet_trio() -> ((Server, Server, Server), Servers) {
    start_servers(|| async {
        (
            Server::quiet().await,
            Server::quiet().await,
            Server::quiet().await,
        )
    })
}

fn in_background<T: Send + 'static>(
    work: impl FnOnce() -> T + Send + 'static,
) -> std::sync::mpsc::Receiver<T> {
    let (tx, rx) = std::sync::mpsc::channel();
    std::thread::spawn(move || tx.send(work()));
    rx
}

#[test]
fn a_node_that_is_down_is_never_replaced() {
    let ((node, public, backup), _servers) = start_servers(|| async {
        (
            Server::down().await,
            Server::quiet().await,
            Server::quiet().await,
        )
    });
    let app = App::start(&servers(&public, &backup), &[&public, &backup]);
    app.use_own_node(&node);

    app.use_the_wallet(&[&public, &backup]);
    app.live
        .wait_for(Duration::from_secs(2), "Disconnected with a reason", |s| {
            s.state == ChainStatusState::Disconnected
                && s.mode == Some(ServerMode::OwnNode)
                && (s.primary_url.as_str(), s.backup_url.as_str()) == (node.url.as_str(), "")
                && s.problem.as_ref().is_some_and(|p| {
                    p.kind == ProblemKind::Unreachable
                        && p.text
                            .contains("may be stopped or still doing its first sync")
                })
        });
    // Past the first retry.
    std::thread::sleep(super::conn_loop::RECONNECT_DELAY + A_MOMENT);
    assert_eq!((public.accepted(), backup.accepted()), (0, 0));
    assert!(app.live.client.connect_to(true).is_err());
}

#[test]
fn a_node_that_ends_the_session_is_tried_again_and_nothing_else_is() {
    let ((node, public), _servers) = start_servers(|| async {
        let node = Server::spawn(|_, request| genesis_or(request, Answer::HangUp)).await;
        (node, Server::quiet().await)
    });
    let app = App::start(&servers(&public, &public), &[&public]);
    app.use_own_node(&node);
    app.open_a_wallet();
    node.wait_until("tried the node twice more", |node| node.accepted() >= 2);
    assert_eq!(public.accepted(), 0);
}

#[test]
fn the_app_starts_on_the_own_node_alone() {
    let ((node, public, _), _servers) = quiet_trio();
    let mut rows = servers(&node, &public);
    // As an older app version may leave it: it doesn't know the mode and lets the backup be
    // turned on.
    rows.extend([
        ("server_mode_signet", "own_node"),
        ("electrum_enabled_signet", "all"),
    ]);
    let app = App::start(&rows, &[&public]);
    app.live.client.reconnect();
    app.open_a_wallet();
    app.wait_connected(&node);
    app.use_the_wallet(&[&public]);
    std::thread::sleep(A_MOMENT);
    assert_eq!(public.accepted(), 0);
}

#[test]
fn an_unanswered_upgrade_question_keeps_everything_offline() {
    let ((node, public, _), _servers) = quiet_trio();
    let app = App::start(&servers(&node, &public), &[&public]);
    let held = ElectrumConfig::Held(HeldReason::UpgradeQuestion);

    app.use_the_wallet(&[&node, &public]);
    let fees = app.live.client.estimate_fee([1]).unwrap_err().to_string();
    assert!(fees.contains("until you choose"), "{fees}");
    for enabled in [ElectrumEnabled::None, ElectrumEnabled::PrimaryOnly] {
        app.change(|s, update| s.set_electrum_enabled(NETWORK, enabled, update))
            .unwrap_err();
    }
    std::thread::sleep(A_MOMENT);
    assert_eq!((node.accepted(), public.accepted()), (0, 0));
    app.live.wait_for(Duration::from_secs(1), "Held", |status| {
        status.held == Some(HeldReason::UpgradeQuestion) && status.mode.is_none()
    });
    assert_eq!(app.config_after_restart(), held, "the question was dropped");

    app.use_own_node(&node);
    app.wait_connected(&node);
    assert_eq!(public.accepted(), 0);
    assert_ne!(app.config_after_restart(), held, "the question comes back");
}

#[test]
fn keeping_the_public_backup_answers_the_question_once() {
    let ((node, public), _servers) =
        start_servers(|| async { (Server::down().await, Server::quiet().await) });
    let app = App::start(&servers(&node, &public), &[&public]);
    app.open_a_wallet();
    app.change(|s, update| s.keep_public_backup(NETWORK, update))
        .unwrap();
    app.wait_connected(&public);
    assert_eq!(app.config_after_restart().mode(), Some(ServerMode::Public));
}

#[test]
fn damaged_rows_keep_the_network_offline() {
    let ((node, public, backup), _servers) = quiet_trio();
    let cases: &[(&Server, Rows)] = &[
        (&public, &[("electrum_enabled_signet", "ALL")]),
        (&public, &[("server_mode_signet", "")]),
        (&public, &[("server_mode_signet", "own_node_v2")]),
        // An own node that is missing, unreadable or in truth a public server.
        (&public, &[("server_mode_signet", "own_node")]),
    ];
    for (primary, damage) in cases {
        let mut rows = servers(primary, &backup);
        rows.extend_from_slice(damage);
        let app = App::start(&rows, &[&public, &backup]);
        app.use_the_wallet(&[&public, &backup]);
        std::thread::sleep(A_MOMENT);
        assert_eq!(
            (public.accepted(), backup.accepted()),
            (0, 0),
            "{damage:?} was ignored"
        );
        let held = ElectrumConfig::Held(HeldReason::UnreadableSettings);
        assert_eq!(app.config_after_restart(), held);

        app.use_own_node(&node);
        app.wait_connected(&node);
        assert_eq!(
            app.config_after_restart().mode(),
            Some(ServerMode::OwnNode),
            "{damage:?} was not repaired"
        );
    }
}

#[test]
fn switching_leaves_a_live_session_and_a_stalled_connect() {
    let ((node, public, stalled), _servers) = start_servers(|| async {
        (
            Server::quiet().await,
            Server::quiet().await,
            Server::stalled().await,
        )
    });
    for old in [&public, &stalled] {
        let app = App::start(&servers(old, old), &[old]);
        app.open_a_wallet();
        old.wait_until("connected to the old server", |s| s.open() == 1);
        app.use_own_node(&node);
        app.wait_connected(&node);
        old.wait_until("closed", |s| s.open() == 0);
        std::thread::sleep(A_MOMENT);
        assert_eq!(old.accepted(), 1, "went back to the old server");
    }
}

/// A server that is synced up to `age` seconds ago.
async fn node_with_tip(age: Arc<AtomicUsize>) -> Server {
    Server::spawn(move |_, request| {
        genesis_or(
            request,
            if request.contains("headers.subscribe") {
                let age = age.load(Ordering::SeqCst) as u64;
                Answer::Result(tip(Duration::from_secs(age)))
            } else {
                Answer::Silence
            },
        )
    })
    .await
}

const THREE_HOURS: usize = 3 * 60 * 60;

/// A balance from a node that is still syncing is old, so "Connected" alone would mislead.
#[test]
fn a_session_says_while_the_own_node_is_still_syncing() {
    let age = Arc::new(AtomicUsize::new(THREE_HOURS));
    let (node, _servers) = start_servers({
        let age = age.clone();
        || node_with_tip(age)
    });
    let app = App::start(&[], &[]);
    app.use_own_node(&node);
    app.open_a_wallet();
    app.live
        .wait_for(Duration::from_secs(2), "syncing", |status| {
            status.state == ChainStatusState::Connected && status.syncing_at == Some(321)
        });
    age.store(60, Ordering::SeqCst);
    app.live
        .wait_for(Duration::from_secs(2), "synced", |status| {
            status.state == ChainStatusState::Connected && status.syncing_at.is_none()
        });
    assert_eq!(node.accepted(), 1, "the session was replaced");
}

/// Public servers are used as before. The same server as the user's own node is looked at, also
/// when the session goes on.
#[test]
fn only_the_own_node_is_asked_if_it_is_syncing() {
    let age = Arc::new(AtomicUsize::new(THREE_HOURS));
    let (server, _servers) = start_servers(|| node_with_tip(age));
    let app = App::start(&servers(&server, &server), &[]);
    app.open_a_wallet();
    app.wait_connected(&server);
    server.wait_until("subscribed", |s| s.requests("headers.subscribe") > 0);
    std::thread::sleep(3 * super::chain_sync::test::TIP_CHECK_DELAY);
    assert_eq!(server.requests("headers.subscribe"), 1, "the session's own");

    app.use_own_node(&server);
    let seen = app
        .live
        .statuses_until(Duration::from_secs(2), |s| s.syncing_at.is_some());
    assert!(seen
        .iter()
        .all(|s| s.mode == Some(ServerMode::OwnNode) || s.syncing_at.is_none()));
    assert_eq!(server.accepted(), 1);
}

/// What the user reads right after a switch is about the server they chose: never that the new
/// one is connected before it was dialed, or that it failed the way the old one did.
#[test]
fn a_switch_never_shows_the_old_servers_state_as_the_new_ones() {
    use ChainStatusState::{Connected, Connecting, Disconnected};
    let ((node, public, down), _servers) = start_servers(|| async {
        (
            Server::quiet().await,
            Server::quiet().await,
            Server::down().await,
        )
    });
    for (backup, before) in [(&public, Connected), (&down, Disconnected)] {
        let app = App::start(&servers(&down, backup), &[&public, &down]);
        app.open_a_wallet();
        app.live
            .wait_for(Duration::from_secs(2), "as before", |s| s.state == before);
        app.use_own_node(&node);
        let seen = app
            .live
            .statuses_until(Duration::from_secs(2), |s| s.state == Connected);
        let of_the_node = seen
            .iter()
            .filter(|status| status.mode == Some(ServerMode::OwnNode));
        let states: Vec<_> = of_the_node
            .map(|s| (s.state, s.on_backup, s.problem.is_some()))
            .collect();
        assert_eq!(
            states,
            [(Connecting, false, false), (Connected, false, false)],
            "{before:?}"
        );

        app.live.client.reconnect();
        let seen = app
            .live
            .statuses_until(Duration::from_secs(2), |s| s.state == Connected);
        assert!(seen.iter().all(|s| s.state != Disconnected), "{seen:?}");
    }
}

/// The wish for the other server after a failed session is about the servers of that time.
#[test]
fn a_failed_node_does_not_send_the_user_to_the_backup_first() {
    let ((node, public, backup), _servers) = start_servers(|| async {
        let node = Server::spawn(|_, request| genesis_or(request, Answer::HangUp)).await;
        (node, Server::quiet().await, Server::quiet().await)
    });
    let app = App::start(&[], &[&public, &backup]);
    app.use_own_node(&node);
    app.open_a_wallet();
    app.live
        .wait_for(Duration::from_secs(2), "Disconnected", |status| {
            status.state == ChainStatusState::Disconnected
        });
    app.change(|settings, update| {
        settings.use_public_servers(NETWORK, public.url.clone(), backup.url.clone(), update)
    })
    .unwrap();
    app.live
        .wait_for(Duration::from_secs(2), "Connected", |status| {
            status.mode == Some(ServerMode::Public) && status.state == ChainStatusState::Connected
        });
    assert_eq!((public.accepted(), backup.accepted()), (1, 0));
}

/// The user has just started the node with its index, and would otherwise wait for half a minute.
/// As above, from one pair of public servers to another.
#[test]
fn a_failed_primary_does_not_send_the_user_to_the_next_backup_first() {
    let ((failing, first, second), _servers) = start_servers(|| async {
        let failing = Server::spawn(|_, request| genesis_or(request, Answer::HangUp)).await;
        (failing, Server::quiet().await, Server::quiet().await)
    });
    let app = App::start(&servers(&failing, &failing), &[&failing]);
    app.open_a_wallet();
    app.live
        .wait_for(Duration::from_secs(2), "Disconnected", |status| {
            status.state == ChainStatusState::Disconnected
        });
    app.change(|settings, update| {
        settings.use_public_servers(NETWORK, first.url.clone(), second.url.clone(), update)
    })
    .unwrap();
    app.wait_connected(&first);
    assert_eq!(second.accepted(), 0);
}

/// A server without an address index, and another one.
fn server_without_index_and_backup() -> ((Server, Server), Servers) {
    start_servers(|| async {
        let server = Server::spawn(|_, request| {
            let scripthash = request.contains("blockchain.scripthash");
            let otherwise = match scripthash {
                true => Answer::Error("scripthash index disabled"),
                false => Answer::Silence,
            };
            genesis_or(request, otherwise)
        });
        (server.await, Server::quiet().await)
    })
}

/// A session goes on when only the mode changes. What comes after it goes by the new settings:
/// here a longer wait, since there is no backup any more.
#[test]
fn a_session_that_outlives_its_backup_is_not_tried_again_too_early() {
    let ((server, backup), _servers) = server_without_index_and_backup();
    let app = App::start(&servers(&server, &backup), &[]);
    app.live.client.start();
    app.wait_connected(&server);
    app.use_own_node(&server);
    app.open_a_wallet();
    app.live
        .wait_for(Duration::from_secs(2), "explained", |status| {
            status.problem.as_ref().map(|p| p.kind) == Some(ProblemKind::NotReady)
        });
    std::thread::sleep(super::conn_loop::RECONNECT_DELAY + A_MOMENT);
    assert_eq!(server.accepted(), 1, "tried again too early");
}

/// The other way round: there is a backup now, and it is next.
#[test]
fn a_session_that_got_a_backup_on_its_way_fails_over_to_it() {
    let ((server, backup), _servers) = server_without_index_and_backup();
    let app = App::start(&[], &[&backup]);
    app.use_own_node(&server);
    app.live.client.start();
    app.wait_connected(&server);
    app.change(|settings, update| {
        settings.use_public_servers(NETWORK, server.url.clone(), backup.url.clone(), update)
    })
    .unwrap();
    app.open_a_wallet();
    let within = super::conn_loop::RECONNECT_DELAY + PROMPTLY;
    assert!(
        backup.becomes(within, |backup| backup.accepted() == 1),
        "the backup was not tried"
    );
    assert_eq!(server.accepted(), 1, "the failed server was tried first");
}

/// Or the wallet would say for good what the node said last, or nothing.
#[test]
fn a_node_that_does_not_answer_about_its_tip_is_asked_again() {
    let (node, _servers) = start_servers(|| async {
        let asked = AtomicUsize::new(0);
        Server::spawn(move |_, request| {
            let is_tip = request.contains("headers.subscribe");
            // The first two are the session's own and the first look.
            let answered = is_tip && asked.fetch_add(1, Ordering::SeqCst) >= 2;
            let otherwise = match answered {
                true => Answer::Result(tip(Duration::from_secs(THREE_HOURS as u64))),
                false => Answer::Silence,
            };
            genesis_or(request, otherwise)
        })
        .await
    });
    let app = App::start(&[], &[]);
    app.use_own_node(&node);
    app.open_a_wallet();
    app.live
        .wait_for(Duration::from_secs(8), "syncing", |status| {
            status.syncing_at == Some(321)
        });
    assert_eq!(node.accepted(), 1, "the session was replaced");
}

#[test]
fn choosing_a_node_without_an_index_again_tries_it_at_once() {
    let (node, _servers) = start_servers(|| {
        node_answering(Duration::ZERO, || {
            Answer::Error("scripthash index disabled")
        })
    });
    let app = App::start(&[], &[]);
    app.use_own_node(&node);
    app.open_a_wallet();
    app.live
        .wait_for(Duration::from_secs(2), "Disconnected", |status| {
            status.state == ChainStatusState::Disconnected
        });
    app.use_own_node(&node);
    node.wait_until("tried again", |node| node.accepted() == 2);
}

/// The broadcast is stopped while it connects and while it waits for the answer. It is not sent
/// again to the new server either: the user has been told that it failed.
#[test]
fn switching_stops_a_broadcast() {
    for stall_at_connect in [true, false] {
        let ((node, public), _servers) = start_servers(move || async move {
            let public = Server::spawn(move |connection, request| {
                if connection > 0 && stall_at_connect {
                    return Answer::Silence;
                }
                genesis_or(request, Answer::Silence)
            });
            (Server::quiet().await, public.await)
        });
        let app = App::start(&servers(&public, &public), &[&public]);
        app.open_a_wallet();
        app.wait_connected(&public);

        let broadcast = in_background({
            let client = app.live.client.clone();
            move || client.broadcast(empty_transaction())
        });
        public.wait_until("started the broadcast", |public| {
            public.accepted() == 2
                && (stall_at_connect || public.requests("transaction.broadcast") == 1)
        });
        app.use_own_node(&node);
        let result = broadcast.recv_timeout(PROMPTLY).unwrap();
        let err = result.unwrap_err().to_string();
        assert!(err.contains("settings changed"), "{err}");
        public.wait_until("closed", |public| public.open() == 0);
        app.wait_connected(&node);
        std::thread::sleep(A_MOMENT);
        assert_eq!(public.accepted(), 2);
        assert_eq!(node.requests("transaction.broadcast"), 0);
    }
}

/// A refusal helps the user, but it is the server that words it.
#[test]
fn why_a_broadcast_was_refused_is_made_safe_to_show() {
    let (node, _servers) = start_servers(|| async {
        Server::spawn(|_, request| match request {
            _ if request.contains("transaction.broadcast") => {
                Answer::Error("fee too low\u{202e}\u{2028}")
            }
            _ => genesis_or(request, Answer::Silence),
        })
        .await
    });
    let app = App::start(&[], &[]);
    app.use_own_node(&node);
    app.open_a_wallet();
    app.wait_connected(&node);
    let result = app.live.broadcast_within(Duration::from_secs(2));
    let err = format!("{:#}", result.unwrap_err());
    assert!(err.contains("fee too low"), "{err}");
    assert!(!err.contains(['\u{202e}', '\u{2028}']), "{err:?}");
}

#[test]
fn switching_stops_a_probe() {
    let ((node, public), _servers) =
        start_servers(|| async { (Server::quiet().await, Server::stalled().await) });
    let app = App::start(&[("electrum_enabled_signet", "none")], &[&public]);
    let probe = in_background({
        let (client, url) = (app.live.client.clone(), public.url.clone());
        move || client.probe_electrum_server(&url).unwrap()
    });
    public.wait_until("probed", |public| public.open() == 1);
    app.use_own_node(&node);
    let result = probe.recv_timeout(PROMPTLY).unwrap();
    assert!(matches!(result, ConnectionResult::Failed(_)), "{result:?}");
    public.wait_until("closed", |public| public.open() == 0);
    assert_eq!(public.accepted(), 1);
}

/// A caller waiting for fee rates is told, both when its server is left for one that is down and
/// when connections are turned off. Asking with no server allowed fails at once.
#[test]
fn a_fee_request_never_waits_for_a_server_that_is_gone() {
    let ((node, public), _servers) =
        start_servers(|| async { (Server::down().await, Server::quiet().await) });
    let app = App::start(&servers(&public, &public), &[&public]);
    let ask = || {
        let client = app.live.client.clone();
        in_background(move || client.estimate_fee([1, 2, 3]))
    };

    let waiting = ask();
    public.wait_until("asked", |public| public.requests("estimatefee") > 0);
    app.use_own_node(&node);
    waiting.recv_timeout(PROMPTLY).unwrap().unwrap_err();

    let waiting = ask();
    std::thread::sleep(A_MOMENT);
    app.turn_connections_off().unwrap();
    waiting.recv_timeout(PROMPTLY).unwrap().unwrap_err();
    ask().recv_timeout(PROMPTLY).unwrap().unwrap_err();
}

#[test]
fn a_switch_returns_only_when_the_old_connections_are_closed() {
    let ((node, public, _), _servers) = quiet_trio();
    let app = App::start(&[], &[&public]);
    let old_connection = app.live.client.gate.to_test(&public.url, |_| true);
    let (returned, on_return) = std::sync::mpsc::channel();
    std::thread::scope(|scope| {
        let (client, settings, db) = (&app.live.client, &app.settings, &app.db);
        scope.spawn(move || {
            let change =
                |s: &mut Settings, update: &mut _| s.use_own_node(NETWORK, &node.url, update);
            client
                .change_servers(NETWORK, settings, db, change)
                .unwrap();
            returned.send(()).unwrap();
        });
        let early = on_return.recv_timeout(A_MOMENT);
        drop(old_connection);
        assert!(early.is_err(), "returned with a connection still open");
        on_return.recv_timeout(PROMPTLY).unwrap();
    });
}

/// Races every kind of request against many switches. After each switch to the own node the
/// public server must have no connection left and get no new one, however short.
#[test]
fn no_request_slips_past_a_switch() {
    let ((node, public, other), _servers) = start_servers(|| async {
        let other = node_answering(Duration::ZERO, || Answer::Result("[]".into()));
        (Server::quiet().await, Server::quiet().await, other.await)
    });
    let app = App::start(&servers(&public, &public), &[&public]);
    app.open_a_wallet();
    let candidate = app.public.own_node(&other.url).unwrap();
    let stop = AtomicBool::new(false);
    std::thread::scope(|scope| {
        let stop_workers = StopWorkers {
            app: &app,
            stop: &stop,
        };
        for worker in 0..14 {
            let (client, stop) = (app.live.client.clone(), &stop);
            let (url, candidate) = (&public.url, &candidate);
            scope.spawn(move || {
                while !stop.load(Ordering::SeqCst) {
                    match worker % 7 {
                        0 => drop(client.probe_electrum_server(url)),
                        1 => drop(client.connect_to(true)),
                        2 => client.reconnect(),
                        3 => drop(client.broadcast(empty_transaction())),
                        4 => drop(client.estimate_fee([1])),
                        5 => drop(client.test_own_node(candidate)),
                        _ => drop(client.check_nodes([candidate.clone()])),
                    }
                    // A broadcast needs a session that is left alone for a moment.
                    let replaces_the_session = matches!(worker % 7, 1 | 2);
                    let pause = if replaces_the_session { 20_000 } else { 300 };
                    std::thread::sleep(Duration::from_micros(pause));
                }
            });
        }
        let slipped = (0..25).find_map(|_| {
            app.use_own_node(&node);
            let switched = public.mark();
            std::thread::sleep(Duration::from_millis(20));
            let later = public.mark() - switched - 1;
            let all_closed = public.becomes(PROMPTLY, |public| public.open() == 0);
            app.change(|s, update| {
                s.use_public_servers(NETWORK, public.url.clone(), public.url.clone(), update)
            })
            .unwrap();
            std::thread::sleep(Duration::from_millis(15));
            (later != 0 || !all_closed).then_some((later, all_closed))
        });
        app.use_own_node(&node);
        drop(stop_workers);
        assert_eq!(slipped, None, "(connections after a switch, all closed)");
    });
    public.wait_until("closed", |public| public.open() == 0);
    assert!(public.accepted() > 75, "the public server was hardly used");
    for method in ["transaction.broadcast", "estimatefee"] {
        assert!(public.requests(method) > 0, "{method} never raced a switch");
    }
    assert!(other.accepted() > 25, "no other node was tested");
}

#[test]
fn a_failed_write_keeps_the_connection_and_the_settings() {
    let ((node, public, _), _servers) = quiet_trio();
    let app = App::start(&servers(&public, &public), &[&public]);
    app.open_a_wallet();
    app.wait_connected(&public);
    let before = app.config_after_restart();
    let trigger = "CREATE TRIGGER full BEFORE INSERT ON fs_app_global_settings \
         WHEN NEW.key = 'electrum_enabled_signet' BEGIN SELECT RAISE(ABORT, 'disk full'); END";
    app.db.lock().unwrap().execute_batch(trigger).unwrap();

    app.change(|settings, update| settings.use_own_node(NETWORK, &node.url, update))
        .unwrap_err();
    assert_eq!(app.config_after_restart(), before, "half was saved");
    let in_memory = app.settings.lock().unwrap().electrum_config(NETWORK);
    assert_eq!(in_memory, before, "memory moved on without the database");
    assert_eq!((public.open(), node.accepted()), (1, 0));
}

/// `bdk_electrum_streaming` ends the session on any error answer. Without the longer wait, the
/// app would send all the wallet's script hashes again every two seconds.
#[test]
fn a_node_without_an_address_index_is_explained_and_left_alone() {
    for (message, expected) in [
        ("scripthash index disabled", "--sh-index"),
        ("scripthash index rebuilding", "building its address index"),
        ("scripthash index updating", "building its address index"),
    ] {
        let ((node, public), _servers) = start_servers(move || async move {
            let node = Server::spawn(move |_, request| {
                let scripthash = request.contains("blockchain.scripthash");
                let otherwise = match scripthash {
                    true => Answer::Error(message),
                    false => Answer::Silence,
                };
                genesis_or(request, otherwise)
            });
            (node.await, Server::quiet().await)
        });
        let app = App::start(&[], &[&public]);
        app.use_own_node(&node);
        app.open_a_wallet();
        app.live
            .wait_for(Duration::from_secs(2), "explained", |status| {
                status.state == ChainStatusState::Disconnected
                    && status.problem.as_ref().is_some_and(|p| {
                        p.kind == ProblemKind::NotReady && p.text.contains(expected)
                    })
            });
        if expected == "--sh-index" {
            std::thread::sleep(super::conn_loop::RECONNECT_DELAY + A_MOMENT);
        }
        assert_eq!(node.accepted(), 1, "tried again at once");
    }
}

fn tip(age: Duration) -> String {
    let now = SystemTime::now().duration_since(UNIX_EPOCH).unwrap();
    let mut header = genesis_block(NETWORK).header;
    header.time = (now - age).as_secs() as u32;
    let hex = serialize_hex(&header);
    format!("{{\"height\":321,\"hex\":\"{hex}\"}}")
}

/// A node that answers everything, with a tip of `tip_age` and `history` for the script hash.
async fn node_answering(tip_age: Duration, history: fn() -> Answer) -> Server {
    Server::spawn(move |_, request| {
        genesis_or(
            request,
            if request.contains("server.version") {
                let name = "x".repeat(5000);
                Answer::Result(format!("[\"rbitcoin\\n\\u202e {name}\",\"1.4\"]"))
            } else if request.contains("headers.subscribe") {
                Answer::Result(tip(tip_age))
            } else {
                history()
            },
        )
    })
    .await
}

fn test_node(app: &App, node: &Server) -> NodeCheck {
    let node = app.public.own_node(&node.url).unwrap();
    app.live.client.test_own_node(&node).unwrap()
}

#[test]
fn testing_a_node_says_what_is_wrong_with_it() {
    const MINUTE: Duration = Duration::from_secs(60);
    let no_history = || Answer::Result("[]".into());
    let ((ready, syncing, no_index, busy, other, down), _servers) =
        start_servers(move || async move {
            (
                node_answering(100 * MINUTE, no_history).await,
                node_answering(130 * MINUTE, no_history).await,
                node_answering(MINUTE, || Answer::Error("scripthash index disabled")).await,
                node_answering(MINUTE, || Answer::Error("scripthash index updating")).await,
                Server::spawn(|_, _| {
                    let header = serialize_hex(&genesis_block(Network::Bitcoin).header);
                    Answer::Result(format!("\"{header}\""))
                })
                .await,
                Server::down().await,
            )
        });
    // Held, so this also shows that a candidate can be tested before the question is answered.
    let app = App::start(&servers(&down, &other), &[&other]);

    match test_node(&app, &ready) {
        NodeCheck::Ready { software, height } => {
            assert_eq!(height, 321);
            assert!(software.starts_with("rbitcoin x"), "{software}");
            assert!(software.chars().count() <= 201, "{}", software.len());
        }
        check => panic!("{check:?}"),
    }
    let check = test_node(&app, &syncing);
    assert!(
        matches!(check, NodeCheck::Syncing { height: 321, .. }),
        "{check:?}"
    );
    let check = test_node(&app, &no_index);
    assert!(matches!(check, NodeCheck::MissingAddressIndex), "{check:?}");
    let check = test_node(&app, &busy);
    assert!(matches!(check, NodeCheck::IndexBusy), "{check:?}");
    match test_node(&app, &down) {
        NodeCheck::Failed(why) => assert!(why.contains("first sync"), "{why}"),
        check => panic!("{check:?}"),
    }
    assert_eq!(ready.accepted(), 1, "the check needs one connection");

    assert!(app.public.own_node(&other.url).is_err());
    let app = App::start(&[], &[]);
    let check = test_node(&app, &other);
    assert!(matches!(check, NodeCheck::WrongNetwork), "{check:?}");
}

/// The setup screen's test of another node is stopped too: once a node is chosen, no other
/// server is connected to.
#[test]
fn switching_stops_the_test_of_another_node() {
    let ((node, other), _servers) =
        start_servers(|| async { (Server::quiet().await, Server::stalled().await) });
    let app = App::start(&[], &[&other]);
    let candidate = PublicServers::for_test(&[]).own_node(&other.url).unwrap();
    let test = in_background({
        let client = app.live.client.clone();
        move || client.test_own_node(&candidate).unwrap()
    });
    other.wait_until("tested", |other| other.open() == 1);
    app.use_own_node(&node);
    let check = test.recv_timeout(PROMPTLY).unwrap();
    assert!(matches!(check, NodeCheck::Failed(_)), "{check:?}");
    other.wait_until("closed", |other| other.open() == 0);
}

/// Also when the settings stay as they are, since the caller is promised that nothing else is
/// connected to. The session with the node itself goes on.
#[test]
fn choosing_the_same_node_again_stops_the_test_of_another() {
    let ((node, other), _servers) =
        start_servers(|| async { (Server::quiet().await, Server::stalled().await) });
    let app = App::start(&[], &[]);
    app.use_own_node(&node);
    app.open_a_wallet();
    app.wait_connected(&node);
    let candidate = app.public.own_node(&other.url).unwrap();
    let test = in_background({
        let client = app.live.client.clone();
        move || client.test_own_node(&candidate).unwrap()
    });
    other.wait_until("tested", |other| other.open() == 1);
    app.use_own_node(&node);
    let check = test.recv_timeout(PROMPTLY).unwrap();
    assert!(matches!(check, NodeCheck::Failed(_)), "{check:?}");
    other.wait_until("closed", |other| other.open() == 0);
    std::thread::sleep(A_MOMENT);
    assert_eq!((node.open(), node.accepted()), (1, 1), "the session ended");
}

/// Finds the nodes that answer without waiting for the one that doesn't, whatever the settings
/// say, and asks them nothing about a wallet.
#[test]
fn finding_nodes_is_quick_and_tells_them_nothing() {
    let ((ready, no_index, stalled, down), _servers) = start_servers(|| async {
        let ready = node_answering(Duration::ZERO, || Answer::Result("[]".into()));
        let no_index = node_answering(Duration::ZERO, || {
            Answer::Error("scripthash index disabled")
        });
        (
            ready.await,
            no_index.await,
            Server::stalled().await,
            Server::down().await,
        )
    });
    let damaged: Rows = &[("server_mode_signet", "damaged")];
    for rows in [&[], damaged] {
        let app = App::start(rows, &[]);
        let nodes = [&stalled, &ready, &down, &no_index]
            .map(|server| app.public.own_node(&server.url).unwrap());
        let start = Instant::now();
        let found = app.live.client.check_nodes(nodes).unwrap();
        assert!(start.elapsed() < Duration::from_millis(1400));
        let found: Vec<_> = found.iter().map(|f| (f.url.as_str(), &f.check)).collect();
        assert!(
            matches!(
                found[..],
                [
                    (first, NodeCheck::Ready { height: 321, .. }),
                    (second, NodeCheck::MissingAddressIndex),
                ] if first == ready.url && second == no_index.url
            ),
            "{found:?}"
        );
        assert_eq!(
            app.config_after_restart().mode().is_none(),
            !rows.is_empty()
        );
    }
    stalled.wait_until("closed", |server| server.open() == 0);
    let asked = ready.requests.lock().unwrap();
    assert_eq!(asked.len(), 2 * 4, "{asked:?}");
}

#[test]
fn switching_stops_the_search_for_nodes() {
    let ((node, other), _servers) =
        start_servers(|| async { (Server::quiet().await, Server::stalled().await) });
    let app = App::start(&[], &[]);
    let search = in_background({
        let (client, other) = (app.live.client.clone(), app.public.own_node(&other.url));
        move || client.check_nodes(vec![other.unwrap()])
    });
    other.wait_until("asked", |other| other.open() == 1);
    app.use_own_node(&node);
    search.recv_timeout(PROMPTLY).unwrap().unwrap_err();
    other.wait_until("closed", |other| other.open() == 0);
}
