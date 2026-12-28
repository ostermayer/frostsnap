use anyhow::{anyhow, Result};
use bitcoin::constants::genesis_block;
use bitcoin::Network as BitcoinNetwork;
use flutter_rust_bridge::frb;
use frostsnap_coordinator::bitcoin::chain_sync::{ChainClient, SUPPORTED_NETWORKS};
pub use frostsnap_coordinator::bitcoin::chain_sync::{
    ChainStatus, ChainStatusState, ConnProblem, ConnectionResult, ProblemKind,
};
pub use frostsnap_coordinator::bitcoin::node_check::NodeCheck;
pub use frostsnap_coordinator::bitcoin::node_finder::FoundNode;
pub use frostsnap_coordinator::bitcoin::server_address::Reach;
pub use frostsnap_coordinator::bitcoin::server_config::HeldReason;
use frostsnap_coordinator::bitcoin::server_config::PublicServers;
pub use frostsnap_coordinator::bitcoin::tofu::verifier::UntrustedCertificate;
pub use frostsnap_coordinator::block_explorer::BlockExplorer;
use frostsnap_coordinator::persist::Persisted;
pub use frostsnap_coordinator::settings::{ElectrumEnabled, ServerMode};
use frostsnap_coordinator::settings::{Mutation, Settings as RSettings};
use std::collections::HashMap;
use std::path::PathBuf;
use std::sync::{Arc, Mutex};
use std::thread;

use crate::frb_generated::StreamSink;
use crate::sink_wrap::SinkWrap;

use super::super_wallet::SuperWallet;

#[frb(opaque)]
pub struct Settings {
    /// Behind its own lock so that changing it takes `&self`. The bindings lock this whole object
    /// for a `&mut self` call, which would then wait for a running server test to time out instead
    /// of cancelling it.
    settings: Mutex<Persisted<RSettings>>,
    db: Arc<Mutex<rusqlite::Connection>>,
    chain_clients: HashMap<BitcoinNetwork, ChainClient>,

    #[allow(unused)]
    app_directory: PathBuf,
    loaded_wallets: HashMap<BitcoinNetwork, SuperWallet>,

    developer_settings_stream: Option<StreamSink<DeveloperSettings>>,
    display_settings_stream: Option<StreamSink<DisplaySettings>>,
    electrum_settings_stream: Option<StreamSink<ElectrumSettings>>,
}

macro_rules! settings_impl {
    ($stream_name:ident, $stream_emit_name:ident, $stream_sub:ident, $type_name:ident) => {
        pub fn $stream_sub(&mut self, stream: StreamSink<$type_name>) -> Result<()> {
            self.$stream_name.replace(stream);
            self.$stream_emit_name();
            Ok(())
        }

        fn $stream_emit_name(&self) {
            if let Some(stream) = &self.$stream_name {
                stream
                    .add(<$type_name>::from_settings(&self.settings.lock().unwrap()))
                    .unwrap();
            }
        }
    };
}

impl Settings {
    pub(crate) fn new(
        db: Arc<Mutex<rusqlite::Connection>>,
        app_directory: PathBuf,
    ) -> anyhow::Result<Self> {
        let persisted: Persisted<RSettings> = {
            let mut db_ = db.lock().unwrap();
            Persisted::new(&mut *db_, PublicServers::default())?
        };

        let mut loaded_wallets: HashMap<BitcoinNetwork, SuperWallet> = Default::default();
        let mut chain_apis = HashMap::new();

        for network in SUPPORTED_NETWORKS {
            let electrum_config = persisted.electrum_config(network);

            let genesis_hash = genesis_block(bitcoin::params::Params::new(network)).block_hash();

            // Load trusted certificates for this network from the database
            let trusted_certificates = {
                let mut db_ = db.lock().unwrap();
                use frostsnap_coordinator::bitcoin::tofu::trusted_certs::TrustedCertificates;
                use frostsnap_coordinator::persist::Persisted;
                Persisted::<TrustedCertificates>::new(&mut *db_, network)?
            };

            let (chain_api, conn_handler) =
                ChainClient::new(genesis_hash, electrum_config, trusted_certificates);
            let super_wallet =
                SuperWallet::load_or_new(&app_directory, network, chain_api.clone())?;
            // FIXME: the dependency relationship here is overly convoluted.
            thread::spawn({
                let super_wallet = super_wallet.clone();
                move || {
                    conn_handler.run(super_wallet.inner.clone(), {
                        let wallet_streams = super_wallet.wallet_streams.clone();
                        move |master_appkey, txs| {
                            let wallet_streams = wallet_streams.lock().unwrap();
                            if let Some(stream) = wallet_streams.get(&master_appkey) {
                                if let Err(err) = stream.add(txs.into()) {
                                    tracing::error!(
                                        {
                                            master_appkey = master_appkey.to_redacted_string(),
                                            err = err.to_string(),
                                        },
                                        "Failed to add txs to stream"
                                    );
                                }
                            }
                        }
                    })
                }
            });
            loaded_wallets.insert(network, super_wallet);
            chain_apis.insert(network, chain_api);
        }

        Ok(Self {
            loaded_wallets,
            settings: Mutex::new(persisted),
            app_directory,
            chain_clients: chain_apis,
            developer_settings_stream: Default::default(),
            display_settings_stream: Default::default(),
            electrum_settings_stream: Default::default(),
            db,
        })
    }

