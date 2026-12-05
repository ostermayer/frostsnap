//! Labels: the user's own notes on a transaction, an address or a coin ("Rent", "Acme payroll",
//! "the KYC one"), which make coin control something other than guesswork.
//!
//! Each label belongs to one wallet and names its record the way BIP-329 does — a transaction by
//! its txid, an address by its string, a coin by its outpoint — so a wallet's labels can be
//! exported and imported as they are (see [`super::bip329`]). Keyed by wallet as well as record,
//! because a transaction between two of the user's wallets is the same txid in both, and each
//! wallet describes it from its own side.
//!
//! Like a freeze, a label is a preference of this app's database and nothing else. It is not part
//! of a key's backup and another coordinator holding the same key does not see it. The export file
//! is how labels travel.

use super::wallet::CoordSuperWallet;
use crate::persist::{Persist, ToStringWrapper};
use anyhow::{anyhow, Result};
use bdk_chain::{
    bitcoin::{self, OutPoint, Txid},
    rusqlite_impl::migrate_schema,
};
use frostsnap_core::{bitcoin_transaction::TransactionTemplate, tweak::Keychain, MasterAppkey};
use rusqlite::params;
use std::{
    collections::{BTreeMap, BTreeSet},
    str::FromStr,
};
use tracing::{event, Level};

/// The longest label kept, in characters: BIP-329's suggested limit, so a label written here fits
/// in any wallet that follows the suggestion.
pub const MAX_LABEL_CHARS: usize = 255;

/// The record a label is on.
#[derive(Clone, Debug, PartialEq, Eq, PartialOrd, Ord, Hash)]
pub enum LabelRef {
    Tx(Txid),
    /// The address as its string, the form BIP-329 names it by.
    Addr(String),
    Output(OutPoint),
}

impl LabelRef {
    /// The record's BIP-329 `type`.
    pub fn kind(&self) -> &'static str {
        match self {
            LabelRef::Tx(_) => "tx",
            LabelRef::Addr(_) => "addr",
            LabelRef::Output(_) => "output",
        }
    }

    /// The record's BIP-329 `ref`: a txid, an address, or `txid:vout`.
    pub fn reference(&self) -> String {
        match self {
            LabelRef::Tx(txid) => txid.to_string(),
            LabelRef::Addr(address) => address.clone(),
            LabelRef::Output(outpoint) => outpoint.to_string(),
        }
    }

    /// The record [`Self::kind`] and [`Self::reference`] describe, or `None` for a kind this app
    /// does not label or a reference that does not parse.
    pub fn from_kind_and_reference(kind: &str, reference: &str) -> Option<Self> {
        Some(match kind {
            "tx" => LabelRef::Tx(Txid::from_str(reference).ok()?),
            "addr" => LabelRef::Addr(reference.to_owned()),
            "output" => LabelRef::Output(OutPoint::from_str(reference).ok()?),
            _ => return None,
        })
    }
}

/// `label` as it is kept: on one line, trimmed, and `None` when nothing visible is left, which
/// clears the label. Longer than [`MAX_LABEL_CHARS`] is refused, not cut, so the user never loses
/// the end of a label without seeing it happen.
pub fn stored_label(label: &str) -> Result<Option<String>> {
    let label = one_line(label);
    if !label.chars().any(is_visible) {
        return Ok(None);
    }
    if label.chars().count() > MAX_LABEL_CHARS {
        return Err(anyhow!(
            "A label can be at most {MAX_LABEL_CHARS} characters long."
        ));
    }
    Ok(Some(label))
}

/// `text` on one line: each line break, with the spaces around it, becomes one space, and the
/// ends are trimmed. A label shows on one line everywhere, and BIP-329 allows no multiline values,
/// so a pasted line break is kept as the gap it was meant as rather than refused.
pub fn one_line(text: &str) -> String {
    let mut line = String::with_capacity(text.len());
    let mut after_break = false;
    for c in text.chars() {
        if breaks_line(c) {
            line.truncate(line.trim_end().len());
            after_break = true;
        } else if after_break && c.is_whitespace() {
            continue;
        } else {
            if after_break {
                line.push(' ');
                after_break = false;
            }
            line.push(c);
        }
    }
    line.trim().to_owned()
}

/// Whether `c` puts something on screen: not a space, a control character or a default
/// ignorable character. A label needs one, or it reads as no label at all. Right-to-left marks,
/// variation selectors and the like inside a label stay with the label, they just don't count as
/// content.
pub(super) fn is_visible(c: char) -> bool {
    !c.is_whitespace() && !c.is_control() && !is_default_ignorable(c)
}

/// Unicode's Default_Ignorable_Code_Point property (DerivedCoreProperties.txt): format
/// characters, variation selectors, fillers and tags, which show nothing on their own. The app's
/// label field checks the same set, and both are tested against
/// `tests/fixtures/labels/visible-text.json`.
fn is_default_ignorable(c: char) -> bool {
    matches!(
        c,
        '\u{00AD}'
            | '\u{034F}'
            | '\u{061C}'
            | '\u{115F}'..='\u{1160}'
            | '\u{17B4}'..='\u{17B5}'
            | '\u{180B}'..='\u{180F}'
            | '\u{200B}'..='\u{200F}'
            | '\u{202A}'..='\u{202E}'
            | '\u{2060}'..='\u{206F}'
            | '\u{3164}'
            | '\u{FE00}'..='\u{FE0F}'
            | '\u{FEFF}'
            | '\u{FFA0}'
            | '\u{FFF0}'..='\u{FFF8}'
            | '\u{1BCA0}'..='\u{1BCA3}'
            | '\u{1D173}'..='\u{1D17A}'
            | '\u{E0000}'..='\u{E0FFF}'
    )
}

/// Line breaks, tabs and the other control characters. Right-to-left marks and the like are
/// formatting, not breaks, so right-to-left text keeps them.
fn breaks_line(c: char) -> bool {
    c.is_control() || matches!(c, '\u{2028}' | '\u{2029}')
}

/// The labels store's schema, by version.
const SCHEMA_NAME: &str = "frostsnap_labels";
const MIGRATIONS: &[&str] = &[
    // Version 0
    "CREATE TABLE IF NOT EXISTS fs_labels ( \
        master_appkey TEXT NOT NULL, \
        kind TEXT NOT NULL, \
        ref TEXT NOT NULL, \
        label TEXT NOT NULL, \
        PRIMARY KEY (master_appkey, kind, ref) \
    )",
    // Version 1
    "CREATE TABLE IF NOT EXISTS fs_signed_sends ( \
        master_appkey TEXT NOT NULL, \
        txid TEXT NOT NULL, \
        PRIMARY KEY (master_appkey, txid) \
    )",
    // Version 2. `change_vouts` holds the send's change output indices, separated by spaces.
    "ALTER TABLE fs_signed_sends ADD COLUMN change_vouts TEXT NOT NULL DEFAULT ''",
];

