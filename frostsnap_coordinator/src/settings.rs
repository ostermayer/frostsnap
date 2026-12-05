use crate::{
    bitcoin::chain_sync::{default_backup_electrum_server, default_electrum_server},
    persist::Persist,
};
use bdk_chain::{bitcoin, rusqlite_impl::migrate_schema};
use core::str::FromStr;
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

/// Where a network's "View in explorer" links go.
#[derive(Debug, Clone, PartialEq, Eq, Default)]
pub enum BlockExplorer {
    #[default]
    MempoolSpace,
    Blockstream,
    /// No links: looking a transaction up tells the explorer which transactions are the user's.
    None,
    /// An explorer with mempool.space's or Esplora's paths, by its base url, such as one the user
    /// runs at home.
    Custom(String),
}

impl BlockExplorer {
    const CUSTOM_PREFIX: &'static str = "custom:";

    /// A custom explorer at `url`, if `url` is a web address that a transaction id can be put on
    /// the end of. Only `http` and `https` pass, so a link never opens a file or another app, and
    /// the host, port and path must be ones any URL parser reads the same way.
    pub fn custom(url: &str) -> anyhow::Result<Self> {
        let url = url.trim();
        // Byte for byte as long as `url`, so the scheme's length indexes `url` too.
        let lowercase = url.to_ascii_lowercase();
        let scheme = ["https://", "http://"]
            .into_iter()
            .find(|scheme| lowercase.starts_with(scheme))
            .ok_or_else(|| anyhow::anyhow!("The address must start with https:// or http://."))?;
        let rest = url[scheme.len()..].trim_end_matches('/');
        let (authority, path) = rest.split_once('/').unwrap_or((rest, ""));
        if !valid_authority(authority) {
            return Err(anyhow::anyhow!(
                "The address needs a host name, and a port from 0 to 65535 if it has a port."
            ));
        }
        if !valid_path(path) {
            return Err(anyhow::anyhow!(
                "After the host, the address can only use letters, digits, - . _ ~ / and % \
                 escapes."
            ));
        }
        Ok(BlockExplorer::Custom(format!("{scheme}{rest}")))
    }

    /// The url a transaction id goes on the end of, or `None` when this explorer shows nothing
    /// for `network` and its links stay hidden.
    pub fn tx_url_base(&self, network: bitcoin::Network) -> Option<String> {
        use bitcoin::Network::*;
        let base = match (self, network) {
            (BlockExplorer::MempoolSpace, Bitcoin) => "https://mempool.space",
            (BlockExplorer::MempoolSpace, Signet) => "https://mempool.space/signet",
            (BlockExplorer::MempoolSpace, Testnet) => "https://mempool.space/testnet",
            (BlockExplorer::MempoolSpace, Testnet4) => "https://mempool.space/testnet4",
            (BlockExplorer::Blockstream, Bitcoin) => "https://blockstream.info",
            (BlockExplorer::Blockstream, Testnet) => "https://blockstream.info/testnet",
            (BlockExplorer::Custom(url), _) => url,
            _ => return None,
        };
        Some(format!("{base}/tx/"))
    }

    /// The explorers the app knows for `network`, other than none or a custom one.
    pub fn known(network: bitcoin::Network) -> Vec<BlockExplorer> {
        [BlockExplorer::MempoolSpace, BlockExplorer::Blockstream]
            .into_iter()
            .filter(|explorer| explorer.tx_url_base(network).is_some())
            .collect()
    }
}

