//! Reading an Electrum server url. What is dialed, what a certificate is kept under and what is
//! compared with the known public servers all come from this one reading, so they can't disagree.
//! So does what we say about the way to the server.
use anyhow::{anyhow, Context, Result};
use std::net::{IpAddr, Ipv6Addr};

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
    /// The one spelling of the host, by [`canonical_host`].
    pub host: String,
    pub port: u16,
}

impl ServerAddress {
    /// `ssl://host:port` or `tcp://host:port`, where no scheme means tcp. An IPv6 address needs
    /// brackets, unless what follows it can only be the port.
    pub fn parse(url: &str) -> Result<Self> {
        let url = url.trim();
        let (scheme, address) = url.split_once("://").unwrap_or(("tcp", url));
        let tls = match scheme.to_ascii_lowercase().as_str() {
            "ssl" => true,
            "tcp" => false,
            _ => return Err(anyhow!("unknown url scheme '{scheme}'")),
        };
        const IPV6_FORM: &str = "an IPv6 address must be written like [::1]:50001";
        let (host, port) = match address.strip_prefix('[') {
            Some(rest) => {
                let (ip, port) = rest.split_once("]:").context(IPV6_FORM)?;
                ip.parse::<Ipv6Addr>().ok().context(IPV6_FORM)?;
                (canonical_host(ip)?, port)
            }
            None => {
                let (host, port) = address
                    .rsplit_once(':')
                    .context("the address needs a port, like example.com:50001")?;
                let is_ipv6 = |text: &str| text.parse::<Ipv6Addr>().is_ok();
                if host.contains(':') && (!is_ipv6(host) || is_ipv6(address)) {
                    return Err(anyhow!(IPV6_FORM));
                }
                (canonical_host(host)?, port)
            }
        };
        match port.parse() {
            Ok(port) if port != 0 => Ok(Self { tls, host, port }),
            _ => Err(anyhow!("the port must be a number from 1 to 65535")),
        }
    }

    pub fn is_ip(&self) -> bool {
        self.host.parse::<IpAddr>().is_ok()
    }

    pub fn reach(&self) -> Reach {
        match self.host.parse::<IpAddr>() {
            Ok(ip) => reach_of_ip(ip.to_canonical()),
            Err(_) => reach_of_name(&self.host),
        }
    }
}

/// The one spelling of `host`, which is a name or an IP address without brackets: an IP address in
/// its shortest form (an IPv4 address inside an IPv6 one as IPv4), and a name in lower case without
/// the final dot that only marks it as complete. The TLS handshake names the host in this spelling
/// too.
pub fn canonical_host(host: &str) -> Result<String> {
    let host = host.strip_suffix('.').unwrap_or(host);
    if let Ok(ip) = host.parse::<IpAddr>() {
        return Ok(ip.to_canonical().to_string());
    }
    if host.split('.').any(str::is_empty) {
        return Err(anyhow!("the address has no complete host name"));
    }
    let is_allowed = |c: char| c.is_ascii_alphanumeric() || matches!(c, '-' | '_' | '.');
    if !host.chars().all(is_allowed) {
        return Err(anyhow!(
            "a host name can only have the letters a to z, digits, dots, - and _"
        ));
    }
    Ok(host.to_ascii_lowercase())
}

/// The canonical url, which [`ServerAddress::parse`] reads back.
impl std::fmt::Display for ServerAddress {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        let scheme = if self.tls { "ssl" } else { "tcp" };
        if self.host.contains(':') {
            write!(f, "{scheme}://[{}]:{}", self.host, self.port)
        } else {
            write!(f, "{scheme}://{}:{}", self.host, self.port)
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
            ("tcp://Node.Example.:50001", false, "node.example", 50001),
            ("tcp://my_node-2:50001", false, "my_node-2", 50001),
            ("tcp://192.168.1.5.:50001", false, "192.168.1.5", 50001),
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
            // Both all of an address and an address with a port.
            "ssl://::1:5002",
            "tcp://fd00::1",
            "tcp://1::2::3:50001",
            "ssl://[::1]",
            "ssl://[::1:50002",
            "ssl://[]:50002",
            "http://node.local:80",
            "tcp://node.local:99999",
            "tcp://node.local:50001/path",
            "tcp://node.local:0",
            "tcp://node.local..:50001",
            "tcp://.:50001",
            "tcp://node local:50001",
            "tcp://node\u{202e}.local:50001",
            "tcp://node\u{0}.local:50001",
            "tcp://n\u{f6}de.local:50001",
            "tcp://user@node.local:50001",
            "tcp://[node.local]:50001",
            "tcp://[192.168.1.5]:50001",
        ] {
            assert!(ServerAddress::parse(url).is_err(), "{url} was accepted");
        }
    }

    #[test]
    fn an_address_has_one_spelling() {
        for (url, canonical) in [
            (" Node.Example.:050001 ", "tcp://node.example:50001"),
            ("SSL://[FD00:0::1]:50002", "ssl://[fd00::1]:50002"),
            ("192.168.1.5:50001", "tcp://192.168.1.5:50001"),
            ("tcp://::1:50001", "tcp://[::1]:50001"),
            ("ssl://FD00::1:50001", "ssl://[fd00::1]:50001"),
            ("tcp://1:2:3:4:5:6:7:8:5001", "tcp://[1:2:3:4:5:6:7:8]:5001"),
            (
                "tcp://[::ffff:192.168.1.5]:50001",
                "tcp://192.168.1.5:50001",
            ),
            ("tcp://::ffff:192.168.1.5:50001", "tcp://192.168.1.5:50001"),
        ] {
            let address = ServerAddress::parse(url).unwrap();
            assert_eq!(address.to_string(), canonical);
            assert_eq!(ServerAddress::parse(canonical).unwrap(), address);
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
