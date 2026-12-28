//! We keep chain at arms length from the rest of the code by only communicating through channels.
use anyhow::{anyhow, Result};
pub use bdk_chain::spk_client::SyncRequest;
use bdk_chain::{
    bitcoin::{self, BlockHash},
    spk_client::{self},
    CheckPoint, ConfirmationBlockTime,
};
use bdk_electrum_streaming::{
    electrum_streaming_client::request, AsyncState, Cache, DerivedSpkTracker, ReqCoord, Update,
};
use frostsnap_core::MasterAppkey;
use futures::{
    channel::mpsc,
    executor::block_on_stream,
    future::{join_all, try_join_all},
    TryFutureExt,
};
use std::{collections::BTreeMap, fmt::Debug, future::Future, ops::Deref, sync};
use tokio::sync::watch;
use tracing::{event, Level};

use crate::persist::Persisted;
use crate::settings::{Mutation, ServerMode, Settings};
use crate::Sink;

pub use super::server_config::ElectrumConfig;
use super::{
    conn_loop::{self, ConnLoop},
    descriptor_for_account_keychain,
    node_check::{self, NodeCheck},
    node_finder::{self, FoundNode, FIND_TIMEOUT},
    server_config::{HeldReason, OwnNode, PublicServers, Server},
    server_gate::{Gate, Lease},
    status_tracker::SharedStatus,
    tofu::{
        trusted_certs::{TrustStore, TrustedCertificates},
        verifier::{TofuError, UntrustedCertificate},
    },
    wallet::{CoordSuperWallet, KeychainId},
};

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
const BROADCAST_TIMEOUT: std::time::Duration = std::time::Duration::from_secs(5);
/// Long enough to first connect to the primary or, after it times out, to the backup.
const FEE_TIMEOUT: std::time::Duration = std::time::Duration::from_secs(15);

/// Between two looks at whether the user's own node is still syncing.
const TIP_CHECK_DELAY: std::time::Duration = std::time::Duration::from_secs(60);

pub const SUPPORTED_NETWORKS: [bitcoin::Network; 4] = {
    use bitcoin::Network::*;
    [Bitcoin, Signet, Testnet, Regtest]
};

pub type SyncResponse = spk_client::SyncResponse<ConfirmationBlockTime>;
pub type KeychainClient = bdk_electrum_streaming::AsyncClient<KeychainId>;
pub type KeychainClientReceiver = bdk_electrum_streaming::AsyncReceiver<KeychainId>;

/// Result of a connection attempt
#[derive(Debug, Clone)]
pub enum ConnectionResult {
    Success,
    CertificatePromptNeeded(UntrustedCertificate),
    Failed(String),
}

/// Everything the connection loop acts on. It is the loop's only input, so every change of mind
/// is a write here.
#[derive(Clone, Debug)]
pub(super) struct Desired {
    pub(super) config: ElectrumConfig,
    /// Connections are lazy: nothing is opened until the wallet first needs the chain.
    pub(super) started: bool,
    pub(super) reconnect: ReconnectRequest,
}

/// A request to drop the current session and connect again. A level value rather than an event,
/// so that it can travel in the watch: the loop acts on each new `generation` once.
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub(super) struct ReconnectRequest {
    pub(super) generation: u64,
    /// `Some` to try that server first (`true` = backup); `None` keeps the loop's own order.
    pub(super) prefer_backup: Option<bool>,
}

impl Desired {
    pub(super) fn new(config: ElectrumConfig) -> Self {
        Self {
            config,
            started: false,
            reconnect: ReconnectRequest::default(),
        }
    }

    pub(super) fn should_connect(&self) -> bool {
        self.started && !self.config.servers().is_empty()
    }

    /// Whether a connection to `server` may be open now.
    pub(super) fn wants(&self, server: &Server) -> bool {
        self.started && self.config.servers().contains(server)
    }
}

/// Opaque API to the chain
#[derive(Clone)]
pub struct ChainClient {
    client: KeychainClient,
    genesis_hash: BlockHash,
    desired: watch::Sender<Desired>,
    pub(super) gate: Gate,
    status: SharedStatus,
    trust: TrustStore,
}

impl ChainClient {
    pub fn new(
        genesis_hash: BlockHash,
        config: ElectrumConfig,
        trusted_certificates: Persisted<TrustedCertificates>,
    ) -> (Self, ConnectionHandler) {
        let (client, client_recv) = KeychainClient::new();
        let (desired, desired_rx) = watch::channel(Desired::new(config));
        let gate = Gate::new(desired_rx.clone());
        let status = SharedStatus::new(desired_rx.clone());
        let trust = TrustStore::new(trusted_certificates);
        (
            Self {
                client: client.clone(),
                genesis_hash,
                desired,
                gate: gate.clone(),
                status: status.clone(),
                trust: trust.clone(),
            },
            ConnectionHandler {
                client,
                client_recv,
                cache: Cache::default(),
                genesis_hash,
                desired: desired_rx,
                gate,
                status,
                trust,
                tip_check_delay: TIP_CHECK_DELAY,
            },
        )
    }

