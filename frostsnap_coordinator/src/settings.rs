use crate::{
    bitcoin::{
        chain_sync::{default_backup_electrum_server, default_electrum_server},
        server_address::{Reach, ServerAddress},
        server_config::{ElectrumConfig, HeldReason, PublicServers},
    },
    block_explorer::BlockExplorer,
    persist::Persist,
};
use anyhow::{anyhow, Result};
use bdk_chain::{bitcoin, rusqlite_impl::migrate_schema};
use core::str::FromStr;
use rusqlite::params;
use std::collections::{BTreeMap, BTreeSet};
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

/// Whose servers a network uses.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum ServerMode {
    /// A primary and a backup server, which may be anyone's.
    Public,
    /// Only the user's own node, whatever happens.
    OwnNode,
}

impl std::fmt::Display for ServerMode {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        match self {
            ServerMode::Public => write!(f, "public"),
            ServerMode::OwnNode => write!(f, "own_node"),
        }
    }
}

impl FromStr for ServerMode {
    type Err = anyhow::Error;

    fn from_str(s: &str) -> Result<Self, Self::Err> {
        match s {
            "public" => Ok(ServerMode::Public),
            "own_node" => Ok(ServerMode::OwnNode),
            _ => Err(anyhow!("invalid server mode value: {}", s)),
        }
    }
}

/// The rows that decide which servers a network uses, and where its transaction links go. Each is
/// kept under its prefix and the name of the network.
#[derive(Debug, Clone, Copy, PartialEq, Eq, PartialOrd, Ord)]
enum ServerRow {
    Mode,
    Primary,
    Backup,
    Enabled,
    /// The primary server from before the user chose their own node, for when they go back.
    FormerPrimary,
    Explorer,
}

impl ServerRow {
    const ALL: [Self; 6] = [
        Self::Mode,
        Self::Primary,
        Self::Backup,
        Self::Enabled,
        Self::FormerPrimary,
        Self::Explorer,
    ];

    const fn prefix(self) -> &'static str {
        match self {
            ServerRow::Mode => "server_mode_",
            ServerRow::Primary => "electrum_server_",
            ServerRow::Backup => "backup_electrum_server_",
            ServerRow::Enabled => "electrum_enabled_",
            ServerRow::FormerPrimary => "former_electrum_server_",
            ServerRow::Explorer => "block_explorer_",
        }
    }

    fn key(self, network: bitcoin::Network) -> String {
        format!("{}{}", self.prefix(), network)
    }

    /// The row that `key` names, and the network's name.
    fn of_key(key: &str) -> Option<(Self, &str)> {
        Self::ALL
            .into_iter()
            .find_map(|row| Some((row, key.strip_prefix(row.prefix())?)))
    }

    fn read(self, network: bitcoin::Network, value: Option<String>) -> Result<Mutation> {
        let value = value.ok_or_else(|| anyhow!("the value is not text"))?;
        let is_url = matches!(self, Self::Primary | Self::Backup | Self::FormerPrimary);
        if is_url {
            ServerAddress::parse(&value)?;
        }
        Ok(match self {
            ServerRow::Mode => Mutation::SetServerMode {
                network,
                mode: value.parse()?,
            },
            ServerRow::Primary => Mutation::SetElectrumServer {
                network,
                url: value,
            },
            ServerRow::Backup => Mutation::SetBackupElectrumServer {
                network,
                url: value,
            },
            ServerRow::Enabled => Mutation::SetElectrumEnabled {
                network,
                enabled: value.parse()?,
            },
            ServerRow::FormerPrimary => Mutation::SetFormerElectrumServer {
                network,
                url: value,
            },
            ServerRow::Explorer => Mutation::SetBlockExplorer {
                network,
                explorer: value.parse()?,
            },
        })
    }
}

#[derive(Default, Clone)]
pub struct Settings {
    electrum_servers: BTreeMap<bitcoin::Network, String>,
    backup_electrum_servers: BTreeMap<bitcoin::Network, String>,
    electrum_enabled: BTreeMap<bitcoin::Network, ElectrumEnabled>,
    server_modes: BTreeMap<bitcoin::Network, ServerMode>,
    former_electrum_servers: BTreeMap<bitcoin::Network, String>,
    block_explorers: BTreeMap<bitcoin::Network, BlockExplorer>,
    /// Rows that exist but could not be read. Writing a row repairs it.
    unreadable: BTreeSet<(bitcoin::Network, ServerRow)>,
    public_servers: PublicServers,
    pub developer_mode: bool,
    pub hide_balance: bool,
}

impl Settings {
    pub fn set_developer_mode(&mut self, value: bool, mutations: &mut Vec<Mutation>) {
        self.mutate(Mutation::SetDeveloperMode { value }, mutations);
    }

