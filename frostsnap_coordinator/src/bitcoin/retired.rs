//! Addresses of ours the wallet must never hand out or pay again although no transaction it
//! stores pays them: those a signed transaction pays whose session was forgotten before the
//! transaction reached the wallet. It can still reach the network, from an exported PSBT for
//! example.
//!
//! Kept apart from the transaction graph on purpose. Everything that reads the graph — balances,
//! the restore-gap simulation, the fee estimate, the chain source's cache — must see only what
//! happened, and a retired script is a promise about the future, not history.

use anyhow::Result;
use bdk_chain::bitcoin::{hashes::Hash as _, ScriptBuf, Txid};
use rusqlite::params;
use std::collections::{HashMap, HashSet};

/// One row per transaction that retired a script: a script two independent transactions pay
/// stays retired against each of them.
const CREATE_TABLE: &str = "CREATE TABLE IF NOT EXISTS frostsnap_retired_outputs (
    spk BLOB NOT NULL,
    txid BLOB NOT NULL,
    PRIMARY KEY (spk, txid)
)";

/// Every retired script, with every transaction that pays it.
#[derive(Debug, Default)]
pub struct RetiredSpks {
    by: HashMap<ScriptBuf, HashSet<Txid>>,
}

impl RetiredSpks {
    pub fn load(conn: &mut rusqlite::Connection) -> Result<Self> {
        let db_tx = conn.transaction()?;
        db_tx.execute(CREATE_TABLE, [])?;
        let mut retired = Self::default();
        for row in db_tx
            .prepare("SELECT spk, txid FROM frostsnap_retired_outputs")?
            .query_map([], |row| {
                Ok((row.get::<_, Vec<u8>>(0)?, row.get::<_, Vec<u8>>(1)?))
            })?
        {
            let (spk, txid) = row?;
            retired.insert(ScriptBuf::from_bytes(spk), Txid::from_slice(&txid)?);
        }
        db_tx.commit()?;
        Ok(retired)
    }

    /// Retire each script of `outputs` on behalf of the transaction that pays it, all in one
    /// database transaction.
    ///
    /// The database is written first and memory only once that has succeeded. A failed write
    /// therefore changes nothing, and calling again writes again — rather than finding the change
    /// already in memory, writing nothing and reporting success, which a restart would undo.
    pub fn retire(
        &mut self,
        conn: &mut rusqlite::Connection,
        outputs: impl IntoIterator<Item = (ScriptBuf, Txid)>,
    ) -> Result<()> {
        let new = outputs
            .into_iter()
            .filter(|(spk, txid)| !self.by.get(spk).is_some_and(|by| by.contains(txid)))
            .collect::<Vec<_>>();
        if new.is_empty() {
            return Ok(());
        }
        let db_tx = conn.transaction()?;
        {
            let mut insert = db_tx.prepare(
                "INSERT OR IGNORE INTO frostsnap_retired_outputs (spk, txid) VALUES (?1, ?2)",
            )?;
            for (spk, txid) in &new {
                insert.execute(params![spk.as_bytes(), txid.to_byte_array().to_vec()])?;
            }
        }
        db_tx.commit()?;
        for (spk, txid) in new {
            self.insert(spk, txid);
        }
        Ok(())
    }

    fn insert(&mut self, spk: ScriptBuf, txid: Txid) {
        self.by.entry(spk).or_default().insert(txid);
    }

    /// Whether `spk` is retired at all.
    pub fn contains(&self, spk: &ScriptBuf) -> bool {
        self.by.contains_key(spk)
    }

    /// Whether some transaction other than `txid` retired `spk`. Sending one of the transactions
    /// that retired it again pays nothing new; any other transaction pays it twice.
    pub fn retired_for(&self, spk: &ScriptBuf, txid: Txid) -> bool {
        self.by
            .get(spk)
            .is_some_and(|by| by.iter().any(|&other| other != txid))
    }

    pub fn spks(&self) -> impl Iterator<Item = &ScriptBuf> {
        self.by.keys()
    }
}

#[cfg(test)]
mod test {
    use super::*;

    fn spk(byte: u8) -> ScriptBuf {
        ScriptBuf::from_bytes(vec![0x51, byte])
    }

    fn txid(byte: u8) -> Txid {
        Txid::from_byte_array([byte; 32])
    }

    /// A write that fails must leave nothing in memory, or the retry finds nothing to write,
    /// succeeds, and a restart forgets the script.
    #[test]
    fn a_failed_write_retried_keeps_the_script_retired_across_a_reload() {
        let mut conn = rusqlite::Connection::open_in_memory().unwrap();
        let mut retired = RetiredSpks::load(&mut conn).unwrap();

        conn.pragma_update(None, "query_only", true).unwrap();
        assert!(retired.retire(&mut conn, [(spk(1), txid(1))]).is_err());
        assert!(!retired.contains(&spk(1)), "a failed write changes nothing");

        conn.pragma_update(None, "query_only", false).unwrap();
        retired.retire(&mut conn, [(spk(1), txid(1))]).unwrap();
        assert!(retired.contains(&spk(1)));

        let reloaded = RetiredSpks::load(&mut conn).unwrap();
        assert!(reloaded.contains(&spk(1)));
    }

    #[test]
    fn a_script_retired_by_a_transaction_is_not_retired_for_that_transaction() {
        let mut conn = rusqlite::Connection::open_in_memory().unwrap();
        let mut retired = RetiredSpks::load(&mut conn).unwrap();
        retired.retire(&mut conn, [(spk(1), txid(1))]).unwrap();

        let reloaded = RetiredSpks::load(&mut conn).unwrap();
        assert!(!reloaded.retired_for(&spk(1), txid(1)));
        assert!(reloaded.retired_for(&spk(1), txid(2)));
    }

    /// Two independent signed transactions paying one script can each still reach the network,
    /// so neither may be sent: each would pay the script the other pays.
    #[test]
    fn a_script_two_transactions_retired_is_retired_for_both() {
        let mut conn = rusqlite::Connection::open_in_memory().unwrap();
        let mut retired = RetiredSpks::load(&mut conn).unwrap();
        retired.retire(&mut conn, [(spk(1), txid(1))]).unwrap();
        retired.retire(&mut conn, [(spk(1), txid(2))]).unwrap();

        let reloaded = RetiredSpks::load(&mut conn).unwrap();
        assert!(reloaded.retired_for(&spk(1), txid(1)));
        assert!(reloaded.retired_for(&spk(1), txid(2)));
        assert!(reloaded.retired_for(&spk(1), txid(3)));
    }
}
