//! Reading an Electrum server url. What is dialed, what a certificate is kept under and what is
//! compared with the known public servers all come from this one reading, so they can't disagree.
use anyhow::{anyhow, Context, Result};
use std::net::IpAddr;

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
        // A final dot only marks a name as complete.
        let name = |host: &str| host.trim_end_matches('.').to_ascii_lowercase();
        name(&self.host) == name(&other.host)
    }

    pub fn is_ip(&self) -> bool {
        self.host.parse::<IpAddr>().is_ok()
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
}