/// Every label the user has kept, by wallet.
#[derive(Debug, Default)]
pub struct Labels {
    labels: BTreeMap<MasterAppkey, BTreeMap<LabelRef, String>>,
    /// Each wallet's sends that a signing session finished, by txid and change output indices. A
    /// signed send can still go out from an exported PSBT after its session is forgotten, so its
    /// transaction and change labels stay and still export and import (see
    /// [`CoordSuperWallet::unlabel_send`]).
    signed_sends: BTreeMap<MasterAppkey, BTreeMap<Txid, BTreeSet<u32>>>,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum LabelsMutation {
    /// Every label of the wallet `key`, and its record of signed sends, for a wallet the app
    /// deletes.
    ForgetWallet {
        key: MasterAppkey,
    },
    Set {
        key: MasterAppkey,
        r: LabelRef,
        label: String,
    },
    Clear {
        key: MasterAppkey,
        r: LabelRef,
    },
    /// A signing session of the send `txid` finished, with the change outputs in `change_vouts`.
    SendSigned {
        key: MasterAppkey,
        txid: Txid,
        change_vouts: BTreeSet<u32>,
    },
}

impl LabelsMutation {
    /// The wallet the mutation changes.
    fn key(&self) -> MasterAppkey {
        match self {
            LabelsMutation::ForgetWallet { key }
            | LabelsMutation::Set { key, .. }
            | LabelsMutation::Clear { key, .. }
            | LabelsMutation::SendSigned { key, .. } => *key,
        }
    }
}

impl Labels {
    pub fn get(&self, key: MasterAppkey, r: &LabelRef) -> Option<&str> {
        self.labels.get(&key)?.get(r).map(String::as_str)
    }

    /// Every label of the wallet `key`, in record order.
    pub fn of_wallet(&self, key: MasterAppkey) -> impl Iterator<Item = (&LabelRef, &str)> {
        self.labels
            .get(&key)
            .into_iter()
            .flatten()
            .map(|(r, label)| (r, label.as_str()))
    }

    /// Whether a signing session of the wallet `key`'s send `txid` finished.
    pub fn send_signed(&self, key: MasterAppkey, txid: Txid) -> bool {
        self.signed_sends
            .get(&key)
            .is_some_and(|signed| signed.contains_key(&txid))
    }

    /// Whether `outpoint` is a change output of a finished signing session of `key`.
    pub fn signed_send_change(&self, key: MasterAppkey, outpoint: OutPoint) -> bool {
        self.signed_sends
            .get(&key)
            .and_then(|signed| signed.get(&outpoint.txid))
            .is_some_and(|vouts| vouts.contains(&outpoint.vout))
    }

    pub(super) fn apply(&mut self, mutation: LabelsMutation) {
        match mutation {
            LabelsMutation::ForgetWallet { key } => {
                self.labels.remove(&key);
                self.signed_sends.remove(&key);
            }
            LabelsMutation::Set { key, r, label } => {
                self.labels.entry(key).or_default().insert(r, label);
            }
            LabelsMutation::Clear { key, r } => {
                if let Some(wallet) = self.labels.get_mut(&key) {
                    wallet.remove(&r);
                }
            }
            LabelsMutation::SendSigned {
                key,
                txid,
                change_vouts,
            } => {
                self.signed_sends
                    .entry(key)
                    .or_default()
                    .entry(txid)
                    .or_default()
                    .extend(change_vouts);
            }
        }
    }
}

impl Persist<rusqlite::Connection> for Labels {
    type Update = Vec<LabelsMutation>;
    type LoadParams = ();

    fn migrate(conn: &mut rusqlite::Connection) -> Result<()> {
        let db_tx = conn.transaction()?;
        migrate_schema(&db_tx, SCHEMA_NAME, MIGRATIONS)?;
        db_tx.commit()?;
        Ok(())
    }

    /// A row that does not decode is skipped, unlike a frozen coin's: losing a label costs a
    /// note, while failing the load would cost the user their whole wallet. It also lets a later
    /// version label a kind of record this one does not know without breaking a downgrade.
    fn load(conn: &mut rusqlite::Connection, _: Self::LoadParams) -> Result<Self> {
        let mut stmt = conn.prepare("SELECT master_appkey, kind, ref, label FROM fs_labels")?;
        let rows = stmt.query_map([], |row| {
            Ok((
                row.get::<_, ToStringWrapper<MasterAppkey>>(0)?.0,
                row.get::<_, String>(1)?,
                row.get::<_, String>(2)?,
                row.get::<_, String>(3)?,
            ))
        })?;
        let mut labels = Labels::default();
        for row in rows {
            let (key, kind, reference, label) = match row {
                Ok(row) => row,
                Err(err) => {
                    event!(Level::WARN, error = err.to_string(), "skipping a label row");
                    continue;
                }
            };
            match LabelRef::from_kind_and_reference(&kind, &reference) {
                Some(r) => labels.apply(LabelsMutation::Set { key, r, label }),
                None => event!(Level::WARN, kind, "skipping a label of an unknown record"),
            }
        }
        drop(stmt);

        let mut stmt =
            conn.prepare("SELECT master_appkey, txid, change_vouts FROM fs_signed_sends")?;
        let rows = stmt.query_map([], |row| {
            Ok((
                row.get::<_, ToStringWrapper<MasterAppkey>>(0)?.0,
                row.get::<_, ToStringWrapper<Txid>>(1)?.0,
                row.get::<_, String>(2)?,
            ))
        })?;
        for row in rows {
            match row {
                Ok((key, txid, change_vouts)) => {
                    let change_vouts = match change_vouts
                        .split_whitespace()
                        .map(str::parse::<u32>)
                        .collect::<Result<BTreeSet<_>, _>>()
                    {
                        Ok(vouts) => vouts,
                        Err(err) => {
                            event!(
                                Level::WARN,
                                error = err.to_string(),
                                "skipping a signed send row with a bad output index"
                            );
                            continue;
                        }
                    };
                    labels.apply(LabelsMutation::SendSigned {
                        key,
                        txid,
                        change_vouts,
                    });
                }
                Err(err) => {
                    event!(
                        Level::WARN,
                        error = err.to_string(),
                        "skipping a signed send row"
                    )
                }
            }
        }
        Ok(labels)
    }

