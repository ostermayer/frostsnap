//! What the coordinator's signing sessions hold, as one wallet decision needs it. The wallet
//! cannot see the sessions, so its caller reads them and hands them over; reading them under the
//! same locks as the wallet is the caller's job.

use super::send::claimed_own_spks;
use super::wallet::CoordSuperWallet;
use bdk_chain::bitcoin::{self, ScriptBuf, Txid};
use frostsnap_core::{bitcoin_transaction::TransactionTemplate, SignSessionId};
use std::collections::{HashMap, HashSet};

/// The signing sessions of one network, read for one decision.
#[derive(Debug, Default, Clone)]
pub struct InFlight {
    /// Every session's transaction, unsigned: each may still reach the network, so every script
    /// it pays is taken. One the graph already has is left out; the graph says what it pays.
    pub txs: Vec<bitcoin::Transaction>,
    /// The outputs the sessions' templates proved are ours. A proof reaches past the wallet's
    /// index, so these count as ours even where the index does not know the script.
    pub claimed_own: HashSet<ScriptBuf>,
}

/// What one session's transaction holds. Rebuilding the transaction derives every output of
/// ours, which is slow enough to feel on every address read, so it is done once per session.
#[derive(Debug)]
struct SessionTx {
    tx: bitcoin::Transaction,
    txid: Txid,
    claimed_own: HashSet<ScriptBuf>,
}

impl SessionTx {
    fn new(template: &TransactionTemplate) -> Self {
        let tx = template.to_rust_bitcoin_tx();
        Self {
            txid: tx.compute_txid(),
            claimed_own: claimed_own_spks(template),
            tx,
        }
    }
}

/// Each live signing session's [`SessionTx`], by session id. A session's transaction never
/// changes, so an entry is right for as long as its session lasts: one is added when a read
/// first meets a session, kept when it finishes, and dropped by the first read after it is
/// cancelled or forgotten.
#[derive(Debug, Default)]
pub struct SessionTxs(HashMap<SignSessionId, SessionTx>);

impl CoordSuperWallet {
    /// What `sessions`, the coordinator's signing sessions on this wallet's network, hold.
    pub fn in_flight<'a>(
        &mut self,
        sessions: impl IntoIterator<Item = (SignSessionId, &'a TransactionTemplate)>,
    ) -> InFlight {
        let mut known = std::mem::take(&mut self.session_txs.0);
        let live = sessions
            .into_iter()
            .map(|(id, template)| {
                let session = known
                    .remove(&id)
                    .unwrap_or_else(|| SessionTx::new(template));
                (id, session)
            })
            .collect::<HashMap<_, _>>();
        let mut in_flight = InFlight::default();
        for session in live.values() {
            in_flight
                .claimed_own
                .extend(session.claimed_own.iter().cloned());
            if self.get_tx(session.txid).is_none() {
                in_flight.txs.push(session.tx.clone());
            }
        }
        self.session_txs.0 = live;
        in_flight
    }
}
