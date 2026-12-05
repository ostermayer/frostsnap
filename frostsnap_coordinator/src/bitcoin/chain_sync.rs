//! We keep chain at arms length from the rest of the code by only communicating through mpsc channels.
use anyhow::{anyhow, Result};
pub use bdk_chain::spk_client::SyncRequest;
use bdk_chain::{
    bitcoin::{self, BlockHash},
    spk_client::{self},
    CheckPoint, ConfirmationBlockTime,
};
use bdk_electrum_streaming::{
    electrum_streaming_client::{self, request, RawNotificationOrResponse, RawRequest},
    AsyncReceiver, AsyncState, Cache, DerivedSpkTracker, ReqCoord, ReqQueue, Update,
};
use frostsnap_core::{tweak::BitcoinAccountKeychain, MasterAppkey};
use futures::{
    channel::{mpsc, oneshot},
    executor::{block_on, block_on_stream},
    select,
    stream::FuturesUnordered,
    FutureExt, SinkExt, StreamExt, TryFutureExt,
};
use futures::{pin_mut, select_biased};
use std::{
    collections::{BTreeMap, BTreeSet},
    fmt::Debug,
    ops::Deref,
    sync::{
        self,
        atomic::{AtomicBool, AtomicU64, Ordering},
        Arc,
    },
    time::Duration,
};
use tokio::io::AsyncWriteExt;
use tokio::sync::watch;
use tokio_util::compat::{TokioAsyncReadCompatExt, TokioAsyncWriteCompatExt};
use tracing::{event, Level};

use crate::persist::Persisted;
use crate::settings::ElectrumEnabled;
use crate::Sink;

use super::{
    descriptor_for_account_keychain,
    handler_state::{ConnectedTo, Establish, HandlerState},
    status_tracker::ConnPhase,
    tofu::{
        connection::{Conn, TargetServerReq},
        trusted_certs::TrustedCertificates,
        verifier::UntrustedCertificate,
    },
    wallet::{CoordSuperWallet, KeychainId},
};

#[derive(Debug)]
pub struct ReqAndResponse<I, O> {
    request: I,
    response: oneshot::Sender<O>,
}

impl<I: Send, O: Send> ReqAndResponse<I, O> {
    pub fn new(request: I) -> (Self, oneshot::Receiver<O>) {
        let (response, response_recv) = oneshot::channel();
        (Self { request, response }, response_recv)
    }

    pub fn into_tuple(self) -> (I, oneshot::Sender<O>) {
        (self.request, self.response)
    }
}

/// Scripts past a keychain's frontier that we subscribe to on the server.
///
/// Slop for activity the frontier doesn't know about yet: another device on the key, a restored
/// wallet, an externally built PSBT paying one of our addresses. The tracker also extends this past
/// any index it sees activity on, so it crawls.
///
/// Kept small on purpose, and deliberately NOT the indexer's [`LOOKAHEAD`]: every script here is
/// one we hand to the server, which costs a subscription, per-block work for every client on it,
/// and a larger fingerprint of our wallet. Finding stranded change is the indexer's job precisely
/// because it can look far without telling anyone.
///
/// [`LOOKAHEAD`]: super::wallet::LOOKAHEAD
const SUBSCRIPTION_LOOKAHEAD: u32 = 50;

/// How many addresses past a keychain's next index the server watches. The tracker's window
/// runs through `next_index + SUBSCRIPTION_LOOKAHEAD + 1`, so one more than the lookahead.
pub const WATCHED_PAST_NEXT: u32 = SUBSCRIPTION_LOOKAHEAD + 1;

pub const SUPPORTED_NETWORKS: [bitcoin::Network; 4] = {
    use bitcoin::Network::*;
    [Bitcoin, Signet, Testnet, Regtest]
};

pub type SyncResponse = spk_client::SyncResponse<ConfirmationBlockTime>;
pub type KeychainClient = bdk_electrum_streaming::AsyncClient<KeychainId>;
pub type KeychainClientReceiver = bdk_electrum_streaming::AsyncReceiver<KeychainId>;
pub type TrackedKeychain = (KeychainId, u32, Vec<(bitcoin::ScriptBuf, bitcoin::Txid)>);

/// The messages the client can send to the backend
pub enum Message {
    ChangeUrlReq(ReqAndResponse<TargetServerReq, Result<ConnectionResult>>),
    SetStatusSink(Box<dyn Sink<ChainStatus>>),
    /// Start the client loop (sent once when first sync request is made)
    StartClient,
    /// Replace the tracked keychains on this client, stopping the connection
    /// when none remain.
    ResetTracked {
        keychains: Vec<TrackedKeychain>,
        chain_tip: CheckPoint,
        discard_until: u64,
    },
    Reconnect,
    TrustCertificate {
        server_url: String,
        certificate_der: Vec<u8>,
    },
    /// Connect to a specific server (primary or backup)
    ConnectTo {
        use_backup: bool,
    },
}

/// Result of a connection attempt
#[derive(Debug, Clone)]
pub enum ConnectionResult {
    Success,
    CertificatePromptNeeded(UntrustedCertificate),
    Failed(String),
}

impl std::fmt::Display for Message {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        match self {
            Message::ChangeUrlReq(_) => write!(f, "Message::ChangeUrlReq"),
            Message::SetStatusSink(_) => write!(f, "Message::SetStatusSink"),
            Message::StartClient => write!(f, "Message::StartClient"),
            Message::ResetTracked { keychains, .. } => {
                write!(f, "Message::ResetTracked(len={})", keychains.len())
            }
            Message::Reconnect => write!(f, "Message::Reconnect"),
            Message::TrustCertificate { server_url, .. } => {
                write!(f, "Message::TrustCertificate({})", server_url)
            }
            Message::ConnectTo { use_backup } => {
                write!(f, "Message::ConnectTo(use_backup={})", use_backup)
            }
        }
    }
}

/// The settings-derived desired state for connecting: which servers and whether enabled.
/// This is the single source of truth shared (via a watch) from the api to the handler —
/// the handler queries it and reacts to its change signal; there is no replica.
#[derive(Clone, Debug)]
pub struct ElectrumConfig {
    pub enabled: ElectrumEnabled,
    pub primary: String,
    pub backup: String,
}

/// Opaque API to the chain
#[derive(Clone)]
pub struct ChainClient {
    req_sender: mpsc::UnboundedSender<Message>,
    client: KeychainClient,
    connection_requested: Arc<AtomicBool>,
    add_descriptor_count: Arc<AtomicU64>,
    config_tx: watch::Sender<ElectrumConfig>,
}

impl ChainClient {
    pub fn new(
        genesis_hash: BlockHash,
        config: ElectrumConfig,
        trusted_certificates: Persisted<TrustedCertificates>,
        db: Arc<sync::Mutex<rusqlite::Connection>>,
    ) -> (Self, ConnectionHandler) {
        let (req_sender, req_recv) = mpsc::unbounded();
        let (client_tx, client_recv) = mpsc::unbounded();
        let client = KeychainClient::from_sender(client_tx.clone());
        let (config_tx, config_rx) = watch::channel(config);
        let cache = Cache::default();
        (
            Self {
                req_sender,
                client: client.clone(),
                connection_requested: Arc::new(AtomicBool::new(false)),
                add_descriptor_count: Arc::new(AtomicU64::new(0)),
                config_tx,
            },
            ConnectionHandler {
                req_recv,
                client_tx,
                client_recv,
                cache,
                client,
                genesis_hash,
                trusted_certificates,
                db,
                config_rx,
            },
        )
    }

