//! The connection loop: keeps a session to the preferred enabled Electrum server.
//!
//! Its only input is the [`Desired`] watch. Every await below is that watch, or is raced against
//! it, or ends when it says the session is no longer wanted, so whatever the loop is doing, a
//! change of mind reaches it. Nothing else talks to the loop: probing a server, trusting a
//! certificate and installing the status sink are done by the caller against shared state.
use anyhow::anyhow;
use bdk_chain::bitcoin::BlockHash;
use bdk_electrum_streaming::{
    electrum_streaming_client::request, AsyncReceiver, AsyncState, Update,
};
use futures::{channel::mpsc, pin_mut, select, select_biased, Future, FutureExt};
use std::{convert::Infallible, io::ErrorKind, time::Duration};
use tokio::sync::watch;
use tokio_util::compat::{TokioAsyncReadCompatExt, TokioAsyncWriteCompatExt};

use crate::settings::ServerMode;

use super::{
    chain_sync::{Desired, KeychainClient, ReconnectRequest},
    node_check,
    server_config::{ElectrumConfig, Server},
    server_gate::{Gate, Lease},
    status_tracker::{ConnPhase, SharedStatus},
    tofu::{connection::Conn, trusted_certs::TrustStore, verifier::TofuError},
    wallet::KeychainId,
};

pub(super) const CONNECT_TIMEOUT: Duration = Duration::from_secs(5);
pub(super) const RECONNECT_DELAY: Duration = Duration::from_secs(2);
/// Before trying again when our only server has no usable address index. Only the user, or some
/// minutes of work by the node, can change that.
const INDEX_RETRY_DELAY: Duration = Duration::from_secs(30);
const PING_DELAY: Duration = Duration::from_secs(21);
const PING_TIMEOUT: Duration = Duration::from_secs(3);

/// A connection the loop is using or about to use.
struct Session {
    conn: Conn,
    server: Server,
    /// Last, so that it is dropped after the connection.
    lease: Lease,
}

pub(super) fn connection_error(err: TofuError) -> anyhow::Error {
    match err {
        TofuError::Other(err) => err,
        TofuError::NotTrusted(_) => anyhow!(err.to_string()),
    }
}

enum Raced<T> {
    Done(T),
    Changed,
    Closed,
}

async fn unless_desired_changes<T>(
    desired: &mut watch::Receiver<Desired>,
    fut: impl Future<Output = T>,
) -> Raced<T> {
    let fut = fut.fuse();
    pin_mut!(fut);
    select_biased! {
        res = desired.changed().fuse() => match res {
            Ok(()) => Raced::Changed,
            Err(_) => Raced::Closed,
        },
        out = fut => Raced::Done(out),
    }
}

enum SessionEnd {
    /// The server stopped serving us after a good connect; prefer the other one next.
    Failed(anyhow::Error),
    NoLongerWanted,
    Closed,
}

pub(super) struct ConnLoop {
    pub(super) genesis_hash: BlockHash,
    pub(super) desired: watch::Receiver<Desired>,
    pub(super) gate: Gate,
    pub(super) status: SharedStatus,
    pub(super) trust: TrustStore,
    pub(super) tip_check_delay: Duration,
    pub(super) client: KeychainClient,
    pub(super) client_recv: AsyncReceiver<KeychainId>,
    pub(super) update_sender: mpsc::UnboundedSender<Update<KeychainId>>,
    pub(super) electrum_state: AsyncState<KeychainId>,
}

impl ConnLoop {
    /// Runs until every `ChainClient` is gone.
    pub(super) async fn run(mut self) {
        let mut prefer_backup = false;
        let mut generation = ReconnectRequest::default().generation;
        let mut servers = vec![];
        loop {
            let desired = self.desired.borrow_and_update().clone();
            if desired.config.servers() != servers {
                servers = desired.config.servers();
                prefer_backup = false;
            }
            if desired.reconnect.generation != generation {
                generation = desired.reconnect.generation;
                if let Some(backup) = desired.reconnect.prefer_backup {
                    prefer_backup = backup;
                }
            }

            if !desired.should_connect() {
                self.status.set_phase(ConnPhase::Idle);
                if self.desired.changed().await.is_err() {
                    return;
                }
                continue;
            }

            let attempt = try_connect(
                self.genesis_hash,
                &desired.config,
                std::mem::take(&mut prefer_backup),
                &self.gate,
                &self.trust,
                &self.status,
            );
            let session = match unless_desired_changes(&mut self.desired, attempt).await {
                Raced::Done(Ok(session)) => session,
                Raced::Done(Err(err)) => {
                    if self.back_off(err).await.is_err() {
                        return;
                    }
                    continue;
                }
                Raced::Changed => continue,
                Raced::Closed => return,
            };

            let server = session.server.clone();
            match self.serve(session, generation).await {
                SessionEnd::Closed => return,
                SessionEnd::NoLongerWanted => {}
                SessionEnd::Failed(err) => {
                    // The session may have outlived the settings it was opened under.
                    servers = self.desired.borrow().config.servers();
                    prefer_backup = servers.len() > 1 && servers[0] == server;
                    if self.back_off(err).await.is_err() {
                        return;
                    }
                }
            }
        }
    }

