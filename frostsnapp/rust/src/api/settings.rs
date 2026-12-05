use anyhow::{anyhow, Result};
use bitcoin::constants::genesis_block;
use bitcoin::Network as BitcoinNetwork;
use flutter_rust_bridge::frb;
use frostsnap_coordinator::bitcoin::chain_sync::{
    test_electrum_server, ChainClient, ElectrumConfig, SUPPORTED_NETWORKS,
};
pub use frostsnap_coordinator::bitcoin::chain_sync::{
    ChainStatus, ChainStatusState, ConnectionResult,
};
pub use frostsnap_coordinator::bitcoin::tofu::trust::ServerTrust;
use frostsnap_coordinator::bitcoin::tofu::trust::{certificate_host, server_trust};
use frostsnap_coordinator::bitcoin::tofu::trusted_certs::TrustedCertificates;
pub use frostsnap_coordinator::bitcoin::tofu::verifier::UntrustedCertificate;
use frostsnap_coordinator::persist::{Persist, Persisted};
use frostsnap_coordinator::settings::Settings as RSettings;
pub use frostsnap_coordinator::settings::{Appearance, BlockExplorer, ElectrumEnabled};
use std::collections::HashMap;
use std::path::PathBuf;
use std::sync::{Arc, Mutex};
use std::thread;

use crate::frb_generated::StreamSink;
use crate::sink_wrap::SinkWrap;

use super::coordinator::Coordinator;
use super::super_wallet::SuperWallet;

#[frb(opaque)]
pub struct Settings {
    settings: Persisted<RSettings>,
    db: Arc<Mutex<rusqlite::Connection>>,
    chain_clients: HashMap<BitcoinNetwork, ChainClient>,

    #[allow(unused)]
    app_directory: PathBuf,
    loaded_wallets: HashMap<BitcoinNetwork, SuperWallet>,

