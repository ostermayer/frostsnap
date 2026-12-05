use crate::{
    bitcoin::chain_sync::{default_backup_electrum_server, default_electrum_server},
    persist::{Persist, Persisted},
    table_layout::{DesktopTable, TableLayout},
};
use bdk_chain::{bitcoin, rusqlite_impl::migrate_schema};
use core::str::FromStr;
use frostsnap_core::KeyId;
use rusqlite::params;
use std::collections::BTreeMap;
use tracing::{event, Level};

#[derive(Debug, Clone, Copy, PartialEq, Eq, Default)]
pub enum ElectrumEnabled {
    #[default]
    All,
    PrimaryOnly,
    None,
}

impl std::fmt::Display for ElectrumEnabled {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        match self {
            ElectrumEnabled::All => write!(f, "all"),
            ElectrumEnabled::PrimaryOnly => write!(f, "primary_only"),
            ElectrumEnabled::None => write!(f, "none"),
        }
    }
}

impl FromStr for ElectrumEnabled {
    type Err = anyhow::Error;

    fn from_str(s: &str) -> Result<Self, Self::Err> {
        match s {
            "all" => Ok(ElectrumEnabled::All),
            "primary_only" => Ok(ElectrumEnabled::PrimaryOnly),
            "none" => Ok(ElectrumEnabled::None),
            _ => Err(anyhow::anyhow!("invalid electrum enabled value: {}", s)),
        }
    }
}

/// How the app chooses between its light and dark themes.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Appearance {
    System,
    Light,
    Dark,
}

impl std::fmt::Display for Appearance {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        match self {
            Appearance::System => write!(f, "system"),
            Appearance::Light => write!(f, "light"),
            Appearance::Dark => write!(f, "dark"),
        }
    }
}

impl FromStr for Appearance {
    type Err = anyhow::Error;

    fn from_str(s: &str) -> Result<Self, Self::Err> {
        match s {
            "system" => Ok(Appearance::System),
            "light" => Ok(Appearance::Light),
            "dark" => Ok(Appearance::Dark),
            _ => Err(anyhow::anyhow!("invalid appearance value: {}", s)),
        }
    }
}

#[derive(Default)]
pub struct Settings {
    pub electrum_servers: BTreeMap<bitcoin::Network, String>,
    pub backup_electrum_servers: BTreeMap<bitcoin::Network, String>,
    pub electrum_enabled: BTreeMap<bitcoin::Network, ElectrumEnabled>,
    pub developer_mode: bool,
    pub hide_balance: bool,
    /// `None` until the user picks one, so each platform can keep its own default.
    pub appearance: Option<Appearance>,
    /// How the user left each wallet's desktop tables.
    pub table_layouts: BTreeMap<(KeyId, DesktopTable), TableLayout>,
    /// Whether the desktop app tells the system about incoming payments. Off until the user
    /// turns it on: a notification shows on a locked or shared screen.
    pub desktop_notifications: bool,
    /// Whether those notifications say how much came in. Off until the user turns it on.
    pub notification_amounts: bool,
}

/// Where a table's layout is stored: one row per wallet and table.
fn table_layout_key(wallet: KeyId, table: DesktopTable) -> String {
    format!("{TABLE_LAYOUT_PREFIX}{table}_{wallet}")
}

const TABLE_LAYOUT_PREFIX: &str = "table_layout_";

/// The wallet and table a stored layout belongs to, from its key.
fn parse_table_layout_key(key: &str) -> Option<(KeyId, DesktopTable)> {
    let (table, wallet) = key.strip_prefix(TABLE_LAYOUT_PREFIX)?.split_once('_')?;
    Some((
        KeyId::from_str(wallet).ok()?,
        DesktopTable::from_str(table).ok()?,
    ))
}

impl Settings {
    pub fn set_developer_mode(&mut self, value: bool, mutations: &mut Vec<Mutation>) {
        self.mutate(Mutation::SetDeveloperMode { value }, mutations);
    }

    pub fn set_hide_balance(&mut self, value: bool, mutations: &mut Vec<Mutation>) {
        self.mutate(Mutation::SetHideBalance { value }, mutations);
    }

