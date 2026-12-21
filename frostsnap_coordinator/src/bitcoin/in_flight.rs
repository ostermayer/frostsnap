//! What the coordinator's signing sessions hold, as one wallet decision needs it. The wallet
//! cannot see the sessions, so its caller reads them and hands them over; reading them under the
//! same locks as the wallet is the caller's job.

use super::wallet::CoordSuperWallet;
use bdk_chain::bitcoin::{self, ScriptBuf};
use frostsnap_core::bitcoin_transaction::TransactionTemplate;
use std::collections::HashSet;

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

impl CoordSuperWallet {
    /// What `templates`, the transactions of the coordinator's signing sessions on this wallet's
    /// network, hold.
    pub fn in_flight<'a>(
        &self,
        templates: impl IntoIterator<Item = &'a TransactionTemplate>,
    ) -> InFlight {
        let mut in_flight = InFlight::default();
        for template in templates {
            let tx = template.to_rust_bitcoin_tx();
            // The template's outputs are the transaction's, in order, so the claimed scripts are
            // read off the transaction rather than derived a second time.
            in_flight.claimed_own.extend(
                template
                    .outputs()
                    .iter()
                    .zip(&tx.output)
                    .filter(|(output, _)| output.local_owner().is_some())
                    .map(|(_, txout)| txout.script_pubkey.clone()),
            );
            if self.get_tx(tx.compute_txid()).is_none() {
                in_flight.txs.push(tx);
            }
        }
        in_flight
    }
}