    pub fn check_and_set_electrum_server_url(
        &self,
        url: String,
        is_backup: bool,
    ) -> Result<ConnectionResult> {
        self.start_client();
        let (req, response) = ReqAndResponse::new(TargetServerReq { url, is_backup });
        self.req_sender
            .unbounded_send(Message::ChangeUrlReq(req))
            .unwrap();
        block_on(response)?
    }

    /// Track `keychain` through `next_index` plus lookahead. Re-calling with a larger
    /// `next_index` widens the live subscription window in place (bdk_electrum_streaming
    /// >= 0.5.3); a smaller one never narrows it.
    ///
    /// `expected_spk_txids` are added to the `(spk, txid)` pairs the chain source expects under
    /// this keychain, whatever `next_index` is. Only expected txids can be reported as evicted.
    pub fn monitor_keychain(
        &self,
        keychain: KeychainId,
        next_index: u32,
        expected_spk_txids: Vec<(bitcoin::ScriptBuf, bitcoin::Txid)>,
    ) {
        self.start_client();
        let descriptor = descriptor_for_account_keychain(
            keychain,
            // this does not matter
            bitcoin::NetworkKind::Main,
        );
        self.client
            .track_descriptor(keychain, descriptor, next_index, expected_spk_txids)
            .expect("must track keychain");
        self.add_descriptor_count.fetch_add(1, Ordering::SeqCst);
    }

    /// Replace the monitored keychains on this client. When `keychains` is empty,
    /// the handler stops connecting and returns to idle until a wallet starts
    /// monitoring again.
    pub fn reset_tracked(&self, keychains: Vec<TrackedKeychain>, chain_tip: CheckPoint) {
        if keychains.is_empty() {
            self.connection_requested.store(false, Ordering::Relaxed);
        }
        let discard_until = self.add_descriptor_count.load(Ordering::SeqCst);
        let _ = self.req_sender.unbounded_send(Message::ResetTracked {
            keychains,
            chain_tip,
            discard_until,
        });
    }

    pub fn broadcast(&self, transaction: bitcoin::Transaction) -> Result<bitcoin::Txid> {
        self.start_client();
        let txid = transaction.compute_txid();
        event!(Level::DEBUG, "Broadcasting: {}", transaction.compute_txid());
        block_on(self.client.send_request(request::BroadcastTx(transaction)))
            .inspect_err(|err| {
                tracing::error!(
                    txid = txid.to_string(),
                    error = err.to_string(),
                    "Failed to broadcast tx"
                )
            })
            .inspect(|txid| tracing::info!(txid = txid.to_string(), "Successfully broadcasted tx"))
    }

    pub fn estimate_fee(
        &self,
        target_blocks: impl IntoIterator<Item = usize>,
    ) -> Result<BTreeMap<usize, bitcoin::FeeRate>> {
        self.start_client();
        use futures::FutureExt;
        block_on_stream(
            target_blocks
                .into_iter()
                .map(|number| {
                    self.client
                        .send_request(request::EstimateFee { number })
                        .map(move |request_result| {
                            request_result
                                .map(|resp| resp.fee_rate.map(|fee_rate| (number, fee_rate)))
                                .transpose()
                        })
                })
                .collect::<FuturesUnordered<_>>(),
        )
        .flatten()
        .collect()
    }

    pub fn set_status_sink(&self, sink: Box<dyn Sink<ChainStatus>>) {
        self.req_sender
            .unbounded_send(Message::SetStatusSink(sink))
            .unwrap();
    }

    pub fn reconnect(&self) {
        self.req_sender.unbounded_send(Message::Reconnect).unwrap();
    }

    pub fn trust_certificate(&self, server_url: String, certificate_der: Vec<u8>) {
        self.req_sender
            .unbounded_send(Message::TrustCertificate {
                server_url,
                certificate_der,
            })
            .unwrap();
    }

    fn start_client(&self) {
        if !self.connection_requested.swap(true, Ordering::Relaxed) {
            self.req_sender
                .unbounded_send(Message::StartClient)
                .unwrap();
        }
    }

    pub fn set_urls(&self, primary: String, backup: String) {
        self.config_tx.send_modify(|c| {
            c.primary = primary;
            c.backup = backup;
        });
    }

    /// Update a single server url (used after a `ChangeUrlReq` probe succeeds).
    pub fn set_electrum_url(&self, url: String, is_backup: bool) {
        self.config_tx.send_modify(|c| {
            if is_backup {
                c.backup = url;
            } else {
                c.primary = url;
            }
        });
    }

    pub fn set_enabled(&self, enabled: ElectrumEnabled) {
        self.config_tx.send_modify(|c| c.enabled = enabled);
    }

    pub fn connect_to(&self, use_backup: bool) {
        self.start_client();
        self.req_sender
            .unbounded_send(Message::ConnectTo { use_backup })
            .unwrap();
    }
}

pub const fn default_electrum_server(network: bitcoin::Network) -> &'static str {
    // a tooling bug means we need this
    #[allow(unreachable_patterns)]
    match network {
        bitcoin::Network::Bitcoin => "ssl://bitcoin-mainnet.blockstream.info:50002",
        // we're using the tcp:// version since ssl ain't working for some reason
        bitcoin::Network::Testnet => "tcp://electrum.blockstream.info:60001",
        bitcoin::Network::Testnet4 => "ssl://blackie.c3-soft.com:57010",
        bitcoin::Network::Regtest => "tcp://localhost:60401",
        // tcp:// because most public signet servers' SSL certs are rejected by rustls
        // (old X.509 versions), and mempool.space's signet electrum is currently unreliable.
        bitcoin::Network::Signet => "tcp://signet.musdomworks.com:50001",
        _ => panic!("Unknown network"),
    }
}

pub const fn default_backup_electrum_server(network: bitcoin::Network) -> &'static str {
    // a tooling bug means we need this
    #[allow(unreachable_patterns)]
    match network {
        bitcoin::Network::Bitcoin => "ssl://electrum.acinq.co:50002",
        bitcoin::Network::Testnet => "ssl://blockstream.info:993",
        bitcoin::Network::Testnet4 => "ssl://mempool.space:40002",
        // Standard fallback: backend is currently down, but it has a valid cert and is
        // expected to recover. The primary (musdom) is the signet server that works today.
        bitcoin::Network::Signet => "ssl://mempool.space:60602",
        bitcoin::Network::Regtest => "tcp://127.0.0.1:51001",
        _ => panic!("Unknown network"),
    }
}

pub struct ConnectionHandler {
    client: KeychainClient,
    client_tx: mpsc::UnboundedSender<bdk_electrum_streaming::AsyncClientAction<KeychainId>>,
    client_recv: KeychainClientReceiver,
    req_recv: mpsc::UnboundedReceiver<Message>,
    cache: Cache,
    genesis_hash: BlockHash,
    trusted_certificates: Persisted<TrustedCertificates>,
    db: Arc<sync::Mutex<rusqlite::Connection>>,
    config_rx: watch::Receiver<ElectrumConfig>,
}

impl ConnectionHandler {
    /// The tracking messages the client has queued and nothing has consumed. Tests never run the
    /// handler, so this queue is where `monitor_keychain` ends up, and reading it needs no server.
    #[cfg(test)]
    pub(super) fn drain_tracked(
        &mut self,
    ) -> Vec<bdk_electrum_streaming::AsyncClientAction<KeychainId>> {
        let mut drained = vec![];
        while let Ok(action) = self.client_recv.try_recv() {
            drained.push(action);
        }
        drained
    }

