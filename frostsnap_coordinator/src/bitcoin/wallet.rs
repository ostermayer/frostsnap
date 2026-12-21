use super::chain_sync::ChainClient;
use super::retired::RetiredSpks;
use crate::persist::Persisted;
use anyhow::{anyhow, Context, Result};
use bdk_chain::{
    bitcoin::{self, BlockHash, OutPoint, ScriptBuf, TxOut, Txid},
    indexed_tx_graph::{self},
    indexer::keychain_txout::{self, KeychainTxOutIndex},
    local_chain,
    miniscript::{Descriptor, DescriptorPublicKey},
    CanonicalizationParams, ChainPosition, CheckPoint, ConfirmationBlockTime, Merge,
};
use frostsnap_core::{
    tweak::{BitcoinAccount, BitcoinAccountKeychain, BitcoinBip32Path, NormalIndex},
    MasterAppkey,
};
use std::{
    collections::{BTreeMap, BTreeSet, HashMap, HashSet},
    ops::RangeBounds,
    sync::{Arc, Mutex},
};
use tracing::{event, Level};

/// Scripts derived past each keychain's reveal frontier and indexed against.
///
/// Wide because 0.3 revealed a change address on every `fee()` call, so a transaction it built
/// could pay change well past the frontier its database kept. Those transactions are already
/// stored — we own one of their spent prevouts — so attributing the change is purely a matter of
/// having derived far enough to recognise the script, and `KeychainTxOutIndex` reveals to any index
/// it matches. A wallet whose change is stranded that way heals itself the next time its key is
/// touched.
///
/// This is a parameter, not a limit anything depends on. Nothing records that a database has been
/// searched, so raising this repairs every affected wallet on its next launch. Cost is linear:
/// roughly this many secp derivations per keychain, once per session.
///
/// Deliberately NOT the chain source's subscription window — see `SUBSCRIPTION_LOOKAHEAD`.
/// Deriving a script is local work against our own keys; subscribing to one hands it to a server.
pub const LOOKAHEAD: u32 = 1000;

pub type KeychainId = (MasterAppkey, BitcoinAccountKeychain);
pub type WalletIndexer = KeychainTxOutIndex<KeychainId>;
pub type WalletIndexedTxGraph =
    indexed_tx_graph::IndexedTxGraph<ConfirmationBlockTime, WalletIndexer>;
pub type WalletIndexedTxGraphChangeSet =
    indexed_tx_graph::ChangeSet<ConfirmationBlockTime, keychain_txout::ChangeSet>;

/// Wallet that manages all the frostsnap keys on the same network in a single transaction graph
pub struct CoordSuperWallet {
    pub(super) tx_graph: Persisted<WalletIndexedTxGraph>,
    pub(super) chain: Persisted<local_chain::LocalChain>,
    pub(super) chain_client: ChainClient,
    pub network: bitcoin::Network,
    pub(super) db: Arc<Mutex<rusqlite::Connection>>,
    /// Scripts no transaction in the graph pays that must still never be handed out or paid.
    pub(super) retired: RetiredSpks,
    /// Transactions handed to the network and not yet in the graph, so two broadcasts paying one
    /// address cannot both pass the check while neither has landed.
    pub(super) broadcasting: HashMap<Txid, bitcoin::Transaction>,
}

impl CoordSuperWallet {
    pub fn load_or_init(
        db: Arc<Mutex<rusqlite::Connection>>,
        network: bitcoin::Network,
        chain_client: ChainClient,
    ) -> anyhow::Result<Self> {
        Self::load_or_init_with_lookahead(db, network, chain_client, LOOKAHEAD)
    }

    /// [`Self::load_or_init`] with the derived window named rather than assumed.
    ///
    /// How far a database is searched is a parameter, not something the database remembers, and the
    /// persistence layer is the wrong place to decide it. Keeping it an argument is also what makes
    /// the promise checkable: raising [`LOOKAHEAD`] in a later release finds what the smaller one
    /// passed over.
    pub fn load_or_init_with_lookahead(
        db: Arc<Mutex<rusqlite::Connection>>,
        network: bitcoin::Network,
        chain_client: ChainClient,
        lookahead: u32,
    ) -> anyhow::Result<Self> {
        event!(
            Level::INFO,
            network = network.to_string(),
            "initializing super wallet"
        );
        let mut db_ = db.lock().unwrap();
        let tx_graph = Persisted::new(&mut *db_, lookahead)
            .context("loading transaction from the database")?;
        let chain = Persisted::new(
            &mut *db_,
            bitcoin::constants::genesis_block(network).block_hash(),
        )
        .context("loading chain from database")?;
        let retired = RetiredSpks::load(&mut db_).context("loading retired addresses")?;
        drop(db_);

        Ok(Self {
            tx_graph,
            chain,
            chain_client,
            db,
            network,
            retired,
            broadcasting: HashMap::new(),
        })
    }

    /// Get the local chain tip.
    pub fn chain_tip(&self) -> CheckPoint {
        self.chain.tip()
    }