    pub fn set_hide_balance(&mut self, value: bool, mutations: &mut Vec<Mutation>) {
        self.mutate(Mutation::SetHideBalance { value }, mutations);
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

    pub fn get_electrum_enabled(&self, network: bitcoin::Network) -> ElectrumEnabled {
        self.electrum_enabled
            .get(&network)
            .copied()
            .unwrap_or_default()
    }

    /// Which servers `network` may use. Damaged rows and an unanswered upgrade question hold the
    /// network offline: what the user chose is not known then, and a default would be a guess at
    /// the cost of their privacy.
    pub fn electrum_config(&self, network: bitcoin::Network) -> ElectrumConfig {
        let unreadable = ElectrumConfig::Held(HeldReason::UnreadableSettings);
        let is_unreadable = |row| self.unreadable.contains(&(network, row));
        if [ServerRow::Mode, ServerRow::Primary, ServerRow::Enabled]
            .into_iter()
            .any(is_unreadable)
        {
            return unreadable;
        }

        let enabled = self.get_electrum_enabled(network);
        let mode = self.server_modes.get(&network);
        if mode == Some(&ServerMode::OwnNode) {
            // An older app version may have put a public server in the primary slot, which it
            // knew nothing special about. That is not the user's node either.
            let node = self
                .electrum_servers
                .get(&network)
                .and_then(|url| self.public_servers.own_node(url).ok());
            return node.map_or(unreadable, |node| ElectrumConfig::OwnNode {
                node,
                enabled: enabled != ElectrumEnabled::None,
            });
        }

        if is_unreadable(ServerRow::Backup) {
            return unreadable;
        }
        let primary = self.get_electrum_server(network);
        let backup = self.get_backup_electrum_server(network);
        let undecided = mode.is_none()
            && network != bitcoin::Network::Regtest
            && enabled == ElectrumEnabled::All
            && !self.public_servers.contains(&primary)
            && self.public_servers.contains(&backup);
        if undecided {
            return ElectrumConfig::Held(HeldReason::UpgradeQuestion);
        }
        ElectrumConfig::Public {
            enabled,
            primary,
            backup,
        }
    }

    pub fn public_servers(&self) -> &PublicServers {
        &self.public_servers
    }

    /// The primary server to offer when the user goes from their own node to public servers: the
    /// one they had before, or else the default.
    pub fn public_electrum_server(&self, network: bitcoin::Network) -> String {
        let own_node = self.server_modes.get(&network) == Some(&ServerMode::OwnNode);
        let may_be_public =
            |url: &&String| self.public_servers.contains(url) || (!own_node && is_on_internet(url));
        let former = self.former_electrum_servers.get(&network);
        let current = self.electrum_servers.get(&network).filter(may_be_public);
        former
            .or(current)
            .cloned()
            .unwrap_or_else(|| default_electrum_server(network).to_string())
    }

    /// Where `network`'s transaction links go. An explorer learns which transactions are the
    /// user's, so there are no links while it is unknown whether the user agrees to that: after
    /// their choice of an explorer was damaged, and when they never chose one but are not in
    /// public mode either.
    pub fn block_explorer(&self, network: bitcoin::Network) -> BlockExplorer {
        let is_public = matches!(self.electrum_config(network), ElectrumConfig::Public { .. });
        self.block_explorer_if(network, is_public)
    }

    /// Where the links would go if the user turned to public servers now.
    pub fn block_explorer_when_public(&self, network: bitcoin::Network) -> BlockExplorer {
        self.block_explorer_if(network, true)
    }

    fn block_explorer_if(&self, network: bitcoin::Network, is_public: bool) -> BlockExplorer {
        if self.unreadable.contains(&(network, ServerRow::Explorer)) {
            return BlockExplorer::None;
        }
        let chosen = self.block_explorers.get(&network).cloned();
        let unchosen = if is_public {
            BlockExplorer::default()
        } else {
            BlockExplorer::None
        };
        let explorer = chosen.unwrap_or(unchosen);
        match explorer.tx_url_base(network) {
            Some(_) => explorer,
            None => BlockExplorer::None,
        }
    }

    pub fn set_block_explorer(
        &mut self,
        network: bitcoin::Network,
        explorer: BlockExplorer,
        mutations: &mut Vec<Mutation>,
    ) {
        self.mutate(Mutation::SetBlockExplorer { network, explorer }, mutations);
    }

    /// Use only the user's own node at `url`.
    ///
    /// Coming from other settings, this also turns transaction links off: they would tell an
    /// explorer what the node keeps private. A choice made in own-node mode stays when the user
    /// changes the address of the node.
    ///
    /// An app version from before own-node mode ignores the mode. The other rows are written so
    /// that such a version, too, connects to nothing but the node.
    pub fn use_own_node(
        &mut self,
        network: bitcoin::Network,
        url: &str,
        mutations: &mut Vec<Mutation>,
    ) -> Result<()> {
        let node = self.public_servers.own_node(url)?;
        let before = self.electrum_config(network);
        if before.mode() != Some(ServerMode::OwnNode) {
            self.set_block_explorer(network, BlockExplorer::None, mutations);
        }
        let former = match before {
            ElectrumConfig::Public { primary, .. } => Some(primary),
            ElectrumConfig::Held(_) => Some(self.public_electrum_server(network)),
            ElectrumConfig::OwnNode { .. } => None,
        };
        if let Some(url) = former.filter(|url| is_on_internet(url) && !node.is_at(url)) {
            self.mutate(
                Mutation::SetFormerElectrumServer { network, url },
                mutations,
            );
        }
        let url = node.url().to_string();
        let mode = ServerMode::OwnNode;
        let enabled = ElectrumEnabled::PrimaryOnly;
        self.mutate(Mutation::SetServerMode { network, mode }, mutations);
        self.mutate(Mutation::SetElectrumServer { network, url }, mutations);
        self.mutate(Mutation::SetElectrumEnabled { network, enabled }, mutations);
        Ok(())
    }

    /// Use `primary` and `backup`, which may be public, and turn both on.
    pub fn use_public_servers(
        &mut self,
        network: bitcoin::Network,
        primary: String,
        backup: String,
        mutations: &mut Vec<Mutation>,
    ) -> Result<()> {
        check_readable([&primary, &backup])?;
        let mode = ServerMode::Public;
        let enabled = ElectrumEnabled::All;
        self.mutate(Mutation::SetServerMode { network, mode }, mutations);
        self.set_server_urls(network, Some(primary), Some(backup), mutations);
        self.mutate(Mutation::SetElectrumEnabled { network, enabled }, mutations);
        Ok(())
    }

    /// Answer the upgrade question with "keep the public backup".
    pub fn keep_public_backup(
        &mut self,
        network: bitcoin::Network,
        mutations: &mut Vec<Mutation>,
    ) -> Result<()> {
        if self.electrum_config(network) != ElectrumConfig::Held(HeldReason::UpgradeQuestion) {
            return Err(anyhow!("there is no open question about the public backup"));
        }
        let mode = ServerMode::Public;
        self.mutate(Mutation::SetServerMode { network, mode }, mutations);
        Ok(())
    }

    /// Change the primary server, the backup server or both. Only for public mode: another node
    /// is chosen with [`use_own_node`](Self::use_own_node).
    pub fn set_electrum_servers(
        &mut self,
        network: bitcoin::Network,
        primary: Option<String>,
        backup: Option<String>,
        mutations: &mut Vec<Mutation>,
    ) -> Result<()> {
        check_readable(primary.iter().chain(&backup))?;
        self.record_public_mode(network, mutations)?;
        self.set_server_urls(network, primary, backup, mutations);
        Ok(())
    }

    pub fn set_electrum_enabled(
        &mut self,
        network: bitcoin::Network,
        enabled: ElectrumEnabled,
        mutations: &mut Vec<Mutation>,
    ) -> Result<()> {
        let own_node = matches!(
            self.electrum_config(network),
            ElectrumConfig::OwnNode { .. }
        );
        if !own_node {
            self.record_public_mode(network, mutations)?;
        } else if enabled == ElectrumEnabled::All {
            return Err(anyhow!("your own node has no backup server"));
        }
        self.mutate(Mutation::SetElectrumEnabled { network, enabled }, mutations);
        Ok(())
    }

    /// Check that the public servers may be edited, and record that they are the user's choice,
    /// so that the edit can't raise the upgrade question later.
    fn record_public_mode(
        &mut self,
        network: bitcoin::Network,
        mutations: &mut Vec<Mutation>,
    ) -> Result<()> {
        match self.electrum_config(network) {
            ElectrumConfig::Public { .. } => {
                let mode = ServerMode::Public;
                self.mutate(Mutation::SetServerMode { network, mode }, mutations);
                Ok(())
            }
            ElectrumConfig::OwnNode { .. } => Err(anyhow!(
                "only your own node is used, so public servers can't be changed"
            )),
            held @ ElectrumConfig::Held(_) => Err(anyhow!(held.why_offline())),
        }
    }

    fn set_server_urls(
        &mut self,
        network: bitcoin::Network,
        primary: Option<String>,
        backup: Option<String>,
        mutations: &mut Vec<Mutation>,
    ) {
        if let Some(url) = primary {
            self.mutate(Mutation::SetElectrumServer { network, url }, mutations);
        }
        if let Some(url) = backup {
            self.mutate(
                Mutation::SetBackupElectrumServer { network, url },
                mutations,
            );
        }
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
            Mutation::SetServerMode { network, mode } => {
                self.server_modes.insert(network, mode);
                self.unreadable.remove(&(network, ServerRow::Mode));
            }
            Mutation::SetElectrumServer { network, url } => {
                self.electrum_servers.insert(network, url);
                self.unreadable.remove(&(network, ServerRow::Primary));
            }
            Mutation::SetBackupElectrumServer { network, url } => {
                self.backup_electrum_servers.insert(network, url);
                self.unreadable.remove(&(network, ServerRow::Backup));
            }
            Mutation::SetHideBalance { value } => {
                self.hide_balance = value;
            }
            Mutation::SetElectrumEnabled { network, enabled } => {
                self.electrum_enabled.insert(network, enabled);
                self.unreadable.remove(&(network, ServerRow::Enabled));
            }
            Mutation::SetFormerElectrumServer { network, url } => {
                self.former_electrum_servers.insert(network, url);
                self.unreadable.remove(&(network, ServerRow::FormerPrimary));
            }
            Mutation::SetBlockExplorer { network, explorer } => {
                self.block_explorers.insert(network, explorer);
                self.unreadable.remove(&(network, ServerRow::Explorer));
            }
        }
    }
}

