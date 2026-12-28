//! Which servers may be used, decided in one place.
//!
//! [`ElectrumConfig::servers`] is the only answer to "where may we connect now". Own-node mode
//! holds a single [`OwnNode`], which [`PublicServers`] makes only from an address that is not a
//! known public server, so that mode has no public url to fall back to.
use super::server_address::{Reach, ServerAddress};
use crate::settings::{ElectrumEnabled, ServerMode};
use anyhow::{anyhow, Result};

/// Every server that a version of this app has used as a default, so that a url an old version
/// saved is recognised too.
const SHIPPED_PUBLIC_SERVERS: &[&str] = &[
    "ssl://bitcoin-mainnet.blockstream.info:50002",
    "ssl://electrum.blockstream.info:50002",
    "ssl://blockstream.info:700",
    "ssl://electrum.acinq.co:50002",
    "ssl://electrum.bitaroo.net:50002",
    "ssl://electrum.frostsn.app:50002",
    "tcp://signet.musdomworks.com:50001",
    "tcp://signet-electrumx.wakiyamap.dev:50001",
    "ssl://mempool.space:60602",
    "ssl://blackie.c3-soft.com:57010",
];

/// The public servers we know. A server that is not on the list may still be public: the list
/// catches our own defaults, not every server on the internet.
#[derive(Clone, Debug)]
pub struct PublicServers(Vec<ServerAddress>);

impl Default for PublicServers {
    fn default() -> Self {
        Self::new(SHIPPED_PUBLIC_SERVERS)
    }
}

impl PublicServers {
    fn new(urls: &[&str]) -> Self {
        let parse = |url: &&str| ServerAddress::parse(url).expect("listed urls are valid");
        Self(urls.iter().map(parse).collect())
    }

    /// Lets local listeners stand in for the public servers.
    #[cfg(test)]
    pub(crate) fn for_test(urls: &[&str]) -> Self {
        Self::new(urls)
    }

    /// Whether `url` is one of the servers. The host name alone decides, since another port of
    /// `blockstream.info` is just as public. Only for a bare IP address does the port count.
    pub fn contains(&self, url: &str) -> bool {
        ServerAddress::parse(url).is_ok_and(|address| {
            self.0.iter().any(|public| {
                public.same_host(&address) && (!public.is_ip() || public.port == address.port)
            })
        })
    }

    /// Take `url` as the address of the user's own node.
    pub fn own_node(&self, url: &str) -> Result<OwnNode> {
        let url = url.trim();
        ServerAddress::parse(url)?;
        if self.contains(url) {
            return Err(anyhow!("{url} is a public server, not your own node"));
        }
        Ok(OwnNode(url.to_string()))
    }

    /// Take what the user typed as the address of their node. `tls` says whether to encrypt if
    /// they typed no scheme.
    pub fn read_own_node(&self, typed: &str, tls: bool) -> Result<OwnNode> {
        let typed = typed.trim();
        if typed.contains("://") {
            return self.own_node(typed);
        }
        let scheme = if tls { "ssl" } else { "tcp" };
        self.own_node(&format!("{scheme}://{typed}"))
    }
}

/// The address of the user's own node. Made only by [`PublicServers::own_node`].
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct OwnNode(String);

impl OwnNode {
    pub fn url(&self) -> &str {
        &self.0
    }

    fn address(&self) -> ServerAddress {
        ServerAddress::parse(&self.0).expect("checked when made")
    }

    pub fn tls(&self) -> bool {
        self.address().tls
    }

    pub fn reach(&self) -> Reach {
        self.address().reach()
    }

    /// Whether `url` leads to this node, however its host is written.
    pub(crate) fn is_at(&self, url: &str) -> bool {
        let node = self.address();
        ServerAddress::parse(url).is_ok_and(|other| {
            node.same_host(&other) && (node.tls, node.port) == (other.tls, other.port)
        })
    }