    /// All of `update` or none of it. A savepoint rather than a transaction, so an import can
    /// write the labels inside the transaction that also writes its freezes.
    fn persist_update(&self, conn: &mut rusqlite::Connection, update: Self::Update) -> Result<()> {
        let db_tx = conn.savepoint()?;
        for mutation in update {
            match mutation {
                LabelsMutation::ForgetWallet { key } => {
                    db_tx.execute(
                        "DELETE FROM fs_signed_sends WHERE master_appkey = ?1",
                        params![ToStringWrapper(key)],
                    )?;
                    db_tx.execute(
                        "DELETE FROM fs_labels WHERE master_appkey = ?1",
                        params![ToStringWrapper(key)],
                    )?
                }
                LabelsMutation::Set { key, r, label } => db_tx.execute(
                    "INSERT OR REPLACE INTO fs_labels (master_appkey, kind, ref, label) \
                     VALUES (?1, ?2, ?3, ?4)",
                    params![ToStringWrapper(key), r.kind(), r.reference(), label],
                )?,
                LabelsMutation::Clear { key, r } => db_tx.execute(
                    "DELETE FROM fs_labels WHERE master_appkey = ?1 AND kind = ?2 AND ref = ?3",
                    params![ToStringWrapper(key), r.kind(), r.reference()],
                )?,
                LabelsMutation::SendSigned {
                    key,
                    txid,
                    change_vouts,
                } => {
                    let vouts = change_vouts
                        .iter()
                        .map(u32::to_string)
                        .collect::<Vec<_>>()
                        .join(" ");
                    db_tx.execute(
                        "INSERT OR REPLACE INTO fs_signed_sends (master_appkey, txid, change_vouts) \
                         VALUES (?1, ?2, ?3)",
                        params![ToStringWrapper(key), ToStringWrapper(txid), vouts],
                    )?
                }
            };
        }
        db_tx.commit()?;
        Ok(())
    }
}

impl CoordSuperWallet {
    /// Label a record of the wallet `master_appkey`, or clear its label with a blank one. The
    /// label is kept as [`stored_label`] describes.
    pub fn set_label(
        &mut self,
        master_appkey: MasterAppkey,
        r: LabelRef,
        label: &str,
    ) -> Result<()> {
        let mutation = match stored_label(label)? {
            Some(label) => LabelsMutation::Set {
                key: master_appkey,
                r,
                label,
            },
            None => LabelsMutation::Clear {
                key: master_appkey,
                r,
            },
        };
        self.apply_label_mutations(vec![mutation])
    }

    /// Written before the labels in memory change, so a write the database refuses changes
    /// nothing the user can see, and a label on screen is always one the next launch has.
    ///
    /// A deletion of the wallet that saw its key go finishes first, or its late finish would
    /// take these labels with the deleted wallet's. While it can't finish, nothing is written.
    pub(super) fn apply_label_mutations(&mut self, mutations: Vec<LabelsMutation>) -> Result<()> {
        let keys = mutations
            .iter()
            .map(LabelsMutation::key)
            .collect::<BTreeSet<_>>();
        for key in keys {
            self.finish_gone_deletion(key)?;
        }
        let mut db = self.db.lock().unwrap();
        self.labels.persist_update(&mut db, mutations.clone())?;
        let labels = self.labels.MUTATE_NO_PERSIST();
        for mutation in mutations {
            labels.apply(mutation);
        }
        Ok(())
    }

    /// What a transaction is called: its own label, else the one it inherits (see
    /// [`Self::inherited_tx_label`]).
    pub fn tx_label(&self, master_appkey: MasterAppkey, txid: Txid) -> Option<String> {
        let own = |r: &LabelRef| self.label(master_appkey, r).map(str::to_owned);
        own(&LabelRef::Tx(txid)).or_else(|| self.inherited_tx_label(master_appkey, txid, own))
    }

    /// The label a transaction takes when it has none of its own, reading labels through
    /// `label_of`. A transaction that spends none of the wallet's coins is a payment to it, named
    /// by the label on the wallet's address it pays, which Receive requires. A send takes none.
    ///
    /// Reading through `label_of` lets an import ask what a label would be once its own records
    /// land, so it can tell a label the file gives from one inheritance already gives.
    pub(super) fn inherited_tx_label(
        &self,
        master_appkey: MasterAppkey,
        txid: Txid,
        label_of: impl Fn(&LabelRef) -> Option<String>,
    ) -> Option<String> {
        let tx = self.get_tx(txid)?;
        if self.is_send(master_appkey, &tx) {
            return None;
        }
        let ours = |spk: &bitcoin::ScriptBuf| self.spk_path(master_appkey, spk.clone()).is_some();
        tx.output
            .iter()
            .filter(|txout| ours(&txout.script_pubkey))
            .find_map(|txout| {
                let address =
                    bitcoin::Address::from_script(&txout.script_pubkey, self.network).ok()?;
                label_of(&LabelRef::Addr(address.to_string()))
            })
    }

    /// Label a send as its plan commits: the label goes on the transaction and on its change, the
    /// two records the send adds to the wallet. The coins it spends keep their own labels. Change
    /// gets a label of its own instead of inheriting the transaction's, so relabelling the send
    /// later leaves the change as it was.
    ///
    /// A send the wallet has already seen on the network or recorded as signed keeps whatever
    /// labels or intentional clears it already has. The label is mandatory, so one with nothing
    /// visible in it is refused, the same as one past the limit.
    pub fn label_send(
        &mut self,
        master_appkey: MasterAppkey,
        template: &TransactionTemplate,
        label: &str,
    ) -> Result<()> {
        let Some(label) = stored_label(label)? else {
            return Err(anyhow!("A label needs at least one visible character."));
        };
        self.finish_gone_deletion(master_appkey)?;
        if self.send_known(master_appkey, template) {
            return Ok(());
        }
        let mutations = send_records(master_appkey, template)
            .map(|r| LabelsMutation::Set {
                key: master_appkey,
                r,
                label: label.clone(),
            })
            .collect();
        self.apply_label_mutations(mutations)
    }