    async fn back_off(&mut self, err: anyhow::Error) -> Result<(), ()> {
        let config = self.desired.borrow().config.clone();
        let own_node = config.mode() == Some(ServerMode::OwnNode);
        self.status
            .set_disconnected(config.mode(), Some(node_check::problem(&err, own_node)));
        let no_index = node_check::index_problem(&err).is_some();
        let delay = if no_index && config.servers().len() == 1 {
            INDEX_RETRY_DELAY
        } else {
            RECONNECT_DELAY
        };
        match unless_desired_changes(&mut self.desired, tokio::time::sleep(delay)).await {
            Raced::Closed => Err(()),
            Raced::Done(()) | Raced::Changed => Ok(()),
        }
    }

    async fn serve(&mut self, session: Session, generation: u64) -> SessionEnd {
        let Session {
            mut conn,
            server,
            lease,
        } = session;
        let Self {
            desired,
            status,
            client,
            client_recv,
            electrum_state,
            update_sender,
            genesis_hash,
            tip_check_delay,
            ..
        } = self;

        let end = {
            let session =
                run_connection(&mut conn, electrum_state, client_recv, update_sender).fuse();
            let keepalive = keepalive(client).fuse();
            let syncing = watch_syncing(
                client,
                desired.clone(),
                status,
                *genesis_hash,
                *tip_check_delay,
            )
            .fuse();
            let reconnect = desired
                .wait_for(|d| d.reconnect.generation != generation)
                .map(|res| res.is_ok())
                .fuse();
            let withdrawn = lease.withdrawn().fuse();
            pin_mut!(session, keepalive, syncing, reconnect, withdrawn);
            select_biased! {
                _ = withdrawn => {
                    tracing::info!(url = server.url, "Leaving the server: no longer allowed");
                    SessionEnd::NoLongerWanted
                },
                still_open = reconnect => if still_open {
                    tracing::info!(url = server.url, "Leaving the server to reconnect");
                    SessionEnd::NoLongerWanted
                } else {
                    SessionEnd::Closed
                },
                err = keepalive => {
                    tracing::error!(error = format!("{err:#}"), "Failed to keep connection alive");
                    SessionEnd::Failed(err)
                },
                never = syncing => match never {},
                err = session => {
                    tracing::warn!(error = format!("{err:#}"), "Connection service failed");
                    SessionEnd::Failed(err)
                },
            }
        };

        // Dropped rather than shut down: a TLS close can stall on a peer that stops reading,
        // and nothing may stand between the loop and the watch.
        drop(conn);
        if matches!(end, SessionEnd::NoLongerWanted) {
            status.set_phase(ConnPhase::Idle);
        }
        // Only now may whoever withdrew the lease go on: the status has left the server too.
        drop(lease);
        end
    }
}

/// Connect to the first allowed server that answers, or fail with what the last one tried said.
async fn try_connect(
    genesis_hash: BlockHash,
    config: &ElectrumConfig,
    prefer_backup: bool,
    gate: &Gate,
    trust: &TrustStore,
    status: &SharedStatus,
) -> anyhow::Result<Session> {
    let mut servers = config.servers();
    if prefer_backup {
        servers.sort_by_key(|server| !server.on_backup);
    }
    let certificates = trust.snapshot();
    let mut last_err = anyhow!("no server may be used");

    for server in servers {
        // `config` may be out of date by now. The gate knows the settings of this moment.
        let Some(lease) = gate.to_use(&server) else {
            continue;
        };
        let url = &server.url;
        status.set_phase(ConnPhase::Connecting(server.clone()));
        tracing::info!("Connecting to {}.", url);

        match lease.connect(genesis_hash, &certificates).await {
            Ok(conn) => {
                status.set_phase(ConnPhase::Connected {
                    server: server.clone(),
                    syncing_at: None,
                });
                tracing::info!("Connection established with {}.", url);
                return Ok(Session {
                    conn,
                    server,
                    lease,
                });
            }
            Err(err) => {
                last_err = connection_error(err);
                tracing::error!(err = format!("{last_err:#}"), url, "failed to connect");
            }
        }
    }

    tracing::error!("Failed to connect to all Electrum servers");
    Err(last_err)
}