    developer_settings_stream: Option<StreamSink<DeveloperSettings>>,
    display_settings_stream: Option<StreamSink<DisplaySettings>>,
    electrum_settings_stream: Option<StreamSink<ElectrumSettings>>,
    explorer_settings_stream: Option<StreamSink<ExplorerSettings>>,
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
                    .add(<$type_name>::from_settings(&self.settings))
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
            Persisted::new(&mut *db_, ())?
        };

        let mut loaded_wallets: HashMap<BitcoinNetwork, SuperWallet> = Default::default();
        let mut chain_apis = HashMap::new();

        for network in SUPPORTED_NETWORKS {
            let electrum_config = ElectrumConfig {
                enabled: persisted.get_electrum_enabled(network),
                primary: persisted.get_electrum_server(network),
                backup: persisted.get_backup_electrum_server(network),
            };

            let genesis_hash = genesis_block(bitcoin::params::Params::new(network)).block_hash();

            // Load trusted certificates for this network from the database
            let trusted_certificates = {
                let mut db_ = db.lock().unwrap();
                use frostsnap_coordinator::bitcoin::tofu::trusted_certs::TrustedCertificates;
                use frostsnap_coordinator::persist::Persisted;
                Persisted::<TrustedCertificates>::new(&mut *db_, network)?
            };

            let (chain_api, conn_handler) = ChainClient::new(
                genesis_hash,
                electrum_config,
                trusted_certificates,
                db.clone(),
            );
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
            settings: persisted,
            app_directory,
            chain_clients: chain_apis,
            developer_settings_stream: Default::default(),
            display_settings_stream: Default::default(),
            electrum_settings_stream: Default::default(),
            explorer_settings_stream: Default::default(),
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

    settings_impl!(
        explorer_settings_stream,
        emit_explorer_settings,
        sub_explorer_settings,
        ExplorerSettings
    );

    /// Finish the wallet deletions the app stopped partway through, in every network's wallet.
    /// A failure is logged, since a launch has to go on, and the next launch tries again.
    pub(crate) fn finish_pending_deletions(&self, coord: &Coordinator) {
        for wallet in self.loaded_wallets.values() {
            if let Err(err) = wallet.finish_pending_deletions(coord) {
                tracing::error!(
                    err = err.to_string(),
                    "failed to finish a pending wallet deletion"
                );
            }
        }
    }

    #[frb(sync)]
    pub fn get_super_wallet(&self, network: BitcoinNetwork) -> Result<SuperWallet> {
        self.loaded_wallets
            .get(&network)
            .cloned()
            .ok_or(anyhow!("unsupported network {:?}", network))
    }

    pub fn set_developer_mode(&mut self, value: bool) -> Result<()> {
        let mut db = self.db.lock().unwrap();
        self.settings.mutate2(&mut *db, |settings, update| {
            settings.set_developer_mode(value, update);
            Ok(())
        })?;

        self.emit_developer_settings();

        Ok(())
    }

    #[frb(sync)]
    pub fn is_in_developer_mode(&self) -> bool {
        self.settings.developer_mode
    }

    pub fn set_hide_balance(&mut self, value: bool) -> Result<()> {
        let mut db = self.db.lock().unwrap();
        self.settings.mutate2(&mut *db, |settings, update| {
            settings.set_hide_balance(value, update);
            Ok(())
        })?;

        self.emit_display_settings();

        Ok(())
    }

    #[frb(sync)]
    pub fn hide_balance(&self) -> bool {
        self.settings.hide_balance
    }

    pub fn set_appearance(&mut self, value: Appearance) -> Result<()> {
        let mut db = self.db.lock().unwrap();
        self.settings.mutate2(&mut *db, |settings, update| {
            settings.set_appearance(value, update);
            Ok(())
        })?;

        self.emit_display_settings();

        Ok(())
    }

    /// `None` until the user picks one; the app supplies a per-platform default.
    #[frb(sync)]
    pub fn appearance(&self) -> Option<Appearance> {
        self.settings.appearance
    }

    /// Save `url` as `network`'s primary or backup server, once ElectrumServerCheck has tested
    /// the server. Nothing here waits on the network.
    pub fn set_electrum_server(
        &mut self,
        network: BitcoinNetwork,
        url: String,
        is_backup: bool,
    ) -> Result<()> {
        let chain_api = self
            .chain_clients
            .get(&network)
            .ok_or_else(|| anyhow!("network not supported {}", network))?;
        // Persist first, since the persisted config is authoritative, then push the new url
        // into the live watch, which reconnects, and emit. A persistence failure never leaves
        // the handler on a url that wasn't saved.
        {
            let mut db = self.db.lock().unwrap();
            self.settings.mutate2(&mut *db, |settings, update| {
                if is_backup {
                    settings.set_backup_electrum_server(network, url.clone(), update);
                } else {
                    settings.set_electrum_server(network, url.clone(), update);
                }
                Ok(())
            })?;
        }
        chain_api.set_electrum_url(url, is_backup);
        self.emit_electrum_settings();
        Ok(())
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
        &mut self,
        network: BitcoinNetwork,
        primary: String,
        backup: String,
    ) -> Result<()> {
        let mut db = self.db.lock().unwrap();
        self.settings.mutate2(&mut *db, |settings, update| {
            settings.set_electrum_server(network, primary.clone(), update);
            settings.set_backup_electrum_server(network, backup.clone(), update);
            Ok(())
        })?;

        let chain_api = self
            .chain_clients
            .get(&network)
            .ok_or_else(|| anyhow!("network not supported {}", network))?;

        chain_api.set_urls(primary, backup);

        self.emit_electrum_settings();
        Ok(())
    }

    pub fn set_electrum_enabled(
        &mut self,
        network: BitcoinNetwork,
        enabled: ElectrumEnabled,
    ) -> Result<()> {
        let mut db = self.db.lock().unwrap();
        self.settings.mutate2(&mut *db, |settings, update| {
            settings.set_electrum_enabled(network, enabled, update);
            Ok(())
        })?;

        let chain_api = self
            .chain_clients
            .get(&network)
            .ok_or_else(|| anyhow!("network not supported {}", network))?;

        chain_api.set_enabled(enabled);

        self.emit_electrum_settings();
        Ok(())
    }

    /// A handle that tests servers and reads their certificate trust without holding Settings.
    #[frb(sync)]
    pub fn electrum_server_check(&self) -> ElectrumServerCheck {
        ElectrumServerCheck {
            db: self.db.clone(),
            chain_clients: self.chain_clients.clone(),
        }
    }

    #[frb(sync)]
    pub fn explorer_settings(&self) -> ExplorerSettings {
        ExplorerSettings::from_settings(&self.settings)
    }

    /// Send `network`'s "View in explorer" links to `explorer`, or hide them with
    /// [`BlockExplorer::None`]. A custom explorer's url is checked first.
    pub fn set_block_explorer(
        &mut self,
        network: BitcoinNetwork,
        explorer: BlockExplorer,
    ) -> Result<()> {
        let explorer = match explorer {
            BlockExplorer::Custom(url) => BlockExplorer::custom(&url)?,
            explorer => explorer,
        };
        let mut db = self.db.lock().unwrap();
        self.settings.mutate2(&mut *db, |settings, update| {
            settings.set_block_explorer(network, explorer, update);
            Ok(())
        })?;
        drop(db);

        self.emit_explorer_settings();
        Ok(())
    }

    pub fn connect_to(&self, network: BitcoinNetwork, use_backup: bool) -> Result<()> {
        let chain_api = self
            .chain_clients
            .get(&network)
            .ok_or_else(|| anyhow!("network not supported {}", network))?;

        chain_api.connect_to(use_backup);
        Ok(())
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
    pub appearance: Option<Appearance>,
}

impl DisplaySettings {
    fn from_settings(settings: &RSettings) -> Self {
        DisplaySettings {
            hide_balance: settings.hide_balance,
            appearance: settings.appearance,
        }
    }
}

pub struct ElectrumServer {
    pub network: BitcoinNetwork,
    pub url: String,
    pub backup_url: String,
    pub enabled: ElectrumEnabled,
}

pub struct ElectrumSettings {
    pub electrum_servers: Vec<ElectrumServer>,
}

impl ElectrumSettings {
    fn from_settings(settings: &RSettings) -> Self {
        let electrum_servers = SUPPORTED_NETWORKS
            .into_iter()
            .map(|network| {
                let url = settings.get_electrum_server(network);
                let backup_url = settings.get_backup_electrum_server(network);
                let enabled = settings.get_electrum_enabled(network);
                ElectrumServer {
                    network,
                    url,
                    backup_url,
                    enabled,
                }
            })
            .collect::<Vec<_>>();
        ElectrumSettings { electrum_servers }
    }
}

/// Tests Electrum servers and reads how their connections are protected. It's a handle of its
/// own because the bridge holds Settings for as long as a call on Settings runs. A test waits on
/// the network for seconds, and on Settings it would hold up every other setting meanwhile, the
/// app's synchronous reads included.
#[frb(opaque)]
pub struct ElectrumServerCheck {
    db: Arc<Mutex<rusqlite::Connection>>,
    chain_clients: HashMap<BitcoinNetwork, ChainClient>,
}

impl ElectrumServerCheck {
    /// Connect to `url` once to see whether it serves `network`, without saving it or trusting
    /// a certificate.
    pub fn test(&self, network: BitcoinNetwork, url: String) -> Result<ConnectionResult> {
        let trusted_certificates = self.trusted_certificates(network)?;
        Ok(test_electrum_server(network, &url, &trusted_certificates))
    }

    /// How a connection to `url` on `network` is protected.
    pub fn trust(&self, network: BitcoinNetwork, url: String) -> Result<ServerTrust> {
        Ok(server_trust(&url, &self.trusted_certificates(network)?))
    }

    /// Trust `certificate` for the host of `server_url` on `network`. The certificate is saved
    /// before this returns, so a test or a trust read straight after sees it. The connection
    /// handler gets it too, for the copy it connects with.
    pub fn trust_certificate(
        &self,
        network: BitcoinNetwork,
        server_url: String,
        certificate: Vec<u8>,
    ) -> Result<()> {
        let chain_client = self
            .chain_clients
            .get(&network)
            .ok_or_else(|| anyhow!("network not supported {}", network))?;
        {
            let mut db = self.db.lock().unwrap();
            let mut store = Persisted::<TrustedCertificates>::new(&mut *db, network)?;
            store.mutate2(&mut *db, |store, update| {
                let host = certificate_host(&server_url).to_string();
                store.add_certificate(certificate.clone().into(), host, update);
                Ok(())
            })?;
        }
        chain_client.trust_certificate(server_url, certificate);
        Ok(())
    }

    /// The certificates the user trusted on `network`, read fresh, since the connection handler
    /// keeps its own copy and saves each change as it makes the change.
    fn trusted_certificates(&self, network: BitcoinNetwork) -> Result<TrustedCertificates> {
        let mut db = self.db.lock().unwrap();
        TrustedCertificates::load(&mut db, network)
    }
}

/// Where each network's "View in explorer" links go.
pub struct ExplorerSettings {
    pub explorers: Vec<NetworkExplorer>,
}

pub struct NetworkExplorer {
    pub network: BitcoinNetwork,
    pub explorer: BlockExplorer,
    /// What a transaction id goes on the end of, or `None` when the links stay hidden.
    pub tx_url_base: Option<String>,
}

impl ExplorerSettings {
    fn from_settings(settings: &RSettings) -> Self {
        let explorers = SUPPORTED_NETWORKS
            .into_iter()
            .map(|network| {
                let explorer = settings.get_block_explorer(network);
                NetworkExplorer {
                    network,
                    tx_url_base: explorer.tx_url_base(network),
                    explorer,
                }
            })
            .collect();
        ExplorerSettings { explorers }
    }
}

/// The explorers the app knows for `network`, other than none or a custom one.
#[frb(sync)]
pub fn known_block_explorers(network: BitcoinNetwork) -> Vec<BlockExplorer> {
    BlockExplorer::known(network)
}

pub struct PublicElectrumServer {
    /// Who runs the server, as the user would know them.
    pub name: String,
    pub url: String,
}

/// The public Electrum servers the app offers for `network`, from a list fixed in the app.
#[frb(sync)]
pub fn public_electrum_servers(network: BitcoinNetwork) -> Vec<PublicElectrumServer> {
    frostsnap_coordinator::bitcoin::public_servers::public_electrum_servers(network)
        .iter()
        .map(|server| PublicElectrumServer {
            name: server.operator.to_string(),
            url: server.url.to_string(),
        })
        .collect()
}

#[frb(mirror(ChainStatus))]
pub struct _ChainStatus {
    pub primary_url: String,
    pub backup_url: String,
    pub on_backup: bool,
    pub state: ChainStatusState,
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

#[frb(mirror(ServerTrust))]
pub enum _ServerTrust {
    Unencrypted,
    Unsupported,
    PublicAuthorities,
    TrustedOnFirstUse {
        fingerprint: String,
        trusted_since: i64,
    },
}

#[frb(mirror(BlockExplorer))]
pub enum _BlockExplorer {
    MempoolSpace,
    Blockstream,
    None,
    Custom(String),
}

#[frb(mirror(Appearance))]
pub enum _Appearance {
    System,
    Light,
    Dark,
}

#[frb(mirror(ElectrumEnabled))]
pub enum _ElectrumEnabled {
    All,
    PrimaryOnly,
    None,
}