    /// Forget the labels [`Self::label_send`] gave a send that never reached the network,
    /// cancelled or forgotten unbroadcast: its transaction and change never existed. A send the
    /// wallet has seen on the network keeps its labels, and so does a send a session signed,
    /// since its signed transaction can go out from an exported PSBT.
    pub fn unlabel_send(
        &mut self,
        master_appkey: MasterAppkey,
        template: &TransactionTemplate,
    ) -> Result<()> {
        self.finish_gone_deletion(master_appkey)?;
        if self.send_known(master_appkey, template) {
            return Ok(());
        }
        let mutations = send_records(master_appkey, template)
            .map(|r| LabelsMutation::Clear {
                key: master_appkey,
                r,
            })
            .collect();
        self.apply_label_mutations(mutations)
    }

    /// Whether the wallet already holds `template` on the network, by one of its change outputs,
    /// or as a recorded signed send.
    fn send_known(&self, master_appkey: MasterAppkey, template: &TransactionTemplate) -> bool {
        let txid = template.txid();
        self.get_tx(txid).is_some()
            || self.send_signed(master_appkey, txid)
            || send_change_vouts(master_appkey, template)
                .any(|vout| self.get_txout(OutPoint::new(txid, vout)).is_some())
    }

    /// Record that a signing session of `template` finished, before the session can be
    /// forgotten. The send and its change outputs keep their labels from then on, and still
    /// export and import even with no session left (see [`Self::unlabel_send`]).
    pub fn note_send_signed(
        &mut self,
        master_appkey: MasterAppkey,
        template: &TransactionTemplate,
    ) -> Result<()> {
        // A deleted wallet's record of the send must not stand in for this wallet's.
        self.finish_gone_deletion(master_appkey)?;
        let txid = template.txid();
        let mut change_vouts = send_change_vouts(master_appkey, template).collect::<BTreeSet<_>>();
        if let Some(existing) = self
            .labels
            .signed_sends
            .get(&master_appkey)
            .and_then(|signed| signed.get(&txid))
        {
            if change_vouts.is_subset(existing) {
                return Ok(());
            }
            change_vouts.extend(existing.iter().copied());
        }
        self.apply_label_mutations(vec![LabelsMutation::SendSigned {
            key: master_appkey,
            txid,
            change_vouts,
        }])
    }

    /// Whether a signing session of the wallet `master_appkey`'s send `txid` finished.
    pub fn send_signed(&self, master_appkey: MasterAppkey, txid: Txid) -> bool {
        !self.key_gone(master_appkey) && self.labels.send_signed(master_appkey, txid)
    }

    /// Whether `outpoint` is a change output of a finished signing session of `master_appkey`.
    pub fn signed_send_change(&self, master_appkey: MasterAppkey, outpoint: OutPoint) -> bool {
        !self.key_gone(master_appkey) && self.labels.signed_send_change(master_appkey, outpoint)
    }

    /// The label the wallet `master_appkey` keeps on `r` itself, if any.
    pub fn label(&self, master_appkey: MasterAppkey, r: &LabelRef) -> Option<&str> {
        if self.key_gone(master_appkey) {
            return None;
        }
        self.labels.get(master_appkey, r)
    }

    /// Every visible label of the wallet `master_appkey`, hiding rows that belong to a deleted
    /// wallet whose finish is still pending.
    pub(super) fn wallet_labels(
        &self,
        master_appkey: MasterAppkey,
    ) -> impl Iterator<Item = (&LabelRef, &str)> {
        let gone = self.key_gone(master_appkey);
        self.labels.of_wallet(master_appkey).filter(move |_| !gone)
    }

    /// Whether `tx` may be a send of the wallet `master_appkey`: a session recorded it as signed,
    /// or it is not a coinbase and at least one input spends a coin of the wallet or an output the
    /// wallet has not synced yet. Signing a send required a label, so its label is replace-only,
    /// and it never inherits a label from an address.
    pub fn is_send(&self, master_appkey: MasterAppkey, tx: &bitcoin::Transaction) -> bool {
        if self.send_signed(master_appkey, tx.compute_txid()) {
            return true;
        }
        !tx.is_coinbase()
            && tx.input.iter().any(|txin| {
                self.get_txout(txin.previous_output).is_none_or(|prevout| {
                    self.spk_path(master_appkey, prevout.script_pubkey)
                        .is_some()
                })
            })
    }

    /// What a coin is called: its own label, else the one it inherits (see
    /// [`Self::inherited_output_label`]).
    pub fn output_label(&self, master_appkey: MasterAppkey, outpoint: OutPoint) -> Option<String> {
        let own = |r: &LabelRef| self.label(master_appkey, r).map(str::to_owned);
        own(&LabelRef::Output(outpoint))
            .or_else(|| self.inherited_output_label(master_appkey, outpoint, own))
    }

    /// The label a coin takes when it has none of its own, reading labels through `label_of`, by
    /// Sparrow's rules: its address's label, which Receive requires of any address it hands
    /// out, else for change, the label of the send that returned it. A coin that is not the
    /// wallet's inherits nothing.
    pub(super) fn inherited_output_label(
        &self,
        master_appkey: MasterAppkey,
        outpoint: OutPoint,
        label_of: impl Fn(&LabelRef) -> Option<String>,
    ) -> Option<String> {
        let txout = self.get_txout(outpoint)?;
        let path = self.spk_path(master_appkey, txout.script_pubkey.clone())?;
        let address = bitcoin::Address::from_script(&txout.script_pubkey, self.network)
            .expect("a taproot script has an address form");
        label_of(&LabelRef::Addr(address.to_string())).or_else(|| {
            (path.account_keychain.keychain == Keychain::Internal)
                .then(|| label_of(&LabelRef::Tx(outpoint.txid)))
                .flatten()
        })
    }
}

/// The change output indices of `template` that belong to `master_appkey`.
fn send_change_vouts(
    master_appkey: MasterAppkey,
    template: &TransactionTemplate,
) -> impl Iterator<Item = u32> + '_ {
    template
        .outputs()
        .iter()
        .enumerate()
        .filter(move |(_, output)| {
            output.local_owner().is_some_and(|owner| {
                owner.master_appkey == master_appkey
                    && owner.bip32_path.account_keychain.keychain == Keychain::Internal
            })
        })
        .map(|(vout, _)| vout as u32)
}

/// The records a send adds to the wallet `master_appkey`: its transaction, and its change.
fn send_records(
    master_appkey: MasterAppkey,
    template: &TransactionTemplate,
) -> impl Iterator<Item = LabelRef> + '_ {
    let txid = template.txid();
    let change = send_change_vouts(master_appkey, template)
        .map(move |vout| LabelRef::Output(OutPoint::new(txid, vout)));
    std::iter::once(LabelRef::Tx(txid)).chain(change)
}