    settings_impl!(
        developer_settings_stream,
        emit_developer_settings,
        sub_developer_settings,
        DeveloperSettings
    );

    settings_impl!(
        display_settings_stream,
        emit_display_settings,
        sub_display_settings,
        DisplaySettings
    );

    settings_impl!(
        electrum_settings_stream,
        emit_electrum_settings,
        sub_electrum_settings,
        ElectrumSettings
    );

    #[frb(sync)]
    pub fn get_super_wallet(&self, network: BitcoinNetwork) -> Result<SuperWallet> {
        self.loaded_wallets
            .get(&network)
            .cloned()
            .ok_or(anyhow!("unsupported network {:?}", network))
    }

    pub fn set_developer_mode(&self, value: bool) -> Result<()> {
        self.settings.lock().unwrap().mutate_or_keep(
            &mut *self.db.lock().unwrap(),
            |settings, update| {
                settings.set_developer_mode(value, update);
                Ok(())
            },
        )?;

        self.emit_developer_settings();

        Ok(())
    }

    #[frb(sync)]
    pub fn is_in_developer_mode(&self) -> bool {
        self.settings.lock().unwrap().developer_mode
    }

    pub fn set_hide_balance(&self, value: bool) -> Result<()> {
        self.settings.lock().unwrap().mutate_or_keep(
            &mut *self.db.lock().unwrap(),
            |settings, update| {
                settings.set_hide_balance(value, update);
                Ok(())
            },
        )?;

        self.emit_display_settings();

        Ok(())
    }

    #[frb(sync)]
    pub fn hide_balance(&self) -> bool {
        self.settings.lock().unwrap().hide_balance
    }

    /// Check that `url` is an electrum server on `network`, without saving it or touching the
    /// live connection. With the user's own node chosen, only that node is contacted.
    pub fn probe_electrum_server(
        &self,
        network: BitcoinNetwork,
        url: String,
    ) -> Result<ConnectionResult> {
        self.chain_client(network)?.probe_electrum_server(&url)
    }

    /// Check that `url` can be the user's own node, before choosing it. Fails without connecting
    /// if it is a known public server.
    pub fn test_own_node(&self, network: BitcoinNetwork, url: String) -> Result<NodeCheck> {
        let public_servers = self.settings.lock().unwrap().public_servers().clone();
        let node = public_servers.own_node(&url)?;
        self.chain_client(network)?.test_own_node(&node)
    }

    /// Look for a node on this computer that serves `network`, for one second at most. Only for
    /// when the user asks for it.
    pub fn find_own_nodes(&self, network: BitcoinNetwork) -> Result<Vec<FoundNode>> {
        let public_servers = self.settings.lock().unwrap().public_servers().clone();
        self.chain_client(network)?
            .find_own_nodes(network, &public_servers)
    }

    /// Use only the user's own node at `url`, and turn transaction links off if another choice
    /// of servers was in use. When this returns, nothing is connected to any other server.
    pub fn use_own_node(&self, network: BitcoinNetwork, url: String) -> Result<()> {
        self.change_servers(network, |settings, update| {
            settings.use_own_node(network, &url, update)
        })
    }

    /// Leave own-node mode, or replace settings that can't be read, and use these servers.
    pub fn use_public_servers(
        &self,
        network: BitcoinNetwork,
        primary: String,
        backup: String,
    ) -> Result<()> {
        self.change_servers(network, |settings, update| {
            settings.use_public_servers(network, primary, backup, update)
        })
    }

