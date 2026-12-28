//! Finding a node of the user's own on this computer, when they ask for it.
use super::{node_check::NodeCheck, server_config::OwnNode};
use bdk_chain::bitcoin::Network;
use std::time::Duration;

/// How long all the checks together may take. A node on the same computer answers at once.
pub(super) const FIND_TIMEOUT: Duration = Duration::from_secs(1);

/// The same node is often reachable at both, so the order says which one to keep.
const LOOPBACK_HOSTS: [&str; 2] = ["127.0.0.1", "[::1]"];

/// A node that answered on this computer. That it runs here doesn't prove that it is the user's,
/// so they are shown what it is and choose it themselves.
#[derive(Clone, Debug)]
pub struct FoundNode {
    pub url: String,
    pub check: NodeCheck,
}

/// Where a node for `network` usually listens on this computer.
pub(super) fn usual_urls(network: Network) -> Vec<String> {
    // a tooling bug means we need this
    #[allow(unreachable_patterns)]
    let ports: &[(&str, u16)] = match network {
        Network::Bitcoin => &[("tcp", 50001), ("ssl", 50002)],
        Network::Signet => &[("tcp", 60601), ("ssl", 60602), ("tcp", 50001)],
        Network::Testnet => &[("tcp", 60001), ("ssl", 60002), ("tcp", 50001)],
        Network::Regtest => &[("tcp", 60401), ("tcp", 50001)],
        _ => &[],
    };
    let urls = ports
        .iter()
        .flat_map(|(scheme, port)| LOOPBACK_HOSTS.map(|host| format!("{scheme}://{host}:{port}")));
    urls.collect()
}

/// The nodes worth showing among all that were `checked`: not what is no node at all, and a node
/// that answers the same at both loopback addresses only once.
pub(super) fn worth_showing(checked: Vec<(OwnNode, NodeCheck)>) -> Vec<FoundNode> {
    let mut found: Vec<(OwnNode, NodeCheck)> = vec![];
    for (node, check) in checked {
        let is_node = !matches!(check, NodeCheck::Failed(_));
        let is_known = found.iter().any(|(known, known_check)| {
            known.is_same_service_as(&node) && is_same_answer(known_check, &check)
        });
        if is_node && !is_known {
            found.push((node, check));
        }
    }
    let show = |(node, check): (OwnNode, NodeCheck)| FoundNode {
        url: node.url().to_string(),
        check,
    };
    found.into_iter().map(show).collect()
}

fn is_same_answer(one: &NodeCheck, other: &NodeCheck) -> bool {
    match (one, other) {
        // These also name the address that was asked.
        (NodeCheck::CertificatePromptNeeded(one), NodeCheck::CertificatePromptNeeded(other)) => {
            one.certificate_der == other.certificate_der
        }
        _ => one == other,
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::bitcoin::{
        chain_sync::SUPPORTED_NETWORKS,
        server_address::{Reach, ServerAddress},
        server_config::PublicServers,
        tofu::verifier::UntrustedCertificate,
    };

    #[test]
    fn only_this_computer_is_searched() {
        for network in SUPPORTED_NETWORKS {
            let urls = usual_urls(network);
            assert!(!urls.is_empty(), "{network}");
            for url in urls {
                let address = ServerAddress::parse(&url).unwrap();
                assert_eq!(address.reach(), Reach::ThisComputer, "{url}");
                assert!(address.is_ip(), "{url} would be looked up");
            }
        }
    }

    #[test]
    fn a_node_at_both_loopback_addresses_is_shown_once() {
        let ready = |height| NodeCheck::Ready {
            software: "rbitcoin".into(),
            height,
        };
        let untrusted = |server_url: &str| {
            NodeCheck::CertificatePromptNeeded(UntrustedCertificate {
                fingerprint: "00".into(),
                server_url: server_url.into(),
                is_changed: false,
                old_fingerprint: None,
                certificate_der: vec![1],
                valid_for_names: None,
            })
        };
        let checked = [
            ("ssl://127.0.0.1:60602", untrusted("ssl://127.0.0.1:60602")),
            ("ssl://[::1]:60602", untrusted("ssl://[::1]:60602")),
            ("tcp://127.0.0.1:50001", ready(7)),
            ("tcp://[::1]:50001", ready(7)),
            ("ssl://127.0.0.1:50002", ready(7)),
            ("tcp://127.0.0.1:60601", NodeCheck::MissingAddressIndex),
            ("tcp://[::1]:60601", ready(8)),
            ("tcp://127.0.0.1:1", NodeCheck::Failed("refused".into())),
        ]
        .map(|(url, check)| (PublicServers::default().own_node(url).unwrap(), check));
        let shown = worth_showing(checked.into());
        let urls: Vec<&str> = shown.iter().map(|node| node.url.as_str()).collect();
        assert_eq!(
            urls,
            [
                "ssl://127.0.0.1:60602",
                "tcp://127.0.0.1:50001",
                "ssl://127.0.0.1:50002",
                "tcp://127.0.0.1:60601",
                "tcp://[::1]:60601",
            ]
        );
    }
}