#[cfg(test)]
mod test {
    use super::*;
    use crate::bitcoin::send::test::Fixture;
    use bdk_chain::bitcoin::{hashes::Hash, Txid};
    use frostsnap_core::{
        bitcoin_transaction::TransactionTemplate, schnorr_fun::fun::Point,
        tweak::BitcoinAccountKeychain,
    };

    fn tx_ref(byte: u8) -> LabelRef {
        LabelRef::Tx(Txid::from_byte_array([byte; 32]))
    }

    /// The address a fixture coin was paid to, the way the address list shows it.
    fn address_of(f: &Fixture, coin: OutPoint) -> LabelRef {
        let txout = f.wallet.get_txout(coin).unwrap();
        LabelRef::Addr(
            bitcoin::Address::from_script(&txout.script_pubkey, f.wallet.network)
                .unwrap()
                .to_string(),
        )
    }

    fn set(f: &mut Fixture, r: &LabelRef, label: &str) {
        f.wallet
            .set_label(f.master_appkey, r.clone(), label)
            .unwrap();
    }

    fn get(f: &Fixture, r: &LabelRef) -> Option<String> {
        f.wallet.label(f.master_appkey, r).map(str::to_owned)
    }

    /// Labels are the user's notes, so they have to be there after a relaunch, every kind of
    /// them, and so does clearing one.
    #[test]
    fn labels_and_their_clearing_survive_a_restart() {
        let mut f = Fixture::on_disk();
        let coin = f.fund(0, 100_000, 100);
        let address = address_of(&f, coin);
        let tx = LabelRef::Tx(coin.txid);
        let output = LabelRef::Output(coin);
        set(&mut f, &tx, "Salary");
        set(&mut f, &address, "Acme payroll");
        set(&mut f, &output, "Kept apart");

        f.restart();
        assert_eq!(get(&f, &tx).as_deref(), Some("Salary"));
        assert_eq!(get(&f, &address).as_deref(), Some("Acme payroll"));
        assert_eq!(get(&f, &output).as_deref(), Some("Kept apart"));

        set(&mut f, &output, "");
        f.restart();
        assert_eq!(get(&f, &output), None, "the clearing is on disk too");
        assert_eq!(get(&f, &tx).as_deref(), Some("Salary"));
    }

    /// A label the database refused is not a label. Showing it would show something the next
    /// launch forgets, so the old value stays, and so does the absence of one.
    #[test]
    fn a_failed_write_leaves_the_label_as_it_was() {
        let mut f = Fixture::new();
        let kept = tx_ref(1);
        let unset = tx_ref(2);
        set(&mut f, &kept, "Rent");

        f.refuse_writes(true);
        f.wallet
            .set_label(f.master_appkey, kept.clone(), "Groceries")
            .expect_err("the database refuses the write");
        f.wallet
            .set_label(f.master_appkey, unset.clone(), "Groceries")
            .expect_err("the database refuses the write");
        f.wallet
            .set_label(f.master_appkey, kept.clone(), "")
            .expect_err("the database refuses the clearing too");

        assert_eq!(get(&f, &kept).as_deref(), Some("Rent"));
        assert_eq!(get(&f, &unset), None);
    }

    #[test]
    fn a_label_is_trimmed_and_a_blank_one_clears_the_label() {
        let mut f = Fixture::new();
        let r = tx_ref(1);
        set(&mut f, &r, "  Coffee with Sam \t");
        assert_eq!(get(&f, &r).as_deref(), Some("Coffee with Sam"));

        set(&mut f, &r, "   ");
        assert_eq!(get(&f, &r), None);
    }

    /// BIP-329's suggested limit, counted in characters after trimming, so a label of emoji is
    /// held to the same 255 as one of letters.
    #[test]
    fn a_label_holds_at_most_255_characters() {
        let mut f = Fixture::new();
        let r = tx_ref(1);
        let longest = "🧡".repeat(MAX_LABEL_CHARS);
        set(&mut f, &r, &format!("  {longest}  "));
        assert_eq!(get(&f, &r).as_deref(), Some(longest.as_str()));

        let err = f
            .wallet
            .set_label(f.master_appkey, r.clone(), &"a".repeat(MAX_LABEL_CHARS + 1))
            .expect_err("one character too many");
        assert_eq!(
            err.to_string(),
            "A label can be at most 255 characters long."
        );
        assert_eq!(get(&f, &r).as_deref(), Some(longest.as_str()));
    }

    /// A label sits on one line wherever it shows, and BIP-329 allows no multiline values, so a
    /// pasted line break becomes a space rather than refusing the paste.
    #[test]
    fn line_breaks_in_a_label_become_spaces() {
        let mut f = Fixture::new();
        let r = tx_ref(1);
        set(&mut f, &r, "Rent\nJanuary");
        assert_eq!(get(&f, &r).as_deref(), Some("Rent January"));

        set(&mut f, &r, "\r\nRent\r\n\r\nFebruary\u{2028}2026\n");
        assert_eq!(get(&f, &r).as_deref(), Some("Rent February 2026"));

        set(&mut f, &r, "مرحبا\u{200f} 🧡");
        assert_eq!(
            get(&f, &r).as_deref(),
            Some("مرحبا\u{200f} 🧡"),
            "right-to-left text and its marks are not line breaks"
        );
    }

    /// A send from one of the user's wallets to another is one transaction in both, and each
    /// wallet keeps its own label for it.
    #[test]
    fn each_wallet_keeps_its_own_label_for_the_same_transaction() {
        let mut f = Fixture::new();
        let other = MasterAppkey::derive_from_rootkey(Point::random(&mut rand::thread_rng()));
        let r = tx_ref(9);
        set(&mut f, &r, "To savings");
        f.wallet
            .set_label(other, r.clone(), "From spending")
            .unwrap();

        assert_eq!(get(&f, &r).as_deref(), Some("To savings"));
        assert_eq!(f.wallet.label(other, &r), Some("From spending"));

        set(&mut f, &r, "");
        assert_eq!(
            f.wallet.label(other, &r),
            Some("From spending"),
            "clearing one wallet's label leaves the other's"
        );
    }

