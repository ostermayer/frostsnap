//! Reading an Electrum server url. What is dialed, what a certificate is kept under and what is
//! compared with the known public servers all come from this one reading, so they can't disagree.
//! So does what we say about the way to the server.
use anyhow::{anyhow, Context, Result};
use std::net::IpAddr;

/// How far away a server is, going by its address. It decides who could read or change what is sent
/// to it without encryption.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Reach {
    ThisComputer,
    LocalNetwork,
    /// Everything that is not known to be nearer.
    Internet,
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct ServerAddress {
    pub tls: bool,
    /// A name, or an IP address without brackets in its shortest form, as the TLS handshake
    /// names it.
    pub host: String,
    pub port: u16,
}

impl ServerAddress {
    /// `ssl://host:port` or `tcp://host:port`, where no scheme means tcp and an IPv6 address
    /// needs brackets.
    pub fn parse(url: &str) -> Result<Self> {
        let url = url.trim();
        let (scheme, address) = url.split_once("://").unwrap_or(("tcp", url));
        let tls = match scheme.to_ascii_lowercase().as_str() {
            "ssl" => true,
            "tcp" => false,
            _ => return Err(anyhow!("unknown url scheme '{scheme}'")),
        };
        let (host, port) = match address.strip_prefix('[') {
            Some(rest) => rest
                .split_once("]:")
                .context("an IPv6 address must be written like [::1]:50001")?,
            None => address
                .rsplit_once(':')
                .context("the address needs a port, like example.com:50001")?,
        };
        if host.is_empty() {
            return Err(anyhow!("the address has no host"));
        }
        if host.contains(':') && !address.starts_with('[') {
            return Err(anyhow!("an IPv6 address must be written like [::1]:50001"));
        }
        Ok(Self {
            tls,
            host: host
                .parse::<IpAddr>()
                .map_or_else(|_| host.to_string(), |ip| ip.to_string()),
            port: port.parse().with_context(|| format!("bad port '{port}'"))?,
        })
    }

    /// Whether both name the same host, however the name is written.
    pub fn same_host(&self, other: &Self) -> bool {
        self.name() == other.name()
    }

    /// A final dot only marks a name as complete.
    fn name(&self) -> String {
        self.host.trim_end_matches('.').to_ascii_lowercase()
    }

    pub fn is_ip(&self) -> bool {
        self.host.parse::<IpAddr>().is_ok()
    }

    pub fn reach(&self) -> Reach {
        match self.host.parse::<IpAddr>() {
            Ok(ip) => reach_of_ip(ip.to_canonical()),
            Err(_) => reach_of_name(&self.name()),
        }
    }
}

fn reach_of_ip(ip: IpAddr) -> Reach {
    let is_local = match ip {
        IpAddr::V4(ip) => ip.is_private() || ip.is_link_local(),
        IpAddr::V6(ip) => ip.is_unique_local() || ip.is_unicast_link_local(),
    };
    match (ip.is_loopback(), is_local) {
        (true, _) => Reach::ThisComputer,
        (false, true) => Reach::LocalNetwork,
        (false, false) => Reach::Internet,
    }
}

/// Goes by the name alone: looking it up would tell a name server about it.
fn reach_of_name(name: &str) -> Reach {
    /// Endings that the public name system doesn't have.
    const LOCAL_ENDINGS: [&str; 4] = [".local", ".lan", ".home.arpa", ".internal"];
    // A name without dots is one the router knows. If it starts with a digit it may be an IP
    // address in an old spelling, like 134744072 for 8.8.8.8.
    let from_the_router = !name.contains('.') && name.starts_with(|c: char| c.is_alphabetic());
    if name == "localhost" {
        Reach::ThisComputer
    } else if from_the_router || LOCAL_ENDINGS.iter().any(|end| name.ends_with(end)) {
        Reach::LocalNetwork
    } else {
        Reach::Internet
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn parsed(url: &str) -> (bool, String, u16) {
        let address = ServerAddress::parse(url).unwrap_or_else(|err| panic!("{url}: {err}"));
        (address.tls, address.host, address.port)
    }

    #[test]
    fn reads_names_ipv4_and_ipv6() {
        for (url, tls, host, port) in [
            ("ssl://node.local:50002", true, "node.local", 50002),
            ("tcp://192.168.1.5:50001", false, "192.168.1.5", 50001),
            ("ssl://[::1]:50002", true, "::1", 50002),
            ("tcp://[fd00:0:0::0001]:50001", false, "fd00::1", 50001),
            ("node.local:50001", false, "node.local", 50001),
            (" SSL://node.local:50002 \n", true, "node.local", 50002),
        ] {
            assert_eq!(parsed(url), (tls, host.to_string(), port), "{url}");
        }
    }

    #[test]
    fn refuses_what_it_cannot_dial() {
        for url in [
            "",
            "node.local",
            "ssl://node.local",
            "ssl://:50002",
            "ssl://::1:50002",
            "ssl://[::1]",
            "ssl://[::1:50002",
            "ssl://[]:50002",
            "http://node.local:80",
            "tcp://node.local:99999",
            "tcp://node.local:50001/path",
        ] {
            assert!(ServerAddress::parse(url).is_err(), "{url} was accepted");
        }
    }

    #[test]
    fn the_same_host_is_recognised_however_it_is_written() {
        let server = ServerAddress::parse("ssl://electrum.example:50002").unwrap();
        for (url, same) in [
            ("ELECTRUM.example:50001", true),
            ("tcp://electrum.example.:50002 ", true),
            ("ssl://other.example:50002", false),
            ("ssl://electrum.example.org:50002", false),
        ] {
            let other = ServerAddress::parse(url).unwrap();
            assert_eq!(server.same_host(&other), same, "{url}");
        }
    }

    #[test]
    fn an_address_that_is_not_known_to_be_near_is_on_the_internet() {
        for (reach, hosts) in [
            (
                Reach::ThisComputer,
                &[
                    "127.0.0.1",
                    "127.8.9.1",
                    "[::1]",
                    "[::ffff:127.0.0.1]",
                    "localhost",
                    "LocalHost.",
                ][..],
            ),
            (
                Reach::LocalNetwork,
                &[
                    "192.168.1.50",
                    "10.0.0.2",
                    "172.31.0.1",
                    "169.254.7.7",
                    "[::ffff:192.168.1.50]",
                    "[fd00::1]",
                    "[fe80::1]",
                    "umbrel.local",
                    "UMBREL.local.",
                    "node.lan",
                    "node.home.arpa",
                    "umbrel",
                ],
            ),
            (
                Reach::Internet,
                &[
                    "8.8.8.8",
                    "172.32.0.1",
                    // Shared between the customers of a provider.
                    "100.64.0.1",
                    "0.0.0.0",
                    "[2001:db8::1]",
                    "[::ffff:8.8.8.8]",
                    "node.example.com",
                    "umbrel.local.example.com",
                    "localhost.example.com",
                    // Other spellings of 8.8.8.8 and 127.0.0.1.
                    "134744072",
                    "0x08080808",
                    "127.1",
                ],
            ),
        ] {
            for host in hosts {
                let address = ServerAddress::parse(&format!("tcp://{host}:50001")).unwrap();
                assert_eq!(address.reach(), reach, "{host}");
            }
        }
    }
}