/// Keep the status up to date on whether the user's own node is still syncing. Until it is not,
/// the balance it gives is an old one. Public servers are not asked.
async fn watch_syncing(
    client: &KeychainClient,
    mut desired: watch::Receiver<Desired>,
    status: &SharedStatus,
    genesis_hash: BlockHash,
    delay: Duration,
) -> Infallible {
    loop {
        let mode = desired.borrow_and_update().config.mode();
        if mode != Some(ServerMode::OwnNode) {
            status.set_syncing(None);
        } else {
            let answer = client.send_request(request::HeadersSubscribe);
            // Without an answer, what the node said last stays.
            if let Ok(Ok(tip)) = tokio::time::timeout(node_check::CHECK_TIMEOUT, answer).await {
                let is_syncing = node_check::is_stale(tip.header.time, genesis_hash);
                status.set_syncing(is_syncing.then_some(tip.height));
            }
        }
        // The session may outlive a change of mode, which is a reason to look again at once.
        if let Ok(Err(_)) = tokio::time::timeout(delay, desired.changed()).await {
            // The app is closing.
            std::future::pending::<()>().await;
        }
    }
}

/// The error of a session that ended because of the connection.
fn lost(kind: ErrorKind, what: &'static str) -> anyhow::Error {
    std::io::Error::new(kind, what).into()
}

async fn keepalive(client: &KeychainClient) -> anyhow::Error {
    loop {
        tokio::time::sleep(PING_DELAY).await;

        let req_fut = client.send_request(request::Ping).fuse();
        let req_timeout_fut = tokio::time::sleep(PING_TIMEOUT).fuse();
        pin_mut!(req_fut);
        pin_mut!(req_timeout_fut);
        select! {
            result = req_fut => {
                if let Err(err) = result {
                    return err;
                }
                tracing::trace!("Received pong from server");
            },
            _ = req_timeout_fut => {
                return lost(ErrorKind::TimedOut, "Timeout waiting for pong");
            },
        }
    }
}

/// Every end is a failure: the loop holds a `KeychainClient`, so the request channel outlives
/// the session, and the only other end is the server closing it.
async fn run_connection(
    conn: &mut Conn,
    state: &mut AsyncState<KeychainId>,
    client_recv: &mut AsyncReceiver<KeychainId>,
    update_sender: &mut mpsc::UnboundedSender<Update<KeychainId>>,
) -> anyhow::Error {
    let conn_result = match conn {
        Conn::Tcp((read_half, write_half)) => {
            bdk_electrum_streaming::run_async(
                state,
                update_sender,
                client_recv,
                read_half.compat(),
                write_half.compat_write(),
            )
            .await
        }
        Conn::Ssl((read_half, write_half)) => {
            bdk_electrum_streaming::run_async(
                state,
                update_sender,
                client_recv,
                read_half.compat(),
                write_half.compat_write(),
            )
            .await
        }
    };
    match conn_result {
        Ok(()) => lost(
            ErrorKind::ConnectionAborted,
            "the server closed the session",
        ),
        Err(err) => err,
    }
}

#[cfg(test)]
pub(crate) mod tests {
    use super::*;
    use crate::bitcoin::tofu::trusted_certs::TrustedCertificates;
    use crate::bitcoin::tofu::verifier::UntrustedCertificate;
    use crate::persist::Persisted;
    use crate::settings::ElectrumEnabled;
    use bdk_chain::bitcoin::{consensus, constants, params::Params, Network};
    use std::sync::{
        atomic::{AtomicUsize, Ordering},
        Arc, Mutex,
    };
    use std::time::Instant;
    use tokio::io::{AsyncRead, AsyncReadExt, AsyncWrite, AsyncWriteExt};
    use tokio::net::TcpListener;

    #[test]
    fn ordinary_connection_errors_include_their_cause_chain() {
        let err =
            anyhow::Error::msg("Connection refused").context("connecting to tcp://127.0.0.1:1");
        let err = TofuError::Other(err);

        assert_eq!(
            format!("{:#}", connection_error(err)),
            "connecting to tcp://127.0.0.1:1: Connection refused"
        );
    }