/// A host name or an IPv6 address in brackets, then an optional port. No user name either: a
/// host after an `@` could make an address look like a different site.
fn valid_authority(authority: &str) -> bool {
    let (host_is_valid, port) = match authority.strip_prefix('[') {
        Some(bracketed) => match bracketed.split_once(']') {
            Some((ip, port)) => (ip.parse::<std::net::Ipv6Addr>().is_ok(), port),
            None => return false,
        },
        None => {
            let (host, port) = authority.split_at(authority.find(':').unwrap_or(authority.len()));
            (valid_host_name(host), port)
        }
    };
    let port_is_valid = match port.strip_prefix(':') {
        None => port.is_empty(),
        Some(digits) => {
            digits.len() <= 5
                && digits.chars().all(|c| c.is_ascii_digit())
                && digits.parse::<u16>().is_ok()
        }
    };
    host_is_valid && port_is_valid
}

/// Dot-separated labels of ASCII letters, digits and inner hyphens. A browser reads a host whose
/// last label is a number as an IPv4 address, in octal or hex too, so such a host must be an
/// address in its plain form, four numbers from 0 to 255 without leading zeros. Otherwise
/// `192.168.1.010` would open 192.168.1.8.
fn valid_host_name(host: &str) -> bool {
    let labels: Vec<&str> = host.split('.').collect();
    let valid_labels = !host.is_empty()
        && labels.iter().all(|label| {
            !label.is_empty()
                && label.len() <= 63
                && !label.starts_with('-')
                && !label.ends_with('-')
                && label.chars().all(|c| c.is_ascii_alphanumeric() || c == '-')
        });
    let last = labels.last().copied().unwrap_or_default();
    let looks_numeric =
        last.chars().all(|c| c.is_ascii_digit()) || last.to_ascii_lowercase().starts_with("0x");
    valid_labels && (!looks_numeric || plain_ipv4(&labels))
}

fn plain_ipv4(labels: &[&str]) -> bool {
    labels.len() == 4
        && labels.iter().all(|label| {
            label.chars().all(|c| c.is_ascii_digit())
                && (label == &"0" || !label.starts_with('0'))
                && label.parse::<u8>().is_ok()
        })
}

/// Unreserved characters, slashes and well-formed `%` escapes.
fn valid_path(path: &str) -> bool {
    let bytes = path.as_bytes();
    let mut i = 0;
    while i < bytes.len() {
        match bytes[i] {
            b'%' => {
                let escaped = bytes.get(i + 1..i + 3);
                if !escaped.is_some_and(|hex| hex.iter().all(u8::is_ascii_hexdigit)) {
                    return false;
                }
                i += 3;
            }
            byte if byte.is_ascii_alphanumeric() || b"-._~/".contains(&byte) => i += 1,
            _ => return false,
        }
    }
    true
}

impl std::fmt::Display for BlockExplorer {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        match self {
            BlockExplorer::MempoolSpace => write!(f, "mempool.space"),
            BlockExplorer::Blockstream => write!(f, "blockstream"),
            BlockExplorer::None => write!(f, "none"),
            BlockExplorer::Custom(url) => write!(f, "{}{url}", Self::CUSTOM_PREFIX),
        }
    }
}

impl FromStr for BlockExplorer {
    type Err = anyhow::Error;