/// Nothing may be written that could not be read again. To be called before the first mutation.
fn check_readable<'a>(urls: impl IntoIterator<Item = &'a String>) -> Result<()> {
    for url in urls {
        ServerAddress::parse(url)?;
    }
    Ok(())
}

fn is_on_internet(url: &str) -> bool {
    ServerAddress::parse(url).is_ok_and(|address| address.reach() == Reach::Internet)
}

#[derive(Debug, Clone, PartialEq)]
pub enum Mutation {
    SetDeveloperMode {
        value: bool,
    },
    SetServerMode {
        network: bitcoin::Network,
        mode: ServerMode,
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
    SetFormerElectrumServer {
        network: bitcoin::Network,
        url: String,
    },
    SetBlockExplorer {
        network: bitcoin::Network,
        explorer: BlockExplorer,
    },
}

impl Mutation {
    /// The row that keeps this setting, as key and value.
    fn into_row(self) -> (String, String) {
        match self {
            Mutation::SetDeveloperMode { value } => ("developer_mode".into(), value.to_string()),
            Mutation::SetHideBalance { value } => ("hide_balance".into(), value.to_string()),
            Mutation::SetServerMode { network, mode } => {
                (ServerRow::Mode.key(network), mode.to_string())
            }
            Mutation::SetElectrumServer { network, url } => (ServerRow::Primary.key(network), url),
            Mutation::SetBackupElectrumServer { network, url } => {
                (ServerRow::Backup.key(network), url)
            }
            Mutation::SetElectrumEnabled { network, enabled } => {
                (ServerRow::Enabled.key(network), enabled.to_string())
            }
            Mutation::SetFormerElectrumServer { network, url } => {
                (ServerRow::FormerPrimary.key(network), url)
            }
            Mutation::SetBlockExplorer { network, explorer } => {
                (ServerRow::Explorer.key(network), explorer.to_string())
            }
        }
    }
}

impl Persist<rusqlite::Connection> for Settings {
    type Update = Vec<Mutation>;
    type LoadParams = PublicServers;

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