    /// Check that `url` is an electrum server on our network, without touching the live
    /// connection. Takes at most the connect timeout, whatever the connection is doing.
    ///
    /// With the user's own node chosen only that node is dialed, and while the network is held
    /// nothing is. Another node is tested with [`test_own_node`](Self::test_own_node).
    pub fn probe_electrum_server(&self, url: &str) -> Result<ConnectionResult> {
        let Some(lease) = self.gate.to_test(url, |config| config.allows_probe(url)) else {
            let config = self.desired.borrow().config.clone();
            return Ok(ConnectionResult::Failed(match config.held() {
                Some(_) => config.why_offline().into(),
                None => "Only your own node is used, so this server was not contacted".into(),
            }));
        };
        let certificates = self.trust.snapshot();
        let probe = run_one_off(&lease, async {
            lease.connect(self.genesis_hash, &certificates).await
        })?;
        Ok(match probe {
            Some(Ok(_conn)) => ConnectionResult::Success,
            Some(Err(TofuError::NotTrusted(cert))) => {
                tracing::info!("Certificate not trusted for {}: {}", url, cert.fingerprint);
                ConnectionResult::CertificatePromptNeeded(*cert)
            }
            Some(Err(TofuError::Other(err))) => {
                tracing::error!("Failed to connect to {}: {:#}", url, err);
                ConnectionResult::Failed(node_check::shown(&format!("{err:#}")))
            }
            None => ConnectionResult::Failed(SETTINGS_CHANGED.into()),
        })
    }

    /// Check that `node` can serve a wallet, whatever the settings say now. It saves nothing and
    /// asks nothing about the user's wallets. An [`OwnNode`] is never a known public server.
    pub fn test_own_node(&self, node: &OwnNode) -> Result<NodeCheck> {
        let lease = self
            .gate
            .to_test(node.url(), |_| true)
            .expect("always allowed");
        let certificates = self.trust.snapshot();
        let check = run_one_off(&lease, async {
            let connection = lease.connect(self.genesis_hash, &certificates).await;
            node_check::check_node(connection, self.genesis_hash).await
        })?;
        Ok(check.unwrap_or_else(|| NodeCheck::Failed(SETTINGS_CHANGED.into())))
    }

    /// Look for nodes on this computer, at the ports they usually use on `network`, which must be
    /// this client's network. Each is checked as by [`test_own_node`](Self::test_own_node). Only
    /// for when the user asks for it.
    pub fn find_own_nodes(
        &self,
        network: bitcoin::Network,
        public_servers: &PublicServers,
    ) -> Result<Vec<FoundNode>> {
        let urls = node_finder::usual_urls(network);
        let nodes = urls
            .iter()
            .filter_map(|url| public_servers.own_node(url).ok());
        self.check_nodes(nodes)
    }

    /// Check `nodes` all at once, and leave out what doesn't answer within [`FIND_TIMEOUT`].
    pub(super) fn check_nodes(
        &self,
        nodes: impl IntoIterator<Item = OwnNode>,
    ) -> Result<Vec<FoundNode>> {
        let certificates = self.trust.snapshot();
        let leases = self.gate.to_test_all(nodes);
        let checks = leases.into_iter().map(|(node, lease)| {
            let certificates = &certificates;
            async move {
                let check = async {
                    let connection = lease.connect(self.genesis_hash, certificates).await;
                    node_check::check_node(connection, self.genesis_hash).await
                };
                let in_time = tokio::time::timeout(FIND_TIMEOUT, check);
                let check = lease.unless_withdrawn(in_time).await?;
                Some(check.ok().map(|check| (node, check)))
            }
        });
        let rt = one_off_runtime()?;
        let checked: Option<Vec<_>> = rt.block_on(join_all(checks)).into_iter().collect();
        rt.shutdown_background();
        let checked = checked.ok_or_else(|| anyhow!(SETTINGS_CHANGED))?;
        Ok(node_finder::worth_showing(
            checked.into_iter().flatten().collect(),
        ))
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
        self.start();
        let descriptor = descriptor_for_account_keychain(
            keychain,
            // this does not matter
            bitcoin::NetworkKind::Main,
        );
        self.client
            .track_descriptor(keychain, descriptor, next_index, expected_spk_txids)
            .expect("must track keychain");
    }