    /// Transaction cache for the chain client.
    pub fn tx_cache(&self) -> impl Iterator<Item = (Txid, Arc<bitcoin::Transaction>)> + '_ {
        self.tx_graph
            .graph()
            .full_txs()
            .map(|tx_node| (tx_node.txid, tx_node.tx))
    }

    pub fn anchor_cache(
        &self,
    ) -> impl Iterator<Item = ((Txid, BlockHash), ConfirmationBlockTime)> + '_ {
        self.tx_graph
            .graph()
            .all_anchors()
            .iter()
            .flat_map(|(&txid, anchors)| {
                anchors
                    .iter()
                    .map(move |&anchor| ((txid, anchor.block_id.hash), anchor))
            })
    }

    /// How far past a frontier the indexer derives. Not what the chain source subscribes to — see
    /// `SUBSCRIPTION_LOOKAHEAD`.
    pub fn lookahead(&self) -> u32 {
        self.tx_graph.index.lookahead()
    }

    pub fn get_tx(&self, txid: Txid) -> Option<Arc<bitcoin::Transaction>> {
        self.tx_graph.graph().get_tx(txid)
    }

    pub fn get_txout(&self, outpoint: OutPoint) -> Option<bitcoin::TxOut> {
        self.tx_graph.graph().get_txout(outpoint).cloned()
    }

    pub fn get_prevouts(
        &self,
        outpoints: impl Iterator<Item = OutPoint>,
    ) -> HashMap<OutPoint, TxOut> {
        outpoints
            .into_iter()
            .filter_map(|op| Some((op, self.get_txout(op)?)))
            .collect()
    }

    /// The derivation this wallet reaches `spk` by, or `None` if it does not reach it.
    /// The keychain is half the answer: receive #5 and change #5 are different scripts,
    /// and an index alone cannot say which one was found.
    pub fn spk_path(
        &self,
        master_appkey: MasterAppkey,
        spk: ScriptBuf,
    ) -> Option<BitcoinBip32Path> {
        let &((key, account_keychain), index) = self.tx_graph.index.index_of_spk(spk)?;
        (key == master_appkey).then(|| BitcoinBip32Path {
            account_keychain,
            index: NormalIndex::new(index)
                .expect("bdk derived this spk, so its index is a normal child"),
        })
    }

    fn descriptors_for_key(
        approot: MasterAppkey,
        network: bitcoin::NetworkKind,
    ) -> Vec<(BitcoinAccountKeychain, Descriptor<DescriptorPublicKey>)> {
        [
            BitcoinAccountKeychain::external(),
            BitcoinAccountKeychain::internal(),
        ]
        .into_iter()
        .zip(
            //XXX: this logic is very brittle and implicit with respect to accounts
            super::multi_x_descriptor_for_account(approot, BitcoinAccount::default(), network)
                .into_single_descriptors()
                .expect("should be well formed"),
        )
        .collect()
    }

    /// Index every key in `master_appkeys` that is not indexed yet: derive its scripts, then
    /// attribute the stored transactions to them in one pass over the graph however many keys
    /// are new. The app calls this as it loads, with every key it holds: a check across keys,
    /// like the used-address guard, cannot see a key nothing has indexed, and must not depend on
    /// which wallets were opened.
    ///
    /// The keys are indexed in memory even when saving what the pass revealed fails; that
    /// failure is returned, and the next launch derives and finds the same again.
    pub fn initialize_keys(
        &mut self,
        master_appkeys: impl IntoIterator<Item = MasterAppkey>,
    ) -> Result<()> {
        let new_keys = master_appkeys
            .into_iter()
            .filter(|&master_appkey| {
                self.tx_graph
                    .index
                    .get_descriptor((master_appkey, BitcoinAccountKeychain::external()))
                    .is_none()
            })
            .collect::<BTreeSet<_>>();
        if new_keys.is_empty() {
            return Ok(());
        }
        // bdk does not persist the txout index and is not going to, so attribution has to be
        // rebuilt from the stored transactions each launch.
        let network = self.network.into();
        let mut db = self.db.lock().unwrap();
        let persisted = self.tx_graph.mutate(&mut db, |tx_graph| {
            for &master_appkey in &new_keys {
                for (account_keychain, descriptor) in
                    Self::descriptors_for_key(master_appkey, network)
                {
                    tx_graph
                        .index
                        .insert_descriptor((master_appkey, account_keychain), descriptor)
                        .expect("two keychains must not have the same spks");
                }
            }
            // insert_descriptor doesn't trigger a re-index of all the transactions so we
            // trigger it manually. You might think that this is always a NOOP but because
            // we've changed the lookahead in versions, the first time it's loaded in a new
            // wallet it can find things.
            Ok(((), tx_graph.reindex()))
        });
        drop(db);

        // Again in case it found something, tell the chain source it has to look further. This
        // is its first sight of these keys, so it gets `expected_spk_txids` too, so that
        // evictions (e.g. a tx dropped while we were offline) can be detected against the local
        // tx set. bdk_electrum_streaming only takes expected txids per keychain.
        let mut expected = HashMap::<KeychainId, Vec<(ScriptBuf, Txid)>>::new();
        for &master_appkey in &new_keys {
            for (spk, txid) in self.tx_graph.list_expected_spk_txids(
                self.chain.as_ref(),
                self.chain.tip().block_id(),
                ((master_appkey, BitcoinAccountKeychain::external()), 0)
                    ..=(
                        (master_appkey, BitcoinAccountKeychain::internal()),
                        u32::MAX,
                    ),
            ) {
                let &(keychain_id, _) = self
                    .tx_graph
                    .index
                    .index_of_spk(spk.clone())
                    .expect("listed spks are indexed");
                expected.entry(keychain_id).or_default().push((spk, txid));
            }
        }
        self.resync_monitoring(expected);
        persisted
    }

    /// [`Self::initialize_keys`] for the one key a reader is about to read, which needs its
    /// index whether or not saving the frontier it found succeeds.
    pub(super) fn lazily_initialize_key(&mut self, master_appkey: MasterAppkey) {
        if let Err(error) = self.initialize_keys([master_appkey]) {
            event!(
                Level::ERROR,
                error = error.to_string(),
                "could not save what indexing a key found"
            );
        }
    }

    /// Tell the chain source where every keychain we know about now ends.
    ///
    /// We actually have a larger lookahead locally than we give to the electrum
    /// client. This saves server bandwidth but if we find something further out
    /// than electrum is looking we have to tell it about it.
    ///
    /// Cheap to over-call: a tracked window only ever widens, and only scripts it does not already
    /// hold become subscribe requests.
    ///
    /// The chain source keeps its expected txids current from server histories, so
    /// `expected_spk_txids` should only hold txids it has never seen: those of a newly tracked key.
    fn resync_monitoring(
        &self,
        mut expected_spk_txids: HashMap<KeychainId, Vec<(ScriptBuf, Txid)>>,
    ) {
        for (keychain_id, _) in self.tx_graph.index.keychains() {
            let next_index = self
                .tx_graph
                .index
                .last_revealed_index(keychain_id)
                .map_or(0, |lr| lr + 1);
            self.chain_client.monitor_keychain(
                keychain_id,
                next_index,
                expected_spk_txids.remove(&keychain_id).unwrap_or_default(),
            );
        }
    }

    /// Every receive address handed out so far, newest first. The next one is not in it: it has
    /// not been shown to anyone, and [`Self::share_next_address`] is the only way it gets shown.
    pub fn list_addresses(&mut self, master_appkey: MasterAppkey) -> Vec<AddressInfo> {
        self.lazily_initialize_key(master_appkey);
        let keychain = BitcoinAccountKeychain::external();
        let Some(last_revealed) = self
            .tx_graph
            .index
            .last_revealed_index((master_appkey, keychain))
        else {
            return vec![];
        };
        let paid = self.paid_spks();
        let held = self.held_spks(&[]);
        (0..=last_revealed)
            .rev()
            .map(|i| {
                let path = BitcoinBip32Path {
                    account_keychain: keychain,
                    index: NormalIndex::new(i)
                        .expect("bdk never reveals an index past BIP32_MAX_INDEX"),
                };
                let spk = self.spk_at(master_appkey, path);
                let used = paid.contains(&spk);
                let taken = used || held.contains(&spk);
                self.address_info_of(master_appkey, path, spk, used, taken)
            })
            .collect()
    }

    pub fn address(&mut self, master_appkey: MasterAppkey, index: u32) -> Option<AddressInfo> {
        self.lazily_initialize_key(master_appkey);
        let keychain = BitcoinAccountKeychain::external();
        Some(self.address_info(
            master_appkey,
            BitcoinBip32Path {
                account_keychain: keychain,
                index: NormalIndex::new(index)?,
            },
        ))
    }

    fn address_info(&self, master_appkey: MasterAppkey, path: BitcoinBip32Path) -> AddressInfo {
        let spk = self.spk_at(master_appkey, path);
        let used = self.is_paid(&spk);
        let taken = used || self.is_taken(&spk, &[]);
        self.address_info_of(master_appkey, path, spk, used, taken)
    }

    fn address_info_of(
        &self,
        master_appkey: MasterAppkey,
        path: BitcoinBip32Path,
        spk: ScriptBuf,
        used: bool,
        taken: bool,
    ) -> AddressInfo {
        let keychain = (master_appkey, path.account_keychain);
        // A retired address reached someone without being revealed here, so it reads as one
        // that was handed out.
        let revealed = Some(path.index.to_u32())
            <= self.tx_graph.index.last_revealed_index(keychain)
            || self.retired.contains(&spk);
        AddressInfo {
            index: path.index.to_u32(),
            address: bitcoin::Address::from_script(&spk, self.network).expect("has address form"),
            external: path.account_keychain == BitcoinAccountKeychain::external(),
            used,
            taken,
            revealed,
            derivation_path: path.path_segments_from_bitcoin_appkey().collect(),
        }
    }

    /// The script at `path`, from the index when it is derived there already.
    fn spk_at(&self, master_appkey: MasterAppkey, path: BitcoinBip32Path) -> ScriptBuf {
        self.tx_graph
            .index
            .spk_at_index((master_appkey, path.account_keychain), path.index.to_u32())
            .unwrap_or_else(|| super::peek_spk(master_appkey, path))
    }

    /// The receive address [`Self::share_next_address`] would hand out now, for a screen to hold
    /// until the user shares it. Reveals nothing, so opening that screen and closing it again
    /// leaves no gap a restore would have to cross.
    pub fn peek_next_address(
        &mut self,
        master_appkey: MasterAppkey,
        in_flight: &[bitcoin::Transaction],
    ) -> Result<AddressInfo> {
        self.lazily_initialize_key(master_appkey);
        let keychain = BitcoinAccountKeychain::external();
        let taken = self.taken_spks(in_flight);
        let index = self.next_fresh_index((master_appkey, keychain), &taken, |_, _| false)?;
        Ok(self.address_info(
            master_appkey,
            BitcoinBip32Path {
                account_keychain: keychain,
                index,
            },
        ))
    }

    /// Hand out a receive address nobody has been given before: the first external index past
    /// the frontier that is not taken (see [`Self::taken_spks`]), revealed and persisted before
    /// it is returned, so asking again never repeats one. This is the only way the app gets an
    /// address to receive on, and the only thing that moves a receive frontier forward besides
    /// the chain.
    pub fn share_next_address(
        &mut self,
        master_appkey: MasterAppkey,
        in_flight: &[bitcoin::Transaction],
    ) -> Result<AddressInfo> {
        self.lazily_initialize_key(master_appkey);
        let keychain = BitcoinAccountKeychain::external();
        let taken = self.taken_spks(in_flight);
        let index = self.next_fresh_index((master_appkey, keychain), &taken, |_, _| false)?;
        self.reveal_to([((master_appkey, keychain), index.to_u32())].into())?;
        Ok(self.address_info(
            master_appkey,
            BitcoinBip32Path {
                account_keychain: keychain,
                index,
            },
        ))
    }

    /// The first index past `keychain`'s frontier whose script is not in `taken` and that `skip`
    /// does not rule out. A payment the lookahead finds reveals its own index, so this is
    /// normally the next index; a payment stored before its script was derived, a retired
    /// address or one a signing session pays is what the check is for.
    pub(super) fn next_fresh_index(
        &self,
        keychain: KeychainId,
        taken: &HashSet<ScriptBuf>,
        skip: impl Fn(u32, &bitcoin::Script) -> bool,
    ) -> Result<NormalIndex> {
        let (master_appkey, account_keychain) = keychain;
        let start = self
            .tx_graph
            .index
            .last_revealed_index(keychain)
            .map_or(0, |last| last + 1);
        (start..)
            .map_while(NormalIndex::new)
            .find(|&index| {
                let spk = self.spk_at(
                    master_appkey,
                    BitcoinBip32Path {
                        account_keychain,
                        index,
                    },
                );
                !skip(index.to_u32(), &spk) && !taken.contains(&spk)
            })
            .ok_or(anyhow!("every address of this keychain has been used"))
    }

    /// Reveal each keychain through its target index and save the new frontiers, so the chain
    /// source watches them and nothing later hands those indices out as new. A target at or
    /// below its frontier changes nothing.
    pub(super) fn reveal_to(&mut self, targets: BTreeMap<KeychainId, u32>) -> Result<()> {
        let mut db = self.db.lock().unwrap();
        self.tx_graph.mutate(&mut db, |tx_graph| {
            Ok(((), tx_graph.index.reveal_to_target_multi(&targets)))
        })?;
        drop(db);
        // The new frontier can be past the window the chain source watches.
        self.resync_monitoring(HashMap::new());
        Ok(())
    }

    /// Whether some transaction in the graph pays `spk`: what "used" means, and what
    /// [`AddressInfo::used`] reports. It asks what was paid instead of reading bdk's per-index
    /// flag, which misses a payment stored before its script was derived and calls every
    /// underived index used. Any stored transaction counts, confirmed or not, replaced or not.
    pub fn is_paid(&self, spk: &bitcoin::Script) -> bool {
        self.tx_graph
            .graph()
            .all_txouts()
            .any(|(_, txout)| txout.script_pubkey.as_script() == spk)
    }

    /// Every script a transaction in the graph pays, for checking many at once.
    pub(super) fn paid_spks(&self) -> HashSet<ScriptBuf> {
        self.tx_graph
            .graph()
            .all_txouts()
            .map(|(_, txout)| txout.script_pubkey.clone())
            .collect()
    }

    /// Every script that must not be handed out or paid by a new transaction: those the graph
    /// pays, retired ones, those a broadcast under way pays, and those `in_flight` pays — the
    /// coordinator's signing sessions, which the caller supplies because the wallet cannot see
    /// them. Built in one pass so a caller checking many scripts pays for the graph once.
    pub fn taken_spks(&self, in_flight: &[bitcoin::Transaction]) -> HashSet<ScriptBuf> {
        let mut taken = self.held_spks(in_flight);
        taken.extend(self.paid_spks());
        taken
    }

    /// The scripts [`Self::taken_spks`] holds back although no transaction in the graph pays
    /// them.
    fn held_spks(&self, in_flight: &[bitcoin::Transaction]) -> HashSet<ScriptBuf> {
        let mut held = self.retired.spks().cloned().collect::<HashSet<_>>();
        held.extend(
            in_flight
                .iter()
                .chain(self.broadcasting.values())
                .flat_map(|tx| tx.output.iter().map(|txout| txout.script_pubkey.clone())),
        );
        held
    }

    /// Whether `spk` is taken (see [`Self::taken_spks`]), for checking one script.
    pub fn is_taken(&self, spk: &ScriptBuf, in_flight: &[bitcoin::Transaction]) -> bool {
        self.retired.contains(spk)
            || in_flight
                .iter()
                .chain(self.broadcasting.values())
                .any(|tx| tx.output.iter().any(|txout| txout.script_pubkey == *spk))
            || self.is_paid(spk)
    }

    /// Whether `spk` is an address of any key this wallet has indexed, either keychain.
    pub fn is_own_spk(&self, spk: &bitcoin::Script) -> bool {
        self.tx_graph.index.index_of_spk(spk.to_owned()).is_some()
    }

    /// Whether `spk` is an address of ours, of any key and either keychain, that a transaction
    /// in the graph already pays. Paying it again would reuse it.
    pub fn is_used_own_spk(&self, spk: &bitcoin::Script) -> bool {
        self.is_own_spk(spk) && self.is_paid(spk)
    }

    /// Never hand out or pay any of `spks` again, across restarts, although no transaction in the
    /// graph pays them. `by` is the transaction that pays them if one does: sending that same
    /// transaction again is not reuse. Saved before it takes effect, so a failure changes
    /// nothing and the caller may retry.
    pub fn retire(
        &mut self,
        spks: impl IntoIterator<Item = ScriptBuf>,
        by: Option<Txid>,
    ) -> Result<()> {
        let mut db = self.db.lock().unwrap();
        self.retired.retire(&mut db, spks, by)
    }

    pub fn address_info_for_path(
        &mut self,
        master_appkey: MasterAppkey,
        path: BitcoinBip32Path,
    ) -> AddressInfo {
        self.lazily_initialize_key(master_appkey);
        self.address_info(master_appkey, path)
    }

    /// The address at `path`, for the address lookup that found it. One past the frontier was
    /// never handed out by this app, yet the user holds it, so it reached them some other way:
    /// it is retired, so Receive never offers it, and the frontier stays where it is.
    pub fn address_found_by_lookup(
        &mut self,
        master_appkey: MasterAppkey,
        path: BitcoinBip32Path,
    ) -> Result<AddressInfo> {
        self.lazily_initialize_key(master_appkey);
        let keychain = (master_appkey, path.account_keychain);
        if Some(path.index.to_u32()) > self.tx_graph.index.last_revealed_index(keychain) {
            let spk = self.spk_at(master_appkey, path);
            self.retire([spk], None)?;
        }
        Ok(self.address_info(master_appkey, path))
    }

    pub(super) fn master_appkeys(&self) -> BTreeSet<MasterAppkey> {
        self.tx_graph
            .index
            .keychains()
            .map(|((master_appkey, _), _)| master_appkey)
            .collect()
    }

    pub fn list_transactions(&mut self, master_appkey: MasterAppkey) -> Vec<Transaction> {
        self.lazily_initialize_key(master_appkey);
        let chain_tip = self.chain.tip();
        let chain_tip_height = chain_tip.height();
        // bdk's canonical order is topological (spend-depth), not by time, so reverse it to
        // get child-before-parent, then sort newest-first by chain position (pending first,
        // then confirmed by height). Stable sort keeps the child-before-parent tiebreak.
        let mut canonical = self
            .tx_graph
            .graph()
            .list_ordered_canonical_txs(
                self.chain.as_ref(),
                chain_tip.block_id(),
                CanonicalizationParams::default(),
            )
            .collect::<Vec<_>>();
        canonical.reverse();
        canonical.sort_by_key(|tx| std::cmp::Reverse(tx.chain_position));
        canonical
            .into_iter()
            .filter_map(|canonical_tx| {
                let inner = canonical_tx.tx_node.tx.clone();
                let txid = canonical_tx.tx_node.txid;
                let confirmation_time = match canonical_tx.chain_position {
                    ChainPosition::Confirmed { anchor, .. } => Some(ConfirmationTime {
                        height: anchor.block_id.height,
                        time: anchor.confirmation_time,
                    }),
                    _ => None,
                };
                let confirmations = confirmation_time.as_ref().map_or(0, |confirmation| {
                    confirmation.confirmations_at_tip(chain_tip_height)
                });
                let first_seen = canonical_tx.tx_node.first_seen;
                let last_seen = canonical_tx.tx_node.last_seen;
                let prevouts =
                    self.get_prevouts(inner.input.iter().map(|txin| txin.previous_output));
                let is_mine = inner
                    .output
                    .iter()
                    .chain(prevouts.values())
                    .filter_map(|txout| {
                        let spk = txout.script_pubkey.clone();
                        Some((spk.clone(), self.spk_path(master_appkey, spk)?))
                    })
                    .collect::<HashMap<ScriptBuf, BitcoinBip32Path>>();
                if is_mine.is_empty() {
                    None
                } else {
                    Some(Transaction {
                        inner,
                        txid,
                        confirmation_time,
                        confirmations,
                        first_seen,
                        last_seen,
                        prevouts,
                        is_mine,
                    })
                }
            })
            .collect()
    }

    pub fn apply_update(
        &mut self,
        update: bdk_electrum_streaming::Update<KeychainId>,
    ) -> Result<bool> {
        let mut db = self.db.lock().unwrap();
        let changed = self
            .tx_graph
            .multi(&mut self.chain)
            .mutate(&mut db, |tx_graph, chain| {
                let chain_changeset = match update.chain_update {
                    Some(update) => chain.apply_update(update)?,
                    None => local_chain::ChangeSet::default(),
                };
                let indexer_changeset = tx_graph
                    .index
                    .reveal_to_target_multi(&update.last_active_indices);
                let mut changeset = tx_graph.apply_update(update.tx_update);
                changeset.indexer.merge(indexer_changeset);
                let changed = !(chain_changeset.is_empty() && changeset.is_empty());
                Ok((changed, (changeset, chain_changeset)))
            })?;
        drop(db);
        // A frontier can only move by revealing, which lands in the changeset, so `changed` covers
        // every case worth signalling.
        if changed {
            self.resync_monitoring(HashMap::new());
        }
        Ok(changed)
    }

    pub fn reconnect(&mut self) {
        self.chain_client.reconnect()
    }

    pub fn calculate_avaliable_value(
        &mut self,
        master_appkey: MasterAppkey,
        target_addresses: impl IntoIterator<Item = bitcoin::Address>,
        feerate: f32,
        max_inputs: Option<usize>,
    ) -> i64 {
        self.lazily_initialize_key(master_appkey);
        use bdk_coin_select::{
            Candidate, Drain, FeeRate, Target, TargetFee, TargetOutputs, TR_KEYSPEND_TXIN_WEIGHT,
            TXOUT_BASE_WEIGHT,
        };

        let feerate = FeeRate::from_sat_per_vb(feerate);
        let target = Target {
            fee: TargetFee::from_feerate(feerate),
            outputs: TargetOutputs::fund_outputs(
                target_addresses
                    .into_iter()
                    .map(|addr| (TXOUT_BASE_WEIGHT + addr.script_pubkey().len() as u64 * 4, 0)),
            ),
        };
        let candidates = self
            .tx_graph
            .graph()
            .filter_chain_unspents(
                self.chain.as_ref(),
                self.chain.tip().block_id(),
                CanonicalizationParams::default(),
                self.tx_graph
                    .index
                    .keychain_outpoints_in_range(Self::key_index_range(master_appkey)),
            )
            .map(|(_path, utxo)| Candidate {
                input_count: 1,
                value: utxo.txout.value.to_sat(),
                weight: TR_KEYSPEND_TXIN_WEIGHT,
                is_segwit: true,
            })
            .collect::<Vec<_>>();

        let cs = super::coin_select::select_spendable(&candidates, feerate, max_inputs);
        cs.excess(target, Drain::NONE)
    }

    pub(super) fn key_index_range(
        master_appkey: MasterAppkey,
    ) -> impl RangeBounds<(MasterAppkey, BitcoinAccountKeychain)> {
        (master_appkey, BitcoinAccountKeychain::external())
            ..=(master_appkey, BitcoinAccountKeychain::internal())
    }

    pub fn fee(&self, tx: &bitcoin::Transaction) -> Result<u64> {
        let fee = self.tx_graph.graph().calculate_fee(tx)?;
        Ok(fee.to_sat())
    }

    pub fn broadcast_success(&mut self, tx: bitcoin::Transaction) {
        // We do our best here, if it fails to persist we should recover from this eventually
        let res = self
            .tx_graph
            .mutate(&mut *self.db.lock().unwrap(), |tx_graph| {
                let mut changeset = tx_graph.insert_seen_at(
                    tx.compute_txid(),
                    std::time::SystemTime::now()
                        .duration_since(std::time::UNIX_EPOCH)
                        .unwrap()
                        .as_secs(),
                );
                changeset.merge(tx_graph.insert_tx(tx));
                Ok(((), changeset))
            });

        if let Err(e) = res {
            event!(
                Level::ERROR,
                error = e.to_string(),
                "failed to persist broadcast"
            );
        }
    }
}