    /// Whether both are the same port, reached the same way, whatever the host.
    pub(super) fn is_same_service_as(&self, other: &Self) -> bool {
        let (node, other) = (self.address(), other.address());
        (node.tls, node.port) == (other.tls, other.port)
    }
}

/// Why a network is kept offline although the user did not turn it off.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum HeldReason {
    /// The user set a server of their own before "my own node" existed, and a public backup is
    /// still on. They must say whether that backup may be used.
    UpgradeQuestion,
    /// The saved settings are damaged, so what the user chose is not known.
    UnreadableSettings,
}

/// A server we may connect to, and the slot it is in.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Server {
    pub on_backup: bool,
    pub url: String,
}

/// The servers the settings choose and whether to use them.
#[derive(Clone, Debug, PartialEq, Eq)]
pub enum ElectrumConfig {
    Public {
        enabled: ElectrumEnabled,
        primary: String,
        backup: String,
    },
    OwnNode {
        node: OwnNode,
        enabled: bool,
    },
    Held(HeldReason),
}

impl ElectrumConfig {
    /// The servers that may be used now, in the order to try them. Nothing else may choose a url.
    pub fn servers(&self) -> Vec<Server> {
        let server = |on_backup, url: &str| Server {
            on_backup,
            url: url.to_string(),
        };
        match self {
            Self::Public {
                enabled,
                primary,
                backup,
            } => match enabled {
                ElectrumEnabled::All => vec![server(false, primary), server(true, backup)],
                ElectrumEnabled::PrimaryOnly => vec![server(false, primary)],
                ElectrumEnabled::None => vec![],
            },
            Self::OwnNode {
                node,
                enabled: true,
            } => vec![server(false, node.url())],
            Self::OwnNode { enabled: false, .. } | Self::Held(_) => vec![],
        }
    }

    /// Whether the user may check that `url` answers, without using it. This also works while
    /// connections are off, since a server is checked before it is saved.
    pub fn allows_probe(&self, url: &str) -> bool {
        match self {
            Self::Public { .. } => true,
            Self::OwnNode { node, .. } => node.is_at(url),
            Self::Held(_) => false,
        }
    }

    /// The urls to show for the primary and the backup slot, empty where there is none.
    pub fn slots(&self) -> (&str, &str) {
        match self {
            Self::Public {
                primary, backup, ..
            } => (primary, backup),
            Self::OwnNode { node, .. } => (node.url(), ""),
            Self::Held(_) => ("", ""),
        }
    }

    /// `None` while held, when no choice of the user is known.
    pub fn mode(&self) -> Option<ServerMode> {
        match self {
            Self::Public { .. } => Some(ServerMode::Public),
            Self::OwnNode { .. } => Some(ServerMode::OwnNode),
            Self::Held(_) => None,
        }
    }

    pub fn held(&self) -> Option<HeldReason> {
        match self {
            Self::Held(reason) => Some(*reason),
            _ => None,
        }
    }

