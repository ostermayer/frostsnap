//! Finding out whether the user's own node can serve a wallet, and saying what is wrong if not.
use super::chain_sync::{ConnProblem, ProblemKind};
use super::tofu::{
    connection::{Conn, WrongNetwork},
    verifier::{TofuError, UntrustedCertificate},
};
use anyhow::{Context, Result};
use bdk_chain::bitcoin::{constants::genesis_block, BlockHash, Network};
use bdk_electrum_streaming::electrum_streaming_client::{request, serde_json::Value};
use std::time::{Duration, SystemTime, UNIX_EPOCH};

pub(super) const CHECK_TIMEOUT: Duration = Duration::from_secs(5);
/// A tip older than this means the node is still syncing. Blocks come every ten minutes, so a gap
/// this long is very rare on a synced node.
const STALE_TIP: Duration = Duration::from_secs(2 * 60 * 60);
/// No script hashes to this, so asking for it tells the node nothing about a wallet.
const NOBODYS_SCRIPT_HASH: &str =
    "0000000000000000000000000000000000000000000000000000000000000000";
const SHOWN_TEXT_LIMIT: usize = 200;

/// What a test of the user's own node found.
#[derive(Clone, Debug, PartialEq, Eq)]
pub enum NodeCheck {
    Ready {
        software: String,
        height: u32,
    },
    /// The node works, but its newest block is old. `tip_time` is in unix seconds.
    Syncing {
        height: u32,
        tip_time: u32,
    },
    /// The node can't look up addresses, as rbitcoin without `--sh-index`.
    MissingAddressIndex,
    /// The node is building or updating its address index and will be able to later.
    IndexBusy,
    WrongNetwork,
    CertificatePromptNeeded(UntrustedCertificate),
    /// No usable answer, with the reason to show.
    Failed(String),
}

/// A node that is up but can't look up addresses now.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub(super) enum IndexProblem {
    Missing,
    Busy,
}

/// The index problem behind `err`, going by the texts rbitcoin answers with.
pub(super) fn index_problem(err: &anyhow::Error) -> Option<IndexProblem> {
    let text = format!("{err:#}");
    if text.contains("scripthash index disabled") {
        Some(IndexProblem::Missing)
    } else if text.contains("scripthash index rebuilding")
        || text.contains("scripthash index updating")
    {
        Some(IndexProblem::Busy)
    } else {
        None
    }
}

/// Why there is no connection.
pub(super) fn problem(err: &anyhow::Error, own_node: bool) -> ConnProblem {
    // Whatever goes wrong on the way to a server is an io error. TLS wraps what it finds wrong
    // with the server itself in one too.
    let on_the_way = |cause: &(dyn std::error::Error + 'static)| {
        cause.downcast_ref::<std::io::Error>().is_some_and(|err| {
            !err.get_ref()
                .is_some_and(|inner| inner.is::<rustls::Error>())
        })
    };
    ConnProblem {
        kind: if index_problem(err).is_some() {
            ProblemKind::NotReady
        } else if err.chain().any(on_the_way) {
            ProblemKind::Unreachable
        } else {
            ProblemKind::Unusable
        },
        text: explain(err, own_node),
    }
}

/// What went wrong, for the user to read.
fn explain(err: &anyhow::Error, own_node: bool) -> String {
    match index_problem(err) {
        Some(IndexProblem::Missing) => {
            "The node runs without an address index. For rbitcoin, restart it with --sh-index."
                .into()
        }
        Some(IndexProblem::Busy) => {
            "The node is building its address index. Wait and try again.".into()
        }
        // rbitcoin opens its port only when its first sync and its index are complete.
        None if own_node && was_refused(err) => {
            "The node refused the connection. It may be stopped or still doing its first sync."
                .into()
        }
        None => shown(&format!("{err:#}")),
    }
}