    pub fn run<SW, F>(mut self, super_wallet: SW, update_action: F)
    where
        SW: Deref<Target = sync::Mutex<CoordSuperWallet>> + Clone + Send + 'static,
        F: FnMut(MasterAppkey, Vec<crate::bitcoin::wallet::Transaction>, bool) + Send + 'static,
    {
        let chain_tip: CheckPoint;
        let network: bitcoin::Network;
        {
            let super_wallet = super_wallet.lock().expect("must lock");
            network = super_wallet.network;
            chain_tip = super_wallet.chain_tip();
            self.cache.tx_cache.txs.extend(super_wallet.tx_cache());
            self.cache
                .tx_cache
                .anchors
                .extend(super_wallet.anchor_cache());
        }

        tracing::info!("Running ConnectionHandler for {} network", network);

        let rt = tokio::runtime::Builder::new_current_thread()
            .enable_all()
            .build()
            .expect("cannot build tokio runtime");

        let (sync_sender, sync_recv) = mpsc::unbounded::<SyncEvent>();

        let _wallet_updates_jh = rt.spawn_blocking({
            let super_wallet = super_wallet.clone();
            move || Self::handle_wallet_updates(super_wallet, sync_recv, update_action)
        });

        let handler = HandlerState::new(
            self.genesis_hash,
            self.config_rx.clone(),
            self.trusted_certificates,
            self.db,
        );

        let electrum_state = AsyncState::<KeychainId>::new(
            ReqCoord::new(rand::random::<u32>()),
            self.cache,
            DerivedSpkTracker::new(SUBSCRIPTION_LOOKAHEAD),
            chain_tip,
        );

        let mut conn_loop = ConnLoop {
            handler,
            client: self.client,
            client_tx: self.client_tx,
            req_recv: self.req_recv,
            client_recv: self.client_recv,
            sync_sender,
            electrum_state,
            tracked_keychains: BTreeSet::new(),
            synced_keys: BTreeSet::new(),
            seen_add_descriptors: 0,
            config_rx: self.config_rx,
        };

        rt.block_on(conn_loop.drive());
    }

    fn handle_wallet_updates<SW, F>(
        super_wallet: SW,
        sync_recv: mpsc::UnboundedReceiver<SyncEvent>,
        mut action: F,
    ) where
        SW: Deref<Target = sync::Mutex<CoordSuperWallet>> + Clone + Send + 'static,
        F: FnMut(MasterAppkey, Vec<crate::bitcoin::wallet::Transaction>, bool) + Send,
    {
        for event in block_on_stream(sync_recv) {
            match event {
                SyncEvent::Update(update) => {
                    let mut wallet = super_wallet.lock().unwrap();
                    let changed = match wallet.apply_update(update) {
                        Ok(changed) => changed,
                        Err(err) => {
                            tracing::error!("Failed to apply wallet update: {}", err);
                            continue;
                        }
                    };
                    if changed {
                        // The update can't tell us whose txs changed: the chain source reports a
                        // spk's activity and its txs in separate updates. bdk's changeset should
                        // say which keychains it affected; until it does, we notify every wallet.
                        for master_appkey in wallet.master_appkeys() {
                            let txs = wallet.list_transactions(master_appkey);
                            let synced = wallet.is_synced(master_appkey);
                            action(master_appkey, txs, synced);
                        }
                    }
                }
                SyncEvent::Synced(keys) => {
                    let mut wallet = super_wallet.lock().unwrap();
                    for master_appkey in wallet.mark_synced(keys) {
                        let txs = wallet.list_transactions(master_appkey);
                        action(master_appkey, txs, true);
                    }
                }
            }
        }
    }
}

enum SyncEvent {
    Update(Update<KeychainId>),
    Synced(BTreeSet<MasterAppkey>),
}

fn is_sync_method(method: &str) -> bool {
    matches!(
        method,
        "blockchain.block.headers"
            | "blockchain.headers.subscribe"
            | "blockchain.scripthash.get_history"
            | "blockchain.scripthash.subscribe"
            | "blockchain.transaction.get"
            | "blockchain.transaction.get_merkle"
    )
}

/// The next state for the connection driver. Each variant is handled by one method that
/// awaits exactly the events meaningful in that state and returns the next `Next`, so the
/// connection lifecycle is an explicit state machine rather than a loop with flags.
enum Next {
    /// Not started or disabled: park without opening a socket (lazy).
    Idle,
    /// Try to establish a connection (with primary→backup failover).
    Connect,
    /// Service a live connection.
    Service(Conn, ConnectedTo),
    /// Wait before the next connect attempt. `failover` rotates away from the failed server
    /// (`was_on_backup`) first, so we don't tight-loop on a server that can't serve us.
    Backoff { failover: bool, was_on_backup: bool },
    /// The control channel closed: stop the loop.
    Stop,
}

/// Owns the connection loop's working state for the lifetime of the runtime and drives it as a
/// state machine. `HandlerState` holds connection policy (which server, enabled, status,
/// certs); `ConnLoop` holds the live I/O plumbing plus the handler.
struct ConnLoop {
    handler: HandlerState,
    client: KeychainClient,
    client_tx: mpsc::UnboundedSender<bdk_electrum_streaming::AsyncClientAction<KeychainId>>,
    req_recv: mpsc::UnboundedReceiver<Message>,
    client_recv: KeychainClientReceiver,
    sync_sender: mpsc::UnboundedSender<SyncEvent>,
    electrum_state: AsyncState<KeychainId>,
    tracked_keychains: BTreeSet<KeychainId>,
    synced_keys: BTreeSet<MasterAppkey>,
    seen_add_descriptors: u64,
    config_rx: watch::Receiver<ElectrumConfig>,
}

impl ConnLoop {
    const PING_DELAY: Duration = Duration::from_secs(21);
    const PING_TIMEOUT: Duration = Duration::from_secs(3);

    fn apply_reset_tracked(
        &mut self,
        keychains: Vec<TrackedKeychain>,
        chain_tip: CheckPoint,
        discard_until: u64,
    ) {
        // Drain stale AddDescriptor actions queued before this reset while
        // preserving later descriptors and pending user requests.
        let mut preserved = Vec::new();
        while let Ok(action) = self.client_recv.try_recv() {
            match action {
                bdk_electrum_streaming::ClientAction::AddDescriptor { .. }
                    if self.seen_add_descriptors < discard_until =>
                {
                    self.seen_add_descriptors += 1;
                }
                other => preserved.push(other),
            }
        }
        for action in preserved {
            let _ = self.client_tx.unbounded_send(action);
        }

        let mut tracker = DerivedSpkTracker::new(SUBSCRIPTION_LOOKAHEAD);
        for (keychain, next_index, expected_spk_txids) in &keychains {
            let descriptor = descriptor_for_account_keychain(*keychain, bitcoin::NetworkKind::Main);
            tracker.insert_descriptor(
                *keychain,
                descriptor,
                *next_index,
                expected_spk_txids.iter().cloned(),
            );
        }

        self.tracked_keychains = keychains.iter().map(|(k, _, _)| *k).collect();
        self.synced_keys.retain(|key| {
            self.tracked_keychains
                .contains(&(*key, BitcoinAccountKeychain::external()))
                && self
                    .tracked_keychains
                    .contains(&(*key, BitcoinAccountKeychain::internal()))
        });

        let mut cache = Cache::default();
        cache.tx_cache = self.electrum_state.cache().tx_cache.clone();
        cache.headers = self.electrum_state.cache().headers.clone();
        self.electrum_state = AsyncState::new(
            ReqCoord::new(rand::random::<u32>()),
            cache,
            tracker,
            chain_tip,
        );
        if keychains.is_empty() {
            self.handler.started = false;
        }
    }