    fn load(
        conn: &mut rusqlite::Connection,
        public_servers: Self::LoadParams,
    ) -> anyhow::Result<Self>
    where
        Self: Sized,
    {
        let mut settings = Settings {
            public_servers,
            ..Default::default()
        };

        let mut stmt = conn.prepare("SELECT key, value FROM fs_app_global_settings")?;
        let row_iter = stmt.query_map([], |row| {
            let key = row.get::<_, String>(0)?;
            let value = row.get_ref(1)?.as_str().ok().map(str::to_string);
            Ok((key, value))
        })?;

        for row in row_iter {
            let (key, value) = row?;
            if let Some((server_row, network_name)) = ServerRow::of_key(&key) {
                let Ok(network) = bitcoin::Network::from_str(network_name) else {
                    event!(
                        Level::WARN,
                        network = network_name,
                        "bitcoin network not supported"
                    );
                    continue;
                };
                match server_row.read(network, value) {
                    Ok(mutation) => settings.apply_mutation(mutation),
                    Err(err) => {
                        event!(
                            Level::ERROR,
                            key = key,
                            error = err.to_string(),
                            "unreadable server setting",
                        );
                        settings.unreadable.insert((network, server_row));
                    }
                }
                continue;
            }
            let value = value.ok_or_else(|| anyhow!("setting {key} is not text"));
            match key.as_str() {
                "developer_mode" => settings.developer_mode = bool::from_str(&value?)?,
                "hide_balance" => settings.hide_balance = bool::from_str(&value?)?,
                _ => event!(Level::WARN, key = key, "unknown global setting"),
            }
        }

        Ok(settings)
    }