    pub fn set_appearance(&mut self, value: Appearance, mutations: &mut Vec<Mutation>) {
        self.mutate(Mutation::SetAppearance { value }, mutations);
    }

    pub fn set_desktop_notifications(&mut self, value: bool, mutations: &mut Vec<Mutation>) {
        self.mutate(Mutation::SetDesktopNotifications { value }, mutations);
        // Clearing notifications clears amounts too, and enabling them while amounts
        // stay disabled also writes false so a stale row from an older database never
        // turns amounts back on after a restart.
        if !value || !self.notification_amounts {
            self.mutate(Mutation::SetNotificationAmounts { value: false }, mutations);
        }
    }

    pub fn set_notification_amounts(&mut self, value: bool, mutations: &mut Vec<Mutation>) {
        // Amounts stay disabled while notifications are disabled.
        let value = value && self.desktop_notifications;
        self.mutate(Mutation::SetNotificationAmounts { value }, mutations);
    }

    /// Keep how the user left `table` for `wallet`. A layout this app could not have written is
    /// refused, so nothing it holds is stored unchecked.
    pub fn set_table_layout(
        &mut self,
        wallet: KeyId,
        table: DesktopTable,
        layout: TableLayout,
        mutations: &mut Vec<Mutation>,
    ) -> anyhow::Result<()> {
        if !layout.is_valid() {
            return Err(anyhow::anyhow!("invalid table layout"));
        }
        self.mutate(
            Mutation::SetTableLayout {
                wallet,
                table,
                layout,
            },
            mutations,
        );
        Ok(())
    }

    /// Drop the table layouts of every wallet `keep` rejects, such as a wallet just deleted,
    /// and any stored layout this app can't read. A layout's key names its wallet, so none may
    /// outlive the wallet.
    pub fn forget_table_layouts(
        &mut self,
        keep: impl Fn(KeyId) -> bool,
        mutations: &mut Vec<Mutation>,
    ) {
        let gone = self
            .table_layouts
            .keys()
            .filter(|(wallet, _)| !keep(*wallet))
            .copied()
            .collect::<Vec<_>>();
        for (wallet, table) in gone {
            self.mutate(Mutation::ForgetTableLayout { wallet, table }, mutations);
        }
        let kept = self
            .table_layouts
            .keys()
            .map(|(wallet, table)| table_layout_key(*wallet, *table))
            .collect();
        self.mutate(Mutation::DropUnreadableTableLayouts { kept }, mutations);
    }

    pub fn get_electrum_server(&self, network: bitcoin::Network) -> String {
        self.electrum_servers
            .get(&network)
            .cloned()
            .or(Some(default_electrum_server(network).to_string()))
            .expect("unsupported network")
    }

    pub fn get_backup_electrum_server(&self, network: bitcoin::Network) -> String {
        self.backup_electrum_servers
            .get(&network)
            .cloned()
            .unwrap_or(default_backup_electrum_server(network).to_string())
    }

    pub fn set_electrum_server(
        &mut self,
        network: bitcoin::Network,
        url: String,
        mutations: &mut Vec<Mutation>,
    ) {
        self.mutate(Mutation::SetElectrumServer { network, url }, mutations)
    }

    pub fn set_backup_electrum_server(
        &mut self,
        network: bitcoin::Network,
        url: String,
        mutations: &mut Vec<Mutation>,
    ) {
        self.mutate(
            Mutation::SetBackupElectrumServer { network, url },
            mutations,
        )
    }

    pub fn get_electrum_enabled(&self, network: bitcoin::Network) -> ElectrumEnabled {
        self.electrum_enabled
            .get(&network)
            .copied()
            .unwrap_or_default()
    }

    pub fn set_electrum_enabled(
        &mut self,
        network: bitcoin::Network,
        enabled: ElectrumEnabled,
        mutations: &mut Vec<Mutation>,
    ) {
        self.mutate(Mutation::SetElectrumEnabled { network, enabled }, mutations)
    }

    fn mutate(&mut self, mutation: Mutation, mutations: &mut Vec<Mutation>) {
        self.apply_mutation(mutation.clone());
        mutations.push(mutation);
    }