    /// A received coin takes its address's label, and its own label wins once it has one. Its
    /// transaction's label is not the coin's.
    #[test]
    fn a_received_coin_takes_its_address_label_until_it_has_its_own() {
        let mut f = Fixture::new();
        let coin = f.fund(0, 100_000, 100);
        assert_eq!(f.wallet.output_label(f.master_appkey, coin), None);

        set(&mut f, &LabelRef::Tx(coin.txid), "Batch payout");
        assert_eq!(f.wallet.output_label(f.master_appkey, coin), None);

        let address = address_of(&f, coin);
        set(&mut f, &address, "Acme payroll");
        assert_eq!(
            f.wallet.output_label(f.master_appkey, coin).as_deref(),
            Some("Acme payroll")
        );

        set(&mut f, &LabelRef::Output(coin), "Kept apart");
        assert_eq!(
            f.wallet.output_label(f.master_appkey, coin).as_deref(),
            Some("Kept apart")
        );
    }

    /// Change from a send takes the send's label until it has its own. A change address the user
    /// handed out by hand carries the label Receive required, and a coin paid to it takes that
    /// label, the way a coin paid to a receive address does.
    #[test]
    fn change_takes_its_address_label_else_its_transaction_label() {
        let mut f = Fixture::new();
        let change = f.fund_keychain(BitcoinAccountKeychain::internal(), 0, 50_000, 100);
        assert_eq!(f.wallet.output_label(f.master_appkey, change), None);

        set(&mut f, &LabelRef::Tx(change.txid), "Rent");
        assert_eq!(
            f.wallet.output_label(f.master_appkey, change).as_deref(),
            Some("Rent")
        );

        let change_address = address_of(&f, change);
        set(&mut f, &change_address, "Handed out to Bob");
        assert_eq!(
            f.wallet.output_label(f.master_appkey, change).as_deref(),
            Some("Handed out to Bob")
        );

        set(&mut f, &LabelRef::Output(change), "Emergency fund");
        assert_eq!(
            f.wallet.output_label(f.master_appkey, change).as_deref(),
            Some("Emergency fund")
        );
    }

    /// A payment to a change address the user handed out is named by that address's label, like a
    /// payment to a receive address.
    #[test]
    fn a_payment_to_a_labelled_change_address_takes_its_label() {
        let mut f = Fixture::new();
        let coin = f.fund_keychain(BitcoinAccountKeychain::internal(), 0, 50_000, 100);
        let change_address = address_of(&f, coin);
        set(&mut f, &change_address, "Handed out to Bob");
        assert_eq!(
            f.wallet.tx_label(f.master_appkey, coin.txid).as_deref(),
            Some("Handed out to Bob")
        );
    }

    /// Another wallet's coin is not this wallet's to label by inheritance, whatever labels this
    /// wallet holds for its transaction.
    #[test]
    fn a_coin_of_another_wallet_inherits_nothing() {
        let mut f = Fixture::new();
        let change = f.fund_keychain(BitcoinAccountKeychain::internal(), 0, 50_000, 100);
        let other = MasterAppkey::derive_from_rootkey(Point::random(&mut rand::thread_rng()));
        f.wallet
            .set_label(other, LabelRef::Tx(change.txid), "Rent")
            .unwrap();
        assert_eq!(f.wallet.output_label(other, change), None);
    }

    /// The cases the app's label field is tested against too, so the two can't disagree on what
    /// counts as something to read.
    const VISIBLE_TEXT: &str = include_str!("../../tests/fixtures/labels/visible-text.json");

    /// A label needs a character that shows. Spaces, control characters and Unicode's default
    /// ignorable characters alone are no label, so setting one clears the label instead.
    #[test]
    fn a_label_with_nothing_visible_is_no_label() {
        #[derive(serde::Deserialize)]
        struct Case {
            text: String,
            visible: bool,
            why: String,
        }
        let cases: Vec<Case> = serde_json::from_str(VISIBLE_TEXT).unwrap();
        let mut f = Fixture::new();
        let r = tx_ref(1);
        for case in cases {
            set(&mut f, &r, "Rent");
            set(&mut f, &r, &case.text);
            assert_eq!(
                get(&f, &r).is_some(),
                case.visible,
                "{} ({:?})",
                case.why,
                case.text
            );
            assert_eq!(
                stored_label(&case.text).unwrap().is_some(),
                case.visible,
                "{}",
                case.why
            );
        }
        assert_eq!(stored_label("  Rent").unwrap().as_deref(), Some("Rent"));
        assert_eq!(
            stored_label("\u{200f}Rent").unwrap().as_deref(),
            Some("\u{200f}Rent"),
            "a mark inside a label stays with the label"
        );
    }

    /// A variation selector only changes how the character before it looks, so on its own it
    /// shows nothing and is no label.
    #[test]
    fn a_lone_variation_selector_is_no_label() {
        assert_eq!(
            stored_label("\u{fe0f}").unwrap(),
            None,
            "a standalone variation selector paints no visible character"
        );
    }

    /// A received transaction is called by its address's label when it has none of its own. A
    /// send is called only by its own label.
    #[test]
    fn a_received_transaction_takes_its_address_label() {
        let mut f = Fixture::new();
        let coin = f.fund(0, 100_000, 100);
        let tx = LabelRef::Tx(coin.txid);
        assert_eq!(f.wallet.tx_label(f.master_appkey, coin.txid), None);

        let address = address_of(&f, coin);
        set(&mut f, &address, "Acme payroll");
        assert_eq!(
            f.wallet.tx_label(f.master_appkey, coin.txid).as_deref(),
            Some("Acme payroll")
        );

        set(&mut f, &tx, "March salary");
        assert_eq!(
            f.wallet.tx_label(f.master_appkey, coin.txid).as_deref(),
            Some("March salary"),
            "its own label wins"
        );
    }

    #[test]
    fn a_send_takes_no_label_from_the_addresses_it_pays() {
        let mut f = Fixture::new();
        let coin = f.fund(0, 100_000, 100);
        f.spend_paying_unannounced_change(coin, 0, 50_000, 101);
        let send = f
            .wallet
            .list_transactions(f.master_appkey)
            .into_iter()
            .find(|tx| {
                tx.inner
                    .input
                    .iter()
                    .any(|txin| txin.previous_output == coin)
            })
            .unwrap();
        let change = OutPoint::new(send.txid, 1);
        let change_address = address_of(&f, change);
        set(&mut f, &change_address, "Change address");
        let paid_from = address_of(&f, coin);
        set(&mut f, &paid_from, "Acme payroll");
        assert_eq!(f.wallet.tx_label(f.master_appkey, send.txid), None);
    }