    /// Writes the whole update or nothing: half of a change of servers could be a combination
    /// that the user never chose.
    fn persist_update(
        &self,
        conn: &mut rusqlite::Connection,
        update: Self::Update,
    ) -> anyhow::Result<()> {
        let db_tx = conn.transaction()?;
        for mutation in update {
            let (key, value) = mutation.into_row();
            event!(Level::DEBUG, key = key, value = value, "changed setting");
            db_tx.execute(
                "INSERT OR REPLACE INTO fs_app_global_settings (key, value) VALUES (?1, ?2)",
                params![key, value],
            )?;
        }
        db_tx.commit()?;
        Ok(())
    }
}

#[cfg(test)]
mod test {
    use super::*;
    use crate::persist::Persisted;
    use bitcoin::Network::{Bitcoin, Regtest, Signet};

    const MINE: &str = "tcp://umbrel.local:50001";

    fn database(rows: &[(&str, &str)]) -> rusqlite::Connection {
        let mut db = rusqlite::Connection::open_in_memory().unwrap();
        Settings::migrate(&mut db).unwrap();
        for (key, value) in rows {
            db.execute(
                "INSERT INTO fs_app_global_settings (key, value) VALUES (?1, ?2)",
                params![key, value],
            )
            .unwrap();
        }
        db
    }

    fn load(db: &mut rusqlite::Connection) -> Persisted<Settings> {
        Persisted::new(db, PublicServers::default()).unwrap()
    }

    fn config(rows: &[(&str, &str)], network: bitcoin::Network) -> ElectrumConfig {
        load(&mut database(rows)).electrum_config(network)
    }

    fn row(db: &rusqlite::Connection, key: &str) -> Option<String> {
        let query = "SELECT value FROM fs_app_global_settings WHERE key = ?1";
        db.query_row(query, [key], |row| row.get(0)).ok()
    }

    fn public(config: &ElectrumConfig) -> ElectrumEnabled {
        match config {
            ElectrumConfig::Public { enabled, .. } => *enabled,
            other => panic!("{other:?}"),
        }
    }

    const QUESTION: ElectrumConfig = ElectrumConfig::Held(HeldReason::UpgradeQuestion);
    const UNREADABLE: ElectrumConfig = ElectrumConfig::Held(HeldReason::UnreadableSettings);

    #[test]
    fn only_an_own_primary_with_a_public_backup_raises_the_question() {
        let mine = ("electrum_server_bitcoin", MINE);
        assert_eq!(config(&[mine], Bitcoin), QUESTION);
        assert_eq!(
            config(&[mine, ("electrum_enabled_bitcoin", "all")], Bitcoin),
            QUESTION
        );
        let no_question: &[(&[(&str, &str)], ElectrumEnabled)] = &[
            (&[], ElectrumEnabled::All),
            (
                &[mine, ("electrum_enabled_bitcoin", "none")],
                ElectrumEnabled::None,
            ),
            (
                &[mine, ("electrum_enabled_bitcoin", "primary_only")],
                ElectrumEnabled::PrimaryOnly,
            ),
            (
                &[mine, ("server_mode_bitcoin", "public")],
                ElectrumEnabled::All,
            ),
            (
                &[mine, ("backup_electrum_server_bitcoin", "tcp://10.0.0.2:1")],
                ElectrumEnabled::All,
            ),
            // Public, however it is written.
            (
                &[("electrum_server_bitcoin", "ELECTRUM.acinq.co:50002 ")],
                ElectrumEnabled::All,
            ),
        ];
        for (rows, enabled) in no_question {
            assert_eq!(public(&config(rows, Bitcoin)), *enabled, "{rows:?}");
        }
        let regtest = config(&[("electrum_server_regtest", MINE)], Regtest);
        assert_eq!(public(&regtest), ElectrumEnabled::All);
    }

