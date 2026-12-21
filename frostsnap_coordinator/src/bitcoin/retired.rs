//! Scripts the wallet must never hand out or pay again although no transaction it stores pays
//! them: the outputs of a signed transaction whose session was forgotten (it can still reach the
//! network, from an exported PSBT for example) and addresses the user found by lookup before this
//! app handed them out.
//!
//! Kept apart from the transaction graph on purpose. Everything that reads the graph — balances,
//! the restore-gap simulation, the fee estimate, the chain source's cache — must see only what
//! happened, and a retired script is a promise about the future, not history.

use anyhow::Result;
use bdk_chain::bitcoin::{hashes::Hash as _, ScriptBuf, Txid};
use rusqlite::params;
use std::collections::HashMap;

const CREATE_TABLE: &str = "CREATE TABLE IF NOT EXISTS frostsnap_retired_spks (
    spk BLOB PRIMARY KEY NOT NULL,
    txid BLOB
)";

/// What retired each script: the transaction that pays it, or `None` when no transaction does,
/// as for an address found by lookup.
#[derive(Debug, Default)]
pub struct RetiredSpks {
    by: HashMap<ScriptBuf, Option<Txid>>,
}

impl RetiredSpks {
    pub fn load(conn: &mut rusqlite::Connection) -> Result<Self> {
        let db_tx = conn.transaction()?;
        db_tx.execute(CREATE_TABLE, [])?;
        let by = db_tx
            .prepare("SELECT spk, txid FROM frostsnap_retired_spks")?
            .query_map([], |row| {
                let spk: Vec<u8> = row.get(0)?;
                let txid: Option<Vec<u8>> = row.get(1)?;
                Ok((spk, txid))
            })?
            .map(|row| {
                let (spk, txid) = row?;
                let txid = txid.map(|bytes| Txid::from_slice(&bytes)).transpose()?;
                Ok((ScriptBuf::from_bytes(spk), txid))
            })
            .collect::<Result<_>>()?;
        db_tx.commit()?;
        Ok(Self { by })
    }

    /// Retire each of `spks`, on behalf of transaction `by` if one pays them.
    ///
    /// The database is written first and memory only once that has succeeded. A failed write
    /// therefore changes nothing, and calling again writes again — rather than finding the change
    /// already in memory, writing nothing and reporting success, which a restart would undo.
    pub fn retire(
        &mut self,
        conn: &mut rusqlite::Connection,
        spks: impl IntoIterator<Item = ScriptBuf>,
        by: Option<Txid>,
    ) -> Result<()> {
        let new = spks
            .into_iter()
            .filter(|spk| !self.by.contains_key(spk))
            .collect::<Vec<_>>();
        if new.is_empty() {
            return Ok(());
        }
        let db_tx = conn.transaction()?;
        {
            let mut insert = db_tx.prepare(
                "INSERT OR IGNORE INTO frostsnap_retired_spks (spk, txid) VALUES (?1, ?2)",
            )?;
            for spk in &new {
                insert.execute(params![
                    spk.as_bytes(),
                    by.map(|txid| txid.to_byte_array().to_vec())
                ])?;
            }
        }
        db_tx.commit()?;
        for spk in new {
            self.by.entry(spk).or_insert(by);
        }
        Ok(())
    }

    /// Whether `spk` is retired at all.
    pub fn contains(&self, spk: &ScriptBuf) -> bool {
        self.by.contains_key(spk)
    }

    /// Whether `spk` is retired by something other than transaction `txid`: sending that same
    /// transaction again pays nothing new.
    pub fn retired_for(&self, spk: &ScriptBuf, txid: Txid) -> bool {
        self.by.get(spk).is_some_and(|by| *by != Some(txid))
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

    /// A write that fails must leave nothing in memory, or the retry finds nothing to write,
    /// succeeds, and a restart forgets the script.
    #[test]
    fn a_failed_write_retried_keeps_the_script_retired_across_a_reload() {
        let mut conn = rusqlite::Connection::open_in_memory().unwrap();
        let mut retired = RetiredSpks::load(&mut conn).unwrap();

        conn.pragma_update(None, "query_only", true).unwrap();
        assert!(retired.retire(&mut conn, [spk(1)], None).is_err());
        assert!(!retired.contains(&spk(1)), "a failed write changes nothing");

        conn.pragma_update(None, "query_only", false).unwrap();
        retired.retire(&mut conn, [spk(1)], None).unwrap();
        assert!(retired.contains(&spk(1)));

        let reloaded = RetiredSpks::load(&mut conn).unwrap();
        assert!(reloaded.contains(&spk(1)));
    }

    #[test]
    fn a_script_retired_by_a_transaction_is_not_retired_for_that_transaction() {
        let mut conn = rusqlite::Connection::open_in_memory().unwrap();
        let mut retired = RetiredSpks::load(&mut conn).unwrap();
        let ours = Txid::from_byte_array([1; 32]);
        let other = Txid::from_byte_array([2; 32]);
        retired.retire(&mut conn, [spk(1)], Some(ours)).unwrap();
        retired.retire(&mut conn, [spk(2)], None).unwrap();

        let reloaded = RetiredSpks::load(&mut conn).unwrap();
        assert!(!reloaded.retired_for(&spk(1), ours));
        assert!(reloaded.retired_for(&spk(1), other));
        assert!(reloaded.retired_for(&spk(2), ours));
    }
}