    fn apply_mutation(&mut self, mutation: Mutation) {
        match mutation {
            Mutation::SetDeveloperMode { value } => {
                self.developer_mode = value;
            }
            Mutation::SetElectrumServer { network, url } => {
                self.electrum_servers.insert(network, url);
            }
            Mutation::SetBackupElectrumServer { network, url } => {
                self.backup_electrum_servers.insert(network, url);
            }
            Mutation::SetHideBalance { value } => {
                self.hide_balance = value;
            }
            Mutation::SetElectrumEnabled { network, enabled } => {
                self.electrum_enabled.insert(network, enabled);
            }
            Mutation::SetAppearance { value } => {
                self.appearance = Some(value);
            }
            Mutation::SetTableLayout {
                wallet,
                table,
                layout,
            } => {
                self.table_layouts.insert((wallet, table), layout);
            }
            Mutation::ForgetTableLayout { wallet, table } => {
                self.table_layouts.remove(&(wallet, table));
            }
            // Loading skipped them, so memory has none.
            Mutation::DropUnreadableTableLayouts { .. } => {}
            Mutation::SetDesktopNotifications { value } => {
                self.desktop_notifications = value;
            }
            Mutation::SetNotificationAmounts { value } => {
                self.notification_amounts = value;
            }
        }
    }
}

/// The two notification choices the user makes.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum NotificationSetting {
    Notify,
    Amounts,
}

impl Settings {
    pub fn notification_setting(&self, which: NotificationSetting) -> bool {
        match which {
            NotificationSetting::Notify => self.desktop_notifications,
            NotificationSetting::Amounts => self.notification_amounts,
        }
    }
}

impl Persisted<Settings> {
    /// Saves a notification choice. Memory changes before the write, so a write that fails puts
    /// the old value back: the app never notifies, or shows an amount, on a choice that the
    /// settings don't hold.
    pub fn set_notification_setting(
        &mut self,
        conn: &mut rusqlite::Connection,
        which: NotificationSetting,
        value: bool,
    ) -> anyhow::Result<()> {
        let before = (self.desktop_notifications, self.notification_amounts);
        let saved = self.mutate2(conn, |settings, update| {
            match which {
                NotificationSetting::Notify => settings.set_desktop_notifications(value, update),
                NotificationSetting::Amounts => settings.set_notification_amounts(value, update),
            }
            Ok(())
        });
        if saved.is_err() {
            let settings = self.MUTATE_NO_PERSIST();
            settings.desktop_notifications = before.0;
            settings.notification_amounts = before.1;
        }
        saved
    }
}

#[derive(Debug, Clone, PartialEq)]
pub enum Mutation {
    SetDeveloperMode {
        value: bool,
    },
    SetElectrumServer {
        network: bitcoin::Network,
        url: String,
    },
    SetBackupElectrumServer {
        network: bitcoin::Network,
        url: String,
    },
    SetHideBalance {
        value: bool,
    },
    SetElectrumEnabled {
        network: bitcoin::Network,
        enabled: ElectrumEnabled,
    },
    SetAppearance {
        value: Appearance,
    },
    SetTableLayout {
        wallet: KeyId,
        table: DesktopTable,
        layout: TableLayout,
    },
    ForgetTableLayout {
        wallet: KeyId,
        table: DesktopTable,
    },
    /// Remove every stored layout row but the `kept` keys: rows loading skipped because they
    /// don't read as a layout.
    DropUnreadableTableLayouts {
        kept: Vec<String>,
    },
    SetDesktopNotifications {
        value: bool,
    },
    SetNotificationAmounts {
        value: bool,
    },
}

impl Persist<rusqlite::Connection> for Settings {
    type Update = Vec<Mutation>;
    type LoadParams = ();

    fn migrate(conn: &mut rusqlite::Connection) -> anyhow::Result<()> {
        const SCHEMA_NAME: &str = "frostsnap_settings";
        const MIGRATIONS: &[&str] = &[
            // Version 0
            "CREATE TABLE IF NOT EXISTS fs_app_global_settings ( \
                key TEXT PRIMARY KEY, \
                value TEXT \
            )",
        ];

        let db_tx = conn.transaction()?;
        migrate_schema(&db_tx, SCHEMA_NAME, MIGRATIONS)?;
        db_tx.commit()?;
        Ok(())
    }