    /// The change a committed send pays back, found the way a reader of the template finds it.
    fn change_of(f: &Fixture, template: &TransactionTemplate) -> OutPoint {
        let txid = template.txid();
        let vout = template
            .outputs()
            .iter()
            .position(|output| {
                output.local_owner().is_some_and(|owner| {
                    owner.master_appkey == f.master_appkey
                        && owner.bip32_path.account_keychain == BitcoinAccountKeychain::internal()
                })
            })
            .expect("the send pays change");
        OutPoint::new(txid, vout as u32)
    }

    /// A send's label goes on its transaction and its change as the plan commits, before any
    /// signing, so a send closed before signing and reopened later already carries the label. The
    /// coins it spends keep their own labels.
    #[test]
    fn a_committed_send_labels_its_transaction_and_change() {
        let mut f = Fixture::new();
        let coin = f.fund(0, 100_000, 100);
        set(&mut f, &LabelRef::Output(coin), "Kept apart");
        let plan = f.plan(30_000);
        let template = f.wallet.commit_send(&plan, []).unwrap();

        f.wallet
            .label_send(f.master_appkey, &template, "  Rent ")
            .unwrap();
        let change = change_of(&f, &template);
        assert_eq!(
            get(&f, &LabelRef::Tx(template.txid())).as_deref(),
            Some("Rent")
        );
        assert_eq!(get(&f, &LabelRef::Output(change)).as_deref(), Some("Rent"));
        assert_eq!(
            f.wallet.output_label(f.master_appkey, change).as_deref(),
            Some("Rent")
        );
        assert_eq!(
            get(&f, &LabelRef::Output(coin)).as_deref(),
            Some("Kept apart")
        );
    }

    /// Change keeps the label it was given when the send's label changes afterwards: change
    /// stays editable on its own.
    #[test]
    fn change_keeps_its_label_when_the_send_is_relabelled() {
        let mut f = Fixture::new();
        f.fund(0, 100_000, 100);
        let plan = f.plan(30_000);
        let template = f.wallet.commit_send(&plan, []).unwrap();
        f.wallet
            .label_send(f.master_appkey, &template, "Rent")
            .unwrap();
        set(&mut f, &LabelRef::Tx(template.txid()), "Rent for March");

        let change = change_of(&f, &template);
        assert_eq!(get(&f, &LabelRef::Output(change)).as_deref(), Some("Rent"));
    }

    #[test]
    fn a_send_label_past_the_limit_labels_nothing() {
        let mut f = Fixture::new();
        f.fund(0, 100_000, 100);
        let plan = f.plan(30_000);
        let template = f.wallet.commit_send(&plan, []).unwrap();
        f.wallet
            .label_send(f.master_appkey, &template, &"a".repeat(MAX_LABEL_CHARS + 1))
            .expect_err("too long");
        assert_eq!(get(&f, &LabelRef::Tx(template.txid())), None);
        assert_eq!(get(&f, &LabelRef::Output(change_of(&f, &template))), None);
    }

    /// A send's label is mandatory, so one of nothing visible is refused and the send is left
    /// unlabelled for the caller to refuse, rather than taken as no label at all.
    #[test]
    fn a_send_label_of_nothing_visible_is_refused() {
        let mut f = Fixture::new();
        f.fund(0, 100_000, 100);
        let plan = f.plan(30_000);
        let template = f.wallet.commit_send(&plan, []).unwrap();
        for invisible in ["\u{1}", "\u{200b}", "\t", "  "] {
            f.wallet
                .label_send(f.master_appkey, &template, invisible)
                .expect_err("nothing visible");
        }
        assert_eq!(get(&f, &LabelRef::Tx(template.txid())), None);
    }

    /// A send cancelled or forgotten before it reached the network leaves no labels behind:
    /// the transaction and its change never existed.
    #[test]
    fn a_send_that_never_went_out_loses_its_labels() {
        let mut f = Fixture::new();
        let coin = f.fund(0, 100_000, 100);
        set(&mut f, &LabelRef::Output(coin), "Kept apart");
        let plan = f.plan(30_000);
        let template = f.wallet.commit_send(&plan, []).unwrap();
        f.wallet
            .label_send(f.master_appkey, &template, "Rent")
            .unwrap();

        f.wallet.unlabel_send(f.master_appkey, &template).unwrap();
        assert_eq!(get(&f, &LabelRef::Tx(template.txid())), None);
        assert_eq!(get(&f, &LabelRef::Output(change_of(&f, &template))), None);
        assert_eq!(
            get(&f, &LabelRef::Output(coin)).as_deref(),
            Some("Kept apart"),
            "the coins it would have spent keep their labels"
        );
    }

    /// A send that reached the network keeps its labels, whatever happens to its signing session
    /// afterwards.
    #[test]
    fn a_send_on_the_network_keeps_its_labels() {
        let mut f = Fixture::new();
        f.fund(0, 100_000, 100);
        let plan = f.plan(30_000);
        let template = f.wallet.commit_send(&plan, []).unwrap();
        f.wallet
            .label_send(f.master_appkey, &template, "Rent")
            .unwrap();
        f.wallet.broadcast_success(template.to_rust_bitcoin_tx());

        f.wallet.unlabel_send(f.master_appkey, &template).unwrap();
        assert_eq!(
            get(&f, &LabelRef::Tx(template.txid())).as_deref(),
            Some("Rent")
        );
    }

    /// A send a session signed keeps its labels, even after a relaunch and with no session
    /// left, since its signed transaction can go out from an exported PSBT.
    #[test]
    fn a_signed_send_keeps_its_labels_after_a_restart() {
        let mut f = Fixture::on_disk();
        f.fund(0, 100_000, 100);
        let plan = f.plan(30_000);
        let template = f.wallet.commit_send(&plan, []).unwrap();
        let key = f.master_appkey;
        f.wallet.label_send(key, &template, "Rent").unwrap();
        f.wallet.note_send_signed(key, &template).unwrap();

        f.restart();
        f.wallet.unlabel_send(key, &template).unwrap();
        assert_eq!(
            get(&f, &LabelRef::Tx(template.txid())).as_deref(),
            Some("Rent")
        );
        assert_eq!(
            get(&f, &LabelRef::Output(change_of(&f, &template))).as_deref(),
            Some("Rent")
        );
    }