    fn mark_newly_synced(
        tracked_keychains: &BTreeSet<KeychainId>,
        synced_keys: &mut BTreeSet<MasterAppkey>,
        sync_sender: &mpsc::UnboundedSender<SyncEvent>,
    ) -> Result<()> {
        let newly_synced: BTreeSet<MasterAppkey> = tracked_keychains
            .iter()
            .map(|(key, _)| *key)
            .filter(|key| {
                !synced_keys.contains(key)
                    && tracked_keychains.contains(&(*key, BitcoinAccountKeychain::external()))
                    && tracked_keychains.contains(&(*key, BitcoinAccountKeychain::internal()))
            })
            .collect();
        if newly_synced.is_empty() {
            return Ok(());
        }
        synced_keys.extend(newly_synced.iter().copied());
        sync_sender
            .unbounded_send(SyncEvent::Synced(newly_synced))
            .map_err(|err| anyhow!(err.to_string()))
    }

    async fn drive(&mut self) {
        let mut next = Next::Idle;
        loop {
            next = match next {
                Next::Idle => self.idle().await,
                Next::Connect => self.connect().await,
                Next::Service(conn, info) => self.service(conn, info).await,
                Next::Backoff {
                    failover,
                    was_on_backup,
                } => self.backoff(failover, was_on_backup).await,
                Next::Stop => return,
            };
        }
    }

    /// Park until we should connect, staying responsive to control messages and config
    /// changes. No socket is opened here, so connections stay lazy.
    async fn idle(&mut self) -> Next {
        if self.handler.should_connect() {
            return Next::Connect;
        }
        // Entering the parked state: this is the single funnel for "not connecting", so
        // asserting Idle here also recovers the status after a disable that interrupted an
        // in-flight connect (which left the phase on Connecting).
        self.handler.status.set_phase(ConnPhase::Idle);
        while !self.handler.should_connect() {
            select_biased! {
                msg_opt = self.req_recv.next() => match msg_opt {
                    Some(Message::ResetTracked { keychains, chain_tip, discard_until }) => {
                        self.apply_reset_tracked(keychains, chain_tip, discard_until);
                    }
                    Some(msg) => { self.handler.handle_msg(msg).await; }
                    None => return Next::Stop,
                },
                res = self.config_rx.changed().fuse() => match res {
                    Ok(()) => self.handler.on_config_changed(),
                    Err(_) => return Next::Stop,
                },
            }
        }
        Next::Connect
    }

    /// Establish a connection. The single place that decides whether to connect at all: when
    /// disabled it parks (`Idle`). The attempt (incl. primary→backup failover) is raced ONLY
    /// against the config watch — never `req_recv` — so a benign control message can't cancel
    /// an in-flight connect. A connect failure becomes a `Backoff` (not an in-line sleep).
    async fn connect(&mut self) -> Next {
        if !self.handler.should_connect() {
            return Next::Idle;
        }
        match self.handler.establish(&mut self.config_rx).await {
            Establish::Connected(conn, info) => Next::Service(conn, info),
            Establish::Retry => Next::Backoff {
                failover: false,
                was_on_backup: false,
            },
            Establish::TargetChanged => {
                // Re-emit status (urls may have changed); re-evaluate from the top — the new
                // target may be disabled, a different server, etc.
                self.handler.on_config_changed();
                Next::Idle
            }
            Establish::Closed => Next::Stop,
        }
    }

    /// Service a live connection until it ends, then tear it down (status + socket shutdown)
    /// before returning. The return value encodes *why* it ended and *what next*: a graceful
    /// stop or deliberate reconnect → `Connect`; a session failure (sync error / ping timeout)
    /// → `Backoff` with failover; a disable → `Idle`.
    async fn service(&mut self, mut conn: Conn, info: ConnectedTo) -> Next {
        let mut pending_reset: Option<(Vec<TrackedKeychain>, CheckPoint, u64)> = None;
        let next = {
            let Self {
                handler,
                client,
                req_recv,
                client_recv,
                sync_sender,
                electrum_state,
                tracked_keychains,
                synced_keys,
                seen_add_descriptors,
                config_rx,
                ..
            } = self;

            let conn_fut = Self::run_connection(
                &mut conn,
                electrum_state,
                client_recv,
                sync_sender,
                tracked_keychains,
                synced_keys,
                seen_add_descriptors,
            )
            .fuse();
            let ping_fut = async {
                loop {
                    tokio::time::sleep(Self::PING_DELAY).await;

                    let req_fut = client.send_request(request::Ping).fuse();
                    let req_timeout_fut = tokio::time::sleep(Self::PING_TIMEOUT).fuse();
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
                            return anyhow!("Timeout waiting for pong");
                        },
                    }
                }
            }
            .fuse();
            pin_mut!(conn_fut);
            pin_mut!(ping_fut);