    fn load(conn: &mut rusqlite::Connection, _: Self::LoadParams) -> anyhow::Result<Self>
    where
        Self: Sized,
    {
        let mut settings = Settings::default();

        {
            let mut stmt = conn.prepare("SELECT key, value FROM fs_app_global_settings")?;
            let row_iter = stmt.query_map([], |row| {
                let key = row.get::<_, String>(0)?;
                let value = row.get::<_, String>(1)?;
                Ok((key, value))
            })?;

            for row in row_iter {
                let (key, value) = row?;
                let span =
                    tracing::span!(Level::DEBUG, "global settings", key = key, value = value);
                let _ = span.enter();
                let mutation = match key.as_str() {
                    "developer_mode" => Mutation::SetDeveloperMode {
                        value: bool::from_str(value.as_str())?,
                    },
                    "hide_balance" => Mutation::SetHideBalance {
                        value: bool::from_str(value.as_str())?,
                    },
                    // A value that doesn't read leaves the choice off, and the rest loads.
                    "desktop_notifications" => match bool::from_str(&value) {
                        Ok(value) => Mutation::SetDesktopNotifications { value },
                        Err(_) => continue,
                    },
                    "notification_amounts" => match bool::from_str(&value) {
                        Ok(value) => Mutation::SetNotificationAmounts { value },
                        Err(_) => continue,
                    },
                    "appearance" => match Appearance::from_str(&value) {
                        Ok(value) => Mutation::SetAppearance { value },
                        Err(_) => {
                            event!(Level::WARN, value = value, "invalid appearance setting",);
                            continue;
                        }
                    },
                    layout if layout.starts_with(TABLE_LAYOUT_PREFIX) => {
                        match (parse_table_layout_key(layout), TableLayout::decode(&value)) {
                            (Some((wallet, table)), Some(layout)) => Mutation::SetTableLayout {
                                wallet,
                                table,
                                layout,
                            },
                            _ => {
                                event!(Level::WARN, key = key, "invalid table layout setting");
                                continue;
                            }
                        }
                    }
                    electrum_server if electrum_server.starts_with("electrum_server_") => {
                        let network = electrum_server.strip_prefix("electrum_server_").unwrap();
                        match bitcoin::Network::from_str(network) {
                            Ok(network) => Mutation::SetElectrumServer {
                                network,
                                url: value.to_string(),
                            },
                            Err(_) => {
                                event!(
                                    Level::WARN,
                                    network = network,
                                    "bitcoin network not supported",
                                );
                                continue;
                            }
                        }
                    }
                    backup if backup.starts_with("backup_electrum_server_") => {
                        let network = backup.strip_prefix("backup_electrum_server_").unwrap();
                        match bitcoin::Network::from_str(network) {
                            Ok(network) => Mutation::SetBackupElectrumServer {
                                network,
                                url: value.to_string(),
                            },
                            Err(_) => {
                                event!(
                                    Level::WARN,
                                    network = network,
                                    "bitcoin network not supported",
                                );
                                continue;
                            }
                        }
                    }
                    enabled if enabled.starts_with("electrum_enabled_") => {
                        let network = enabled.strip_prefix("electrum_enabled_").unwrap();
                        match (
                            bitcoin::Network::from_str(network),
                            ElectrumEnabled::from_str(&value),
                        ) {
                            (Ok(network), Ok(enabled)) => {
                                Mutation::SetElectrumEnabled { network, enabled }
                            }
                            _ => {
                                event!(
                                    Level::WARN,
                                    key = key,
                                    value = value,
                                    "invalid electrum_enabled setting",
                                );
                                continue;
                            }
                        }
                    }
                    _ => {
                        event!(
                            Level::WARN,
                            key = key,
                            value = value,
                            "unknown global setting",
                        );
                        continue;
                    }
                };

                settings.apply_mutation(mutation);
            }
        }

        // Older databases could store amounts enabled while notifications were disabled.
        if !settings.desktop_notifications {
            settings.notification_amounts = false;
        }

        Ok(settings)
    }