    /// Damage to an address is no reason to ask who may see the user's wallet.
    #[test]
    fn an_address_that_cannot_be_read_is_unreadable() {
        let (primary, backup) = ("electrum_server_bitcoin", "backup_electrum_server_bitcoin");
        for damaged in ["", "nonsense", "tcp://um\u{202e}brel:50001", "tcp://mine:0"] {
            assert_eq!(config(&[(primary, damaged)], Bitcoin), UNREADABLE);
            assert_eq!(config(&[(backup, damaged)], Bitcoin), UNREADABLE);
            let own = [
                ("server_mode_bitcoin", "own_node"),
                (primary, MINE),
                (backup, damaged),
            ];
            assert_eq!(config(&own, Bitcoin).mode(), Some(ServerMode::OwnNode));

            let mut settings = Settings::default();
            let (good, bad) = (MINE.to_string(), damaged.to_string());
            let update = &mut vec![];
            for (primary, backup) in [(&good, &bad), (&bad, &good)] {
                settings
                    .use_public_servers(Bitcoin, primary.clone(), backup.clone(), update)
                    .unwrap_err();
                settings
                    .set_electrum_servers(
                        Bitcoin,
                        Some(primary.clone()),
                        Some(backup.clone()),
                        update,
                    )
                    .unwrap_err();
                let public_mode = |s: &Settings| s.server_modes.get(&Bitcoin).copied();
                assert_eq!(public_mode(&settings), None, "changed without being saved");
                assert_eq!(*update, []);
            }
        }
    }

    #[test]
    fn an_own_node_row_without_a_node_is_unreadable() {
        let own = ("server_mode_signet", "own_node");
        for primary in [
            None,
            Some("nonsense"),
            Some("ssl://mempool.space:60602"),
            Some("tcp://MEMPOOL.space.:60601"),
        ] {
            let mut rows = vec![own];
            rows.extend(primary.map(|url| ("electrum_server_signet", url)));
            assert_eq!(config(&rows, Signet), UNREADABLE, "{primary:?}");
        }
    }

    #[test]
    fn a_value_that_is_not_text_is_unreadable() {
        for (key, needed_by_own_node) in [
            ("server_mode_signet", true),
            ("electrum_enabled_signet", true),
            ("electrum_server_signet", true),
            ("backup_electrum_server_signet", false),
        ] {
            for own_node in [false, true] {
                let mut db = database(&[]);
                if own_node {
                    let mut settings = load(&mut db);
                    settings
                        .mutate_or_keep(&mut db, |s, update| s.use_own_node(Signet, MINE, update))
                        .unwrap();
                }
                let damage = "INSERT OR REPLACE INTO fs_app_global_settings VALUES (?1, x'ff')";
                db.execute(damage, [key]).unwrap();
                let held = load(&mut db).electrum_config(Signet) == UNREADABLE;
                assert_eq!(held, needed_by_own_node || !own_node, "{key} {own_node}");
                assert_eq!(
                    public(&load(&mut db).electrum_config(Bitcoin)),
                    ElectrumEnabled::All,
                    "{key} held another network"
                );
            }
        }
    }

    /// The rows as an app version without own-node mode reads them.
    #[test]
    fn an_older_app_version_still_uses_only_the_own_node() {
        let mut db = database(&[("electrum_enabled_signet", "none")]);
        load(&mut db)
            .mutate_or_keep(&mut db, |s, update| {
                s.use_own_node(Signet, &format!(" {MINE}\n"), update)
            })
            .unwrap();
        assert_eq!(row(&db, "electrum_server_signet").as_deref(), Some(MINE));
        assert_eq!(
            row(&db, "electrum_enabled_signet").as_deref(),
            Some("primary_only")
        );
        assert_eq!(row(&db, "server_mode_signet").as_deref(), Some("own_node"));
        assert_eq!(row(&db, "backup_electrum_server_signet"), None);
    }

    #[test]
    fn own_node_mode_can_only_be_turned_off_and_on() {
        let mut settings = Settings::default();
        let update = &mut vec![];
        settings.use_own_node(Signet, MINE, update).unwrap();
        let on = settings.electrum_config(Signet);

        let other = || Some("tcp://other:1".to_string());
        settings
            .set_electrum_servers(Signet, other(), None, update)
            .unwrap_err();
        settings
            .set_electrum_servers(Signet, None, other(), update)
            .unwrap_err();
        settings
            .set_electrum_enabled(Signet, ElectrumEnabled::All, update)
            .unwrap_err();
        settings
            .use_own_node(Signet, "ssl://mempool.space:60602", update)
            .unwrap_err();
        settings.keep_public_backup(Signet, update).unwrap_err();
        assert_eq!(settings.electrum_config(Signet), on);

        settings
            .set_electrum_enabled(Signet, ElectrumEnabled::None, update)
            .unwrap();
        assert_eq!(settings.electrum_config(Signet).servers(), vec![]);
        settings
            .set_electrum_enabled(Signet, ElectrumEnabled::PrimaryOnly, update)
            .unwrap();
        assert_eq!(settings.electrum_config(Signet), on);
    }