pub use frostsnap_core::psbt::PsbtValidationError;

#[derive(Clone, Debug)]
pub struct AddressInfo {
    pub index: u32,
    pub address: bitcoin::Address,
    pub external: bool,
    /// A transaction in the wallet pays it.
    pub used: bool,
    /// It must not be handed out or paid: it is used, retired, or paid by a transaction being
    /// signed or broadcast.
    pub taken: bool,
    pub revealed: bool,
    pub derivation_path: Vec<u32>,
}

#[derive(Clone, Debug)]
pub struct Transaction {
    pub inner: Arc<bitcoin::Transaction>,
    pub txid: Txid,

    pub confirmation_time: Option<ConfirmationTime>,
    /// Confirmations against the same chain snapshot that canonicalized this transaction.
    pub confirmations: u32,
    pub first_seen: Option<u64>,
    pub last_seen: Option<u64>,

    pub prevouts: HashMap<OutPoint, TxOut>,
    pub is_mine: HashMap<ScriptBuf, BitcoinBip32Path>,
}

#[derive(Clone, Debug)]
pub struct ConfirmationTime {
    pub height: u32,
    pub time: u64,
}

impl ConfirmationTime {
    fn confirmations_at_tip(&self, chain_tip_height: u32) -> u32 {
        chain_tip_height
            .checked_sub(self.height)
            .map_or(0, |depth| depth + 1)
    }
}