            loop {
                select_biased! {
                    msg_opt = req_recv.next() => {
                        let msg = match msg_opt {
                            Some(msg) => msg,
                            None => break Next::Stop,
                        };
                        tracing::info!(msg = msg.to_string(), "Handling message");
                        if let Message::ResetTracked {
                            keychains,
                            chain_tip,
                            discard_until,
                        } = msg
                        {
                            let go_idle = keychains.is_empty();
                            pending_reset = Some((keychains, chain_tip, discard_until));
                            break if go_idle { Next::Idle } else { Next::Connect };
                        }
                        let should_reconnect = handler.handle_msg(msg).await;

                        if !handler.should_connect() {
                            tracing::info!("Electrum disabled");
                            break Next::Idle;
                        }
                        if should_reconnect {
                            tracing::info!("Breaking connection loop due to reconnect request");
                            break Next::Connect;
                        }
                    }
                    res = config_rx.changed().fuse() => {
                        if res.is_err() {
                            break Next::Stop;
                        }
                        // Always re-emit status (displayed urls may have changed), but only tear
                        // down the live connection if the change affects the server we're on — a
                        // change to the other slot (e.g. toggling the backup while on the
                        // primary) leaves it untouched.
                        handler.on_config_changed();
                        if handler.reconnect_needed(info.on_backup, &info.url) {
                            tracing::info!("Breaking connection loop: config change affects the current server");
                            break Next::Connect;
                        }
                    }
                    err = ping_fut => {
                        tracing::error!(error = err.to_string(), "Failed to keep connection alive");
                        break Next::Backoff { failover: true, was_on_backup: info.on_backup };
                    },
                    res = conn_fut => {
                        break match res {
                            Ok(()) => {
                                tracing::info!("Connection service stopped gracefully");
                                Next::Connect
                            }
                            Err(err) => {
                                // `{err:#}` keeps the cause chain on one line without anyhow's
                                // backtrace dump.
                                tracing::warn!(error = format!("{err:#}"), "Connection service failed");
                                Next::Backoff { failover: true, was_on_backup: info.on_backup }
                            }
                        };
                    },
                }
            }
        };

        if let Some((keychains, chain_tip, discard_until)) = pending_reset {
            self.apply_reset_tracked(keychains, chain_tip, discard_until);
        }

        // The control channel closed: stop without touching status (the app is going away).
        if matches!(next, Next::Stop) {
            return Next::Stop;
        }

        // Leaving the connection: assert the phase from the authoritative predicate (disabled
        // → Idle, else Disconnected) before the socket shutdown, so the UI never lingers on a
        // stale Connected while the socket closes. We don't infer it from `next`: a disable
        // arrives as a config change that maps to Next::Connect, the same as a same-server
        // reconnect, so `next` can't tell them apart.
        if self.handler.should_connect() {
            self.handler.status.set_disconnected();
        } else {
            self.handler.status.set_phase(ConnPhase::Idle);
        }
        let shutdown_result = match conn {
            Conn::Tcp((rh, wh)) => rh.unsplit(wh).shutdown().await,
            Conn::Ssl((rh, wh)) => rh.unsplit(wh).shutdown().await,
        };
        tracing::info!(result = ?shutdown_result, "Connection shutdown");
        next
    }

    /// Wait before the next connect attempt, interruptibly. On a session failure (`failover`),
    /// rotate to the other server first.
    async fn backoff(&mut self, failover: bool, was_on_backup: bool) -> Next {
        // Between attempts we are disconnected (will retry). The service teardown already
        // asserted this on the failover path; on the connect-failure path the phase is still
        // Connecting, so assert it here. Deduped, so the redundant case is silent.
        self.handler.status.set_disconnected();
        if failover {
            self.handler.prefer_other_server(was_on_backup);
        }
        let sleep = tokio::time::sleep(HandlerState::RECONNECT_DELAY).fuse();
        pin_mut!(sleep);
        loop {
            select_biased! {
                msg_opt = self.req_recv.next() => match msg_opt {
                    Some(Message::ResetTracked { keychains, chain_tip, discard_until }) => {
                        self.apply_reset_tracked(keychains, chain_tip, discard_until);
                        if !self.handler.should_connect() {
                            return Next::Idle;
                        }
                    }
                    Some(msg) => {
                        let reconnect = self.handler.handle_msg(msg).await;
                        if !self.handler.should_connect() {
                            return Next::Idle;
                        }
                        if reconnect {
                            return Next::Connect;
                        }
                    }
                    None => return Next::Stop,
                },
                res = self.config_rx.changed().fuse() => match res {
                    Ok(()) => {
                        self.handler.on_config_changed();
                        return Next::Connect;
                    }
                    Err(_) => return Next::Stop,
                },
                _ = sleep => return Next::Connect,
            }
        }
    }

    /// Run the sync loop with an established connection. `Ok` is a graceful stop; `Err` is a
    /// session failure (e.g. the server passed the connectivity probe but rejected the real
    /// sync) — `service` turns that into a failover `Backoff`.
    async fn run_connection(
        conn: &mut Conn,
        state: &mut AsyncState<KeychainId>,
        client_recv: &mut AsyncReceiver<KeychainId>,
        sync_sender: &mut mpsc::UnboundedSender<SyncEvent>,
        tracked_keychains: &mut BTreeSet<KeychainId>,
        synced_keys: &mut BTreeSet<MasterAppkey>,
        seen_add_descriptors: &mut u64,
    ) -> Result<()> {
        match conn {
            Conn::Tcp((read_half, write_half)) => {
                Self::run_async_stream(
                    state,
                    sync_sender,
                    client_recv,
                    tracked_keychains,
                    synced_keys,
                    seen_add_descriptors,
                    read_half.compat(),
                    write_half.compat_write(),
                )
                .await
            }
            Conn::Ssl((read_half, write_half)) => {
                Self::run_async_stream(
                    state,
                    sync_sender,
                    client_recv,
                    tracked_keychains,
                    synced_keys,
                    seen_add_descriptors,
                    read_half.compat(),
                    write_half.compat_write(),
                )
                .await
            }
        }
    }

    #[allow(clippy::too_many_arguments)]
    async fn run_async_stream<R, W>(
        state: &mut AsyncState<KeychainId>,
        sync_sender: &mut mpsc::UnboundedSender<SyncEvent>,
        client_recv: &mut AsyncReceiver<KeychainId>,
        tracked_keychains: &mut BTreeSet<KeychainId>,
        synced_keys: &mut BTreeSet<MasterAppkey>,
        seen_add_descriptors: &mut u64,
        read: R,
        mut write: W,
    ) -> Result<()>
    where
        R: futures::io::AsyncRead + Unpin,
        W: futures::io::AsyncWrite + Unpin,
    {
        let (mut write_tx, mut write_rx) = mpsc::unbounded::<RawRequest>();
        let mut read_stream =
            electrum_streaming_client::io::ReadStreamer::new(futures::io::BufReader::new(read));
        let mut req_queue = ReqQueue::new();
        let mut in_flight_sync = BTreeSet::<u32>::new();
        state.start(&mut req_queue);

        let read_fut = async move {
            let apply_client_action =
                |action: bdk_electrum_streaming::AsyncClientAction<KeychainId>,
                 state: &mut AsyncState<KeychainId>,
                 req_queue: &mut ReqQueue,
                 tracked_keychains: &mut BTreeSet<KeychainId>,
                 seen_add_descriptors: &mut u64|
                 -> bool {
                    match action {
                        bdk_electrum_streaming::ClientAction::Request(batch) => {
                            state.user_request(req_queue, batch);
                            true
                        }
                        bdk_electrum_streaming::ClientAction::AddDescriptor {
                            keychain,
                            descriptor,
                            next_index,
                            expected_spk_txids,
                        } => {
                            *seen_add_descriptors += 1;
                            tracked_keychains.insert(keychain);
                            state.insert_descriptor(
                                req_queue,
                                keychain,
                                *descriptor,
                                next_index,
                                expected_spk_txids,
                            );
                            true
                        }
                        bdk_electrum_streaming::ClientAction::Stop => {
                            tracing::info!("Client sent stop signal");
                            false
                        }
                    }
                };

            loop {
                // Drain queued client actions first so newly tracked keychains join
                // `in_flight_sync` before checking whether initial sync has settled.
                let mut stopped = false;
                while let Ok(action) = client_recv.try_recv() {
                    if !apply_client_action(
                        action,
                        state,
                        &mut req_queue,
                        tracked_keychains,
                        seen_add_descriptors,
                    ) {
                        stopped = true;
                        break;
                    }
                }
                if stopped {
                    break;
                }

                while let Some(req) = req_queue.pop_front() {
                    if is_sync_method(&req.method) {
                        in_flight_sync.insert(req.id);
                    }
                    write_tx.feed(req).await?;
                }
                write_tx.flush().await?;

                if in_flight_sync.is_empty() {
                    Self::mark_newly_synced(tracked_keychains, synced_keys, sync_sender)?;
                }

                select! {
                    opt = read_stream.next().fuse() => {
                        let raw = match opt {
                            Some(r) => r?,
                            None => break,
                        };
                        match &raw {
                            RawNotificationOrResponse::Notification(raw_notification) => {
                                tracing::trace!(
                                    method = &*raw_notification.method,
                                    params = raw_notification.params.to_string(),
                                    "Read raw notification",
                                );
                            }
                            RawNotificationOrResponse::Response(raw_response) => {
                                in_flight_sync.remove(&raw_response.id);
                                tracing::trace!(
                                    id = raw_response.id,
                                    is_ok = raw_response.result.is_ok(),
                                    "Read raw response",
                                );
                            }
                        }
                        if let Some(update) = state.poll(&mut req_queue, raw)? {
                            sync_sender
                                .unbounded_send(SyncEvent::Update(update))
                                .map_err(|err| anyhow!(err.to_string()))?;
                        }
                    }
                    opt = client_recv.next().fuse() => {
                        let action = match opt {
                            Some(action) => action,
                            None => break,
                        };
                        if !apply_client_action(
                            action,
                            state,
                            &mut req_queue,
                            tracked_keychains,
                            seen_add_descriptors,
                        ) {
                            break;
                        }
                    }
                }
            }

            tracing::debug!("Finished read future");
            write_tx.close_channel();
            anyhow::Ok(())
        }
        .inspect_err(|e| tracing::error!(err = e.to_string(), "Finished read future with error"))
        .inspect_ok(|_| tracing::debug!("Finished read future cleanly"));

        let write_fut = async move {
            while let Some(req) = write_rx.next().await {
                tracing::debug!(
                    method = &*req.method,
                    id = req.id,
                    params = ?req.params,
                    "Writing",
                );
                electrum_streaming_client::io::async_write(&mut write, req).await?;
            }
            anyhow::Ok(())
        }
        .inspect_err(|e| tracing::error!(err = e.to_string(), "Finished write future with error"))
        .inspect_ok(|_| tracing::debug!("Finished write future cleanly"));

        pin_mut!(read_fut);
        pin_mut!(write_fut);

        select! {
            result = read_fut => result?,
            result = write_fut => result?,
        }
        Ok(())
    }
}