    #[test]
    fn trust_decision_errors_keep_their_specialized_message() {
        let err = TofuError::NotTrusted(Box::new(UntrustedCertificate {
            fingerprint: "00".into(),
            server_url: "ssl://electrum.example:50002".into(),
            is_changed: false,
            old_fingerprint: None,
            certificate_der: vec![],
            valid_for_names: None,
        }));

        assert_eq!(
            format!("{:#}", connection_error(err)),
            "Untrusted certificate for ssl://electrum.example:50002"
        );
    }

    pub(crate) fn signet_genesis() -> BlockHash {
        constants::genesis_block(Params::new(Network::Signet)).block_hash()
    }

    pub(crate) fn signet_trust_store() -> TrustStore {
        signet_trust_store_in(&mut rusqlite::Connection::open_in_memory().unwrap())
    }

    pub(crate) fn signet_trust_store_in(db: &mut rusqlite::Connection) -> TrustStore {
        TrustStore::new(Persisted::<TrustedCertificates>::new(db, Network::Signet).unwrap())
    }

    /// A self-signed certificate for localhost, 127.0.0.1 and ::1, and its key.
    pub(crate) fn loopback_certificate() -> (
        rustls_pki_types::CertificateDer<'static>,
        rustls_pki_types::PrivateKeyDer<'static>,
    ) {
        const CERTIFICATE: &[u8] = include_bytes!("../../tests/certs/loopback.der");
        const KEY: &[u8] = include_bytes!("../../tests/certs/loopback.key.der");
        (CERTIFICATE.into(), KEY.try_into().unwrap())
    }

    /// A url that always refuses fast (a port we bound then immediately freed).
    pub(crate) async fn refused_url() -> String {
        let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
        let addr = listener.local_addr().unwrap();
        drop(listener);
        format!("tcp://{addr}")
    }

    /// A server that accepts connections and never replies, so connecting to it takes the whole
    /// `CONNECT_TIMEOUT`.
    pub(crate) async fn spawn_hanging_server() -> String {
        let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
        let addr = listener.local_addr().unwrap();
        tokio::spawn(async move {
            let mut held = Vec::new();
            while let Ok((sock, _)) = listener.accept().await {
                held.push(sock);
            }
        });
        format!("tcp://{addr}")
    }

    /// A fake signet electrum server that passes the connectivity check and then holds the
    /// connection open, answering nothing else. Returns its url and how many connections it has
    /// accepted.
    pub(crate) async fn spawn_counting_signet_server() -> (String, Arc<AtomicUsize>) {
        let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
        let addr = listener.local_addr().unwrap();
        let accepted = Arc::new(AtomicUsize::new(0));
        tokio::spawn({
            let accepted = accepted.clone();
            async move {
                while let Ok((mut sock, _)) = listener.accept().await {
                    accepted.fetch_add(1, Ordering::SeqCst);
                    tokio::spawn(async move {
                        if !answer_the_connectivity_check(&mut sock).await {
                            return;
                        }
                        let mut sink = [0u8; 1024];
                        while let Ok(n) = sock.read(&mut sink).await {
                            if n == 0 {
                                return;
                            }
                        }
                    });
                }
            }
        });
        (format!("tcp://{addr}"), accepted)
    }

    /// A fake signet electrum server that passes the connectivity check and then closes the
    /// connection. Returns its url and when it accepted each connection.
    pub(crate) async fn spawn_closing_signet_server() -> (String, Arc<Mutex<Vec<Instant>>>) {
        let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
        let addr = listener.local_addr().unwrap();
        let accepted = Arc::new(Mutex::new(Vec::new()));
        tokio::spawn({
            let accepted = accepted.clone();
            async move {
                while let Ok((mut sock, _)) = listener.accept().await {
                    accepted.lock().unwrap().push(Instant::now());
                    tokio::spawn(async move {
                        answer_the_connectivity_check(&mut sock).await;
                    });
                }
            }
        });
        (format!("tcp://{addr}"), accepted)
    }

