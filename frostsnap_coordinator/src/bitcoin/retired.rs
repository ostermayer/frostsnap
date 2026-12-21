//! Addresses of ours the wallet must never hand out or pay again although no transaction it
//! stores pays them: those a signed transaction pays whose session was forgotten before the
//! transaction reached the wallet. It can still reach the network, from an exported PSBT for
//! example.
//!
//! Kept apart from the transaction graph on purpose. Everything that reads the graph — balances,
//! the restore-gap simulation, the fee estimate, the chain source's cache — must see only what
//! happened, and a retired script is a promise about the future, not history.

use anyhow::Result;
use bdk_chain::bitcoin::{consensus, hashes::Hash as _, OutPoint, ScriptBuf, Txid};
use rusqlite::params;
use std::collections::{HashMap, HashSet};

/// One row per transaction that retired a script: a script two independent transactions pay
/// stays retired against each of them.
const CREATE_OUTPUTS: &str = "CREATE TABLE IF NOT EXISTS frostsnap_retired_outputs (
    spk BLOB NOT NULL,
    txid BLOB NOT NULL,
    PRIMARY KEY (spk, txid)
)";

/// The coins each retiring transaction spends: a transaction spending one of them conflicts
/// with it, so only one of the two can confirm.
const CREATE_SPENDS: &str = "CREATE TABLE IF NOT EXISTS frostsnap_retired_spends (
    txid BLOB NOT NULL,
    outpoint BLOB NOT NULL,
    PRIMARY KEY (txid, outpoint)
)";

/// A signed transaction whose addresses of ours are retired.
#[derive(Debug, Clone)]
pub struct Retiring {
    pub txid: Txid,
    /// The coins it spends.
    pub spends: Vec<OutPoint>,
    /// The scripts of ours it pays.
    pub pays: Vec<ScriptBuf>,
}

/// Every retired script, with every transaction that pays it, and what each of those spends.
#[derive(Debug, Default)]
pub struct RetiredSpks {
    by: HashMap<ScriptBuf, HashSet<Txid>>,
    spends: HashMap<Txid, HashSet<OutPoint>>,
}

impl RetiredSpks {
    pub fn load(conn: &mut rusqlite::Connection) -> Result<Self> {
        let db_tx = conn.transaction()?;
        db_tx.execute(CREATE_OUTPUTS, [])?;
        db_tx.execute(CREATE_SPENDS, [])?;
        let mut retired = Self::default();
        for row in db_tx
            .prepare("SELECT spk, txid FROM frostsnap_retired_outputs")?
            .query_map([], |row| {
                Ok((row.get::<_, Vec<u8>>(0)?, row.get::<_, Vec<u8>>(1)?))
            })?
        {
            let (spk, txid) = row?;
            retired
                .by
                .entry(ScriptBuf::from_bytes(spk))
                .or_default()
                .insert(Txid::from_slice(&txid)?);
        }
        for row in db_tx
            .prepare("SELECT txid, outpoint FROM frostsnap_retired_spends")?
            .query_map([], |row| {
                Ok((row.get::<_, Vec<u8>>(0)?, row.get::<_, Vec<u8>>(1)?))
            })?
        {
            let (txid, outpoint) = row?;
            retired
                .spends
                .entry(Txid::from_slice(&txid)?)
                .or_default()
                .insert(consensus::deserialize(&outpoint)?);
        }
        db_tx.commit()?;
        Ok(retired)
    }

    /// Retire what each of `txs` pays on its behalf, and record what it spends, all in one
    /// database transaction.
    ///
    /// The database is written first and memory only once that has succeeded. A failed write
    /// therefore changes nothing, and calling again writes again — rather than finding the change
    /// already in memory, writing nothing and reporting success, which a restart would undo.
    pub fn retire(
        &mut self,
        conn: &mut rusqlite::Connection,
        txs: impl IntoIterator<Item = Retiring>,
    ) -> Result<()> {
        let new = txs
            .into_iter()
            .filter(|tx| !tx.pays.is_empty() && !self.has(tx))
            .collect::<Vec<_>>();
        if new.is_empty() {
            return Ok(());
        }
        let db_tx = conn.transaction()?;
        {
            let mut insert_output = db_tx.prepare(
                "INSERT OR IGNORE INTO frostsnap_retired_outputs (spk, txid) VALUES (?1, ?2)",
            )?;
            let mut insert_spend = db_tx.prepare(
                "INSERT OR IGNORE INTO frostsnap_retired_spends (txid, outpoint) VALUES (?1, ?2)",
            )?;
            for tx in &new {
                let txid = tx.txid.to_byte_array().to_vec();
                for spk in &tx.pays {
                    insert_output.execute(params![spk.as_bytes(), txid])?;
                }
                for outpoint in &tx.spends {
                    insert_spend.execute(params![txid, consensus::serialize(outpoint)])?;
                }
            }
        }
        db_tx.commit()?;
        for tx in new {
            for spk in tx.pays {
                self.by.entry(spk).or_default().insert(tx.txid);
            }
            self.spends.entry(tx.txid).or_default().extend(tx.spends);
        }
        Ok(())
    }