    /// Answer [`HeldReason::UpgradeQuestion`] with "keep using the public backup".
    pub fn keep_public_backup(&self, network: BitcoinNetwork) -> Result<()> {
        self.change_servers(network, |settings, update| {
            settings.keep_public_backup(network, update)
        })
    }

    /// Send `network`'s transaction links to `explorer`, or hide them with
    /// [`BlockExplorer::None`]. The address of a custom explorer is checked first.
    pub fn set_block_explorer(
        &self,
        network: BitcoinNetwork,
        explorer: BlockExplorer,
    ) -> Result<()> {
        let explorer = match explorer {
            BlockExplorer::Custom(url) => BlockExplorer::custom(&url)?,
            explorer => explorer,
        };
        self.settings.lock().unwrap().mutate_or_keep(
            &mut *self.db.lock().unwrap(),
            |settings, update| {
                settings.set_block_explorer(network, explorer, update);
                Ok(())
            },
        )?;
        self.emit_electrum_settings();
        Ok(())
    }

    fn change_servers(
        &self,
        network: BitcoinNetwork,
        change: impl FnOnce(&mut RSettings, &mut Vec<Mutation>) -> Result<()>,
    ) -> Result<()> {
        self.chain_client(network)?
            .change_servers(network, &self.settings, &self.db, change)?;
        self.emit_electrum_settings();
        Ok(())
    }

    pub fn trust_electrum_certificate(
        &self,
        network: BitcoinNetwork,
        server_url: String,
        certificate: Vec<u8>,
    ) -> Result<()> {
        let chain_api = self.chain_client(network)?;
        let mut db = self.db.lock().unwrap();
        chain_api.trust_certificate(&mut db, &server_url, certificate)
    }

    pub fn set_electrum_server(
        &self,
        network: BitcoinNetwork,
        url: String,
        is_backup: bool,
    ) -> Result<()> {
        let (primary, backup) = if is_backup {
            (None, Some(url))
        } else {
            (Some(url), None)
        };
        self.change_servers(network, |settings, update| {
            settings.set_electrum_servers(network, primary, backup, update)
        })
    }

    fn chain_client(&self, network: BitcoinNetwork) -> Result<&ChainClient> {
        self.chain_clients
            .get(&network)
            .ok_or_else(|| anyhow!("network not supported {}", network))
    }

    pub fn subscribe_chain_status(
        &self,
        network: BitcoinNetwork,
        sink: StreamSink<ChainStatus>,
    ) -> Result<()> {
        let chain_api = self
            .chain_clients
            .get(&network)
            .ok_or_else(|| anyhow!("network not supported {}", network))?;

        chain_api.set_status_sink(Box::new(SinkWrap(sink)));
        Ok(())
    }

    pub fn set_electrum_servers(
        &self,
        network: BitcoinNetwork,
        primary: String,
        backup: String,
    ) -> Result<()> {
        self.change_servers(network, |settings, update| {
            settings.set_electrum_servers(network, Some(primary), Some(backup), update)
        })
    }

    pub fn set_electrum_enabled(
        &self,
        network: BitcoinNetwork,
        enabled: ElectrumEnabled,
    ) -> Result<()> {
        self.change_servers(network, |settings, update| {
            settings.set_electrum_enabled(network, enabled, update)
        })
    }

    pub fn connect_to(&self, network: BitcoinNetwork, use_backup: bool) -> Result<()> {
        self.chain_client(network)?.connect_to(use_backup)
    }
}

pub struct DeveloperSettings {
    pub developer_mode: bool,
}

impl DeveloperSettings {
    fn from_settings(settings: &RSettings) -> Self {
        DeveloperSettings {
            developer_mode: settings.developer_mode,
        }
    }
}

pub struct DisplaySettings {
    pub hide_balance: bool,
}

impl DisplaySettings {
    fn from_settings(settings: &RSettings) -> Self {
        DisplaySettings {
            hide_balance: settings.hide_balance,
        }
    }
}

pub struct ElectrumServer {
    pub network: BitcoinNetwork,
    /// `None` while the network is held.
    pub mode: Option<ServerMode>,
    /// Why the network is kept offline until the user makes a choice.
    pub held: Option<HeldReason>,
    /// The primary server, which is the user's own node in own-node mode.
    pub url: String,
    /// The saved backup server. Not used in own-node mode.
    pub backup_url: String,
    pub enabled: ElectrumEnabled,
    /// The primary server to offer when the user turns to public servers.
    pub public_url: String,
    pub explorer: BlockExplorer,
    /// What `explorer` would be if the user turned to public servers now.
    pub public_explorer: BlockExplorer,
    /// What a transaction id goes on the end of to open it in the explorer, or `None` when there
    /// are no links.
    pub tx_url_base: Option<String>,
}