    fn from_str(s: &str) -> Result<Self, Self::Err> {
        match s {
            "mempool.space" => Ok(BlockExplorer::MempoolSpace),
            "blockstream" => Ok(BlockExplorer::Blockstream),
            "none" => Ok(BlockExplorer::None),
            _ => match s.strip_prefix(Self::CUSTOM_PREFIX) {
                Some(url) => BlockExplorer::custom(url),
                None => Err(anyhow::anyhow!("invalid block explorer: {s}")),
            },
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
    pub block_explorers: BTreeMap<bitcoin::Network, BlockExplorer>,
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

    pub fn get_block_explorer(&self, network: bitcoin::Network) -> BlockExplorer {
        self.block_explorers
            .get(&network)
            .cloned()
            .unwrap_or_default()
    }

    pub fn set_block_explorer(
        &mut self,
        network: bitcoin::Network,
        explorer: BlockExplorer,
        mutations: &mut Vec<Mutation>,
    ) {
        self.mutate(Mutation::SetBlockExplorer { network, explorer }, mutations)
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
            Mutation::SetBlockExplorer { network, explorer } => {
                self.block_explorers.insert(network, explorer);
            }
        }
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
    SetBlockExplorer {
        network: bitcoin::Network,
        explorer: BlockExplorer,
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
                    "appearance" => match Appearance::from_str(&value) {
                        Ok(value) => Mutation::SetAppearance { value },
                        Err(_) => {
                            event!(Level::WARN, value = value, "invalid appearance setting",);
                            continue;
                        }
                    },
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
                    explorer if explorer.starts_with("block_explorer_") => {
                        let network = explorer.strip_prefix("block_explorer_").unwrap();
                        match (
                            bitcoin::Network::from_str(network),
                            BlockExplorer::from_str(&value),
                        ) {
                            (Ok(network), Ok(explorer)) => {
                                Mutation::SetBlockExplorer { network, explorer }
                            }
                            _ => {
                                event!(
                                    Level::WARN,
                                    key = key,
                                    value = value,
                                    "invalid block_explorer setting",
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

        Ok(settings)
    }

    fn persist_update(
        &self,
        conn: &mut rusqlite::Connection,
        update: Self::Update,
    ) -> anyhow::Result<()> {
        for mutation in update {
            match mutation {
                Mutation::SetDeveloperMode { value } => {
                    event!(Level::DEBUG, value = value, "changed developer mode");
                    conn.execute(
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
                    conn.execute(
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
                    conn.execute(
                        "INSERT OR REPLACE INTO fs_app_global_settings (key, value) VALUES (?1, ?2)",
                        params![format!("backup_electrum_server_{}", network), url.to_string()],
                    )?;
                }
                Mutation::SetHideBalance { value } => {
                    event!(Level::DEBUG, value = value, "changed hide balance");
                    conn.execute(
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
                    conn.execute(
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
                    conn.execute(
                        "INSERT OR REPLACE INTO fs_app_global_settings (key, value) VALUES (?1, ?2)",
                        params!["appearance", value.to_string()],
                    )?;
                }
                Mutation::SetBlockExplorer { network, explorer } => {
                    event!(
                        Level::DEBUG,
                        network = network.to_string(),
                        explorer = explorer.to_string(),
                        "set block explorer for network"
                    );
                    conn.execute(
                        "INSERT OR REPLACE INTO fs_app_global_settings (key, value) VALUES (?1, ?2)",
                        params![format!("block_explorer_{}", network), explorer.to_string()],
                    )?;
                }
            }
        }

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

    #[test]
    fn block_explorers_round_trip_per_network_and_default_to_mempool() {
        use bitcoin::Network::{Bitcoin, Signet};
        let mut conn = rusqlite::Connection::open_in_memory().unwrap();
        let mut settings = Persisted::<Settings>::new(&mut conn, ()).unwrap();
        assert_eq!(
            settings.get_block_explorer(Bitcoin),
            BlockExplorer::MempoolSpace
        );

        let custom = BlockExplorer::custom("http://umbrel.local:3006/").unwrap();
        for (network, explorer) in [
            (Bitcoin, BlockExplorer::Blockstream),
            (Bitcoin, BlockExplorer::None),
            (Bitcoin, custom.clone()),
            (Signet, BlockExplorer::None),
        ] {
            settings
                .mutate2(&mut conn, |settings, update| {
                    settings.set_block_explorer(network, explorer.clone(), update);
                    Ok(())
                })
                .unwrap();
            let reloaded = Persisted::<Settings>::new(&mut conn, ()).unwrap();
            assert_eq!(reloaded.get_block_explorer(network), explorer);
        }
        let reloaded = Persisted::<Settings>::new(&mut conn, ()).unwrap();
        assert_eq!(reloaded.get_block_explorer(Bitcoin), custom);
    }

    #[test]
    fn an_invalid_stored_explorer_is_ignored() {
        let mut conn = rusqlite::Connection::open_in_memory().unwrap();
        Settings::migrate(&mut conn).unwrap();
        conn.execute(
            "INSERT INTO fs_app_global_settings (key, value) VALUES ('block_explorer_bitcoin', 'custom:file:///etc/passwd')",
            [],
        )
        .unwrap();
        let settings = Settings::load(&mut conn, ()).unwrap();
        assert_eq!(
            settings.get_block_explorer(bitcoin::Network::Bitcoin),
            BlockExplorer::MempoolSpace
        );
    }

    #[test]
    fn explorer_links_use_each_network_path() {
        use bitcoin::Network::*;
        let base = |explorer: BlockExplorer, network| explorer.tx_url_base(network);
        assert_eq!(
            base(BlockExplorer::MempoolSpace, Bitcoin).as_deref(),
            Some("https://mempool.space/tx/")
        );
        assert_eq!(
            base(BlockExplorer::MempoolSpace, Signet).as_deref(),
            Some("https://mempool.space/signet/tx/")
        );
        assert_eq!(
            base(BlockExplorer::Blockstream, Testnet).as_deref(),
            Some("https://blockstream.info/testnet/tx/")
        );
        // Blockstream shows no signet, and no public explorer shows a regtest chain.
        assert_eq!(base(BlockExplorer::Blockstream, Signet), None);
        assert_eq!(base(BlockExplorer::MempoolSpace, Regtest), None);
        assert_eq!(base(BlockExplorer::None, Bitcoin), None);
        assert_eq!(
            base(
                BlockExplorer::custom("https://ex.example/btc/").unwrap(),
                Regtest
            )
            .as_deref(),
            Some("https://ex.example/btc/tx/")
        );
        assert_eq!(BlockExplorer::known(Signet), [BlockExplorer::MempoolSpace]);
        assert_eq!(
            BlockExplorer::known(Bitcoin),
            [BlockExplorer::MempoolSpace, BlockExplorer::Blockstream]
        );
    }

    #[test]
    fn a_custom_explorer_must_be_a_web_address() {
        for bad in [
            "",
            "umbrel.local",
            "file:///etc/passwd",
            "javascript:alert(1)",
            "https://",
            "https:///tx",
            "https://ex.example/a b",
            "https://ex.example/?q=",
            "https://ex.example/#x",
            "https://:3006",
            "https://ex.example:",
            "https://ex.example:abc",
            "https://ex.example:99999",
            "https://ex.example:80:90",
            "https://[::1",
            "https://[not-an-ip]:80",
            "http://2001:db8::1:3006",
            "https://mempool.space@evil.example",
            "http://umbrel.local\\btc",
            "https://ex.example/%zz",
            "https://ex.example/%4",
            "https://ex.example/a\u{0}b",
            "https://ex.example/\u{202e}tx",
            "https://ex.ample-/",
            "https://bücher.example",
            "http://192.168.1.010",
            "http://0127.0.0.1",
            "http://0x7f000001",
            "http://127.1",
            "http://256.1.1.1",
            "http://1.2.3.4.5",
            "http://example.123",
        ] {
            assert!(BlockExplorer::custom(bad).is_err(), "{bad:?} passed");
        }
        for (good, stored) in [
            ("  https://ex.example//  ", "https://ex.example"),
            ("HTTP://Umbrel.local:3006/", "http://Umbrel.local:3006"),
            ("https://[::1]:3006/btc", "https://[::1]:3006/btc"),
            ("http://192.168.1.20:3006", "http://192.168.1.20:3006"),
            ("http://10.0.0.1", "http://10.0.0.1"),
            ("http://0x.example", "http://0x.example"),
            (
                "https://ex.example/my%20explorer/",
                "https://ex.example/my%20explorer",
            ),
        ] {
            assert_eq!(
                BlockExplorer::custom(good).unwrap(),
                BlockExplorer::Custom(stored.into()),
                "{good:?}"
            );
        }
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