    /// Send `transaction` to the server a session is live on, over a connection of its own.
    /// Fails at once when there is no live session, and within `BROADCAST_TIMEOUT` of
    /// connecting otherwise: a broadcast is never queued to go out later. A server that received
    /// the transaction before the failure may still relay it.
    pub fn broadcast(&self, transaction: bitcoin::Transaction) -> Result<bitcoin::Txid> {
        self.start();
        let txid = transaction.compute_txid();
        event!(Level::DEBUG, "Broadcasting: {}", txid);
        self.broadcast_on_its_own_connection(transaction)
            .map_err(|err| anyhow!(node_check::shown(&format!("{err:#}"))))
            .inspect_err(|err| {
                tracing::error!(
                    txid = txid.to_string(),
                    error = err.to_string(),
                    "Failed to broadcast tx"
                )
            })
            .inspect(|txid| tracing::info!(txid = txid.to_string(), "Successfully broadcasted tx"))
    }

    fn broadcast_on_its_own_connection(
        &self,
        transaction: bitcoin::Transaction,
    ) -> Result<bitcoin::Txid> {
        let lease = self
            .status
            .connected_server()
            .and_then(|server| self.gate.to_use(&server))
            .ok_or_else(|| anyhow!("not connected to an Electrum server"))?;
        let certificates = self.trust.snapshot();
        run_one_off(&lease, async {
            let mut conn = lease
                .connect(self.genesis_hash, &certificates)
                .await
                .map_err(conn_loop::connection_error)?;
            tokio::time::timeout(
                BROADCAST_TIMEOUT,
                conn.request(request::BroadcastTx(transaction)),
            )
            .await
            .map_err(|_| anyhow!("no answer to the broadcast within {BROADCAST_TIMEOUT:?}"))?
        })?
        .ok_or_else(|| {
            anyhow!("{SETTINGS_CHANGED}. The transaction may already have reached the old server.")
        })?
    }

    /// Ask the session's server for fee rates. Fails at once when no server may be used, and as
    /// soon as the server settings change: the answer would come from a server that the settings
    /// moved past, or never.
    ///
    /// A request outlives its session inside `bdk_electrum_streaming`, which sends it again on the
    /// next one, so an abandoned request can still reach a later server. That server is one the
    /// settings allow, and all it learns is the number of blocks asked for.
    pub fn estimate_fee(
        &self,
        target_blocks: impl IntoIterator<Item = usize>,
    ) -> Result<BTreeMap<usize, bitcoin::FeeRate>> {
        self.start();
        let mut desired = self.desired.subscribe();
        let config = desired.borrow().config.clone();
        if config.servers().is_empty() {
            return Err(anyhow!(config.why_offline()));
        }
        let answers = try_join_all(target_blocks.into_iter().map(|number| {
            self.client
                .send_request(request::EstimateFee { number })
                .map_ok(move |answer| answer.fee_rate.map(|fee_rate| (number, fee_rate)))
        }));
        one_off_runtime()?.block_on(async {
            tokio::select! {
                biased;
                _ = desired.wait_for(|desired| desired.config != config) => {
                    Err(anyhow!(SETTINGS_CHANGED))
                }
                answers = tokio::time::timeout(FEE_TIMEOUT, answers) => {
                    let answers = answers.map_err(|_| anyhow!("the server did not answer in time"))?;
                    let answers =
                        answers.map_err(|err| anyhow!(node_check::shown(&format!("{err:#}"))))?;
                    Ok(answers.into_iter().flatten().collect())
                }
            }
        })
    }

    pub fn set_status_sink(&self, sink: Box<dyn Sink<ChainStatus>>) {
        self.status.set_sink(sink);
    }

    pub fn reconnect(&self) {
        self.desired.send_modify(|d| {
            d.reconnect = ReconnectRequest {
                generation: d.reconnect.generation.wrapping_add(1),
                prefer_backup: None,
            }
        });
    }

    pub fn trust_certificate(
        &self,
        db: &mut rusqlite::Connection,
        server_url: &str,
        certificate_der: Vec<u8>,
    ) -> Result<()> {
        self.trust.trust(db, server_url, certificate_der)
    }

    pub(super) fn start(&self) {
        self.desired
            .send_if_modified(|d| !std::mem::replace(&mut d.started, true));
    }

    /// Change the server settings of `network`, which must be this client's network: save them,
    /// apply them, and return when nothing is connected to a server they no longer allow.
    ///
    /// They are saved first, so a failed write leaves the connection as it was. What was already
    /// sent to an old server can't be taken back: a transaction it received may still be relayed.
    /// A name lookup for an old server may also still be finishing in the operating system, but
    /// nothing connects to its result.
    pub fn change_servers(
        &self,
        network: bitcoin::Network,
        settings: &sync::Mutex<Persisted<Settings>>,
        db: &sync::Mutex<rusqlite::Connection>,
        change: impl FnOnce(&mut Settings, &mut Vec<Mutation>) -> Result<()>,
    ) -> Result<()> {
        {
            // Held until the change is applied, so that changes are applied in the order in which
            // they are saved.
            let mut settings = settings.lock().unwrap();
            settings.mutate_or_keep(&mut *db.lock().unwrap(), change)?;
            self.set_config(settings.electrum_config(network));
        }
        self.gate.wait_for_withdrawn();
        Ok(())
    }