    /// Whether everything `tx` would record is recorded already.
    fn has(&self, tx: &Retiring) -> bool {
        let spends = self.spends.get(&tx.txid);
        tx.pays
            .iter()
            .all(|spk| self.by.get(spk).is_some_and(|by| by.contains(&tx.txid)))
            && tx
                .spends
                .iter()
                .all(|outpoint| spends.is_some_and(|spends| spends.contains(outpoint)))
    }

    /// Whether `spk` is retired at all.
    pub fn contains(&self, spk: &ScriptBuf) -> bool {
        self.by.contains_key(spk)
    }

    /// Whether a transaction that retired `spk` stops transaction `txid`, which spends `spends`,
    /// from paying it. Sending a transaction that retired it again pays nothing new, and neither
    /// does one that spends a coin a retiring transaction spends: it replaces that one, or is
    /// replaced by it, and only one of the two can confirm. Any other transaction pays it twice.
    pub fn retired_for(&self, spk: &ScriptBuf, txid: Txid, spends: &HashSet<OutPoint>) -> bool {
        let conflicts = |other: &Txid| {
            self.spends
                .get(other)
                .is_some_and(|theirs| !theirs.is_disjoint(spends))
        };
        self.by
            .get(spk)
            .is_some_and(|by| by.iter().any(|other| *other != txid && !conflicts(other)))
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

    fn coin(byte: u8) -> OutPoint {
        OutPoint::new(Txid::from_byte_array([byte; 32]), u32::from(byte))
    }

    /// `txid(id)`, spending `coin(id)`, paying `spks`.
    fn retiring(id: u8, spks: &[u8]) -> Retiring {
        Retiring {
            txid: txid(id),
            spends: vec![coin(id)],
            pays: spks.iter().copied().map(spk).collect(),
        }
    }

    fn spending(ids: &[u8]) -> HashSet<OutPoint> {
        ids.iter().copied().map(coin).collect()
    }

    /// A write that fails must leave nothing in memory, or the retry finds nothing to write,
    /// succeeds, and a restart forgets the script.
    #[test]
    fn a_failed_write_retried_keeps_the_script_retired_across_a_reload() {
        let mut conn = rusqlite::Connection::open_in_memory().unwrap();
        let mut retired = RetiredSpks::load(&mut conn).unwrap();

        conn.pragma_update(None, "query_only", true).unwrap();
        assert!(retired.retire(&mut conn, [retiring(1, &[1])]).is_err());
        assert!(!retired.contains(&spk(1)), "a failed write changes nothing");

        conn.pragma_update(None, "query_only", false).unwrap();
        retired.retire(&mut conn, [retiring(1, &[1])]).unwrap();
        assert!(retired.contains(&spk(1)));

        let reloaded = RetiredSpks::load(&mut conn).unwrap();
        assert!(reloaded.contains(&spk(1)));
    }

    #[test]
    fn a_script_retired_by_a_transaction_is_not_retired_for_that_transaction() {
        let mut conn = rusqlite::Connection::open_in_memory().unwrap();
        let mut retired = RetiredSpks::load(&mut conn).unwrap();
        retired.retire(&mut conn, [retiring(1, &[1])]).unwrap();

        let reloaded = RetiredSpks::load(&mut conn).unwrap();
        assert!(!reloaded.retired_for(&spk(1), txid(1), &spending(&[1])));
        assert!(reloaded.retired_for(&spk(1), txid(2), &spending(&[2])));
    }

    /// Two independent signed transactions paying one script can each still reach the network,
    /// so neither may be sent: each would pay the script the other pays.
    #[test]
    fn a_script_two_transactions_retired_is_retired_for_both() {
        let mut conn = rusqlite::Connection::open_in_memory().unwrap();
        let mut retired = RetiredSpks::load(&mut conn).unwrap();
        retired.retire(&mut conn, [retiring(1, &[1])]).unwrap();
        retired.retire(&mut conn, [retiring(2, &[1])]).unwrap();

        let reloaded = RetiredSpks::load(&mut conn).unwrap();
        assert!(reloaded.retired_for(&spk(1), txid(1), &spending(&[1])));
        assert!(reloaded.retired_for(&spk(1), txid(2), &spending(&[2])));
        assert!(reloaded.retired_for(&spk(1), txid(3), &spending(&[3])));
    }

    /// A transaction spending a coin the retiring one spends replaces it, so it may pay the
    /// same script; one spending other coins may not. Both facts survive a restart.
    #[test]
    fn a_script_is_not_retired_for_a_transaction_that_conflicts_with_its_retirer() {
        let mut conn = rusqlite::Connection::open_in_memory().unwrap();
        let mut retired = RetiredSpks::load(&mut conn).unwrap();
        retired.retire(&mut conn, [retiring(1, &[1])]).unwrap();

        let reloaded = RetiredSpks::load(&mut conn).unwrap();
        assert!(!reloaded.retired_for(&spk(1), txid(2), &spending(&[1, 2])));
        assert!(reloaded.retired_for(&spk(1), txid(2), &spending(&[2])));
    }
}
