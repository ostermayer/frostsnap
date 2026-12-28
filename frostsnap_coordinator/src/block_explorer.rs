//! Where a network's transaction links go.
use anyhow::{anyhow, Error, Result};
use bdk_chain::bitcoin;
use core::str::FromStr;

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
    pub fn custom(url: &str) -> Result<Self> {
        let url = url.trim();
        // Byte for byte as long as `url`, so the scheme's length indexes `url` too.
        let lowercase = url.to_ascii_lowercase();
        let scheme = ["https://", "http://"]
            .into_iter()
            .find(|scheme| lowercase.starts_with(scheme))
            .ok_or_else(|| anyhow!("The address must start with https:// or http://."))?;
        let rest = url[scheme.len()..].trim_end_matches('/');
        let (authority, path) = rest.split_once('/').unwrap_or((rest, ""));
        if !valid_authority(authority) {
            return Err(anyhow!(
                "The address needs a host name, and a port from 0 to 65535 if it has a port."
            ));
        }
        if !valid_path(path) {
            return Err(anyhow!(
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

/// Dot-separated labels of ASCII letters, digits and inner hyphens, which an IPv4 address also
/// is.
fn valid_host_name(host: &str) -> bool {
    !host.is_empty()
        && host.split('.').all(|label| {
            !label.is_empty()
                && label.len() <= 63
                && !label.starts_with('-')
                && !label.ends_with('-')
                && label.chars().all(|c| c.is_ascii_alphanumeric() || c == '-')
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
    type Err = Error;

    fn from_str(s: &str) -> Result<Self, Self::Err> {
        match s {
            "mempool.space" => Ok(BlockExplorer::MempoolSpace),
            "blockstream" => Ok(BlockExplorer::Blockstream),
            "none" => Ok(BlockExplorer::None),
            _ => match s.strip_prefix(Self::CUSTOM_PREFIX) {
                Some(url) => BlockExplorer::custom(url),
                None => Err(anyhow!("invalid block explorer: {s}")),
            },
        }
    }
}

#[cfg(test)]
mod test {
    use super::*;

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
        ] {
            assert!(BlockExplorer::custom(bad).is_err(), "{bad:?} passed");
        }
        for (good, stored) in [
            ("  https://ex.example//  ", "https://ex.example"),
            ("HTTP://Umbrel.local:3006/", "http://Umbrel.local:3006"),
            ("https://[::1]:3006/btc", "https://[::1]:3006/btc"),
            ("http://192.168.1.20:3006", "http://192.168.1.20:3006"),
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
}