#[cfg(test)]
mod test {
    use super::*;
    use crate::bitcoin::send::test::chain_client;
    use bdk_chain::TxUpdate;
    use bitcoin::key::{Secp256k1, TweakedPublicKey};
    use bitcoin::{hashes::Hash, Amount, TxIn};
    use frostsnap_core::{schnorr_fun::fun::Point, tweak::AppTweak};

    #[test]
    fn a_pending_transaction_keeps_its_first_seen_and_owned_keychains() {
        let network = bitcoin::Network::Bitcoin;
        let db = Arc::new(Mutex::new(rusqlite::Connection::open_in_memory().unwrap()));
        let (client, _handler) = chain_client(&db);
        let master_appkey =
            MasterAppkey::derive_from_rootkey(Point::random(&mut rand::thread_rng()));
        let mut wallet = CoordSuperWallet::load_or_init(db, network, client).unwrap();
        wallet.list_addresses(master_appkey);

        let receive = BitcoinBip32Path::external(NormalIndex::new(3).unwrap());
        let change = BitcoinBip32Path::internal(NormalIndex::new(3).unwrap());
        let tx = bitcoin::Transaction {
            version: bitcoin::transaction::Version::TWO,
            lock_time: bitcoin::absolute::LockTime::ZERO,
            input: vec![TxIn {
                previous_output: OutPoint::new(Txid::from_byte_array([7; 32]), 0),
                ..Default::default()
            }],
            output: [receive, change]
                .map(|path| TxOut {
                    value: Amount::from_sat(10_000),
                    script_pubkey: crate::bitcoin::peek_spk(master_appkey, path),
                })
                .to_vec(),
        };
        let txid = tx.compute_txid();

        for seen_at in [1_000, 2_000] {
            let mut tx_update = TxUpdate::default();
            tx_update.txs = vec![Arc::new(tx.clone())];
            tx_update.seen_ats = [(txid, seen_at)].into();
            wallet
                .apply_update(bdk_electrum_streaming::Update {
                    tx_update,
                    last_active_indices: Default::default(),
                    chain_update: None,
                })
                .unwrap();
        }

        let listed = wallet.list_transactions(master_appkey);
        let listed = listed.iter().find(|t| t.txid == txid).unwrap();
        assert_eq!(listed.first_seen, Some(1_000));
        assert_eq!(listed.last_seen, Some(2_000));
        assert_eq!(
            listed.is_mine.get(&tx.output[0].script_pubkey),
            Some(&receive)
        );
        assert_eq!(
            listed.is_mine.get(&tx.output[1].script_pubkey),
            Some(&change),
            "change at the same index is told apart by its keychain"
        );
    }