    fn set_config(&self, config: ElectrumConfig) {
        // Also when nothing changed: that ends the test of another node, and a wait before the
        // next attempt.
        self.desired.send_modify(|desired| {
            desired.config = config;
            self.gate.withdraw_disallowed(desired);
        });
        self.status.refresh();
    }

    /// Reconnect, trying the chosen server first. Fails if the settings don't allow that server.
    pub fn connect_to(&self, use_backup: bool) -> Result<()> {
        self.start();
        let mut refused = None;
        self.desired.send_if_modified(|d| {
            let servers = d.config.servers();
            if !servers.iter().any(|server| server.on_backup == use_backup) {
                refused = Some(if servers.is_empty() {
                    d.config.why_offline()
                } else {
                    "The backup server is not in use"
                });
                return false;
            }
            d.reconnect = ReconnectRequest {
                generation: d.reconnect.generation.wrapping_add(1),
                prefer_backup: Some(use_backup),
            };
            true
        });
        refused.map_or(Ok(()), |reason| Err(anyhow!(reason)))
    }
}

const SETTINGS_CHANGED: &str = "Stopped because the server settings changed";

fn one_off_runtime() -> Result<tokio::runtime::Runtime> {
    Ok(tokio::runtime::Builder::new_current_thread()
        .enable_all()
        .build()?)
}