    /// What to tell the user when something needs a server and none may be used.
    pub fn why_offline(&self) -> &'static str {
        match self {
            Self::Held(HeldReason::UpgradeQuestion) => {
                "No server is used until you choose between your own node and the public backup"
            }
            Self::Held(HeldReason::UnreadableSettings) => {
                "The saved server settings can't be read, so no server is used until you choose one"
            }
            Self::Public { .. } | Self::OwnNode { .. } => "Connections are turned off",
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::bitcoin::chain_sync::{
        default_backup_electrum_server, default_electrum_server, SUPPORTED_NETWORKS,
    };
    use bdk_chain::bitcoin::Network;

    fn public(enabled: ElectrumEnabled) -> ElectrumConfig {
        ElectrumConfig::Public {
            enabled,
            primary: "tcp://p:1".into(),
            backup: "tcp://b:1".into(),
        }
    }

    fn own(url: &str, enabled: bool) -> ElectrumConfig {
        ElectrumConfig::OwnNode {
            node: PublicServers::default().own_node(url).unwrap(),
            enabled,
        }
    }

    fn urls(config: &ElectrumConfig) -> Vec<(bool, String)> {
        let servers = config.servers();
        servers.into_iter().map(|s| (s.on_backup, s.url)).collect()
    }

    #[test]
    fn only_the_chosen_servers_may_be_used() {
        let (p, b) = ((false, "tcp://p:1".into()), (true, "tcp://b:1".into()));
        assert_eq!(
            urls(&public(ElectrumEnabled::All)),
            vec![p.clone(), b.clone()]
        );
        assert_eq!(urls(&public(ElectrumEnabled::PrimaryOnly)), vec![p]);
        assert_eq!(urls(&public(ElectrumEnabled::None)), vec![]);
        assert_eq!(
            urls(&own("tcp://mine:1", true)),
            vec![(false, "tcp://mine:1".into())]
        );
        assert_eq!(urls(&own("tcp://mine:1", false)), vec![]);
        for reason in [HeldReason::UpgradeQuestion, HeldReason::UnreadableSettings] {
            assert_eq!(urls(&ElectrumConfig::Held(reason)), vec![]);
        }
    }

    #[test]
    fn only_public_mode_probes_any_server() {
        assert!(public(ElectrumEnabled::None).allows_probe("tcp://any:1"));
        let own = own("tcp://mine:1", true);
        assert!(own.allows_probe(" TCP://mine:1"));
        assert!(own.allows_probe("tcp://Mine.:1"));
        assert!(!own.allows_probe("ssl://mine:1"));
        assert!(!own.allows_probe("tcp://mine:2"));
        assert!(!own.allows_probe("tcp://b:1"));
        assert!(!own.allows_probe("nonsense"));
        assert!(!ElectrumConfig::Held(HeldReason::UpgradeQuestion).allows_probe("tcp://p:1"));
    }

    #[test]
    fn every_default_is_a_known_public_server() {
        let public = PublicServers::default();
        for network in SUPPORTED_NETWORKS {
            for url in [
                default_electrum_server(network),
                default_backup_electrum_server(network),
            ] {
                assert_eq!(public.contains(url), network != Network::Regtest, "{url}");
            }
        }
    }

    #[test]
    fn a_public_server_is_never_an_own_node() {
        let public = PublicServers::for_test(&["ssl://electrum.example:50002", "tcp://10.0.0.9:1"]);
        for url in [
            "ssl://electrum.example:50002",
            "ELECTRUM.example:50001",
            " tcp://electrum.example.:50002 ",
            "ssl://10.0.0.9:1",
        ] {
            assert!(public.own_node(url).is_err(), "{url} was accepted");
        }
        for url in [
            "tcp://10.0.0.9:2",
            "ssl://[::1]:50002",
            "umbrel.local:50001",
        ] {
            assert_eq!(public.own_node(url).unwrap().url(), url);
        }
        assert!(public.own_node("not a url").is_err());
    }

    #[test]
    fn a_typed_scheme_wins_over_the_choice_of_encryption() {
        let public = PublicServers::default();
        for (typed, tls, url) in [
            (" 192.168.1.50:50001 ", false, "tcp://192.168.1.50:50001"),
            ("umbrel.local:50002", true, "ssl://umbrel.local:50002"),
            (
                "ssl://umbrel.local:50002",
                false,
                "ssl://umbrel.local:50002",
            ),
            ("tcp://umbrel.local:50001", true, "tcp://umbrel.local:50001"),
        ] {
            let node = public.read_own_node(typed, tls).unwrap();
            assert_eq!(node.url(), url);
            assert_eq!(node.tls(), url.starts_with("ssl"), "{typed}");
        }
        for typed in ["", "192.168.1.50", "mempool.space:60601"] {
            assert!(public.read_own_node(typed, false).is_err(), "{typed}");
        }
    }
}