pub struct ElectrumSettings {
    pub electrum_servers: Vec<ElectrumServer>,
}

impl ElectrumSettings {
    fn from_settings(settings: &RSettings) -> Self {
        let electrum_servers = SUPPORTED_NETWORKS
            .into_iter()
            .map(|network| {
                let config = settings.electrum_config(network);
                let url = settings.get_electrum_server(network);
                let backup_url = settings.get_backup_electrum_server(network);
                let enabled = settings.get_electrum_enabled(network);
                let explorer = settings.block_explorer(network);
                ElectrumServer {
                    network,
                    mode: config.mode(),
                    held: config.held(),
                    url,
                    backup_url,
                    enabled,
                    public_url: settings.public_electrum_server(network),
                    public_explorer: settings.block_explorer_when_public(network),
                    tx_url_base: explorer.tx_url_base(network),
                    explorer,
                }
            })
            .collect::<Vec<_>>();
        ElectrumSettings { electrum_servers }
    }
}

/// The explorers the app knows for `network`, other than none or a custom one.
#[frb(sync)]
pub fn known_block_explorers(network: BitcoinNetwork) -> Vec<BlockExplorer> {
    BlockExplorer::known(network)
}

/// The address of the user's own node, as they typed it.
pub struct OwnNodeAddress {
    pub url: String,
    pub tls: bool,
    pub reach: Reach,
}

/// Read what the user typed as the address of their node, without contacting anything. `tls` says
/// whether to encrypt if they typed no scheme. Fails with what is wrong with the address.
#[frb(sync)]
pub fn read_own_node_address(typed: String, tls: bool) -> Result<OwnNodeAddress> {
    let node = PublicServers::default().read_own_node(&typed, tls)?;
    Ok(OwnNodeAddress {
        url: node.url().to_string(),
        tls: node.tls(),
        reach: node.reach(),
    })
}

#[frb(mirror(ChainStatus))]
pub struct _ChainStatus {
    pub mode: Option<ServerMode>,
    pub held: Option<HeldReason>,
    pub primary_url: String,
    pub backup_url: String,
    pub on_backup: bool,
    pub state: ChainStatusState,
    pub problem: Option<ConnProblem>,
    pub syncing_at: Option<u32>,
}

#[frb(mirror(ConnProblem))]
pub struct _ConnProblem {
    pub kind: ProblemKind,
    pub text: String,
}

#[frb(mirror(ProblemKind))]
pub enum _ProblemKind {
    Unreachable,
    NotReady,
    Unusable,
}

#[frb(mirror(ChainStatusState))]
pub enum _ChainStatusState {
    Idle,
    Connecting,
    Connected,
    Disconnected,
}

#[frb(mirror(ConnectionResult))]
pub enum _ConnectionResult {
    Success,
    CertificatePromptNeeded(UntrustedCertificate),
    Failed(String),
}

#[frb(mirror(UntrustedCertificate))]
pub struct _UntrustedCertificate {
    pub fingerprint: String,
    pub server_url: String,
    pub is_changed: bool,
    pub old_fingerprint: Option<String>,
    pub certificate_der: Vec<u8>,
    pub valid_for_names: Option<Vec<String>>,
}

#[frb(mirror(ElectrumEnabled))]
pub enum _ElectrumEnabled {
    All,
    PrimaryOnly,
    None,
}

#[frb(mirror(ServerMode))]
pub enum _ServerMode {
    Public,
    OwnNode,
}

#[frb(mirror(HeldReason))]
pub enum _HeldReason {
    UpgradeQuestion,
    UnreadableSettings,
}

#[frb(mirror(NodeCheck))]
pub enum _NodeCheck {
    Ready { software: String, height: u32 },
    Syncing { height: u32, tip_time: u32 },
    MissingAddressIndex,
    IndexBusy,
    WrongNetwork,
    CertificatePromptNeeded(UntrustedCertificate),
    Failed(String),
}

#[frb(mirror(FoundNode))]
pub struct _FoundNode {
    pub url: String,
    pub check: NodeCheck,
}

#[frb(mirror(Reach))]
pub enum _Reach {
    ThisComputer,
    LocalNetwork,
    Internet,
}

#[frb(mirror(BlockExplorer))]
pub enum _BlockExplorer {
    MempoolSpace,
    Blockstream,
    None,
    Custom(String),
}