    #[test]
    fn a_held_network_is_only_released_by_an_explicit_choice() {
        for rows in [
            &[("electrum_server_signet", MINE)][..],
            &[("electrum_enabled_signet", "damaged")],
        ] {
            let mut db = database(rows);
            let mut settings = load(&mut db);
            let held = settings.electrum_config(Signet);
            let update = &mut vec![];
            for enabled in [
                ElectrumEnabled::All,
                ElectrumEnabled::PrimaryOnly,
                ElectrumEnabled::None,
            ] {
                let refused = settings.mutate_or_keep(&mut db, |s, _| {
                    s.set_electrum_enabled(Signet, enabled, update)
                });
                refused.unwrap_err();
            }
            let url = || Some(MINE.to_string());
            settings
                .mutate_or_keep(&mut db, |s, update| {
                    s.set_electrum_servers(Signet, url(), url(), update)
                })
                .unwrap_err();
            assert_eq!(settings.electrum_config(Signet), held);
            assert_eq!(load(&mut db).electrum_config(Signet), held);

            settings
                .mutate_or_keep(&mut db, |s, update| {
                    s.use_public_servers(Signet, MINE.into(), "tcp://b:1".into(), update)
                })
                .unwrap();
            assert_eq!(
                public(&load(&mut db).electrum_config(Signet)),
                ElectrumEnabled::All
            );
        }
    }

    #[test]
    fn an_edit_in_public_mode_never_raises_the_question_later() {
        let mut db = database(&[]);
        load(&mut db)
            .mutate_or_keep(&mut db, |s, update| {
                s.set_electrum_servers(Bitcoin, Some(MINE.into()), None, update)
            })
            .unwrap();
        assert_eq!(
            public(&load(&mut db).electrum_config(Bitcoin)),
            ElectrumEnabled::All
        );

        let mut db = database(&[
            ("electrum_server_bitcoin", MINE),
            ("electrum_enabled_bitcoin", "primary_only"),
        ]);
        load(&mut db)
            .mutate_or_keep(&mut db, |s, update| {
                s.set_electrum_enabled(Bitcoin, ElectrumEnabled::All, update)
            })
            .unwrap();
        assert_eq!(
            public(&load(&mut db).electrum_config(Bitcoin)),
            ElectrumEnabled::All
        );
    }

    #[test]
    fn a_failed_write_changes_neither_the_database_nor_memory() {
        let mut db = database(&[]);
        let mut settings = load(&mut db);
        db.execute_batch(
            "CREATE TRIGGER full BEFORE INSERT ON fs_app_global_settings \
             WHEN NEW.key = 'electrum_enabled_signet' BEGIN SELECT RAISE(ABORT, 'full'); END",
        )
        .unwrap();
        let before = settings.electrum_config(Signet);
        settings
            .mutate_or_keep(&mut db, |s, update| s.use_own_node(Signet, MINE, update))
            .unwrap_err();
        assert_eq!(settings.electrum_config(Signet), before);
        assert_eq!(row(&db, "server_mode_signet"), None);
        assert_eq!(row(&db, "electrum_server_signet"), None);
    }

    fn change(db: &mut rusqlite::Connection, f: impl FnOnce(&mut Settings, &mut Vec<Mutation>)) {
        load(db)
            .mutate_or_keep(db, |settings, update| {
                f(settings, update);
                Ok(())
            })
            .unwrap();
    }

    fn explorer(db: &mut rusqlite::Connection) -> BlockExplorer {
        load(db).block_explorer(Signet)
    }

    #[test]
    fn choosing_an_own_node_turns_transaction_links_off() {
        let my_explorer = BlockExplorer::custom("http://umbrel.local:3006/").unwrap();
        for before in [
            None,
            Some("custom:http://ex.example"),
            Some("mempool.space"),
        ] {
            let mut db = database(&[]);
            if let Some(before) = before {
                let explorer = before.parse().unwrap();
                change(&mut db, |s, u| s.set_block_explorer(Signet, explorer, u));
            }
            assert_ne!(explorer(&mut db), BlockExplorer::None);
            change(&mut db, |s, u| s.use_own_node(Signet, MINE, u).unwrap());
            assert_eq!(explorer(&mut db), BlockExplorer::None, "{before:?}");
            assert_eq!(
                load(&mut db).block_explorer(Bitcoin),
                BlockExplorer::MempoolSpace
            );

            // What the user chooses then stays, at another address and in public mode too.
            for chosen in [my_explorer.clone(), BlockExplorer::MempoolSpace] {
                let set = chosen.clone();
                change(&mut db, |s, u| s.set_block_explorer(Signet, set, u));
                change(&mut db, |s, u| {
                    s.use_own_node(Signet, "tcp://10.0.0.3:1", u).unwrap()
                });
                assert_eq!(explorer(&mut db), chosen);
            }
        }
    }