    /// Saves all of `update` inside one savepoint, so a failed write leaves nothing half-saved.
    fn persist_update(
        &self,
        conn: &mut rusqlite::Connection,
        update: Self::Update,
    ) -> anyhow::Result<()> {
        let db_tx = conn.savepoint()?;
        for mutation in update {
            match mutation {
                Mutation::SetDeveloperMode { value } => {
                    event!(Level::DEBUG, value = value, "changed developer mode");
                    db_tx.execute(
                        "INSERT OR REPLACE INTO fs_app_global_settings (key, value) VALUES (?1, ?2)",
                        params!["developer_mode", value.to_string()],
                    )?;
                }
                Mutation::SetElectrumServer { network, url } => {
                    event!(
                        Level::DEBUG,
                        network = network.to_string(),
                        url,
                        "set electrum server for network"
                    );
                    db_tx.execute(
                        "INSERT OR REPLACE INTO fs_app_global_settings (key, value) VALUES (?1, ?2)",
                        params![format!("electrum_server_{}", network), url.to_string()],
                    )?;
                }
                Mutation::SetBackupElectrumServer { network, url } => {
                    event!(
                        Level::DEBUG,
                        network = network.to_string(),
                        url,
                        "set backup electrum server for network"
                    );
                    db_tx.execute(
                        "INSERT OR REPLACE INTO fs_app_global_settings (key, value) VALUES (?1, ?2)",
                        params![format!("backup_electrum_server_{}", network), url.to_string()],
                    )?;
                }
                Mutation::SetHideBalance { value } => {
                    event!(Level::DEBUG, value = value, "changed hide balance");
                    db_tx.execute(
                        "INSERT OR REPLACE INTO fs_app_global_settings (key, value) VALUES (?1, ?2)",
                        params!["hide_balance", value.to_string()],
                    )?;
                }
                Mutation::SetElectrumEnabled { network, enabled } => {
                    event!(
                        Level::DEBUG,
                        network = network.to_string(),
                        enabled = enabled.to_string(),
                        "set electrum enabled for network"
                    );
                    db_tx.execute(
                        "INSERT OR REPLACE INTO fs_app_global_settings (key, value) VALUES (?1, ?2)",
                        params![format!("electrum_enabled_{}", network), enabled.to_string()],
                    )?;
                }
                Mutation::SetAppearance { value } => {
                    event!(
                        Level::DEBUG,
                        value = value.to_string(),
                        "changed appearance"
                    );
                    db_tx.execute(
                        "INSERT OR REPLACE INTO fs_app_global_settings (key, value) VALUES (?1, ?2)",
                        params!["appearance", value.to_string()],
                    )?;
                }
                Mutation::SetTableLayout {
                    wallet,
                    table,
                    layout,
                } => {
                    db_tx.execute(
                        "INSERT OR REPLACE INTO fs_app_global_settings (key, value) VALUES (?1, ?2)",
                        params![table_layout_key(wallet, table), layout.encode()],
                    )?;
                }
                Mutation::ForgetTableLayout { wallet, table } => {
                    db_tx.execute(
                        "DELETE FROM fs_app_global_settings WHERE key = ?1",
                        params![table_layout_key(wallet, table)],
                    )?;
                }
                Mutation::SetDesktopNotifications { value } => {
                    db_tx.execute(
                        "INSERT OR REPLACE INTO fs_app_global_settings (key, value) VALUES (?1, ?2)",
                        params!["desktop_notifications", value.to_string()],
                    )?;
                }
                Mutation::SetNotificationAmounts { value } => {
                    db_tx.execute(
                        "INSERT OR REPLACE INTO fs_app_global_settings (key, value) VALUES (?1, ?2)",
                        params!["notification_amounts", value.to_string()],
                    )?;
                }
                Mutation::DropUnreadableTableLayouts { kept } => {
                    let stored = db_tx
                        .prepare("SELECT key FROM fs_app_global_settings")?
                        .query_map([], |row| row.get::<_, String>(0))?
                        .collect::<Result<Vec<_>, _>>()?;
                    for key in stored {
                        if key.starts_with(TABLE_LAYOUT_PREFIX) && !kept.contains(&key) {
                            db_tx.execute(
                                "DELETE FROM fs_app_global_settings WHERE key = ?1",
                                params![key],
                            )?;
                        }
                    }
                }
            }
        }
        db_tx.commit()?;

        Ok(())
    }
}

#[cfg(test)]
mod test {
    use super::*;
    use crate::persist::Persisted;