    fn new_wallet(
        db: &Arc<Mutex<rusqlite::Connection>>,
    ) -> (
        CoordSuperWallet,
        crate::bitcoin::chain_sync::ConnectionHandler,
    ) {
        let (client, handler) = chain_client(db);
        let wallet =
            CoordSuperWallet::load_or_init(db.clone(), bitcoin::Network::Bitcoin, client).unwrap();
        (wallet, handler)
    }

    /// An unconfirmed payment to receive address `index`, the way a sync delivers one.
    fn pay_receive_address(wallet: &mut CoordSuperWallet, master_appkey: MasterAppkey, index: u32) {
        let tx = bitcoin::Transaction {
            version: bitcoin::transaction::Version::TWO,
            lock_time: bitcoin::absolute::LockTime::ZERO,
            input: vec![TxIn {
                previous_output: OutPoint::new(Txid::from_byte_array([index as u8; 32]), 0),
                ..Default::default()
            }],
            output: vec![TxOut {
                value: Amount::from_sat(10_000),
                script_pubkey: crate::bitcoin::peek_spk(
                    master_appkey,
                    BitcoinBip32Path::external(NormalIndex::new(index).unwrap()),
                ),
            }],
        };
        let mut tx_update = TxUpdate::default();
        tx_update.seen_ats = [(tx.compute_txid(), 1_000)].into();
        tx_update.txs = vec![Arc::new(tx)];
        wallet
            .apply_update(bdk_electrum_streaming::Update {
                tx_update,
                last_active_indices: Default::default(),
                chain_update: None,
            })
            .unwrap();
    }