#[derive(Clone, PartialEq, Eq)]
pub struct ChainStatus {
    pub primary_url: String,
    pub backup_url: String,
    pub on_backup: bool,
    pub state: ChainStatusState,
}

#[derive(Clone, Copy, PartialEq, Eq, Debug)]
pub enum ChainStatusState {
    /// No connection has been attempted yet
    Idle,
    Connecting,
    Connected,
    Disconnected,
}

#[cfg(test)]
mod test {
    use super::*;
    use bdk_electrum_streaming::electrum_streaming_client::ElectrumScriptHash;
    use frostsnap_core::schnorr_fun::fun::Point;
    use frostsnap_core::tweak::{BitcoinAccountKeychain, BitcoinBip32Path, NormalIndex};

    fn spk_hash_at(keychain: KeychainId, index: u32) -> ElectrumScriptHash {
        let spk = crate::bitcoin::peek_spk(
            keychain.0,
            BitcoinBip32Path {
                account_keychain: keychain.1,
                index: NormalIndex::new(index).unwrap(),
            },
        );
        ElectrumScriptHash::new(&spk)
    }

    /// The Addresses tab tells the user how far past the next address the wallet watches, so
    /// that number has to be the tracker's own boundary.
    #[test]
    fn the_server_watches_exactly_watched_past_next_beyond_the_next_index() {
        let master_appkey =
            MasterAppkey::derive_from_rootkey(Point::random(&mut rand::thread_rng()));
        let keychain = (master_appkey, BitcoinAccountKeychain::external());
        let descriptor = descriptor_for_account_keychain(keychain, bitcoin::NetworkKind::Main);
        let mut tracker = DerivedSpkTracker::new(SUBSCRIPTION_LOOKAHEAD);
        let next = 7;
        tracker.insert_descriptor(keychain, descriptor, next, []);

        let watched = |index| {
            tracker
                .indices_of_spk_hash(spk_hash_at(keychain, index))
                .next()
                .is_some()
        };
        assert!(watched(next + WATCHED_PAST_NEXT), "the last one counted");
        assert!(!watched(next + WATCHED_PAST_NEXT + 1), "the first one not");
    }

    /// Pins the upstream contract `monitor_keychain` rides on (bdk_electrum_streaming >= 0.5.3):
    /// re-inserting the SAME descriptor with a larger `next_index` widens the tracked window in
    /// place, and equal or smaller never narrows it. Before 0.5.3 an unchanged descriptor was an
    /// early return, so the window could not grow.
    #[test]
    fn re_tracking_a_descriptor_widens_and_never_narrows() {
        let master_appkey =
            MasterAppkey::derive_from_rootkey(Point::random(&mut rand::thread_rng()));
        let keychain = (master_appkey, BitcoinAccountKeychain::internal());
        let lookahead = 50;
        let descriptor = descriptor_for_account_keychain(keychain, bitcoin::NetworkKind::Main);

        let mut tracker = DerivedSpkTracker::new(lookahead);
        tracker.insert_descriptor(keychain, descriptor.clone(), 5, []);
        assert_eq!(
            tracker
                .indices_of_spk_hash(spk_hash_at(keychain, 900))
                .next(),
            None
        );

        let widened = tracker.insert_descriptor(keychain, descriptor.clone(), 901, []);
        assert!(
            !widened.is_empty(),
            "widening must hand back new hashes to subscribe"
        );
        assert_eq!(
            tracker
                .indices_of_spk_hash(spk_hash_at(keychain, 900))
                .next(),
            Some((keychain, 900)),
            "the matched index must be watched"
        );
        assert_eq!(
            tracker
                .indices_of_spk_hash(spk_hash_at(keychain, 901 + lookahead + 1))
                .next(),
            Some((keychain, 901 + lookahead + 1)),
            "lookahead extends past next_index"
        );
        assert_eq!(
            tracker
                .indices_of_spk_hash(spk_hash_at(keychain, 901 + lookahead + 2))
                .next(),
            None
        );

        assert!(
            tracker
                .insert_descriptor(keychain, descriptor, 5, [])
                .is_empty(),
            "a smaller next_index must be a no-op"
        );
        assert_eq!(
            tracker
                .indices_of_spk_hash(spk_hash_at(keychain, 900))
                .next(),
            Some((keychain, 900)),
            "the window must never narrow"
        );
    }