/// Run `work`, which connects with `lease`, or drop it when the lease is withdrawn and return
/// `None`.
fn run_one_off<T>(lease: &Lease, work: impl Future<Output = T>) -> Result<Option<T>> {
    let rt = one_off_runtime()?;
    let out = rt.block_on(lease.unless_withdrawn(work));
    // Dropping the runtime would wait for a name lookup that nobody needs any more.
    rt.shutdown_background();
    Ok(out)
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
        bitcoin::Network::Bitcoin => "ssl://electrum.bitaroo.net:50002",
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
    client_recv: KeychainClientReceiver,
    cache: Cache,
    genesis_hash: BlockHash,
    desired: watch::Receiver<Desired>,
    gate: Gate,
    status: SharedStatus,
    trust: TrustStore,
    tip_check_delay: std::time::Duration,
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
        F: FnMut(MasterAppkey, Vec<crate::bitcoin::wallet::Transaction>) + Send + 'static,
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

        let (update_sender, update_recv) = mpsc::unbounded::<Update<KeychainId>>();

        let _wallet_updates_jh = rt.spawn_blocking({
            let super_wallet = super_wallet.clone();
            move || Self::handle_wallet_updates(super_wallet, update_recv, update_action)
        });

        rt.block_on(self.into_conn_loop(chain_tip, update_sender).run());
    }

    fn into_conn_loop(
        self,
        chain_tip: CheckPoint,
        update_sender: mpsc::UnboundedSender<Update<KeychainId>>,
    ) -> ConnLoop {
        ConnLoop {
            genesis_hash: self.genesis_hash,
            desired: self.desired,
            gate: self.gate,
            status: self.status,
            trust: self.trust,
            tip_check_delay: self.tip_check_delay,
            client: self.client,
            client_recv: self.client_recv,
            update_sender,
            electrum_state: AsyncState::<KeychainId>::new(
                ReqCoord::new(rand::random::<u32>()),
                self.cache,
                DerivedSpkTracker::new(SUBSCRIPTION_LOOKAHEAD),
                chain_tip,
            ),
        }
    }

    fn handle_wallet_updates<SW, F>(
        super_wallet: SW,
        update_recv: mpsc::UnboundedReceiver<Update<KeychainId>>,
        mut action: F,
    ) where
        SW: Deref<Target = sync::Mutex<CoordSuperWallet>> + Clone + Send + 'static,
        F: FnMut(MasterAppkey, Vec<crate::bitcoin::wallet::Transaction>) + Send,
    {
        for update in block_on_stream(update_recv) {
            let mut wallet = super_wallet.lock().unwrap();
            let changed = match wallet.apply_update(update) {
                Ok(changed) => changed,
                Err(err) => {
                    tracing::error!("Failed to apply wallet update: {}", err);
                    continue;
                }
            };
            if changed {
                // The update can't tell us whose txs changed: the chain source reports a spk's
                // activity and its txs in separate updates. bdk's changeset should say which
                // keychains it affected; until it does, we notify every wallet.
                for master_appkey in wallet.master_appkeys() {
                    let txs = wallet.list_transactions(master_appkey);
                    action(master_appkey, txs);
                }
            }
        }
    }
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct ChainStatus {
    /// `None` while the network is held.
    pub mode: Option<ServerMode>,
    /// Why the network is kept offline although the user did not turn it off.
    pub held: Option<HeldReason>,
    /// The primary public server or the user's own node. Empty while the network is held.
    pub primary_url: String,
    /// Empty unless public servers are chosen.
    pub backup_url: String,
    pub on_backup: bool,
    pub state: ChainStatusState,
    /// While disconnected, why there is no connection, if that is known.
    pub problem: Option<ConnProblem>,
    /// While the user's own node is connected but still syncing, its newest block. What it says
    /// about a wallet may be out of date.
    pub syncing_at: Option<u32>,
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct ConnProblem {
    pub kind: ProblemKind,
    /// For the user to read.
    pub text: String,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum ProblemKind {
    /// Nothing answers, or no longer.
    Unreachable,
    /// The server answers but can't look up addresses, or not yet.
    NotReady,
    /// The server answers, but not in a way we accept.
    Unusable,
}

#[derive(Clone, Copy, PartialEq, Eq, Debug)]
pub enum ChainStatusState {
    /// No connection is wanted now
    Idle,
    Connecting,
    Connected,
    Disconnected,
}

#[cfg(test)]
pub(super) mod test {
    use super::*;
    use crate::settings::ElectrumEnabled;
    use bdk_electrum_streaming::electrum_streaming_client::ElectrumScriptHash;
    use frostsnap_core::schnorr_fun::fun::Point;
    use frostsnap_core::tweak::{BitcoinAccountKeychain, BitcoinBip32Path, NormalIndex};
    use std::sync::atomic::Ordering;
    use std::time::Duration;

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

    struct StatusChannel(sync::Mutex<std::sync::mpsc::Sender<ChainStatus>>);

    impl Sink<ChainStatus> for StatusChannel {
        fn send(&self, state: ChainStatus) {
            let _ = self.0.lock().unwrap().send(state);
        }
    }

    /// Async test servers on their own runtime thread, stopped when dropped.
    pub(in crate::bitcoin) struct Servers {
        stop: Option<futures::channel::oneshot::Sender<()>>,
        thread: Option<std::thread::JoinHandle<()>>,
    }

    impl Drop for Servers {
        fn drop(&mut self) {
            drop(self.stop.take());
            if let Some(thread) = self.thread.take() {
                let _ = thread.join();
            }
        }
    }

    pub(in crate::bitcoin) fn start_servers<T, Fut>(
        make: impl FnOnce() -> Fut + Send + 'static,
    ) -> (T, Servers)
    where
        T: Send + 'static,
        Fut: std::future::Future<Output = T>,
    {
        let (made_tx, made_rx) = std::sync::mpsc::channel();
        let (stop, stopped) = futures::channel::oneshot::channel::<()>();
        let thread = std::thread::spawn(move || {
            let rt = tokio::runtime::Builder::new_current_thread()
                .enable_all()
                .build()
                .unwrap();
            rt.block_on(async {
                made_tx.send(make().await).unwrap();
                let _ = stopped.await;
            })
        });
        let made = made_rx.recv().unwrap();
        (
            made,
            Servers {
                stop: Some(stop),
                thread: Some(thread),
            },
        )
    }

    pub(in crate::bitcoin) struct LiveLoop {
        pub(in crate::bitcoin) client: ChainClient,
        statuses: std::sync::mpsc::Receiver<ChainStatus>,
        thread: std::thread::JoinHandle<()>,
    }

    fn public(enabled: ElectrumEnabled, primary: &str, backup: &str) -> ElectrumConfig {
        ElectrumConfig::Public {
            enabled,
            primary: primary.into(),
            backup: backup.into(),
        }
    }

    fn live_loop(enabled: ElectrumEnabled, primary: String, backup: String) -> LiveLoop {
        live_loop_after(public(enabled, &primary, &backup), |_| {})
    }

    /// Instead of the minute that users wait.
    pub(in crate::bitcoin) const TIP_CHECK_DELAY: Duration = Duration::from_millis(50);

    pub(in crate::bitcoin) fn live_loop_after(
        config: ElectrumConfig,
        before_the_loop_runs: impl FnOnce(&ChainClient),
    ) -> LiveLoop {
        let mut db = rusqlite::Connection::open_in_memory().unwrap();
        let certs =
            Persisted::<TrustedCertificates>::new(&mut db, bitcoin::Network::Signet).unwrap();
        let genesis = conn_loop::tests::signet_genesis();
        let (client, mut handler) = ChainClient::new(genesis, config, certs);
        handler.tip_check_delay = TIP_CHECK_DELAY;
        let (status_tx, statuses) = std::sync::mpsc::channel();
        client.set_status_sink(Box::new(StatusChannel(sync::Mutex::new(status_tx))));
        before_the_loop_runs(&client);
        let thread = std::thread::spawn(move || {
            let (update_sender, _update_recv) = mpsc::unbounded();
            let chain_tip = CheckPoint::new(bdk_chain::BlockId {
                height: 0,
                hash: genesis,
            });
            let rt = tokio::runtime::Builder::new_current_thread()
                .enable_all()
                .build()
                .unwrap();
            rt.block_on(handler.into_conn_loop(chain_tip, update_sender).run());
        });
        LiveLoop {
            client,
            statuses,
            thread,
        }
    }

    pub(in crate::bitcoin) fn empty_transaction() -> bitcoin::Transaction {
        bitcoin::Transaction {
            version: bitcoin::transaction::Version::TWO,
            lock_time: bitcoin::absolute::LockTime::ZERO,
            input: vec![],
            output: vec![],
        }
    }

    impl LiveLoop {
        pub(in crate::bitcoin) fn wait_for(
            &self,
            within: Duration,
            what: &str,
            pred: impl Fn(&ChainStatus) -> bool,
        ) {
            let deadline = std::time::Instant::now() + within;
            loop {
                let left = deadline.saturating_duration_since(std::time::Instant::now());
                match self.statuses.recv_timeout(left) {
                    Ok(status) if pred(&status) => return,
                    Ok(_) => {}
                    Err(_) => panic!("status never became {what} within {within:?}"),
                }
            }
        }

        /// Every status up to the first that `pred` accepts, that one included.
        pub(in crate::bitcoin) fn statuses_until(
            &self,
            within: Duration,
            pred: impl Fn(&ChainStatus) -> bool,
        ) -> Vec<ChainStatus> {
            let seen = std::cell::RefCell::new(vec![]);
            self.wait_for(within, "the last one", |status| {
                seen.borrow_mut().push(status.clone());
                pred(status)
            });
            seen.into_inner()
        }

        pub(in crate::bitcoin) fn broadcast_within(
            &self,
            within: Duration,
        ) -> Result<bitcoin::Txid> {
            let (tx, rx) = std::sync::mpsc::channel();
            std::thread::spawn({
                let client = self.client.clone();
                move || {
                    let _ = tx.send(client.broadcast(empty_transaction()));
                }
            });
            rx.recv_timeout(within)
                .unwrap_or_else(|_| panic!("the broadcast was not answered within {within:?}"))
        }

        pub(in crate::bitcoin) fn probe_within(
            &self,
            url: &str,
            within: Duration,
        ) -> ConnectionResult {
            let (tx, rx) = std::sync::mpsc::channel();
            std::thread::spawn({
                let client = self.client.clone();
                let url = url.to_string();
                move || {
                    let result = client.probe_electrum_server(&url);
                    let _ = tx.send(result);
                }
            });
            rx.recv_timeout(within)
                .unwrap_or_else(|_| panic!("the probe of {url} was not answered within {within:?}"))
                .unwrap()
        }
    }

    fn connected_to(url: &str, on_backup: bool) -> impl Fn(&ChainStatus) -> bool + '_ {
        move |s| {
            s.state == ChainStatusState::Connected
                && s.on_backup == on_backup
                && (if on_backup {
                    &s.backup_url
                } else {
                    &s.primary_url
                }) == url
        }
    }

    /// The v0.4.1 settings hang: with both configured servers unreachable, a server edit made in
    /// settings is answered and applied.
    #[test]
    fn server_edit_applies_while_every_server_is_failing() {
        let ((primary, backup, healthy), _servers) = start_servers(|| async {
            (
                conn_loop::tests::refused_url().await,
                conn_loop::tests::refused_url().await,
                conn_loop::tests::spawn_fake_signet_server().await,
            )
        });
        let live = live_loop(ElectrumEnabled::All, primary, backup.clone());

        live.client.start();
        live.wait_for(Duration::from_secs(10), "Disconnected", |s| {
            s.state == ChainStatusState::Disconnected
        });

        let probe = live.probe_within(&healthy, Duration::from_secs(10));
        assert!(matches!(probe, ConnectionResult::Success), "{probe:?}");

        live.client
            .set_config(public(ElectrumEnabled::All, &healthy, &backup));
        live.wait_for(
            conn_loop::RECONNECT_DELAY,
            "Connected to the edited server",
            connected_to(&healthy, false),
        );
    }

    /// The probe doesn't wait for the loop even mid-connect, where the loop is busy for up to
    /// two connect timeouts.
    #[test]
    fn probe_answers_while_the_loop_is_stuck_connecting() {
        let ((primary, backup, healthy), _servers) = start_servers(|| async {
            (
                conn_loop::tests::spawn_hanging_server().await,
                conn_loop::tests::spawn_hanging_server().await,
                conn_loop::tests::spawn_fake_signet_server().await,
            )
        });
        let live = live_loop(ElectrumEnabled::All, primary, backup);

        live.client.start();
        live.wait_for(Duration::from_secs(2), "Connecting", |s| {
            s.state == ChainStatusState::Connecting
        });

        let probe = live.probe_within(&healthy, conn_loop::CONNECT_TIMEOUT / 5);
        assert!(matches!(probe, ConnectionResult::Success), "{probe:?}");
    }

    #[test]
    fn choosing_the_backup_mid_connect_takes_effect_at_once() {
        let ((primary, backup), _servers) = start_servers(|| async {
            (
                conn_loop::tests::spawn_hanging_server().await,
                conn_loop::tests::spawn_fake_signet_server().await,
            )
        });
        let live = live_loop(ElectrumEnabled::All, primary, backup.clone());

        live.client.start();
        live.wait_for(Duration::from_secs(2), "Connecting to the primary", |s| {
            s.state == ChainStatusState::Connecting && !s.on_backup
        });

        live.client.connect_to(true).unwrap();
        live.wait_for(
            conn_loop::CONNECT_TIMEOUT / 5,
            "Connected to the backup",
            connected_to(&backup, true),
        );
    }

    #[test]
    fn disabling_mid_connect_parks_at_once() {
        let ((primary, backup), _servers) = start_servers(|| async {
            (
                conn_loop::tests::spawn_hanging_server().await,
                conn_loop::tests::spawn_hanging_server().await,
            )
        });
        let live = live_loop(ElectrumEnabled::All, primary.clone(), backup.clone());

        live.client.start();
        live.wait_for(Duration::from_secs(2), "Connecting", |s| {
            s.state == ChainStatusState::Connecting
        });

        live.client
            .set_config(public(ElectrumEnabled::None, &primary, &backup));
        live.wait_for(conn_loop::CONNECT_TIMEOUT / 5, "Idle", |s| {
            s.state == ChainStatusState::Idle
        });
    }

    #[test]
    fn opens_no_connection_before_start_or_while_disabled() {
        let ((url, accepted), _servers) =
            start_servers(conn_loop::tests::spawn_counting_signet_server);
        let live = live_loop(ElectrumEnabled::All, url.clone(), url.clone());

        std::thread::sleep(Duration::from_millis(500));
        assert_eq!(accepted.load(Ordering::SeqCst), 0, "connected before start");

        live.client
            .set_config(public(ElectrumEnabled::None, &url, &url));
        live.client.start();
        live.client.reconnect();
        std::thread::sleep(Duration::from_millis(500));
        assert_eq!(
            accepted.load(Ordering::SeqCst),
            0,
            "connected while disabled"
        );

        live.client
            .set_config(public(ElectrumEnabled::All, &url, &url));
        live.wait_for(
            Duration::from_secs(2),
            "Connected once enabled",
            connected_to(&url, false),
        );
    }

    /// The #508 regression: changing the slot we are not on must not disturb the session.
    #[test]
    fn changing_the_other_slot_leaves_the_session_alone() {
        let (((primary, primary_accepted), backup, other_backup), _servers) =
            start_servers(|| async {
                (
                    conn_loop::tests::spawn_counting_signet_server().await,
                    conn_loop::tests::spawn_fake_signet_server().await,
                    conn_loop::tests::spawn_fake_signet_server().await,
                )
            });
        let live = live_loop(ElectrumEnabled::All, primary.clone(), backup.clone());

        live.client.start();
        live.wait_for(
            Duration::from_secs(2),
            "Connected to the primary",
            connected_to(&primary, false),
        );
        let sessions = primary_accepted.load(Ordering::SeqCst);

        for (enabled, backup) in [
            (ElectrumEnabled::PrimaryOnly, &backup),
            (ElectrumEnabled::PrimaryOnly, &other_backup),
            (ElectrumEnabled::All, &other_backup),
        ] {
            live.client.set_config(public(enabled, &primary, backup));
        }
        std::thread::sleep(Duration::from_millis(500));

        assert_eq!(primary_accepted.load(Ordering::SeqCst), sessions);
        let after: Vec<ChainStatus> = live.statuses.try_iter().collect();
        assert!(
            after.iter().all(|s| s.state == ChainStatusState::Connected),
            "{:?}",
            after.iter().map(|s| s.state).collect::<Vec<_>>()
        );
        assert_eq!(
            after.last().map(|s| s.backup_url.as_str()),
            Some(other_backup.as_str())
        );
    }

    #[test]
    fn reconnect_replaces_a_healthy_session() {
        let ((url, accepted), _servers) =
            start_servers(conn_loop::tests::spawn_counting_signet_server);
        let live = live_loop(ElectrumEnabled::PrimaryOnly, url.clone(), url.clone());

        live.client.start();
        live.wait_for(
            Duration::from_secs(2),
            "Connected",
            connected_to(&url, false),
        );
        let sessions = accepted.load(Ordering::SeqCst);

        live.client.reconnect();
        live.wait_for(Duration::from_secs(2), "Connecting", |s| {
            s.state == ChainStatusState::Connecting
        });
        live.wait_for(
            Duration::from_secs(2),
            "Connected again",
            connected_to(&url, false),
        );
        assert!(accepted.load(Ordering::SeqCst) > sessions);
    }

    #[test]
    fn a_session_the_server_ends_fails_over_and_backs_off() {
        let (((primary, primary_accepts), (backup, backup_accepts)), _servers) =
            start_servers(|| async {
                (
                    conn_loop::tests::spawn_closing_signet_server().await,
                    conn_loop::tests::spawn_closing_signet_server().await,
                )
            });
        let live = live_loop(ElectrumEnabled::All, primary.clone(), backup);

        live.client.start();
        live.wait_for(
            Duration::from_secs(2),
            "Connected to the primary",
            connected_to(&primary, false),
        );
        let deadline = std::time::Instant::now() + 4 * conn_loop::RECONNECT_DELAY;
        while primary_accepts.lock().unwrap().len() < 2 && std::time::Instant::now() < deadline {
            std::thread::sleep(Duration::from_millis(20));
        }

        let primary_accepts = primary_accepts.lock().unwrap().clone();
        let backup_accepts = backup_accepts.lock().unwrap().clone();
        assert!(
            primary_accepts.len() >= 2 && !backup_accepts.is_empty(),
            "expected primary, backup, primary; primary {primary_accepts:?}, backup {backup_accepts:?}"
        );
        let (first, retry, other) = (primary_accepts[0], primary_accepts[1], backup_accepts[0]);
        assert!(
            first < other && other < retry,
            "the primary was retried before the backup was tried"
        );
        assert!(
            other - first >= conn_loop::RECONNECT_DELAY,
            "the backup was tried {:?} after the primary's session ended, without backing off",
            other - first
        );
        assert!(
            retry - other >= conn_loop::RECONNECT_DELAY,
            "the primary was retried {:?} after the backup's session ended, without backing off",
            retry - other
        );
    }

    #[test]
    fn a_broadcast_while_disconnected_is_refused_and_never_sent_later() {
        let ((dead, (server, broadcasts)), _servers) = start_servers(|| async {
            (
                conn_loop::tests::refused_url().await,
                conn_loop::tests::spawn_broadcast_recording_signet_server().await,
            )
        });
        let live = live_loop(ElectrumEnabled::PrimaryOnly, dead.clone(), dead);
        live.client.start();
        live.wait_for(Duration::from_secs(2), "Disconnected", |s| {
            s.state == ChainStatusState::Disconnected
        });

        assert!(live.broadcast_within(Duration::from_secs(1)).is_err());

        live.client
            .set_config(public(ElectrumEnabled::PrimaryOnly, &server, &server));
        live.wait_for(
            Duration::from_secs(2),
            "Connected",
            connected_to(&server, false),
        );
        std::thread::sleep(Duration::from_millis(500));
        assert!(
            broadcasts.lock().unwrap().is_empty(),
            "the refused broadcast reached the server once it connected"
        );

        live.broadcast_within(Duration::from_secs(2)).unwrap();
        assert_eq!(broadcasts.lock().unwrap().len(), 1);
    }

    #[test]
    fn choosing_the_backup_before_the_loop_runs_takes_effect() {
        let ((primary, backup), _servers) = start_servers(|| async {
            (
                conn_loop::tests::spawn_fake_signet_server().await,
                conn_loop::tests::spawn_fake_signet_server().await,
            )
        });
        let live = live_loop_after(public(ElectrumEnabled::All, &primary, &backup), |client| {
            client.connect_to(true).unwrap()
        });

        live.wait_for(
            Duration::from_secs(2),
            "Connected to the backup",
            connected_to(&backup, true),
        );
    }

    #[test]
    fn the_loop_stops_when_every_client_is_gone() {
        let live = live_loop(
            ElectrumEnabled::All,
            "tcp://127.0.0.1:1".into(),
            "tcp://127.0.0.1:1".into(),
        );
        drop(live.client);
        let deadline = std::time::Instant::now() + Duration::from_secs(2);
        while !live.thread.is_finished() {
            assert!(
                std::time::Instant::now() < deadline,
                "the loop kept running with no client"
            );
            std::thread::sleep(Duration::from_millis(10));
        }
    }

    #[test]
    fn should_connect_requires_started_and_enabled() {
        let mut desired = Desired::new(public(ElectrumEnabled::All, "tcp://p:1", "tcp://b:1"));
        assert!(!desired.should_connect(), "not started");
        desired.started = true;
        assert!(desired.should_connect());
        desired.config = public(ElectrumEnabled::None, "tcp://p:1", "tcp://b:1");
        assert!(!desired.should_connect(), "disabled");
    }
}