    /// Closing and reopening the receive screen must never show an address twice, and neither
    /// may restarting the app in between.
    #[test]
    fn a_shared_address_is_never_shared_again() {
        let db = Arc::new(Mutex::new(rusqlite::Connection::open_in_memory().unwrap()));
        let master_appkey =
            MasterAppkey::derive_from_rootkey(Point::random(&mut rand::thread_rng()));
        let (mut wallet, _handler) = new_wallet(&db);

        let first = wallet.share_next_address(master_appkey, &[]).unwrap();
        let second = wallet.share_next_address(master_appkey, &[]).unwrap();
        assert_eq!((first.index, second.index), (0, 1));
        assert!(second.revealed && !second.used);
        assert_eq!(
            wallet
                .list_addresses(master_appkey)
                .iter()
                .map(|a| a.index)
                .collect::<Vec<_>>(),
            vec![1, 0],
            "the history lists what was handed out and nothing more"
        );

        drop(wallet);
        let (mut reloaded, _handler) = new_wallet(&db);
        assert_eq!(
            reloaded
                .share_next_address(master_appkey, &[])
                .unwrap()
                .index,
            2
        );
    }

    #[test]
    fn a_shared_address_is_never_one_already_paid() {
        let db = Arc::new(Mutex::new(rusqlite::Connection::open_in_memory().unwrap()));
        let master_appkey =
            MasterAppkey::derive_from_rootkey(Point::random(&mut rand::thread_rng()));
        let (mut wallet, _handler) = new_wallet(&db);
        wallet.list_addresses(master_appkey);

        // A payment to an address nobody was shown yet, as when another wallet on the same key
        // handed it out.
        pay_receive_address(&mut wallet, master_appkey, 0);
        let shared = wallet.share_next_address(master_appkey, &[]).unwrap();
        assert_eq!(shared.index, 1);
        assert!(!shared.used);
    }