    #[test]
    fn stop_monitoring_drops_removed_key_and_idles_when_none_remain() {
        use bdk_chain::bitcoin::{consensus, constants::genesis_block, params::Params, Network};
        use std::collections::BTreeSet;
        use std::io::{BufRead, BufReader, Write};
        use std::net::TcpListener;
        use std::sync::{Condvar, Mutex};

        let network = Network::Signet;
        let genesis = genesis_block(Params::new(network));
        let header_hex = consensus::encode::serialize_hex(&genesis.header);

        #[derive(Default)]
        struct ServerState {
            conns: Vec<BTreeSet<String>>,
            closed: usize,
        }
        let server_state = Arc::new((Mutex::new(ServerState::default()), Condvar::new()));
        let listener = TcpListener::bind("127.0.0.1:0").unwrap();
        let addr = listener.local_addr().unwrap();

        let accept_state = server_state.clone();
        let accept_header = header_hex.clone();
        std::thread::spawn(move || {
            for stream in listener.incoming() {
                let Ok(stream) = stream else { break };
                let state = accept_state.clone();
                let header_hex = accept_header.clone();
                std::thread::spawn(move || {
                    let conn_idx = {
                        let (lock, cv) = &*state;
                        let mut guard = lock.lock().unwrap();
                        let idx = guard.conns.len();
                        guard.conns.push(BTreeSet::new());
                        cv.notify_all();
                        idx
                    };
                    let mut writer = stream.try_clone().unwrap();
                    let reader = BufReader::new(stream);
                    for line in reader.lines() {
                        let Ok(line) = line else { break };
                        let Ok(req) = serde_json::from_str::<serde_json::Value>(&line) else {
                            break;
                        };
                        let id = req.get("id").cloned().unwrap_or(serde_json::json!(0));
                        let method = req.get("method").and_then(|v| v.as_str()).unwrap_or("");
                        let result = match method {
                            "blockchain.block.header" => serde_json::json!(header_hex),
                            "blockchain.headers.subscribe" => {
                                serde_json::json!({ "height": 0, "hex": header_hex })
                            }
                            "blockchain.scripthash.subscribe" => {
                                if let Some(hash) = req
                                    .get("params")
                                    .and_then(|p| p.get(0))
                                    .and_then(|v| v.as_str())
                                {
                                    let (lock, cv) = &*state;
                                    lock.lock().unwrap().conns[conn_idx].insert(hash.to_string());
                                    cv.notify_all();
                                }
                                serde_json::Value::Null
                            }
                            _ => serde_json::Value::Null,
                        };
                        let resp = serde_json::json!({
                            "jsonrpc": "2.0",
                            "id": id,
                            "result": result,
                        });
                        if writeln!(writer, "{resp}").is_err() || writer.flush().is_err() {
                            break;
                        }
                    }
                    let (lock, cv) = &*state;
                    lock.lock().unwrap().closed += 1;
                    cv.notify_all();
                });
            }
        });

        let wait_server = |pred: &dyn Fn(&ServerState) -> bool| {
            let (lock, cv) = &*server_state;
            let deadline = std::time::Instant::now() + Duration::from_secs(5);
            let mut guard = lock.lock().unwrap();
            while !pred(&guard) {
                let remaining = deadline.saturating_duration_since(std::time::Instant::now());
                assert!(!remaining.is_zero(), "timed out waiting for fake server");
                let (g, _) = cv.wait_timeout(guard, remaining).unwrap();
                guard = g;
            }
        };

        let status_state = Arc::new((Mutex::new(Vec::<ChainStatusState>::new()), Condvar::new()));
        struct StatusSink(Arc<(Mutex<Vec<ChainStatusState>>, Condvar)>);
        impl Sink<ChainStatus> for StatusSink {
            fn send(&self, data: ChainStatus) {
                let (lock, cv) = &*self.0;
                lock.lock().unwrap().push(data.state);
                cv.notify_all();
            }
        }

        let db = Arc::new(Mutex::new(rusqlite::Connection::open_in_memory().unwrap()));
        let trusted = {
            let mut conn = db.lock().unwrap();
            Persisted::<TrustedCertificates>::new(&mut *conn, network).unwrap()
        };
        let (client, handler) = ChainClient::new(
            genesis.block_hash(),
            ElectrumConfig {
                enabled: ElectrumEnabled::PrimaryOnly,
                primary: format!("tcp://{addr}"),
                backup: String::new(),
            },
            trusted,
            db.clone(),
        );
        client.set_status_sink(Box::new(StatusSink(status_state.clone())));
        let wallet = Arc::new(Mutex::new(
            CoordSuperWallet::load_or_init(db, network, client).unwrap(),
        ));
        let run_wallet = wallet.clone();
        std::thread::spawn(move || {
            handler.run(run_wallet, |_, _, _| {});
        });

        let key_a = MasterAppkey::derive_from_rootkey(Point::random(&mut rand::thread_rng()));
        let key_b = MasterAppkey::derive_from_rootkey(Point::random(&mut rand::thread_rng()));
        let hash_a = spk_hash_at((key_a, BitcoinAccountKeychain::external()), 0).to_string();
        let hash_b = spk_hash_at((key_b, BitcoinAccountKeychain::external()), 0).to_string();

        wallet.lock().unwrap().list_transactions(key_a);
        wallet.lock().unwrap().list_transactions(key_b);
        wait_server(&|s| {
            s.conns
                .first()
                .is_some_and(|c| c.contains(&hash_a) && c.contains(&hash_b))
        });

        // Stop monitoring key_b: reconnects subscribing only to key_a.
        wallet.lock().unwrap().stop_monitoring(key_b);
        assert!(!wallet.lock().unwrap().is_monitoring(key_b));
        assert!(wallet.lock().unwrap().is_monitoring(key_a));
        let per_wallet_spks = (WATCHED_PAST_NEXT as usize + 1) * 2;
        wait_server(&|s| {
            s.closed >= 1
                && s.conns
                    .get(1)
                    .is_some_and(|c| c.len() >= per_wallet_spks && c.contains(&hash_a))
        });
        {
            let guard = server_state.0.lock().unwrap();
            assert!(
                !guard.conns[1].contains(&hash_b),
                "stopped wallet must not be subscribed on the fresh connection"
            );
        }

        // Stop monitoring the last wallet: closes the socket and returns to Idle.
        wallet.lock().unwrap().stop_monitoring(key_a);
        wait_server(&|s| s.closed >= 2);
        {
            let (lock, cv) = &*status_state;
            let deadline = std::time::Instant::now() + Duration::from_secs(5);
            let mut guard = lock.lock().unwrap();
            while guard.last() != Some(&ChainStatusState::Idle) {
                let remaining = deadline.saturating_duration_since(std::time::Instant::now());
                assert!(
                    !remaining.is_zero(),
                    "timed out waiting for Idle status, saw {:?}",
                    *guard
                );
                let (g, _) = cv.wait_timeout(guard, remaining).unwrap();
                guard = g;
            }
        }

        // Watching key_b again reconnects and subscribes only to key_b.
        wallet.lock().unwrap().list_transactions(key_b);
        wait_server(&|s| s.conns.get(2).is_some_and(|c| c.contains(&hash_b)));
        {
            let guard = server_state.0.lock().unwrap();
            assert!(!guard.conns[2].contains(&hash_a));
        }
    }

