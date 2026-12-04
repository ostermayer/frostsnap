//! The public Electrum servers the app offers to pick from, per network.
//!
//! The list is fixed in the code. Fetching one would tell whoever serves it that this app is
//! choosing a server, and a list that arrives over the network could steer users to a server
//! that watches them. Every entry here answered with its network's genesis block when it was
//! added, and the networks' defaults come from the same servers.
use bdk_chain::bitcoin::Network;

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct PublicElectrumServer {
    /// Who runs the server, as the user would know them.
    pub operator: &'static str,
    pub url: &'static str,
}

const fn server(operator: &'static str, url: &'static str) -> PublicElectrumServer {
    PublicElectrumServer { operator, url }
}

const BITCOIN: &[PublicElectrumServer] = &[
    server(
        "Blockstream",
        "ssl://bitcoin-mainnet.blockstream.info:50002",
    ),
    server("ACINQ", "ssl://electrum.acinq.co:50002"),
];

const SIGNET: &[PublicElectrumServer] = &[
    server("musdomworks", "tcp://signet.musdomworks.com:50001"),
    server("mempool.space", "ssl://mempool.space:60602"),
];

const TESTNET: &[PublicElectrumServer] = &[server(
    "Blockstream",
    "tcp://electrum.blockstream.info:60001",
)];

const TESTNET4: &[PublicElectrumServer] = &[
    server("mempool.space", "ssl://mempool.space:40002"),
    server("c3-soft", "ssl://blackie.c3-soft.com:57010"),
];

/// The public servers for `network`. Regtest has none, since a regtest chain is always the
/// user's own.
pub fn public_electrum_servers(network: Network) -> &'static [PublicElectrumServer] {
    match network {
        Network::Bitcoin => BITCOIN,
        Network::Signet => SIGNET,
        Network::Testnet => TESTNET,
        Network::Testnet4 => TESTNET4,
        _ => &[],
    }
}

#[cfg(test)]
mod test {
    use super::*;
    use crate::bitcoin::chain_sync::default_electrum_server;

    /// Every network the list covers, including testnet4, which the app doesn't offer yet, so a
    /// typo there fails too.
    const NETWORKS: [Network; 5] = [
        Network::Bitcoin,
        Network::Testnet,
        Network::Testnet4,
        Network::Signet,
        Network::Regtest,
    ];

    #[test]
    fn every_url_names_a_scheme_host_and_port() {
        for network in NETWORKS {
            for server in public_electrum_servers(network) {
                let (scheme, address) = server.url.split_once("://").expect(server.url);
                assert!(matches!(scheme, "ssl" | "tcp"), "{}", server.url);
                let (host, port) = address.rsplit_once(':').expect(server.url);
                assert!(!host.is_empty(), "{}", server.url);
                assert!(port.parse::<u16>().is_ok(), "{}", server.url);
            }
        }
    }

    #[test]
    fn each_public_network_offers_its_default_server() {
        for network in NETWORKS {
            let servers = public_electrum_servers(network);
            if network == Network::Regtest {
                assert!(servers.is_empty());
                continue;
            }
            let default = default_electrum_server(network);
            assert!(
                servers.iter().any(|server| server.url == default),
                "{network} lists no {default}"
            );
        }
    }

    #[test]
    fn no_server_is_listed_twice() {
        for network in NETWORKS {
            let servers = public_electrum_servers(network);
            for (i, server) in servers.iter().enumerate() {
                assert!(
                    !servers[i + 1..].iter().any(|other| other.url == server.url),
                    "{} twice on {network}",
                    server.url
                );
            }
        }
    }
}