    /// bdk does not rescan what it stores when it derives further, so a payment that arrived
    /// before its script was derived is invisible to its per-index flag. Receive must still
    /// never hand that address out.
    #[test]
    fn a_payment_stored_before_its_address_was_derived_is_never_shared() {
        let db = Arc::new(Mutex::new(rusqlite::Connection::open_in_memory().unwrap()));
        let master_appkey =
            MasterAppkey::derive_from_rootkey(Point::random(&mut rand::thread_rng()));
        let (client, _handler) = chain_client(&db);
        let mut wallet =
            CoordSuperWallet::load_or_init_with_lookahead(db, bitcoin::Network::Bitcoin, client, 2)
                .unwrap();
        wallet.list_addresses(master_appkey);

        pay_receive_address(&mut wallet, master_appkey, 3);
        for expected in 0..3 {
            assert_eq!(
                wallet.share_next_address(master_appkey, &[]).unwrap().index,
                expected
            );
        }
        assert!(wallet.address(master_appkey, 3).unwrap().used);
        assert_eq!(
            wallet.peek_next_address(master_appkey, &[]).unwrap().index,
            4
        );
        assert_eq!(
            wallet.share_next_address(master_appkey, &[]).unwrap().index,
            4
        );
    }

    /// The user holds an address the lookup found past the frontier, so Receive must never offer
    /// it, not even after a restart. Nothing is revealed for it.
    #[test]
    fn an_address_found_by_lookup_is_never_handed_out() {
        let db = Arc::new(Mutex::new(rusqlite::Connection::open_in_memory().unwrap()));
        let master_appkey =
            MasterAppkey::derive_from_rootkey(Point::random(&mut rand::thread_rng()));
        let (mut wallet, _handler) = new_wallet(&db);

        let found = wallet
            .address_found_by_lookup(master_appkey, BitcoinBip32Path::external(NormalIndex::ZERO))
            .unwrap();
        assert!(found.revealed && found.taken && !found.used);
        let external = (master_appkey, BitcoinAccountKeychain::external());
        assert_eq!(wallet.tx_graph.index.last_revealed_index(external), None);
        assert_eq!(
            wallet.peek_next_address(master_appkey, &[]).unwrap().index,
            1
        );

        drop(wallet);
        let (mut reloaded, _handler) = new_wallet(&db);
        assert_eq!(
            reloaded
                .share_next_address(master_appkey, &[])
                .unwrap()
                .index,
            1
        );
    }