    /// A deleted wallet's record of a signed send never stands in for the restored wallet's.
    /// Recording the send finishes the old deletion first, and is refused while the deletion
    /// can't finish, since the finish would take the record later.
    #[test]
    fn recording_a_signed_send_finishes_an_old_deletion_first() {
        let mut f = Fixture::on_disk();
        f.fund(0, 100_000, 100);
        let plan = f.plan(30_000);
        let template = f.wallet.commit_send(&plan, []).unwrap();
        let txid = template.txid();
        let key = f.master_appkey;
        f.wallet.note_send_signed(key, &template).unwrap();
        f.wallet.begin_forget_wallet(key).unwrap();
        let refuse = |f: &Fixture, sql: &str| f.wallet.db.lock().unwrap().execute_batch(sql);
        refuse(
            &f,
            "CREATE TRIGGER refuse_forget BEFORE DELETE ON fs_signed_sends \
             BEGIN SELECT RAISE(ABORT, 'refused'); END;",
        )
        .unwrap();
        assert!(f.wallet.finish_forget_wallet(key).is_err());

        assert!(f.wallet.note_send_signed(key, &template).is_err());
        refuse(&f, "DROP TRIGGER refuse_forget").unwrap();
        f.wallet.note_send_signed(key, &template).unwrap();
        f.wallet.list_transactions(key);
        assert!(f.wallet.labels.send_signed(key, txid));
    }

    /// A database from before signed sends or their change indices were recorded upgrades on the
    /// next launch and keeps its labels.
    #[test]
    fn an_older_labels_database_upgrades() {
        let mut conn = rusqlite::Connection::open_in_memory().unwrap();
        let key = MasterAppkey::derive_from_rootkey(Point::random(&mut rand::thread_rng()));
        let txid = Txid::from_byte_array([7; 32]);
        let older_signed = Txid::from_byte_array([8; 32]);
        let db_tx = conn.transaction().unwrap();
        migrate_schema(&db_tx, SCHEMA_NAME, &MIGRATIONS[..2]).unwrap();
        db_tx
            .execute(
                "INSERT INTO fs_labels (master_appkey, kind, ref, label) VALUES (?1, 'tx', ?2, 'Rent')",
                params![ToStringWrapper(key), txid.to_string()],
            )
            .unwrap();
        db_tx
            .execute(
                "INSERT INTO fs_signed_sends (master_appkey, txid) VALUES (?1, ?2)",
                params![ToStringWrapper(key), ToStringWrapper(older_signed)],
            )
            .unwrap();
        db_tx.commit().unwrap();

        Labels::migrate(&mut conn).unwrap();
        let labels = Labels::load(&mut conn, ()).unwrap();
        assert_eq!(labels.get(key, &LabelRef::Tx(txid)), Some("Rent"));
        assert!(labels.send_signed(key, older_signed));
        assert!(!labels.send_signed(key, txid));
        let mut labels = labels;
        let signed = LabelsMutation::SendSigned {
            key,
            txid,
            change_vouts: BTreeSet::from([1]),
        };
        labels
            .persist_update(&mut conn, vec![signed.clone()])
            .unwrap();
        labels.apply(signed);
        let reloaded = Labels::load(&mut conn, ()).unwrap();
        assert!(reloaded.send_signed(key, txid));
        assert!(reloaded.signed_send_change(key, OutPoint::new(txid, 1)));
    }

    /// Deleting a wallet forgets which of its sends were signed along with its labels, so a
    /// restored wallet starts with no such record.
    #[test]
    fn a_deleted_wallet_forgets_its_signed_sends() {
        let mut f = Fixture::on_disk();
        f.fund(0, 100_000, 100);
        let plan = f.plan(30_000);
        let template = f.wallet.commit_send(&plan, []).unwrap();
        let key = f.master_appkey;
        f.wallet.note_send_signed(key, &template).unwrap();

        f.wallet.begin_forget_wallet(key).unwrap();
        f.wallet.finish_forget_wallet(key).unwrap();
        assert!(!f.wallet.labels.send_signed(key, template.txid()));
        f.restart();
        assert!(!f.wallet.labels.send_signed(key, template.txid()));
    }

    /// A transaction whose inputs the wallet has not synced yet may be a send, so it never
    /// inherits an address label.
    #[test]
    fn a_send_with_unsynced_inputs_takes_no_address_label() {
        let mut f = Fixture::new();
        let coin = f.pay_from_unsynced_input(BitcoinAccountKeychain::external(), 0, 50_000, 100);
        let address = address_of(&f, coin);
        set(&mut f, &address, "Bob");
        let tx = f.wallet.get_tx(coin.txid).unwrap();
        assert!(f.wallet.is_send(f.master_appkey, &tx));
        assert_eq!(f.wallet.tx_label(f.master_appkey, coin.txid), None);
    }

    /// Re-labelling a send that is already broadcast or recorded as signed keeps its existing
    /// transaction label, custom change label, and any cleared change label intact.
    #[test]
    fn label_send_preserves_existing_labels_of_known_or_signed_sends() {
        let mut f = Fixture::on_disk();
        let key = f.master_appkey;
        f.fund(0, 100_000, 100);
        let plan_a = f.plan(30_000);
        let broadcast_send = f.wallet.commit_send(&plan_a, []).unwrap();
        let broadcast_change = change_of(&f, &broadcast_send);
        f.wallet
            .label_send(key, &broadcast_send, "April Rent")
            .unwrap();
        set(&mut f, &LabelRef::Output(broadcast_change), "Savings");
        f.wallet
            .broadcast_success(broadcast_send.to_rust_bitcoin_tx());

        f.wallet
            .label_send(key, &broadcast_send, "May Rent")
            .unwrap();
        assert_eq!(
            get(&f, &LabelRef::Tx(broadcast_send.txid())).as_deref(),
            Some("April Rent")
        );
        assert_eq!(
            get(&f, &LabelRef::Output(broadcast_change)).as_deref(),
            Some("Savings")
        );

        f.fund(1, 100_000, 101);
        let plan_b = f.plan(30_000);
        let signed_send = f.wallet.commit_send(&plan_b, []).unwrap();
        let signed_change = change_of(&f, &signed_send);
        f.wallet
            .label_send(key, &signed_send, "April Rent")
            .unwrap();
        set(&mut f, &LabelRef::Output(signed_change), "");
        f.wallet.note_send_signed(key, &signed_send).unwrap();
        f.restart();

        f.wallet.label_send(key, &signed_send, "May Rent").unwrap();
        assert_eq!(
            get(&f, &LabelRef::Tx(signed_send.txid())).as_deref(),
            Some("April Rent")
        );
        assert_eq!(get(&f, &LabelRef::Output(signed_change)), None);
    }
}