    /// A fake signet electrum server that passes the connectivity check, holds the session open,
    /// and accepts every broadcast. Returns its url and the broadcast requests it has received.
    pub(crate) async fn spawn_broadcast_recording_signet_server(
    ) -> (String, Arc<Mutex<Vec<String>>>) {
        let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
        let addr = listener.local_addr().unwrap();
        let broadcasts = Arc::new(Mutex::new(Vec::new()));
        tokio::spawn({
            let broadcasts = broadcasts.clone();
            async move {
                while let Ok((mut sock, _)) = listener.accept().await {
                    let broadcasts = broadcasts.clone();
                    tokio::spawn(async move {
                        while let Some((req, id)) = read_request(&mut sock).await {
                            let result = if req.contains("blockchain.block.header") {
                                format!("\"{}\"", signet_genesis_header_hex())
                            } else if req.contains("blockchain.transaction.broadcast") {
                                broadcasts.lock().unwrap().push(req);
                                format!("\"{}\"", "00".repeat(32))
                            } else {
                                continue;
                            };
                            if !reply(&mut sock, &id, &result).await {
                                return;
                            }
                        }
                    });
                }
            }
        });
        (format!("tcp://{addr}"), broadcasts)
    }

    async fn answer_the_connectivity_check(sock: &mut tokio::net::TcpStream) -> bool {
        let Some((_, id)) = read_request(sock).await else {
            return false;
        };
        reply(sock, &id, &format!("\"{}\"", signet_genesis_header_hex())).await
    }

    pub(crate) fn signet_genesis_header_hex() -> String {
        consensus::encode::serialize_hex(
            &constants::genesis_block(Params::new(Network::Signet)).header,
        )
    }

    pub(crate) async fn read_request(
        sock: &mut (impl AsyncRead + Unpin),
    ) -> Option<(String, String)> {
        let mut buf = Vec::new();
        let mut b = [0u8; 1];
        loop {
            match sock.read(&mut b).await {
                Ok(0) | Err(_) => return None,
                Ok(_) => {}
            }
            if b[0] == b'\n' {
                break;
            }
            buf.push(b[0]);
        }
        let req = String::from_utf8_lossy(&buf).into_owned();
        let id = req
            .split("\"id\":")
            .nth(1)
            .and_then(|t| {
                t.trim_start()
                    .split(|c: char| !c.is_ascii_digit())
                    .find(|s| !s.is_empty())
            })
            .unwrap_or("0")
            .to_string();
        Some((req, id))
    }

    pub(crate) async fn reply(
        sock: &mut (impl AsyncWrite + Unpin),
        id: &str,
        result: &str,
    ) -> bool {
        let resp = format!("{{\"jsonrpc\":\"2.0\",\"id\":{id},\"result\":{result}}}\n");
        sock.write_all(resp.as_bytes()).await.is_ok() && sock.flush().await.is_ok()
    }

    pub(crate) async fn spawn_fake_signet_server() -> String {
        spawn_counting_signet_server().await.0
    }

    fn cfg(enabled: ElectrumEnabled, primary: &str, backup: &str) -> ElectrumConfig {
        ElectrumConfig::Public {
            enabled,
            primary: primary.into(),
            backup: backup.into(),
        }
    }

    async fn connect(config: &ElectrumConfig, prefer_backup: bool) -> anyhow::Result<Session> {
        let mut desired = Desired::new(config.clone());
        desired.started = true;
        let (_desired, desired_rx) = watch::channel(desired);
        try_connect(
            signet_genesis(),
            config,
            prefer_backup,
            &Gate::new(desired_rx.clone()),
            &signet_trust_store(),
            &SharedStatus::new(desired_rx),
        )
        .await
    }

    /// musdom's bug: a broken primary must not stop the failover to a working backup.
    #[tokio::test]
    async fn try_connect_fails_over_to_backup_when_primary_broken() {
        let config = cfg(
            ElectrumEnabled::All,
            &refused_url().await,
            &spawn_fake_signet_server().await,
        );
        let session = connect(&config, false)
            .await
            .expect("should fail over to the working backup");
        assert!(session.server.on_backup);
    }

    /// adam's bug: after a session failure the loop prefers the other server, and the attempt
    /// must honour that even though the failed server would still connect.
    #[tokio::test]
    async fn preferring_the_backup_tries_it_first() {
        let backup = spawn_fake_signet_server().await;
        let config = cfg(
            ElectrumEnabled::All,
            &spawn_fake_signet_server().await,
            &backup,
        );
        let session = connect(&config, true).await.expect("should connect");
        assert_eq!(session.server.url, backup);
    }

    #[tokio::test]
    async fn primary_only_never_tries_the_backup() {
        let config = cfg(
            ElectrumEnabled::PrimaryOnly,
            &refused_url().await,
            &spawn_fake_signet_server().await,
        );
        assert!(connect(&config, true).await.is_err());
    }
}