    /// Indexing a key at load can find a payment and need to save the frontier it reveals. A
    /// database that refuses the write must not take the app down: the key is indexed in memory
    /// and the failure is returned for the caller to log.
    #[test]
    fn a_key_whose_frontier_cannot_be_saved_is_still_indexed() {
        let db = Arc::new(Mutex::new(rusqlite::Connection::open_in_memory().unwrap()));
        let master_appkey =
            MasterAppkey::derive_from_rootkey(Point::random(&mut rand::thread_rng()));
        let (client, _handler) = chain_client(&db);
        let mut narrow = CoordSuperWallet::load_or_init_with_lookahead(
            db.clone(),
            bitcoin::Network::Bitcoin,
            client,
            2,
        )
        .unwrap();
        narrow.list_addresses(master_appkey);
        pay_receive_address(&mut narrow, master_appkey, 5);
        drop(narrow);

        let (mut wider, _handler) = new_wallet(&db);
        db.lock()
            .unwrap()
            .pragma_update(None, "query_only", true)
            .unwrap();
        assert!(wider.initialize_keys([master_appkey]).is_err());
        let paid = crate::bitcoin::peek_spk(
            master_appkey,
            BitcoinBip32Path::external(NormalIndex::new(5).unwrap()),
        );
        assert!(wider.is_own_spk(&paid), "indexed all the same");
    }

    /// Looking at the next address must not spend it: a screen that only shows it can be
    /// opened and closed any number of times without leaving a gap.
    #[test]
    fn peeking_at_the_next_address_reveals_nothing() {
        let db = Arc::new(Mutex::new(rusqlite::Connection::open_in_memory().unwrap()));
        let master_appkey =
            MasterAppkey::derive_from_rootkey(Point::random(&mut rand::thread_rng()));
        let (mut wallet, _handler) = new_wallet(&db);

        for _ in 0..3 {
            let peeked = wallet.peek_next_address(master_appkey, &[]).unwrap();
            assert_eq!(peeked.index, 0);
            assert!(!peeked.revealed);
        }
        assert!(wallet.list_addresses(master_appkey).is_empty());

        drop(wallet);
        let (mut reloaded, _handler) = new_wallet(&db);
        assert_eq!(
            reloaded
                .peek_next_address(master_appkey, &[])
                .unwrap()
                .index,
            0
        );
        let shared = reloaded.share_next_address(master_appkey, &[]).unwrap();
        assert_eq!(shared.index, 0);
        assert!(shared.revealed);
        assert_eq!(
            reloaded
                .peek_next_address(master_appkey, &[])
                .unwrap()
                .index,
            1
        );
    }

    /// Address lookup searches farther than the wallet derives. An address nothing has paid is
    /// unused however far out it is.
    #[test]
    fn an_address_past_the_derived_window_is_not_called_used() {
        let db = Arc::new(Mutex::new(rusqlite::Connection::open_in_memory().unwrap()));
        let master_appkey =
            MasterAppkey::derive_from_rootkey(Point::random(&mut rand::thread_rng()));
        let (mut wallet, _handler) = new_wallet(&db);

        let far = wallet.address(master_appkey, 3_000).unwrap();
        assert!(!far.used && !far.revealed);
        let far_change = wallet.address_info_for_path(
            master_appkey,
            BitcoinBip32Path::internal(NormalIndex::new(3_000).unwrap()),
        );
        assert!(!far_change.used);
    }

    #[test]
    fn a_used_address_of_any_wallet_is_recognised() {
        let db = Arc::new(Mutex::new(rusqlite::Connection::open_in_memory().unwrap()));
        let ours = MasterAppkey::derive_from_rootkey(Point::random(&mut rand::thread_rng()));
        let other = MasterAppkey::derive_from_rootkey(Point::random(&mut rand::thread_rng()));
        let (mut wallet, _handler) = new_wallet(&db);
        wallet.list_addresses(ours);
        wallet.list_addresses(other);
        pay_receive_address(&mut wallet, other, 4);

        let spk = |key, index| {
            crate::bitcoin::peek_spk(
                key,
                BitcoinBip32Path::external(NormalIndex::new(index).unwrap()),
            )
        };
        assert!(wallet.is_used_own_spk(&spk(other, 4)));
        assert!(!wallet.is_used_own_spk(&spk(other, 5)));
        assert!(!wallet.is_used_own_spk(&spk(ours, 4)));
    }

    #[test]
    fn confirmation_count_is_derived_from_the_wallet_snapshot_tip() {
        let confirmation = ConfirmationTime {
            height: 100,
            time: 0,
        };

        assert_eq!(confirmation.confirmations_at_tip(100), 1);
        assert_eq!(confirmation.confirmations_at_tip(105), 6);
        assert_eq!(confirmation.confirmations_at_tip(99), 0);
    }

    #[test]
    fn wallet_descriptors_match_our_tweaking() {
        let master_appkey =
            MasterAppkey::derive_from_rootkey(Point::random(&mut rand::thread_rng()));
        let descriptors =
            CoordSuperWallet::descriptors_for_key(master_appkey, bitcoin::NetworkKind::Main);

        let (account_keychain, external_descriptor) = &descriptors[0];
        let xonly = AppTweak::Bitcoin(BitcoinBip32Path {
            account_keychain: *account_keychain,
            index: NormalIndex::new(42).unwrap(),
        })
        .derive_xonly_key(&master_appkey.to_xpub());

        let definite_descriptor = external_descriptor.at_derivation_index(42).unwrap();
        definite_descriptor
            .derived_descriptor(&Secp256k1::default())
            .unwrap()
            .to_string();

        let desc_spk = definite_descriptor.script_pubkey();

        assert_eq!(
            desc_spk,
            bitcoin::ScriptBuf::new_p2tr_tweaked(TweakedPublicKey::dangerous_assume_tweaked(
                xonly.into()
            )),
        );
    }
}