fn was_refused(err: &anyhow::Error) -> bool {
    err.chain()
        .filter_map(|cause| cause.downcast_ref::<std::io::Error>())
        .any(|cause| cause.kind() == std::io::ErrorKind::ConnectionRefused)
}

/// Text that may come from a server, made safe to show: short, on one line, and without the
/// characters that are invisible or reorder what surrounds them.
pub(super) fn shown(text: &str) -> String {
    let is_hidden = |c| {
        matches!(c, '\u{61c}' | '\u{200b}'..='\u{200f}' | '\u{2028}'..='\u{202e}'
            | '\u{2060}'..='\u{2064}' | '\u{2066}'..='\u{2069}' | '\u{feff}')
    };
    let mut chars = text.chars().filter(|c| !c.is_control() && !is_hidden(*c));
    let mut shown: String = chars.by_ref().take(SHOWN_TEXT_LIMIT).collect();
    if chars.next().is_some() {
        shown.push('…');
    }
    shown
}

/// Whether a node whose newest block is from `tip_time` is still syncing.
pub(super) fn is_stale(tip_time: u32, genesis_hash: BlockHash) -> bool {
    // Regtest blocks are made on demand, so their age says nothing.
    let regtest = genesis_hash == genesis_block(Network::Regtest).block_hash();
    let tip_time = UNIX_EPOCH + Duration::from_secs(tip_time.into());
    let age = SystemTime::now().duration_since(tip_time);
    !regtest && age.is_ok_and(|age| age > STALE_TIP)
}

/// Check the node behind `connection`, which has already been asked for its genesis block.
pub(super) async fn check_node(
    connection: Result<Conn, TofuError>,
    genesis_hash: BlockHash,
) -> NodeCheck {
    let checked = match connection {
        Ok(conn) => tokio::time::timeout(CHECK_TIMEOUT, ask_node(conn, genesis_hash))
            .await
            .unwrap_or_else(|_| Err(anyhow::anyhow!("The node stopped answering"))),
        Err(TofuError::NotTrusted(certificate)) => {
            return NodeCheck::CertificatePromptNeeded(*certificate)
        }
        Err(TofuError::Other(err)) => Err(err),
    };
    checked.unwrap_or_else(|err| match index_problem(&err) {
        Some(IndexProblem::Missing) => NodeCheck::MissingAddressIndex,
        Some(IndexProblem::Busy) => NodeCheck::IndexBusy,
        None if err.downcast_ref::<WrongNetwork>().is_some() => NodeCheck::WrongNetwork,
        None => NodeCheck::Failed(explain(&err, true)),
    })
}

async fn ask_node(mut conn: Conn, genesis_hash: BlockHash) -> Result<NodeCheck> {
    let version = conn
        .request(request::Custom {
            method: "server.version".into(),
            params: vec!["frostsnap".into(), "1.4".into()],
        })
        .await?;
    let software = version
        .get(0)
        .and_then(Value::as_str)
        .context("The server did not say what software it is")?;
    let tip = conn.request(request::HeadersSubscribe).await?;
    conn.request(request::Custom {
        method: "blockchain.scripthash.get_history".into(),
        params: vec![NOBODYS_SCRIPT_HASH.into()],
    })
    .await?;

    Ok(if is_stale(tip.header.time, genesis_hash) {
        NodeCheck::Syncing {
            height: tip.height,
            tip_time: tip.header.time,
        }
    } else {
        NodeCheck::Ready {
            software: shown(software),
            height: tip.height,
        }
    })
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn text_from_a_server_is_shown_without_what_the_eye_misses() {
        let invisible = "\u{61c}\u{200b}\u{200f}\u{2028}\u{2029}\u{202e}\u{2060}\u{2064}\u{2066}\u{feff}\n\u{7f}";
        for c in invisible.chars() {
            assert_eq!(shown(&format!("no{c}de")), "node", "{c:?}");
        }
        assert_eq!(shown(&"é".repeat(300)).chars().count(), 201);
    }
}