    #[test]
    fn initial_sync_reports_synced_only_after_crawl_finishes() {
        use bdk_chain::bitcoin::{
            absolute::LockTime, consensus, constants::genesis_block, params::Params,
            transaction::Version, Amount, Network, OutPoint, ScriptBuf, Sequence, TxIn, TxOut,
            Txid, Witness,
        };
        use bdk_electrum_streaming::electrum_streaming_client::{response, ElectrumScriptStatus};
        use std::io::{BufRead, BufReader, Write};
        use std::net::TcpListener;
        use std::sync::{Condvar, Mutex};

        let network = Network::Signet;
        let genesis = genesis_block(Params::new(network));
        let header_hex = consensus::encode::serialize_hex(&genesis.header);

        let key = MasterAppkey::derive_from_rootkey(Point::random(&mut rand::thread_rng()));
        let spk_0 = crate::bitcoin::peek_spk(
            key,
            BitcoinBip32Path {
                account_keychain: BitcoinAccountKeychain::external(),
                index: NormalIndex::new(0).unwrap(),
            },
        );
        let spk_1 = crate::bitcoin::peek_spk(
            key,
            BitcoinBip32Path {
                account_keychain: BitcoinAccountKeychain::external(),
                index: NormalIndex::new(1).unwrap(),
            },
        );
        let hash_0 = ElectrumScriptHash::new(&spk_0).to_string();
        let hash_1 = ElectrumScriptHash::new(&spk_1).to_string();

        let tx_prev = bitcoin::Transaction {
            version: Version::TWO,
            lock_time: LockTime::ZERO,
            input: vec![TxIn {
                previous_output: OutPoint::null(),
                script_sig: ScriptBuf::new(),
                sequence: Sequence::MAX,
                witness: Witness::new(),
            }],
            output: vec![
                TxOut {
                    value: Amount::from_sat(100_000),
                    script_pubkey: ScriptBuf::new(),
                },
                TxOut {
                    value: Amount::from_sat(100_000),
                    script_pubkey: ScriptBuf::new(),
                },
            ],
        };
        let tx_prev_id = tx_prev.compute_txid();
        let tx_prev_hex = consensus::encode::serialize_hex(&tx_prev);

        let make_tx = |spk: ScriptBuf, sat: u64, prev_vout: u32| bitcoin::Transaction {
            version: Version::TWO,
            lock_time: LockTime::ZERO,
            input: vec![TxIn {
                previous_output: OutPoint {
                    txid: tx_prev_id,
                    vout: prev_vout,
                },
                script_sig: ScriptBuf::new(),
                sequence: Sequence::ENABLE_RBF_NO_LOCKTIME,
                witness: Witness::new(),
            }],
            output: vec![TxOut {
                value: Amount::from_sat(sat),
                script_pubkey: spk,
            }],
        };

        let tx_history = make_tx(spk_0, 50_000, 0);
        let tx_history_id = tx_history.compute_txid();
        let tx_history_hex = consensus::encode::serialize_hex(&tx_history);
        let status_history =
            ElectrumScriptStatus::from_history(&[response::Tx::Mempool(response::MempoolTx {
                txid: tx_history_id,
                fee: Amount::from_sat(1000),
                confirmed_inputs: true,
            })])
            .unwrap()
            .to_string();

        let tx_live = make_tx(spk_1, 75_000, 1);
        let tx_live_id = tx_live.compute_txid();
        let tx_live_hex = consensus::encode::serialize_hex(&tx_live);
        let status_live =
            ElectrumScriptStatus::from_history(&[response::Tx::Mempool(response::MempoolTx {
                txid: tx_live_id,
                fee: Amount::from_sat(1000),
                confirmed_inputs: true,
            })])
            .unwrap()
            .to_string();

        let live_writer: Arc<Mutex<Option<std::net::TcpStream>>> = Arc::new(Mutex::new(None));
        let live_active = Arc::new(AtomicBool::new(false));
        let listener = TcpListener::bind("127.0.0.1:0").unwrap();
        let addr = listener.local_addr().unwrap();

        let srv_writer = live_writer.clone();
        let srv_live = live_active.clone();
        let srv_header = header_hex.clone();
        let srv_hash_0 = hash_0.clone();
        let srv_hash_1 = hash_1.clone();
        let srv_status_0 = status_history.clone();
        let srv_status_1 = status_live.clone();
        let srv_tx_prev_id = tx_prev_id.to_string();
        let srv_tx_prev_hex = tx_prev_hex.clone();
        let srv_tx_0_id = tx_history_id.to_string();
        let srv_tx_0_hex = tx_history_hex.clone();
        let srv_tx_1_id = tx_live_id.to_string();
        let srv_tx_1_hex = tx_live_hex.clone();
        std::thread::spawn(move || {
            for stream in listener.incoming() {
                let Ok(stream) = stream else { break };
                let writer = stream.try_clone().unwrap();
                *srv_writer.lock().unwrap() = Some(writer.try_clone().unwrap());
                let mut writer = writer;
                let reader = BufReader::new(stream);
                for line in reader.lines() {
                    let Ok(line) = line else { break };
                    let Ok(req) = serde_json::from_str::<serde_json::Value>(&line) else {
                        break;
                    };
                    let id = req.get("id").cloned().unwrap_or(serde_json::json!(0));
                    let method = req.get("method").and_then(|v| v.as_str()).unwrap_or("");
                    let param0 = req
                        .get("params")
                        .and_then(|p| p.get(0))
                        .and_then(|v| v.as_str())
                        .unwrap_or("");
                    let result = match method {
                        "blockchain.block.header" => serde_json::json!(srv_header),
                        "blockchain.headers.subscribe" => {
                            serde_json::json!({ "height": 0, "hex": srv_header })
                        }
                        "blockchain.scripthash.subscribe" => {
                            if param0 == srv_hash_0 {
                                serde_json::json!(srv_status_0)
                            } else if param0 == srv_hash_1 && srv_live.load(Ordering::SeqCst) {
                                serde_json::json!(srv_status_1)
                            } else {
                                serde_json::Value::Null
                            }
                        }
                        "blockchain.scripthash.get_history" => {
                            if param0 == srv_hash_0 {
                                serde_json::json!([{
                                    "tx_hash": srv_tx_0_id,
                                    "height": 0,
                                    "fee": 1000,
                                }])
                            } else if param0 == srv_hash_1 && srv_live.load(Ordering::SeqCst) {
                                serde_json::json!([{
                                    "tx_hash": srv_tx_1_id,
                                    "height": 0,
                                    "fee": 1000,
                                }])
                            } else {
                                serde_json::json!([])
                            }
                        }
                        "blockchain.transaction.get" => {
                            if param0 == srv_tx_prev_id {
                                serde_json::json!(srv_tx_prev_hex)
                            } else if param0 == srv_tx_0_id {
                                serde_json::json!(srv_tx_0_hex)
                            } else if param0 == srv_tx_1_id {
                                serde_json::json!(srv_tx_1_hex)
                            } else {
                                serde_json::Value::Null
                            }
                        }
                        _ => serde_json::Value::Null,
                    };
                    let resp = serde_json::json!({
                        "jsonrpc": "2.0",
                        "id": id,
                        "result": result,
                    });
                    if writeln!(writer, "{resp}").is_err() || writer.flush().is_err() {
                        break;
                    }
                }
            }
        });

        type Emission = (Vec<Txid>, bool);
        let emissions = Arc::new((Mutex::new(Vec::<Emission>::new()), Condvar::new()));
        let wait_emissions = |pred: &dyn Fn(&[Emission]) -> bool| {
            let (lock, cv) = &*emissions;
            let deadline = std::time::Instant::now() + Duration::from_secs(5);
            let mut guard = lock.lock().unwrap();
            while !pred(&guard) {
                let remaining = deadline.saturating_duration_since(std::time::Instant::now());
                assert!(
                    !remaining.is_zero(),
                    "timed out waiting for wallet emissions, saw {:?}",
                    *guard
                );
                let (g, _) = cv.wait_timeout(guard, remaining).unwrap();
                guard = g;
            }
        };

        let db = Arc::new(Mutex::new(rusqlite::Connection::open_in_memory().unwrap()));
        let trusted = {
            let mut conn = db.lock().unwrap();
            Persisted::<TrustedCertificates>::new(&mut *conn, network).unwrap()
        };
        let (client, handler) = ChainClient::new(
            genesis.block_hash(),
            ElectrumConfig {
                enabled: ElectrumEnabled::PrimaryOnly,
                primary: format!("tcp://{addr}"),
                backup: String::new(),
            },
            trusted,
            db.clone(),
        );
        let wallet = Arc::new(Mutex::new(
            CoordSuperWallet::load_or_init(db, network, client).unwrap(),
        ));
        let run_wallet = wallet.clone();
        let cb_emissions = emissions.clone();
        std::thread::spawn(move || {
            handler.run(run_wallet, move |emitted_key, txs, synced| {
                if emitted_key == key {
                    let ids = txs.into_iter().map(|tx| tx.txid).collect::<Vec<_>>();
                    let (lock, cv) = &*cb_emissions;
                    lock.lock().unwrap().push((ids, synced));
                    cv.notify_all();
                }
            });
        });

        // Start monitoring the restored wallet.
        wallet.lock().unwrap().list_transactions(key);
        assert!(!wallet.lock().unwrap().is_synced(key));

        // Initial crawl delivers the pre-existing mempool transaction unsynced,
        // then reports synced once the crawl completes.
        wait_emissions(&|es| {
            es.iter()
                .any(|(ids, synced)| *synced && ids.contains(&tx_history_id))
        });
        {
            let guard = emissions.0.lock().unwrap();
            assert!(
                guard
                    .iter()
                    .any(|(ids, synced)| !*synced && ids.contains(&tx_history_id)),
                "pre-existing tx during initial crawl must arrive with synced=false, saw {:?}",
                *guard
            );
            assert!(wallet.lock().unwrap().is_synced(key));
        }

        // A live payment arriving after initial sync reports synced=true.
        live_active.store(true, Ordering::SeqCst);
        {
            let mut guard = live_writer.lock().unwrap();
            let writer = guard.as_mut().expect("server connection must exist");
            let note = serde_json::json!({
                "jsonrpc": "2.0",
                "method": "blockchain.scripthash.subscribe",
                "params": [hash_1, status_live],
            });
            writeln!(writer, "{note}").unwrap();
            writer.flush().unwrap();
        }
        wait_emissions(&|es| {
            es.iter()
                .any(|(ids, synced)| *synced && ids.contains(&tx_live_id))
        });

        // Stopping monitoring resets the synced flag.
        wallet.lock().unwrap().stop_monitoring(key);
        assert!(!wallet.lock().unwrap().is_synced(key));
    }
}