    #[test]
    fn appearance_round_trips_and_defaults_to_none() {
        let mut conn = rusqlite::Connection::open_in_memory().unwrap();
        let mut settings = Persisted::<Settings>::new(&mut conn, ()).unwrap();
        assert_eq!(settings.appearance, None);

        for appearance in [Appearance::Light, Appearance::Dark, Appearance::System] {
            settings
                .mutate2(&mut conn, |settings, update| {
                    settings.set_appearance(appearance, update);
                    Ok(())
                })
                .unwrap();
            let reloaded = Persisted::<Settings>::new(&mut conn, ()).unwrap();
            assert_eq!(reloaded.appearance, Some(appearance));
        }
    }

    fn wallet(byte: u8) -> KeyId {
        KeyId([byte; 32])
    }

    fn widths(width: f64) -> TableLayout {
        use crate::table_layout::{ColumnSort, ColumnWidth};
        TableLayout {
            widths: vec![ColumnWidth {
                column: "amount".into(),
                width,
            }],
            sort: Some(ColumnSort {
                column: "label".into(),
                ascending: true,
            }),
        }
    }

    #[test]
    fn table_layouts_round_trip_per_wallet_and_table() {
        let mut conn = rusqlite::Connection::open_in_memory().unwrap();
        let mut settings = Persisted::<Settings>::new(&mut conn, ()).unwrap();
        settings
            .mutate2(&mut conn, |settings, update| {
                settings.set_table_layout(wallet(1), DesktopTable::Coins, widths(150.0), update)?;
                settings.set_table_layout(wallet(2), DesktopTable::Coins, widths(200.0), update)?;
                settings.set_table_layout(
                    wallet(1),
                    DesktopTable::Transactions,
                    widths(250.0),
                    update,
                )
            })
            .unwrap();
        let reloaded = Persisted::<Settings>::new(&mut conn, ()).unwrap();
        let layout = |key, table| reloaded.table_layouts.get(&(wallet(key), table)).cloned();
        assert_eq!(layout(1, DesktopTable::Coins), Some(widths(150.0)));
        assert_eq!(layout(2, DesktopTable::Coins), Some(widths(200.0)));
        assert_eq!(layout(1, DesktopTable::Transactions), Some(widths(250.0)));
        assert_eq!(layout(2, DesktopTable::Addresses), None);
    }

    #[test]
    fn a_layout_this_app_could_not_write_is_refused_and_ignored() {
        let mut conn = rusqlite::Connection::open_in_memory().unwrap();
        let mut settings = Persisted::<Settings>::new(&mut conn, ()).unwrap();
        let refused = settings.mutate2(&mut conn, |settings, update| {
            settings.set_table_layout(wallet(1), DesktopTable::Coins, widths(f64::NAN), update)
        });
        assert!(refused.is_err());
        assert!(settings.table_layouts.is_empty());

        for (key, value) in [
            (
                table_layout_key(wallet(1), DesktopTable::Coins),
                "{".to_string(),
            ),
            ("table_layout_sideways_00".to_string(), widths(1.0).encode()),
            (
                "table_layout_coins_nothex".to_string(),
                widths(1.0).encode(),
            ),
        ] {
            conn.execute(
                "INSERT OR REPLACE INTO fs_app_global_settings (key, value) VALUES (?1, ?2)",
                params![key, value],
            )
            .unwrap();
        }
        let reloaded = Persisted::<Settings>::new(&mut conn, ()).unwrap();
        assert!(reloaded.table_layouts.is_empty());
    }

    #[test]
    fn forgetting_a_wallets_layouts_removes_them_from_disk() {
        let mut conn = rusqlite::Connection::open_in_memory().unwrap();
        let mut settings = Persisted::<Settings>::new(&mut conn, ()).unwrap();
        settings
            .mutate2(&mut conn, |settings, update| {
                for table in DesktopTable::ALL {
                    settings.set_table_layout(wallet(1), table, widths(150.0), update)?;
                }
                settings.set_table_layout(wallet(2), DesktopTable::Coins, widths(200.0), update)
            })
            .unwrap();
        settings
            .mutate2(&mut conn, |settings, update| {
                settings.forget_table_layouts(|key| key == wallet(2), update);
                Ok(())
            })
            .unwrap();
        let reloaded = Persisted::<Settings>::new(&mut conn, ()).unwrap();
        assert_eq!(
            reloaded.table_layouts.keys().copied().collect::<Vec<_>>(),
            vec![(wallet(2), DesktopTable::Coins)]
        );
    }

