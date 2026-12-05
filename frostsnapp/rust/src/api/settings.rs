use anyhow::{anyhow, Result};
use bitcoin::constants::genesis_block;
use bitcoin::Network as BitcoinNetwork;
use flutter_rust_bridge::frb;
use frostsnap_coordinator::bitcoin::chain_sync::{ChainClient, ElectrumConfig, SUPPORTED_NETWORKS};
pub use frostsnap_coordinator::bitcoin::chain_sync::{
    ChainStatus, ChainStatusState, ConnectionResult,
};
pub use frostsnap_coordinator::bitcoin::tofu::verifier::UntrustedCertificate;
use frostsnap_coordinator::persist::Persisted;
pub use frostsnap_coordinator::settings::{Appearance, ElectrumEnabled};
use frostsnap_coordinator::settings::{NotificationSetting, Settings as RSettings};
pub use frostsnap_coordinator::table_layout::{ColumnSort, ColumnWidth, DesktopTable, TableLayout};
use frostsnap_core::KeyId;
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
    notification_settings_stream: Option<StreamSink<DesktopNotificationSettings>>,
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
                        move |master_appkey, txs, synced| {
                            let wallet_streams = wallet_streams.lock().unwrap();
                            if let Some(stream) = wallet_streams.get(&master_appkey) {
                                if let Err(err) =
                                    stream.add(super::super_wallet::TxState::from_txs(txs, synced))
                                {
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
            notification_settings_stream: Default::default(),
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
        notification_settings_stream,
        emit_notification_settings,
        sub_notification_settings,
        DesktopNotificationSettings
    );

    /// How the user left `table` for `wallet`, or `None` while it keeps the app's defaults.
    #[frb(sync)]
    pub fn table_layout(&self, wallet: KeyId, table: DesktopTable) -> Option<TableLayout> {
        self.settings.table_layouts.get(&(wallet, table)).cloned()
    }

    pub fn set_table_layout(
        &mut self,
        wallet: KeyId,
        table: DesktopTable,
        layout: TableLayout,
    ) -> Result<()> {
        let mut db = self.db.lock().unwrap();
        self.settings.mutate2(&mut *db, |settings, update| {
            settings.set_table_layout(wallet, table, layout, update)
        })
    }

    /// Drop `wallet`'s table layouts, once the wallet is deleted. A layout holds no wallet data,
    /// but the key id it is stored under would outlive the wallet.
    pub fn forget_table_layouts(&mut self, wallet: KeyId) -> Result<()> {
        let mut db = self.db.lock().unwrap();
        self.settings.mutate2(&mut *db, |settings, update| {
            settings.forget_table_layouts(|kept| kept != wallet, update);
            Ok(())
        })
    }

    /// Drop the table layouts of wallets deleted since they were saved, for a deletion the app
    /// stopped partway through. A failure is logged, since a launch has to go on, and the next
    /// launch tries again.
    pub(crate) fn forget_table_layouts_of_deleted_wallets(&mut self, coord: &Coordinator) {
        // Asked before the database is locked: the coordinator takes its own lock first and
        // then the database's, so holding them the other way round could deadlock.
        let deleted = self
            .settings
            .table_layouts
            .keys()
            .map(|(wallet, _)| *wallet)
            .filter(|wallet| coord.get_frost_key(*wallet).is_none())
            .collect::<std::collections::BTreeSet<_>>();
        let mut db = self.db.lock().unwrap();
        let forgotten = self.settings.mutate2(&mut *db, |settings, update| {
            settings.forget_table_layouts(|wallet| !deleted.contains(&wallet), update);
            Ok(())
        });
        if let Err(err) = forgotten {
            tracing::error!(
                err = err.to_string(),
                "failed to forget a deleted wallet's table layouts"
            );
        }
    }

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

    /// Whether the desktop app tells the system about incoming payments. Off by default.
    #[frb(sync)]
    pub fn desktop_notifications(&self) -> bool {
        self.settings.desktop_notifications
    }

    pub fn set_desktop_notifications(&mut self, value: bool) -> Result<()> {
        {
            let mut db = self.db.lock().unwrap();
            self.settings
                .set_notification_setting(&mut db, NotificationSetting::Notify, value)?;
        }
        self.emit_notification_settings();
        Ok(())
    }

    /// Whether those notifications say how much came in. Off by default.
    #[frb(sync)]
    pub fn notification_amounts(&self) -> bool {
        self.settings.desktop_notifications && self.settings.notification_amounts
    }

    pub fn set_notification_amounts(&mut self, value: bool) -> Result<()> {
        {
            let mut db = self.db.lock().unwrap();
            self.settings
                .set_notification_setting(&mut db, NotificationSetting::Amounts, value)?;
        }
        self.emit_notification_settings();
        Ok(())
    }

    pub fn check_and_set_electrum_server(
        &mut self,
        network: BitcoinNetwork,
        url: String,
        is_backup: bool,
    ) -> Result<ConnectionResult> {
        let chain_api = self
            .chain_clients
            .get(&network)
            .ok_or_else(|| anyhow!("network not supported {}", network))?;

        match chain_api.check_and_set_electrum_server_url(url.clone(), is_backup)? {
            ConnectionResult::Success => {
                // Persist first — the persisted config is authoritative — then push the new
                // url into the live watch (which triggers a reconnect) and emit. Ordering it
                // this way means a persistence failure never leaves the handler on a url that
                // wasn't saved.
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
                Ok(ConnectionResult::Success)
            }
            result => {
                // Return TOFU prompt or failure without persisting
                Ok(result)
            }
        }
    }

    pub fn accept_certificate_and_retry(
        &mut self,
        network: BitcoinNetwork,
        server_url: String,
        certificate: Vec<u8>,
        is_backup: bool,
    ) -> Result<ConnectionResult> {
        // Use message-passing to trust the certificate
        let chain_api = self
            .chain_clients
            .get(&network)
            .ok_or_else(|| anyhow!("network not supported {}", network))?;

        // Send the trust certificate message - the backend will handle persistence
        chain_api.trust_certificate(server_url.clone(), certificate);

        // Retry connection now that we've trusted the certificate
        self.check_and_set_electrum_server(network, server_url, is_backup)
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

pub struct DesktopNotificationSettings {
    pub desktop_notifications: bool,
    pub notification_amounts: bool,
}

impl DesktopNotificationSettings {
    fn from_settings(settings: &RSettings) -> Self {
        DesktopNotificationSettings {
            desktop_notifications: settings.desktop_notifications,
            notification_amounts: settings.desktop_notifications && settings.notification_amounts,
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

#[frb(mirror(Appearance))]
pub enum _Appearance {
    System,
    Light,
    Dark,
}

#[frb(mirror(DesktopTable))]
pub enum _DesktopTable {
    Transactions,
    Coins,
    Addresses,
}

#[frb(mirror(TableLayout))]
pub struct _TableLayout {
    pub widths: Vec<ColumnWidth>,
    pub sort: Option<ColumnSort>,
}

#[frb(mirror(ColumnWidth))]
pub struct _ColumnWidth {
    pub column: String,
    pub width: f64,
}

#[frb(mirror(ColumnSort))]
pub struct _ColumnSort {
    pub column: String,
    pub ascending: bool,
}

#[frb(mirror(ElectrumEnabled))]
pub enum _ElectrumEnabled {
    All,
    PrimaryOnly,
    None,
}