    #[test]
    fn going_back_to_public_servers_leaves_transaction_links_off() {
        let mut db = database(&[]);
        change(&mut db, |s, u| s.use_own_node(Signet, MINE, u).unwrap());
        change(&mut db, |s, u| {
            s.use_public_servers(Signet, "tcp://p:1".into(), "tcp://b:1".into(), u)
                .unwrap()
        });
        assert_eq!(explorer(&mut db), BlockExplorer::None);
    }

    #[test]
    fn an_explorer_without_pages_for_the_network_is_none() {
        for (network, rows) in [
            (Regtest, &[][..]),
            (Signet, &[("block_explorer_signet", "blockstream")]),
        ] {
            let settings = load(&mut database(rows));
            assert_eq!(settings.block_explorer(network), BlockExplorer::None);
        }
    }

    #[test]
    fn no_transaction_links_while_the_choice_is_unknown() {
        let own = ("server_mode_signet", "own_node");
        let mine = ("electrum_server_signet", MINE);
        let damaged = ("block_explorer_signet", "custom:file:///etc/passwd");
        for (rows, expected) in [
            (&[][..], BlockExplorer::MempoolSpace),
            (&[damaged], BlockExplorer::None),
            (&[own, mine, damaged], BlockExplorer::None),
            (&[own, mine], BlockExplorer::None),
            // Held.
            (&[mine], BlockExplorer::None),
            (&[own], BlockExplorer::None),
        ] {
            assert_eq!(explorer(&mut database(rows)), expected, "{rows:?}");

            // What the app says about going public is what then happens.
            let mut db = database(rows);
            let announced = load(&mut db).block_explorer_when_public(Signet);
            change(&mut db, |s, u| {
                s.use_public_servers(Signet, "tcp://p:1".into(), "tcp://b:1".into(), u)
                    .unwrap()
            });
            assert_eq!(announced, explorer(&mut db), "{rows:?}");
        }
        let mut db = database(&[damaged]);
        db.execute("UPDATE fs_app_global_settings SET value = x'ff'", [])
            .unwrap();
        assert_eq!(explorer(&mut db), BlockExplorer::None);
        assert_eq!(
            public(&load(&mut db).electrum_config(Signet)),
            ElectrumEnabled::All,
            "a damaged explorer held the servers"
        );
        change(&mut db, |s, u| {
            s.set_block_explorer(Signet, BlockExplorer::MempoolSpace, u)
        });
        assert_eq!(explorer(&mut db), BlockExplorer::MempoolSpace);
    }

    #[test]
    fn going_back_offers_the_public_server_from_before() {
        let default = default_electrum_server(Signet);
        let public = ("server_mode_signet", "public");
        let off = ("electrum_enabled_signet", "none");
        let theirs = "ssl://electrum.example:2";
        for (rows, offered) in [
            (&[][..], default),
            (&[public, ("electrum_server_signet", theirs)], theirs),
            // The user's own servers are not public ones: on their network, or already the node.
            (
                &[public, ("electrum_server_signet", "tcp://10.0.0.7:1")],
                default,
            ),
            (&[off, ("electrum_server_signet", MINE)], default),
        ] {
            let mut db = database(rows);
            for node in [MINE, "tcp://10.0.0.3:1"] {
                change(&mut db, |s, u| s.use_own_node(Signet, node, u).unwrap());
            }
            let settings = load(&mut db);
            assert_eq!(settings.public_electrum_server(Signet), offered, "{rows:?}");
        }

        let known = "ssl://mempool.space:60602";
        for (primary, offered) in [(known, known), (theirs, theirs), (MINE, default)] {
            let damaged = [
                ("server_mode_signet", "damaged"),
                ("electrum_server_signet", primary),
            ];
            let mut db = database(&damaged);
            let mut offers = || load(&mut db).public_electrum_server(Signet);
            assert_eq!(offers(), offered);
            change(&mut db, |s, u| s.use_own_node(Signet, MINE, u).unwrap());
            let settings = load(&mut db);
            assert_eq!(settings.public_electrum_server(Signet), offered);
        }

        // The user's node may be on the Internet too, but it is not a public server.
        let mut db = database(&[]);
        change(&mut db, |s, u| s.use_own_node(Signet, theirs, u).unwrap());
        assert_eq!(load(&mut db).public_electrum_server(Signet), default);
        let question = [("electrum_server_signet", theirs)];
        let mut db = database(&question);
        change(&mut db, |s, u| s.use_own_node(Signet, theirs, u).unwrap());
        assert_eq!(load(&mut db).public_electrum_server(Signet), default);
    }
}