    #[test]
    fn forgetting_layouts_also_removes_unreadable_ones_from_disk() {
        let mut conn = rusqlite::Connection::open_in_memory().unwrap();
        let mut settings = Persisted::<Settings>::new(&mut conn, ()).unwrap();
        settings
            .mutate2(&mut conn, |settings, update| {
                settings.set_table_layout(wallet(2), DesktopTable::Coins, widths(200.0), update)
            })
            .unwrap();
        conn.execute(
            "INSERT INTO fs_app_global_settings (key, value) VALUES (?1, '{')",
            params![table_layout_key(wallet(1), DesktopTable::Coins)],
        )
        .unwrap();
        let mut settings = Persisted::<Settings>::new(&mut conn, ()).unwrap();
        settings
            .mutate2(&mut conn, |settings, update| {
                settings.forget_table_layouts(|_| true, update);
                Ok(())
            })
            .unwrap();
        let stored = conn
            .prepare("SELECT key FROM fs_app_global_settings")
            .unwrap()
            .query_map([], |row| row.get::<_, String>(0))
            .unwrap()
            .collect::<Result<Vec<_>, _>>()
            .unwrap();
        assert_eq!(
            stored,
            vec![table_layout_key(wallet(2), DesktopTable::Coins)]
        );
    }

    #[test]
    fn notifications_are_off_until_turned_on_and_clearing_them_clears_amounts() {
        let mut conn = rusqlite::Connection::open_in_memory().unwrap();
        let mut settings = Persisted::<Settings>::new(&mut conn, ()).unwrap();
        assert!(!settings.desktop_notifications);
        assert!(!settings.notification_amounts);

        settings
            .set_notification_setting(&mut conn, NotificationSetting::Notify, true)
            .unwrap();
        settings
            .set_notification_setting(&mut conn, NotificationSetting::Amounts, true)
            .unwrap();
        let reloaded = Persisted::<Settings>::new(&mut conn, ()).unwrap();
        assert!(reloaded.desktop_notifications);
        assert!(reloaded.notification_amounts);

        // Turning notifications off clears amounts too, so turning them back on stays quiet about amounts.
        settings
            .set_notification_setting(&mut conn, NotificationSetting::Notify, false)
            .unwrap();
        let reloaded = Persisted::<Settings>::new(&mut conn, ()).unwrap();
        assert!(!reloaded.desktop_notifications);
        assert!(!reloaded.notification_amounts);

        settings
            .set_notification_setting(&mut conn, NotificationSetting::Notify, true)
            .unwrap();
        let reloaded = Persisted::<Settings>::new(&mut conn, ()).unwrap();
        assert!(reloaded.desktop_notifications);
        assert!(!reloaded.notification_amounts);
    }

    #[test]
    fn a_notification_choice_that_fails_to_save_stays_as_it_was() {
        let mut conn = rusqlite::Connection::open_in_memory().unwrap();
        let mut settings = Persisted::<Settings>::new(&mut conn, ()).unwrap();
        conn.execute("DROP TABLE fs_app_global_settings", [])
            .unwrap();
        for which in [NotificationSetting::Notify, NotificationSetting::Amounts] {
            assert!(settings
                .set_notification_setting(&mut conn, which, true)
                .is_err());
            assert!(!settings.notification_setting(which));
        }

        // A failed turn-off restores both notify and amounts in memory.
        let mut conn = rusqlite::Connection::open_in_memory().unwrap();
        let mut settings = Persisted::<Settings>::new(&mut conn, ()).unwrap();
        settings
            .set_notification_setting(&mut conn, NotificationSetting::Notify, true)
            .unwrap();
        settings
            .set_notification_setting(&mut conn, NotificationSetting::Amounts, true)
            .unwrap();
        conn.execute("DROP TABLE fs_app_global_settings", [])
            .unwrap();
        assert!(settings
            .set_notification_setting(&mut conn, NotificationSetting::Notify, false)
            .is_err());
        assert!(settings.desktop_notifications);
        assert!(settings.notification_amounts);
    }

    #[test]
    fn clearing_notifications_rolls_back_both_flags_on_disk_when_the_second_write_fails() {
        let mut conn = rusqlite::Connection::open_in_memory().unwrap();
        let mut settings = Persisted::<Settings>::new(&mut conn, ()).unwrap();
        settings
            .set_notification_setting(&mut conn, NotificationSetting::Notify, true)
            .unwrap();
        settings
            .set_notification_setting(&mut conn, NotificationSetting::Amounts, true)
            .unwrap();

        conn.execute_batch(
            "CREATE TRIGGER refuse_clear_amounts \
             BEFORE INSERT ON fs_app_global_settings \
             WHEN NEW.key = 'notification_amounts' AND NEW.value = 'false' \
             BEGIN SELECT RAISE(ABORT, 'refused'); END;",
        )
        .unwrap();

        assert!(settings
            .set_notification_setting(&mut conn, NotificationSetting::Notify, false)
            .is_err());
        assert!(settings.desktop_notifications);
        assert!(settings.notification_amounts);

        conn.execute_batch("DROP TRIGGER refuse_clear_amounts")
            .unwrap();
        let reloaded = Persisted::<Settings>::new(&mut conn, ()).unwrap();
        assert!(reloaded.desktop_notifications);
        assert!(reloaded.notification_amounts);
    }

    #[test]
    fn loading_repairs_stored_amounts_left_on_while_notifications_are_off() {
        for stored_notify in ["false", "True"] {
            let mut conn = rusqlite::Connection::open_in_memory().unwrap();
            Settings::migrate(&mut conn).unwrap();
            conn.execute(
                "INSERT INTO fs_app_global_settings (key, value) VALUES \
                 ('desktop_notifications', ?1), \
                 ('notification_amounts', 'true')",
                params![stored_notify],
            )
            .unwrap();

            let mut settings = Persisted::<Settings>::new(&mut conn, ()).unwrap();
            assert!(!settings.desktop_notifications);
            assert!(!settings.notification_amounts);

            settings
                .set_notification_setting(&mut conn, NotificationSetting::Notify, true)
                .unwrap();
            assert!(settings.desktop_notifications);
            assert!(!settings.notification_amounts);

            let reloaded = Persisted::<Settings>::new(&mut conn, ()).unwrap();
            assert!(reloaded.desktop_notifications);
            assert!(!reloaded.notification_amounts);
        }
    }

    #[test]
    fn amounts_cannot_be_turned_on_while_notifications_are_off() {
        let mut conn = rusqlite::Connection::open_in_memory().unwrap();
        let mut settings = Persisted::<Settings>::new(&mut conn, ()).unwrap();
        settings
            .set_notification_setting(&mut conn, NotificationSetting::Amounts, true)
            .unwrap();
        assert!(!settings.desktop_notifications);
        assert!(!settings.notification_amounts);

        let reloaded = Persisted::<Settings>::new(&mut conn, ()).unwrap();
        assert!(!reloaded.desktop_notifications);
        assert!(!reloaded.notification_amounts);
    }

    #[test]
    fn a_notification_choice_that_doesnt_read_stays_off() {
        let mut conn = rusqlite::Connection::open_in_memory().unwrap();
        Settings::migrate(&mut conn).unwrap();
        conn.execute(
            "INSERT INTO fs_app_global_settings (key, value) VALUES \
             ('desktop_notifications', 'True'), \
             ('notification_amounts', 'YES'), \
             ('hide_balance', 'true')",
            [],
        )
        .unwrap();
        let settings = Settings::load(&mut conn, ()).unwrap();
        assert!(!settings.desktop_notifications);
        assert!(!settings.notification_amounts);
        assert!(settings.hide_balance);
    }

    #[test]
    fn unknown_appearance_is_ignored() {
        let mut conn = rusqlite::Connection::open_in_memory().unwrap();
        Settings::migrate(&mut conn).unwrap();
        conn.execute(
            "INSERT INTO fs_app_global_settings (key, value) VALUES ('appearance', 'sepia')",
            [],
        )
        .unwrap();
        let settings = Settings::load(&mut conn, ()).unwrap();
        assert_eq!(settings.appearance, None);
    }
}
