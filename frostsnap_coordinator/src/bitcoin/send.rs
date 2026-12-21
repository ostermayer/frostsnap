//! Building a spend, as the two stages with different rights over the wallet: planning may only
//! read, committing is the single place a change address comes from. The boundary value
//! [`SendPlan`] is a finished coin selection that has reserved nothing, so a caller can plan (and
//! re-plan) as often as it likes — a fee display bound to a plan cannot move the wallet's
//! keychain indices.

use super::coin_select::{self, SelectCoinsError};
use super::wallet::{CoordSuperWallet, KeychainId};
use anyhow::{anyhow, Result};
use bdk_chain::{
    bitcoin::{self, Amount, OutPoint, ScriptBuf, TxOut},
    CanonicalizationParams,
};
use bdk_coin_select::{
    Candidate, ChangePolicy, CoinSelector, Drain, DrainWeights, FeeRate, InsufficientFunds, Target,
    TargetFee, TargetOutputs, TR_DUST_RELAY_MIN_VALUE, TR_KEYSPEND_TXIN_WEIGHT, TXOUT_BASE_WEIGHT,
};
use frostsnap_core::{
    bitcoin_transaction::{LocalSpk, PushInput, TransactionTemplate},
    tweak::{BitcoinAccountKeychain, BitcoinBip32Path, NormalIndex},
    MasterAppkey,
};
use std::collections::{BTreeMap, BTreeSet, HashSet};

/// A coin a restore with this scan window cannot reach gets force-spent by every plan. From
/// last used index p a restore derives p+1..=p+window and stalls where no history appears; 20
/// is BIP44's gap limit, the strictest convention in common use, and defending it covers every
/// wider window too (bdk's default 25 included) — whatever a 20-window crawl reaches, a wider
/// one reaches a fortiori. It must stay below the wallet's own lookahead — a coin past a bigger
/// gap never enters the UTXO set, so there is nothing to force.
const RISKY_GAP: u32 = 20;

/// A finished coin selection that has reserved nothing.
///
/// Each selected input is pinned as the keychain outpoint it came from — derivation path and
/// outpoint, its immutable identity, plus the value it carried when selected; only its
/// spendability can change. Every input is a taproot keyspend of weight
/// [`TR_KEYSPEND_TXIN_WEIGHT`], and the change output is a value without an address. The plan
/// carries the outputs it was selected FOR and the fee the selection fixed, so the fee it reports
/// is the fee the committed transaction pays. Only [`CoordSuperWallet::commit_send`] turns it into
/// something the wallet is committed to.
#[derive(Debug)]
pub struct SendPlan {
    master_appkey: MasterAppkey,
    selected: Vec<(BitcoinBip32Path, OutPoint, u64)>,
    recipients: Vec<TxOut>,
    change_value: Option<u64>,
    fee: u64,
    /// The plan is a consolidation: its one output holds everything it moves, so committing
    /// refuses a change address a restore would not find rather than move the coins out of its
    /// sight.
    requires_findable_change: bool,
}

impl SendPlan {
    /// The only way to make a plan, so what a plan means is checked once here instead of trusted
    /// at each site that reads one: the inputs it pins pay for the outputs it carries and the fee
    /// it reports, exactly.
    ///
    /// The check has teeth because the two sides come from different places. A planner derives the
    /// fee from its coin selector's own running total, while `selected` is the input set the plan
    /// will actually be committed with — so this is where the two are made to agree, and a
    /// selection that drifted from the set it priced cannot become a plan.
    fn new(
        master_appkey: MasterAppkey,
        selected: Vec<(BitcoinBip32Path, OutPoint, u64)>,
        recipients: Vec<TxOut>,
        change_value: Option<u64>,
        fee: u64,
    ) -> Result<Self> {
        let inputs: u64 = selected.iter().map(|&(_, _, value)| value).sum();
        let outputs: u64 = recipients.iter().map(|txo| txo.value.to_sat()).sum::<u64>()
            + change_value.unwrap_or(0);
        let spent = outputs
            .checked_add(fee)
            .ok_or_else(|| anyhow!("plan outputs plus fee overflow"))?;
        if inputs != spent {
            return Err(anyhow!(
                "plan does not balance: {inputs} sats of inputs against {outputs} of outputs \
                 and a {fee} sat fee"
            ));
        }
        Ok(Self {
            master_appkey,
            selected,
            recipients,
            change_value,
            fee,
            requires_findable_change: false,
        })
    }

    pub fn master_appkey(&self) -> MasterAppkey {
        self.master_appkey
    }

    pub fn change_value(&self) -> Option<u64> {
        self.change_value
    }

    pub fn fee(&self) -> u64 {
        self.fee
    }

    pub fn input_count(&self) -> usize {
        self.selected.len()
    }

    /// The total value the plan spends: the sum of the inputs it pins, as they stood when
    /// selected. Not a wallet lookup, so it is what the committed transaction consumes even if the
    /// wallet's view moves after planning.
    pub fn input_total(&self) -> u64 {
        self.selected.iter().map(|&(_, _, value)| value).sum()
    }

    /// The coins this plan spends, in selection order.
    pub fn selected_outpoints(&self) -> impl Iterator<Item = OutPoint> + '_ {
        self.selected.iter().map(|&(_, outpoint, _)| outpoint)
    }

    /// What this plan pays recipient `index`, the value the committed transaction carries.
    ///
    /// For send max this is the maximum as the selection fixed it, not as the wallet reports it
    /// now: a deposit landing after planning does not raise it. A display that re-asks the
    /// wallet "what is the max?" shows a number this plan does not pay.
    pub fn recipient_value(&self, index: usize) -> Option<u64> {
        self.recipients.get(index).map(|txo| txo.value.to_sat())
    }
}

/// Why a consolidation cannot be planned.
#[derive(Clone, Copy, Debug, PartialEq)]
pub enum ConsolidateError {
    /// Fewer coins are held than the consolidation needs, whatever the feerate.
    TooFewCoins { held: usize },
    /// Enough coins are held, but fewer than the consolidation needs are worth more than the
    /// `input_cost` sats each costs to spend at `feerate`.
    TooFewWorthMoving {
        held: usize,
        worth_moving: usize,
        input_cost: u64,
        feerate: f32,
    },
    /// The devices can sign fewer inputs than merging needs.
    InputLimitTooLow { max_inputs: usize },
    /// What the coins hold cannot pay the fee and still leave an output above dust.
    CannotPayFee { coins: usize, sum: u64, fee: u64 },
    /// Every change address a restore would find is taken, so the consolidation's one output
    /// would be out of a restore's sight.
    NoFindableChange,
}

impl ConsolidateError {
    /// Whether a different feerate could plan what this one refused.
    pub fn rate_dependent(&self) -> bool {
        match self {
            ConsolidateError::TooFewWorthMoving { .. } | ConsolidateError::CannotPayFee { .. } => {
                true
            }
            ConsolidateError::TooFewCoins { .. }
            | ConsolidateError::InputLimitTooLow { .. }
            | ConsolidateError::NoFindableChange => false,
        }
    }
}

impl core::fmt::Display for ConsolidateError {
    fn fmt(&self, f: &mut core::fmt::Formatter<'_>) -> core::fmt::Result {
        match *self {
            ConsolidateError::TooFewCoins { held: 0 } => {
                write!(f, "There are no coins to consolidate.")
            }
            ConsolidateError::TooFewCoins { .. } => write!(
                f,
                "There is only one coin, and merging one coin only pays a fee."
            ),
            ConsolidateError::TooFewWorthMoving {
                held,
                worth_moving,
                input_cost,
                feerate,
            } => {
                let cost = format!(
                    "the ~{} sat it costs to spend at {feerate} sat/vB",
                    group_digits(input_cost)
                );
                match (held, worth_moving) {
                    (1, 0) => write!(
                        f,
                        "The coin isn't worth more than {cost}. Pick a lower feerate."
                    ),
                    (_, 0) => write!(
                        f,
                        "None of the {held} coins is worth more than {cost}. Pick a lower feerate."
                    ),
                    _ => write!(
                        f,
                        "Only {worth_moving} of the {held} coins is worth more than {cost}, and \
                         merging one coin only pays a fee. Pick a lower feerate."
                    ),
                }
            }
            ConsolidateError::InputLimitTooLow { max_inputs } => write!(
                f,
                "Your devices can only sign {max_inputs} input at a time right now, and merging \
                 needs at least 2."
            ),
            ConsolidateError::CannotPayFee { coins, sum, fee } => write!(
                f,
                "The {coins} coin(s) hold {} sat, not enough to pay the {} sat fee and leave a \
                 usable output.",
                group_digits(sum),
                group_digits(fee)
            ),
            ConsolidateError::NoFindableChange => write!(
                f,
                "These coins can't be moved to where a restore finds them: every change address \
                 it checks first is taken by another transaction."
            ),
        }
    }
}

impl std::error::Error for ConsolidateError {}

/// A send that would pay an address of ours a second time. Reusing an address links every
/// payment to it on chain, so it is refused however the send was put together.
#[derive(Clone, Debug, PartialEq)]
pub struct SendToUsedAddressError {
    pub script_pubkey: bitcoin::ScriptBuf,
}

impl core::fmt::Display for SendToUsedAddressError {
    fn fmt(&self, f: &mut core::fmt::Formatter<'_>) -> core::fmt::Result {
        write!(
            f,
            "This address already received bitcoin, so Frostsnap won't pay it again. Ask for a \
             new address."
        )
    }
}

impl std::error::Error for SendToUsedAddressError {}

fn input_candidate(value: u64) -> Candidate {
    Candidate {
        input_count: 1,
        value,
        weight: TR_KEYSPEND_TXIN_WEIGHT,
        is_segwit: true,
    }
}

fn worth_moving(value: u64, rate: FeeRate) -> bool {
    input_candidate(value).effective_value(rate) > 0.0
}

fn group_digits(n: u64) -> String {
    let digits = n.to_string();
    let mut grouped = String::new();
    for (i, c) in digits.chars().enumerate() {
        if i > 0 && (digits.len() - i).is_multiple_of(3) {
            grouped.push(',');
        }
        grouped.push(c);
    }
    grouped
}

/// What a send pays.
#[derive(Clone, Debug, Default)]
pub struct SendRequest {
    /// Fixed amounts. May be empty when there is a drain.
    pub recipients: Vec<(bitcoin::Address, u64)>,
    /// Send max: everything left after `recipients` and the fee goes here, with no change back to
    /// the wallet.
    pub drain: Option<bitcoin::Address>,
}

impl CoordSuperWallet {
    /// Coin-select for a send. Reads the wallet and reserves nothing, so a display path may call
    /// this freely; only [`commit_send`](Self::commit_send) consumes the result.
    ///
    /// With `max_inputs` the plan spends at most that many coins, failing with
    /// [`SelectCoinsError::InputLimitExceeded`] when that can't reach the amount.
    pub fn plan_send(
        &mut self,
        master_appkey: MasterAppkey,
        request: SendRequest,
        feerate: f32,
        max_inputs: Option<usize>,
    ) -> Result<SendPlan> {
        self.lazily_initialize_key(master_appkey);
        // Signing sessions are the caller's to know about; recipient entry and the commit check
        // them.
        let paid = request.recipients.iter().map(|(address, _)| address);
        self.refuse_used_own_addresses(
            paid.chain(&request.drain)
                .map(|address| address.script_pubkey()),
            &[],
        )?;

        let (keychain_indices, utxos): (Vec<(KeychainId, u32)>, Vec<bdk_chain::FullTxOut<_>>) =
            self.tx_graph
                .graph()
                .filter_chain_unspents(
                    self.chain.as_ref(),
                    self.chain.tip().block_id(),
                    CanonicalizationParams::default(),
                    self.tx_graph
                        .index
                        .keychain_outpoints_in_range(Self::key_index_range(master_appkey)),
                )
                .unzip();

        let candidates = utxos
            .iter()
            .map(|utxo| Candidate {
                input_count: 1,
                value: utxo.txout.value.to_sat(),
                weight: TR_KEYSPEND_TXIN_WEIGHT,
                is_segwit: true,
            })
            .collect::<Vec<_>>();

        let feerate = FeeRate::from_sat_per_vb(feerate);
        let mut target_outputs = request
            .recipients
            .into_iter()
            .map(|(address, value)| TxOut {
                value: Amount::from_sat(value),
                script_pubkey: address.script_pubkey(),
            })
            .collect::<Vec<_>>();
        let target = Target {
            fee: TargetFee::from_feerate(feerate),
            outputs: TargetOutputs::fund_outputs(
                target_outputs
                    .iter()
                    .map(|txo| (txo.weight().to_wu(), txo.value.to_sat())),
            ),
        };
        let (cs, change_value) = match request.drain {
            Some(address) => {
                let cs = coin_select::select_spendable(&candidates, feerate, max_inputs);
                let script_pubkey = address.script_pubkey();
                // drain_value wants strictly more than min_value, and an output of exactly the
                // dust limit is standard.
                let drain_policy = ChangePolicy::min_value(
                    DrainWeights {
                        output_weight: TXOUT_BASE_WEIGHT + script_pubkey.len() as u64 * 4,
                        spend_weight: 0,
                        n_outputs: 1,
                    },
                    script_pubkey.minimal_non_dust().to_sat() - 1,
                );
                let value = match cs.drain_value(target, drain_policy) {
                    Some(value) => value,
                    None if max_inputs == Some(0) => {
                        return Err(SelectCoinsError::InputLimitExceeded { max_inputs: 0 }.into())
                    }
                    None => {
                        let excess = cs.excess(
                            target,
                            Drain {
                                weights: drain_policy.drain_weights,
                                value: 0,
                            },
                        );
                        let missing = (drain_policy.min_value as i64 + 1 - excess) as u64;
                        return Err(SelectCoinsError::InsufficientFunds(InsufficientFunds {
                            missing,
                        })
                        .into());
                    }
                };
                target_outputs.push(TxOut {
                    value: Amount::from_sat(value),
                    script_pubkey,
                });
                (cs, None)
            }
            None => {
                // we try and guess the usual feerate from the existing transactions in the graph
                // This is not a great heuristic since it doesn't focus on transactions the user has
                // sent recently.
                let long_term_feerate_guess = {
                    let feerates = self
                        .tx_graph
                        .graph()
                        .full_txs()
                        .filter_map(|tx| {
                            Some(
                                self.tx_graph.graph().calculate_fee(&tx).ok()?.to_sat() as f32
                                    / tx.weight().to_wu() as f32,
                            )
                        })
                        .collect::<Vec<_>>();

                    let mut average = feerates.iter().sum::<f32>() / feerates.len() as f32;

                    if !average.is_normal() {
                        average = 10.0;
                    }
                    FeeRate::from_sat_per_vb(average)
                };

                let change_policy = ChangePolicy::min_value_and_waste(
                    DrainWeights::TR_KEYSPEND,
                    TR_DUST_RELAY_MIN_VALUE,
                    feerate,
                    long_term_feerate_guess,
                );

                let mut cs = CoinSelector::new(&candidates);
                for position in self.gap_stranded(master_appkey, &keychain_indices) {
                    // A coin below its spend cost is the same coin `calculate_avaliable_value`
                    // leaves out of the spendable figure, so forcing it would both destroy value
                    // and set a target the selection can no longer fund.
                    if candidates[position].effective_value(feerate) > 0.0 {
                        cs.select(position);
                    }
                }
                let cs = coin_select::select_coins(
                    cs,
                    target,
                    change_policy,
                    long_term_feerate_guess,
                    max_inputs,
                )?;
                let change_value = cs.drain_value(target, change_policy);
                (cs, change_value)
            }
        };

        let selected = cs
            .selected_indices()
            .iter()
            .map(|&position| {
                let ((_, account_keychain), index) = keychain_indices[position];
                (
                    BitcoinBip32Path {
                        account_keychain,
                        index: NormalIndex::new(index)
                            .expect("bdk indexed this utxo against a spk it derived"),
                    },
                    utxos[position].outpoint,
                    utxos[position].txout.value.to_sat(),
                )
            })
            .collect();

        let recipient_value: u64 = target_outputs.iter().map(|txo| txo.value.to_sat()).sum();
        // Not saturating: a selection that does not cover its own outputs is a bug in the
        // selection, and clamping the fee to zero would hide it behind a plausible number.
        let fee = cs
            .selected_value()
            .checked_sub(recipient_value + change_value.unwrap_or(0))
            .ok_or_else(|| anyhow!("selection does not cover its outputs"))?;
        SendPlan::new(master_appkey, selected, target_outputs, change_value, fee)
    }

    /// Fail with [`SendToUsedAddressError`] if any of `spks` is an address of ours, of any key in
    /// this wallet, that is taken (see [`CoordSuperWallet::taken_spks`]) — for a new payment,
    /// which replaces nothing.
    pub fn refuse_used_own_addresses(
        &self,
        spks: impl IntoIterator<Item = bitcoin::ScriptBuf>,
        in_flight: &[bitcoin::Transaction],
    ) -> Result<(), SendToUsedAddressError> {
        // Only our own addresses are retired, and a retired one can lie past the index.
        let spks = spks
            .into_iter()
            .filter(|spk| self.retired.contains(spk) || self.is_own_spk(spk))
            .collect::<Vec<_>>();
        if spks.is_empty() {
            return Ok(());
        }
        let taken = self.taken_spks(in_flight);
        match spks.into_iter().find(|spk| taken.contains(spk)) {
            Some(script_pubkey) => Err(SendToUsedAddressError { script_pubkey }),
            None => Ok(()),
        }
    }

    /// Positions in `coins` of ones a [`RISKY_GAP`]-window restore cannot discover, found by
    /// simulating its crawl per keychain: the window starts covering the first RISKY_GAP indices,
    /// and each REACHABLE used index u extends it through u + RISKY_GAP. Reachability is
    /// transitive — history sitting above the window extends nothing, so a whole cluster above
    /// one wide gap is stranded together; measuring only the run below each coin would let
    /// unreachable history reset the gap and leave the cluster's upper coins stranded forever.
    /// "Used" is the indexer's is_used semantics — some txout was indexed there, spent or not —
    /// because spent history feeds a restore's crawl just the same.
    ///
    /// Only a send without a drain consults this: a drain (send max) already spends every coin
    /// worth spending, stranded or not, up to the cap.
    fn gap_stranded(&self, master_appkey: MasterAppkey, coins: &[(KeychainId, u32)]) -> Vec<usize> {
        let crawl = self.restore_crawl(master_appkey);
        coins
            .iter()
            .enumerate()
            .filter(|(_, (keychain, index))| {
                crawl
                    .get(keychain)
                    .is_some_and(|(_, unreachable)| unreachable.contains(index))
            })
            .map(|(position, _)| position)
            .collect()
    }

    /// The crawl [`Self::gap_stranded`] describes, per keychain of `master_appkey` that has
    /// history: the last index it derives, and the used indices past every reach.
    fn restore_crawl(
        &self,
        master_appkey: MasterAppkey,
    ) -> BTreeMap<KeychainId, (u32, BTreeSet<u32>)> {
        let mut used: BTreeMap<KeychainId, BTreeSet<u32>> = BTreeMap::new();
        for ((keychain, index), _) in self
            .tx_graph
            .index
            .keychain_outpoints_in_range(Self::key_index_range(master_appkey))
        {
            used.entry(keychain).or_default().insert(index);
        }
        used.into_iter()
            .map(|(keychain, indices)| {
                let mut unreachable = BTreeSet::new();
                let mut reach = RISKY_GAP - 1;
                for index in indices {
                    if index <= reach {
                        reach = index + RISKY_GAP;
                    } else {
                        unreachable.insert(index);
                    }
                }
                (keychain, (reach, unreachable))
            })
            .collect()
    }

    /// Fail with [`ConsolidateError::NoFindableChange`] unless a [`RISKY_GAP`]-window restore
    /// would find change at internal `index`, by the same crawl that found the coins stranded.
    fn refuse_unfindable_change(
        &self,
        master_appkey: MasterAppkey,
        index: NormalIndex,
    ) -> Result<()> {
        let internal = (master_appkey, BitcoinAccountKeychain::internal());
        let reach = self
            .restore_crawl(master_appkey)
            .get(&internal)
            .map_or(RISKY_GAP - 1, |&(reach, _)| reach);
        if index.to_u32() > reach {
            return Err(ConsolidateError::NoFindableChange.into());
        }
        Ok(())
    }
    /// How many coins the wallet holds — what the "Consolidate (n)" menu action shows and gates on
    /// (one coin into one coin is a pure fee burn). A plain count: which of them a consolidation
    /// actually spends depends on the rate the user has not picked yet.
    pub fn utxo_count(&mut self, master_appkey: MasterAppkey) -> usize {
        self.all_unspent(master_appkey).len()
    }

    /// Resolve a plan's outpoints into the identities it pins: derivation path and the value each
    /// carries right now. Every one must still be an unspent coin of this key, since a plan can
    /// outlive a sync that spends one of its coins.
    fn owned_unspent(
        &mut self,
        master_appkey: MasterAppkey,
        outpoints: impl IntoIterator<Item = OutPoint>,
    ) -> Result<Vec<(BitcoinBip32Path, OutPoint, u64)>> {
        let held: BTreeMap<OutPoint, (BitcoinBip32Path, u64)> = self
            .all_unspent(master_appkey)
            .into_iter()
            .map(|(path, outpoint, value)| (outpoint, (path, value)))
            .collect();
        outpoints
            .into_iter()
            .map(|outpoint| {
                let &(path, value) = held
                    .get(&outpoint)
                    .ok_or_else(|| anyhow!("{outpoint} is not an unspent coin of this wallet"))?;
                Ok((path, outpoint, value))
            })
            .collect()
    }

    /// Every unspent coin, as consolidation identities.
    fn all_unspent(
        &mut self,
        master_appkey: MasterAppkey,
    ) -> Vec<(BitcoinBip32Path, OutPoint, u64)> {
        self.lazily_initialize_key(master_appkey);
        self.tx_graph
            .graph()
            .filter_chain_unspents(
                self.chain.as_ref(),
                self.chain.tip().block_id(),
                CanonicalizationParams::default(),
                self.tx_graph
                    .index
                    .keychain_outpoints_in_range(Self::key_index_range(master_appkey)),
            )
            .map(|(((_, account_keychain), index), utxo)| {
                (
                    BitcoinBip32Path {
                        account_keychain,
                        index: NormalIndex::new(index).expect("bdk never derives a hardened index"),
                    },
                    utxo.outpoint,
                    utxo.txout.value.to_sat(),
                )
            })
            .collect()
    }

    /// The coins a [`RISKY_GAP`]-window restore cannot reach, found the way
    /// [`Self::gap_stranded`] finds them: what the nudge counts and the rescue moves, from one
    /// source, so the remedy always clears the nudge of every coin it is worth moving.
    fn gap_stranded_coins(
        &mut self,
        master_appkey: MasterAppkey,
    ) -> Vec<(BitcoinBip32Path, OutPoint, u64)> {
        self.lazily_initialize_key(master_appkey);
        let (keychain_indices, utxos): (Vec<(KeychainId, u32)>, Vec<bdk_chain::FullTxOut<_>>) =
            self.tx_graph
                .graph()
                .filter_chain_unspents(
                    self.chain.as_ref(),
                    self.chain.tip().block_id(),
                    CanonicalizationParams::default(),
                    self.tx_graph
                        .index
                        .keychain_outpoints_in_range(Self::key_index_range(master_appkey)),
                )
                .unzip();
        self.gap_stranded(master_appkey, &keychain_indices)
            .into_iter()
            .map(|position| {
                let ((_, account_keychain), index) = keychain_indices[position];
                (
                    BitcoinBip32Path {
                        account_keychain,
                        index: NormalIndex::new(index).expect("bdk never derives a hardened index"),
                    },
                    utxos[position].outpoint,
                    utxos[position].txout.value.to_sat(),
                )
            })
            .collect()
    }

    /// How many coins a `RISKY_GAP`-window restore could not discover and would be worth
    /// rescuing at `feerate`, and their total value in sats — what the consolidation nudge shows,
    /// and whether it appears at all.
    ///
    /// `feerate` here is a high-water mark rather than a price: nothing is being spent, and the
    /// caller is asking whether a coin's rescue would be worth paying for at an ordinary rate. It
    /// does not constrain what [`Self::plan_consolidate_stranded`] later moves, which answers the
    /// same question at the rate the user actually picked.
    pub fn gap_stranded_value(&mut self, master_appkey: MasterAppkey, feerate: f32) -> (u64, u64) {
        let rate = FeeRate::from_sat_per_vb(feerate);
        self.gap_stranded_coins(master_appkey)
            .iter()
            .filter(|&&(_, _, value)| worth_moving(value, rate))
            .fold((0, 0), |(count, sats), (_, _, value)| {
                (count + 1, sats + value)
            })
    }

    /// Plan merging every coin worth moving at `feerate` into one change output.
    ///
    /// Refuses when that would be one coin into one coin, which only pays a fee.
    pub fn plan_consolidate_wallet(
        &mut self,
        master_appkey: MasterAppkey,
        feerate: f32,
        max_inputs: Option<usize>,
        in_flight: &[bitcoin::Transaction],
    ) -> Result<SendPlan> {
        let coins = self.all_unspent(master_appkey);
        self.plan_consolidation(master_appkey, coins, feerate, max_inputs, 2, in_flight)
    }

    /// Plan moving every stranded coin worth moving at `feerate` to a change address a restore
    /// can reach. A single coin is enough, since moving it is the point.
    pub fn plan_consolidate_stranded(
        &mut self,
        master_appkey: MasterAppkey,
        feerate: f32,
        max_inputs: Option<usize>,
        in_flight: &[bitcoin::Transaction],
    ) -> Result<SendPlan> {
        let coins = self.gap_stranded_coins(master_appkey);
        self.plan_consolidation(master_appkey, coins, feerate, max_inputs, 1, in_flight)
    }

    /// Every one of `coins` worth more than it costs to spend at `feerate` goes in, the largest
    /// `max_inputs` of them with a cap, and one change output, allocated by
    /// [`Self::commit_send`] like any other, comes back. There is no recipient. Refused when no
    /// change address a restore would find is free of the graph, the retired set and
    /// `in_flight`: that one output holds everything moved.
    ///
    /// A coin below its own spend cost is left where it is, because moving it destroys value and
    /// forfeits spending it later at a rate where it does pay. That is the same coin
    /// [`Self::plan_send`] declines to force and [`Self::calculate_avaliable_value`] leaves out of
    /// the spendable figure.
    fn plan_consolidation(
        &mut self,
        master_appkey: MasterAppkey,
        coins: Vec<(BitcoinBip32Path, OutPoint, u64)>,
        feerate: f32,
        max_inputs: Option<usize>,
        min_inputs: usize,
        in_flight: &[bitcoin::Transaction],
    ) -> Result<SendPlan> {
        let rate = FeeRate::from_sat_per_vb(feerate);
        let min_inputs = min_inputs.max(1);
        let held = coins.len();
        // Refusals no feerate lifts come first, so none is reported as the feerate's.
        if held < min_inputs {
            return Err(ConsolidateError::TooFewCoins { held }.into());
        }
        match max_inputs {
            Some(0) => return Err(SelectCoinsError::InputLimitExceeded { max_inputs: 0 }.into()),
            Some(max_inputs) if max_inputs < min_inputs => {
                return Err(ConsolidateError::InputLimitTooLow { max_inputs }.into())
            }
            _ => {}
        }
        let coins = coins
            .into_iter()
            .filter(|&(_, _, value)| worth_moving(value, rate))
            .collect::<Vec<_>>();
        if coins.len() < min_inputs {
            return Err(ConsolidateError::TooFewWorthMoving {
                held,
                worth_moving: coins.len(),
                input_cost: input_candidate(0).implied_fee(rate).ceil() as u64,
                feerate,
            }
            .into());
        }

        let candidates = coins
            .iter()
            .map(|&(_, _, value)| input_candidate(value))
            .collect::<Vec<_>>();
        let mut cs = coin_select::largest_first(&candidates);
        match max_inputs {
            Some(max_inputs) => {
                for _ in 0..max_inputs {
                    cs.select_next();
                }
            }
            None => cs.select_all(),
        }
        let coins = cs.apply_selection(&coins).cloned().collect::<Vec<_>>();
        let target = Target {
            fee: TargetFee::from_feerate(rate),
            outputs: TargetOutputs::fund_outputs([]),
        };
        let fee = cs.implied_fee(target, DrainWeights::TR_KEYSPEND);
        let sum = cs.selected_value();
        let change_value = sum
            .checked_sub(fee)
            .filter(|value| *value >= TR_DUST_RELAY_MIN_VALUE)
            .ok_or(ConsolidateError::CannotPayFee {
                coins: coins.len(),
                sum,
                fee,
            })?;

        let mut plan = SendPlan::new(master_appkey, coins, vec![], Some(change_value), fee)?;
        plan.requires_findable_change = true;
        // Said here, where the user picks a rate. The commit asks again: a signing session can
        // take the address in between.
        let change = self.change_index(master_appkey, &self.taken_spks(in_flight), |_| false)?;
        self.refuse_unfindable_change(master_appkey, change)?;
        Ok(plan)
    }

    /// Turn a [`SendPlan`] into a signable template. This is the wallet's single change-address
    /// allocation point: the lowest revealed internal index that is not taken (see
    /// [`CoordSuperWallet::taken_spks`]) and that the transaction does not also pay as a
    /// recipient, else the first such index past the frontier, revealed once the commit is
    /// sound so the wallet knows the address it pays. Nothing else is revealed or stored: a
    /// recipient of ours keeps its frontier, and a commit nobody signs leaves at most a revealed
    /// change index the next commit takes again. Once signing starts, the transaction is in
    /// `in_flight` — the coordinator's signing sessions, active and finished, every output of
    /// them — until it is broadcast into the graph or forgotten into the retired set. A
    /// consolidation is refused when no change address a restore would find is free.
    ///
    /// The plan pinned its inputs' immutable identities, so committing re-canonicalizes only
    /// the plan's own outpoints to re-check the one mutable fact: each must still be unspent —
    /// a plan can outlive a sync that spends one of its coins. A recipient of ours is checked
    /// again for the same reason: a payment or a signing session that reached it after planning
    /// makes paying it reuse. The plan is dead then; the caller builds a new one.
    pub fn commit_send(
        &mut self,
        plan: &SendPlan,
        in_flight: &[bitcoin::Transaction],
    ) -> Result<TransactionTemplate> {
        self.lazily_initialize_key(plan.master_appkey);

        self.owned_unspent(plan.master_appkey, plan.selected_outpoints())
            .map_err(|err| anyhow!("a planned input is no longer spendable: {err}"))?;

        let mut template = TransactionTemplate::new();
        let mut change = None;

        for &(bip32_path, outpoint, _) in &plan.selected {
            let prev_tx = self
                .tx_graph
                .graph()
                .get_tx(outpoint.txid)
                .expect("unspent output implies its tx is in the graph");
            template
                .push_owned_input(
                    PushInput::spend_tx_output(prev_tx.as_ref(), outpoint.vout),
                    LocalSpk {
                        master_appkey: plan.master_appkey,
                        bip32_path,
                    },
                )
                .expect("must be able to add input");
        }

        if let Some(value) = plan.change_value {
            let taken = self.taken_spks(in_flight);
            let index = self.change_index(plan.master_appkey, &taken, |spk| {
                plan.recipients
                    .iter()
                    .any(|txo| txo.script_pubkey.as_script() == spk)
            })?;
            if plan.requires_findable_change {
                self.refuse_unfindable_change(plan.master_appkey, index)?;
            }
            change = Some(index);

            template.push_owned_output(
                Amount::from_sat(value),
                LocalSpk {
                    master_appkey: plan.master_appkey,
                    bip32_path: BitcoinBip32Path {
                        account_keychain: BitcoinAccountKeychain::internal(),
                        index,
                    },
                },
            );
        }

        for txo in &plan.recipients {
            // A recipient can be an address of our own: pasting one is how a user moves coins
            // between their own wallets. Claim it here or the signing device has nothing to name
            // it by, and the user is asked to approve a bare address the app already told them
            // was theirs. Checked because the device derives a claimed output's script from the
            // path rather than reading it here, so a path that did not reproduce this script
            // would move the payment to a different address of ours.
            match self.spk_path(plan.master_appkey, txo.script_pubkey.clone()) {
                Some(bip32_path) => template
                    .push_owned_output_checked(
                        txo,
                        LocalSpk {
                            master_appkey: plan.master_appkey,
                            bip32_path,
                        },
                    )
                    .expect("spk_path resolved this path from this very script"),
                None => template.push_foreign_output(txo.clone()),
            }
        }

        self.refuse_reuse_by(
            &template.to_rust_bitcoin_tx(),
            &claimed_own_spks(&template),
            in_flight,
        )?;
        // The wallet must know the change address before the template leaves here, or once it
        // is paid the change is not counted, not spendable, and not watched for. Revealed only
        // now, so a refused commit allocates nothing; the next commit takes it again if nothing
        // signs this one.
        if let Some(index) = change {
            let internal = (plan.master_appkey, BitcoinAccountKeychain::internal());
            if Some(index.to_u32()) > self.tx_graph.index.last_revealed_index(internal) {
                self.reveal_to([(internal, index.to_u32())].into())?;
            }
        }
        Ok(template)
    }

    /// The change index for a new transaction: the lowest revealed one whose script is not in
    /// `taken` and that `pays` does not rule out, else the first such index past the frontier.
    /// Choosing reveals nothing; the commit reveals the one it uses.
    fn change_index(
        &self,
        master_appkey: MasterAppkey,
        taken: &HashSet<ScriptBuf>,
        pays: impl Fn(&bitcoin::Script) -> bool,
    ) -> Result<NormalIndex> {
        let internal = (master_appkey, BitcoinAccountKeychain::internal());
        let revealed = self
            .tx_graph
            .index
            .revealed_keychain_spks(internal)
            .find(|(_, spk)| !taken.contains(spk) && !pays(spk))
            .map(|(index, _)| {
                NormalIndex::new(index)
                    .expect("bdk never reveals a change spk past BIP32_MAX_INDEX")
            });
        match revealed {
            Some(index) => Ok(index),
            None => self.next_fresh_index(internal, taken, |_, spk| pays(spk)),
        }
    }

    /// Fail with [`SendToUsedAddressError`] if sending `tx` would pay an address of ours twice.
    /// The check for a transaction that exists — at commit, PSBT import, signing, PSBT export,
    /// broadcast and rebroadcast. An output is ours when the wallet's index knows its script or
    /// `claimed_own` holds it (a template or PSBT that proved the derivation, which reaches past
    /// the derived window). Refused when:
    ///
    /// - two outputs of `tx` pay the same address of ours;
    /// - it is retired, unless `tx` itself retired it or spends a coin its retirer spends;
    /// - a transaction in the graph, in `in_flight` or being broadcast pays it — unless that is
    ///   `tx` itself or spends a coin `tx` spends: that one is what `tx` replaces (or is replaced
    ///   by), and only one of the two can confirm.
    ///
    /// One pass over the graph whatever the number of outputs.
    pub fn refuse_reuse_by(
        &self,
        tx: &bitcoin::Transaction,
        claimed_own: &HashSet<ScriptBuf>,
        in_flight: &[bitcoin::Transaction],
    ) -> Result<(), SendToUsedAddressError> {
        let refuse = |spk: &ScriptBuf| SendToUsedAddressError {
            script_pubkey: spk.clone(),
        };
        let mut own = HashSet::new();
        for spk in tx.output.iter().map(|txout| &txout.script_pubkey) {
            if !(claimed_own.contains(spk) || self.is_own_spk(spk)) {
                continue;
            }
            if !own.insert(spk) {
                return Err(refuse(spk));
            }
        }
        if own.is_empty() {
            return Ok(());
        }
        let txid = tx.compute_txid();
        let spends = tx
            .input
            .iter()
            .map(|txin| txin.previous_output)
            .collect::<HashSet<_>>();
        if let Some(spk) = own
            .iter()
            .find(|spk| self.retired.retired_for(spk, txid, &spends))
        {
            return Err(refuse(spk));
        }

        let replaces = |payer: &bitcoin::Transaction| {
            payer
                .input
                .iter()
                .any(|txin| spends.contains(&txin.previous_output))
        };
        let graph = self.tx_graph.graph();
        for (outpoint, txout) in graph.all_txouts() {
            if !own.contains(&txout.script_pubkey) || outpoint.txid == txid {
                continue;
            }
            // A payer known only by its outputs cannot be shown to conflict, so it counts.
            if !graph
                .get_tx(outpoint.txid)
                .is_some_and(|payer| replaces(&payer))
            {
                return Err(refuse(&txout.script_pubkey));
            }
        }
        for payer in in_flight
            .iter()
            .chain(self.broadcasting.values().map(|(tx, _)| tx))
        {
            if payer.compute_txid() == txid || replaces(payer) {
                continue;
            }
            if let Some(txout) = payer
                .output
                .iter()
                .find(|txout| own.contains(&txout.script_pubkey))
            {
                return Err(refuse(&txout.script_pubkey));
            }
        }
        Ok(())
    }

    /// Check `tx` (see [`Self::refuse_reuse_by`]) and count it as paying its outputs until
    /// [`Self::end_broadcast`], so a second broadcast to one of them made before this one lands
    /// is refused. The check and the marking happen under one lock of the wallet, before any
    /// network I/O. `claimed_own` carries the ownership the signing sessions proved: `tx` itself
    /// is only a transaction.
    pub fn begin_broadcast(
        &mut self,
        tx: &bitcoin::Transaction,
        claimed_own: &HashSet<ScriptBuf>,
        in_flight: &[bitcoin::Transaction],
    ) -> Result<(), SendToUsedAddressError> {
        self.refuse_reuse_by(tx, claimed_own, in_flight)?;
        self.broadcasting
            .entry(tx.compute_txid())
            .or_insert_with(|| (tx.clone(), 0))
            .1 += 1;
        Ok(())
    }

    /// One broadcast of `txid` is over: on success the graph has the transaction by now, and on
    /// failure nothing pays its outputs. Another broadcast of it still under way keeps them.
    pub fn end_broadcast(&mut self, txid: bitcoin::Txid) {
        if let Some((_, count)) = self.broadcasting.get_mut(&txid) {
            *count -= 1;
            if *count == 0 {
                self.broadcasting.remove(&txid);
            }
        }
    }

    /// Fail with [`SendToUsedAddressError`] if `psbt` pays an address of ours that one of its own
    /// inputs spends from. The coin's funding paid that address already, whether or not the
    /// wallet has seen it: an offline PSBT carries its inputs' previous outputs with it. Ours
    /// means indexed or in `claimed_own`.
    pub fn refuse_paying_its_inputs(
        &self,
        psbt: &bitcoin::Psbt,
        claimed_own: &HashSet<ScriptBuf>,
    ) -> Result<(), SendToUsedAddressError> {
        let spent = psbt
            .inputs
            .iter()
            .zip(&psbt.unsigned_tx.input)
            .filter_map(|(input, txin)| {
                input.witness_utxo.as_ref().or_else(|| {
                    let funding = input.non_witness_utxo.as_ref()?;
                    funding.output.get(txin.previous_output.vout as usize)
                })
            })
            .map(|txout| &txout.script_pubkey)
            .collect::<HashSet<_>>();
        match psbt.unsigned_tx.output.iter().find(|txout| {
            let spk = &txout.script_pubkey;
            spent.contains(spk) && (claimed_own.contains(spk) || self.is_own_spk(spk))
        }) {
            Some(txout) => Err(SendToUsedAddressError {
                script_pubkey: txout.script_pubkey.clone(),
            }),
            None => Ok(()),
        }
    }
}

/// The outputs `template` claims as some key's of ours. Each claim was proved when it was made —
/// the commit derived it, or the PSBT's derivation reproduced the script — so it stands even for
/// a script past the wallet's derived window, which the index does not know.
pub fn claimed_own_spks<S>(template: &TransactionTemplate<S>) -> HashSet<ScriptBuf> {
    template
        .outputs()
        .iter()
        .filter_map(|output| output.local_owner().map(|owner| owner.spk()))
        .collect()
}

#[cfg(test)]
pub(crate) mod test {
    use super::*;
    use crate::bitcoin::chain_sync::{ChainClient, ConnectionHandler, ElectrumConfig};
    use crate::bitcoin::in_flight::InFlight;
    use crate::bitcoin::retired::Retiring;
    use crate::bitcoin::wallet::{CoordSuperWallet, LOOKAHEAD};
    use crate::persist::Persisted;
    use crate::settings::ElectrumEnabled;
    use bdk_chain::{
        bitcoin::{hashes::Hash, BlockHash, TxIn},
        BlockId, CheckPoint, ConfirmationBlockTime, TxUpdate,
    };
    use bdk_coin_select::{CoinSelector, Drain};
    use frostsnap_core::schnorr_fun::fun::Point;
    use frostsnap_core::tweak::NormalIndex;
    use frostsnap_core::SignSessionId;
    use std::str::FromStr;
    use std::sync::{Arc, Mutex};

    const NETWORK: bitcoin::Network = bitcoin::Network::Bitcoin;

    /// The rate the app raises the nudge at: worth mentioning a coin whose rescue pays for itself
    /// at an ordinary feerate. It is the app's number, not the wallet's — these tests pass it
    /// explicitly for the same reason the Dart caller does.
    const NUDGE_BAR: f32 = 10.0;

    /// The handler owns the receiving ends of the client's channels, so it must outlive every
    /// `ChainClient` call or `monitor_keychain`'s send panics.
    pub(crate) fn chain_client(
        db: &Arc<Mutex<rusqlite::Connection>>,
    ) -> (ChainClient, ConnectionHandler) {
        let trusted = {
            let mut conn = db.lock().unwrap();
            Persisted::new(&mut *conn, NETWORK).unwrap()
        };
        ChainClient::new(
            bitcoin::constants::genesis_block(NETWORK).block_hash(),
            ElectrumConfig {
                enabled: ElectrumEnabled::None,
                primary: String::new(),
                backup: String::new(),
            },
            trusted,
        )
    }

    struct Fixture {
        wallet: CoordSuperWallet,
        handler: ConnectionHandler,
        master_appkey: MasterAppkey,
        recipient: bitcoin::Address,
        blocks: Vec<BlockId>,
    }

    impl Fixture {
        fn new() -> Self {
            let db = Arc::new(Mutex::new(rusqlite::Connection::open_in_memory().unwrap()));
            let (client, handler) = chain_client(&db);
            let master_appkey =
                MasterAppkey::derive_from_rootkey(Point::random(&mut rand::thread_rng()));
            let mut wallet = CoordSuperWallet::load_or_init(db, NETWORK, client).unwrap();
            wallet.list_addresses(master_appkey);
            let recipient =
                bitcoin::Address::from_str("bc1qw508d6qejxtdg4y5r3zarvary0c5xw7kv8f3t4")
                    .unwrap()
                    .require_network(NETWORK)
                    .unwrap();
            Self {
                wallet,
                handler,
                master_appkey,
                recipient,
                blocks: vec![BlockId {
                    height: 0,
                    hash: bitcoin::constants::genesis_block(NETWORK).block_hash(),
                }],
            }
        }

        /// Deliver a confirmed external payment the way a sync would.
        fn fund(&mut self, index: u32, value: u64, height: u32) -> OutPoint {
            self.fund_keychain(BitcoinAccountKeychain::external(), index, value, height)
        }

        /// Deliver a confirmed payment to either keychain. Change lands on the internal one,
        /// which is where the burned indices are.
        fn fund_keychain(
            &mut self,
            account_keychain: BitcoinAccountKeychain,
            index: u32,
            value: u64,
            height: u32,
        ) -> OutPoint {
            self.fund_key(self.master_appkey, account_keychain, index, value, height)
        }

        /// Deliver a confirmed payment to any key the wallet tracks, ours or another wallet's.
        fn fund_key(
            &mut self,
            master_appkey: MasterAppkey,
            account_keychain: BitcoinAccountKeychain,
            index: u32,
            value: u64,
            height: u32,
        ) -> OutPoint {
            let spk = crate::bitcoin::peek_spk(
                master_appkey,
                BitcoinBip32Path {
                    account_keychain,
                    index: NormalIndex::new(index).expect("fixture index is a literal below 2^31"),
                },
            );
            let tx = bitcoin::Transaction {
                version: bitcoin::transaction::Version::TWO,
                lock_time: bitcoin::absolute::LockTime::ZERO,
                input: vec![TxIn::default()],
                output: vec![TxOut {
                    value: Amount::from_sat(value),
                    script_pubkey: spk,
                }],
            };
            let block = BlockId {
                height,
                hash: BlockHash::from_byte_array([height as u8; 32]),
            };
            self.blocks.push(block);
            let mut tx_update = TxUpdate::default();
            tx_update.txs = vec![Arc::new(tx.clone())];
            tx_update.anchors = [(
                ConfirmationBlockTime {
                    block_id: block,
                    confirmation_time: 1_700_000_000,
                },
                tx.compute_txid(),
            )]
            .into();
            self.wallet
                .apply_update(bdk_electrum_streaming::Update {
                    tx_update,
                    last_active_indices: [((master_appkey, account_keychain), index)].into(),
                    chain_update: Some(
                        CheckPoint::from_block_ids(self.blocks.iter().copied()).unwrap(),
                    ),
                })
                .unwrap();
            OutPoint {
                txid: tx.compute_txid(),
                vout: 0,
            }
        }

        /// Deliver a spend of one of our coins that pays change to `change_index`, with the server
        /// naming nothing.
        ///
        /// This is the shape the whole recovery rests on and the one `fund_keychain` cannot make: a
        /// server only reports activity on scripts it subscribes to, so change sent past that window
        /// arrives as an unattributed output of a transaction we hold only because we own a spent
        /// prevout. Nothing in the update points at it.
        fn spend_paying_unannounced_change(
            &mut self,
            spend: OutPoint,
            change_index: u32,
            change_value: u64,
            height: u32,
        ) {
            let change_spk = crate::bitcoin::peek_spk(
                self.master_appkey,
                BitcoinBip32Path {
                    account_keychain: BitcoinAccountKeychain::internal(),
                    index: NormalIndex::new(change_index).expect("fixture index below 2^31"),
                },
            );
            let tx = bitcoin::Transaction {
                version: bitcoin::transaction::Version::TWO,
                lock_time: bitcoin::absolute::LockTime::ZERO,
                input: vec![TxIn {
                    previous_output: spend,
                    ..Default::default()
                }],
                output: vec![
                    TxOut {
                        value: Amount::from_sat(10_000),
                        script_pubkey: self.recipient.script_pubkey(),
                    },
                    TxOut {
                        value: Amount::from_sat(change_value),
                        script_pubkey: change_spk,
                    },
                ],
            };
            let block = BlockId {
                height,
                hash: BlockHash::from_byte_array([height as u8; 32]),
            };
            self.blocks.push(block);
            let mut tx_update = TxUpdate::default();
            tx_update.txs = vec![Arc::new(tx.clone())];
            tx_update.anchors = [(
                ConfirmationBlockTime {
                    block_id: block,
                    confirmation_time: 1_700_000_000,
                },
                tx.compute_txid(),
            )]
            .into();
            self.wallet
                .apply_update(bdk_electrum_streaming::Update {
                    tx_update,
                    last_active_indices: Default::default(),
                    chain_update: Some(
                        CheckPoint::from_block_ids(self.blocks.iter().copied()).unwrap(),
                    ),
                })
                .unwrap();
        }

        fn last_revealed_internal(&self) -> Option<u32> {
            self.wallet
                .tx_graph
                .index
                .last_revealed_index((self.master_appkey, BitcoinAccountKeychain::internal()))
        }

        fn plan_all(&mut self, feerate: f32) -> Result<SendPlan> {
            self.wallet
                .plan_consolidate_wallet(self.master_appkey, feerate, None, &[])
        }

        fn plan_stranded(&mut self, feerate: f32) -> Result<SendPlan> {
            self.wallet
                .plan_consolidate_stranded(self.master_appkey, feerate, None, &[])
        }

        fn plan(&mut self, sats: u64) -> SendPlan {
            self.wallet
                .plan_send(
                    self.master_appkey,
                    SendRequest {
                        recipients: vec![(self.recipient.clone(), sats)],
                        drain: None,
                    },
                    1.0,
                    None,
                )
                .unwrap()
        }
    }

    /// The feature, in the shape that produced it. 0.3 could pay change far past the frontier it
    /// persisted; the transaction is held anyway because we own a spent prevout, and nothing in the
    /// update points at the change. Attributing it is purely a matter of having derived that far, so
    /// this fails at the old lookahead of 50 and passes at `LOOKAHEAD`.
    #[test]
    fn change_the_server_never_named_is_attributed_and_spendable() {
        let mut f = Fixture::new();
        let coin = f.fund(0, 100_000, 100);
        f.spend_paying_unannounced_change(coin, 800, 60_000, 101);

        assert_eq!(
            f.last_revealed_internal(),
            Some(800),
            "the frontier must land on the index that was actually paid"
        );
        // The funding coin is spent, so the recovered change is the only thing a plan can spend.
        let plan = f.plan(20_000);
        assert_eq!(plan.input_count(), 1);
        assert_eq!(plan.input_total(), 60_000);
    }

    /// `LOOKAHEAD` is a parameter, not a boundary: nothing records that a database has been searched,
    /// so a coin the shipped constant passes over is still there for a larger one to find. That is
    /// what makes raising it in a later release a repair rather than a no-op, and it is the one
    /// property that cannot be checked end to end — a drive cannot vary a compiled-in constant.
    #[test]
    fn a_wider_lookahead_finds_what_the_shipped_one_passed_over() {
        let beyond = crate::bitcoin::wallet::LOOKAHEAD + 500;
        let mut f = Fixture::new();
        let coin = f.fund(0, 100_000, 100);
        f.spend_paying_unannounced_change(coin, beyond, 60_000, 101);
        assert_eq!(
            f.last_revealed_internal(),
            None,
            "beyond the window there is nothing to attribute it with"
        );

        let db = f.wallet.db.clone();
        let (client, _handler) = chain_client(&db);
        let mut wider =
            CoordSuperWallet::load_or_init_with_lookahead(db, NETWORK, client, beyond + 10)
                .unwrap();
        // Touching the key is what rebuilds attribution, and the wider window is what lets that
        // pass recognise the change.
        wider.lazily_initialize_key(f.master_appkey);

        // Spendability, not the frontier: the funding coin is spent, so a plan that balances at all
        // is paying from change the narrower window could not see.
        let plan = wider
            .plan_send(
                f.master_appkey,
                SendRequest {
                    recipients: vec![(f.recipient.clone(), 20_000)],
                    drain: None,
                },
                1.0,
                None,
            )
            .unwrap();
        assert_eq!(plan.input_count(), 1);
        assert_eq!(
            plan.input_total(),
            60_000,
            "the same database, searched further, gives the coin back"
        );
    }

    /// The guard the constructor exists for. A plan whose pinned inputs do not pay for what it
    /// says it pays is not a plan, and before the values were carried this was unrepresentable:
    /// `input_total` was derived from the outputs, so such a plan reported the amount it should
    /// have been spending while pinning nothing that could pay it.
    #[test]
    fn a_plan_whose_inputs_do_not_cover_its_outputs_is_refused() {
        let f = Fixture::new();
        let input = (
            BitcoinBip32Path {
                account_keychain: BitcoinAccountKeychain::external(),
                index: NormalIndex::new(0).unwrap(),
            },
            OutPoint::null(),
            10_000,
        );
        let recipient = |value| {
            vec![TxOut {
                value: Amount::from_sat(value),
                script_pubkey: f.recipient.script_pubkey(),
            }]
        };

        SendPlan::new(f.master_appkey, vec![input], recipient(9_000), None, 1_000)
            .expect("10,000 in, 9,000 out, 1,000 fee");

        let err = SendPlan::new(f.master_appkey, vec![input], recipient(9_500), None, 1_000)
            .expect_err("9,500 out and a 1,000 fee cannot come from 10,000");
        assert!(err.to_string().contains("does not balance"), "got: {err}");
    }

    #[test]
    fn planning_reserves_nothing() {
        let mut f = Fixture::new();
        f.fund(0, 1_000_000, 100);

        for _ in 0..10 {
            f.plan(10_000);
        }
        assert_eq!(
            f.last_revealed_internal(),
            None,
            "a fee display re-planning every frame must not move the change keychain"
        );
    }

    #[test]
    fn commit_pays_the_planned_fee_from_the_first_change_index() {
        let mut f = Fixture::new();
        f.fund(0, 1_000_000, 100);

        let plan = f.plan(10_000);
        let planned_fee = plan.fee();
        let template = f.wallet.commit_send(&plan, &[]).unwrap();

        assert_eq!(template.fee(), Some(planned_fee), "fee shown is fee paid");
        assert_eq!(
            change_index(&template, f.master_appkey),
            0,
            "the first send's change uses the first change address"
        );
    }

    #[test]
    fn consecutive_broadcast_sends_use_consecutive_change_indices() {
        let mut f = Fixture::new();
        for (i, height) in (0..3).zip(100..) {
            f.fund(i, 1_000_000, height);
        }

        for expected_index in 0..3 {
            // The signers page re-plans on every rebuild; none of that may widen the gap.
            for _ in 0..5 {
                f.plan(10_000);
            }
            let plan = f.plan(10_000);
            let template = f.wallet.commit_send(&plan, &[]).unwrap();
            assert_eq!(change_index(&template, f.master_appkey), expected_index);
            // Broadcasting puts the tx in the graph, where its change counts as paid — that, not
            // any in-RAM reservation, is what advances allocation.
            f.wallet.broadcast_success(template.to_rust_bitcoin_tx());
        }
    }

    /// The change index a committed template pays, read off the template itself.
    fn change_index(template: &TransactionTemplate, master_appkey: MasterAppkey) -> u32 {
        template
            .as_seen_by(master_appkey)
            .iter_our_outputs()
            .map(|(_, _, spk)| spk.bip32_path)
            .find(|path| path.account_keychain == BitcoinAccountKeychain::internal())
            .expect("send has a change output")
            .index
            .to_u32()
    }

    /// Committing reserves nothing, so a send nobody signs leaves no gap: however many are built
    /// and dropped, the next one takes the same index, and its change stays where a restore
    /// looks.
    #[test]
    fn abandoned_unsigned_commits_burn_no_change_index() {
        let mut f = Fixture::new();
        f.fund(0, 1_000_000, 100);

        for _ in 0..=RISKY_GAP {
            let plan = f.plan(10_000);
            let template = f.wallet.commit_send(&plan, &[]).unwrap();
            assert_eq!(change_index(&template, f.master_appkey), 0);
        }
        assert_eq!(
            f.last_revealed_internal(),
            Some(0),
            "the commits share one change index, revealed once"
        );

        let plan = f.plan(10_000);
        let template = f.wallet.commit_send(&plan, &[]).unwrap();
        f.wallet.broadcast_success(template.to_rust_bitcoin_tx());
        assert_eq!(
            f.wallet.gap_stranded_value(f.master_appkey, NUDGE_BAR),
            (0, 0),
            "nothing is left past the gap"
        );
    }

    /// A signing session in flight reserves its change index, so the next send takes another.
    #[test]
    fn a_pending_sends_change_index_is_skipped() {
        let mut f = Fixture::new();
        f.fund(0, 1_000_000, 100);

        let plan = f.plan(10_000);
        let pending = f.wallet.commit_send(&plan, &[]).unwrap();
        let plan = f.plan(10_000);
        let template = f
            .wallet
            .commit_send(&plan, &[pending.to_rust_bitcoin_tx()])
            .unwrap();
        assert_eq!(change_index(&template, f.master_appkey), 1);
    }

    /// What forgetting a signed session does to the wallet: its outputs are retired, on behalf of
    /// the transaction.
    fn forget(f: &mut Fixture, template: &TransactionTemplate) {
        f.wallet.retire_forgotten([template]).unwrap();
    }

    /// A signed transaction the user forgets without broadcasting can still reach the network,
    /// so its change address must never be another transaction's change, not even after a
    /// restart. It must not count as spending its coins either.
    #[test]
    fn a_forgotten_signed_transactions_change_is_never_handed_out_again() {
        let mut f = Fixture::new();
        f.fund(0, 1_000_000, 100);
        let plan = f.plan(10_000);
        let forgotten = f.wallet.commit_send(&plan, &[]).unwrap();
        assert_eq!(change_index(&forgotten, f.master_appkey), 0);
        forget(&mut f, &forgotten);

        let db = f.wallet.db.clone();
        let (client, _handler) = chain_client(&db);
        let mut reloaded = CoordSuperWallet::load_or_init(db, NETWORK, client).unwrap();
        assert_eq!(
            reloaded.list_transactions(f.master_appkey).len(),
            1,
            "history shows the funding only"
        );
        let plan = reloaded
            .plan_send(
                f.master_appkey,
                SendRequest {
                    recipients: vec![(f.recipient.clone(), 10_000)],
                    drain: None,
                },
                1.0,
                None,
            )
            .expect("the forgotten transaction's coin is still spendable");
        let template = reloaded.commit_send(&plan, &[]).unwrap();
        assert_eq!(change_index(&template, f.master_appkey), 1);
    }

    /// A coin past the gap is moved to change a restore can find: the lowest change index
    /// nothing pays, not the one past the coin.
    #[test]
    fn a_stranded_change_coins_sweep_lands_back_inside_the_restore_window() {
        let mut f = Fixture::new();
        f.fund_keychain(BitcoinAccountKeychain::internal(), 25, 500_000, 100);
        assert_eq!(
            f.wallet.gap_stranded_value(f.master_appkey, NUDGE_BAR),
            (1, 500_000)
        );

        let plan = f.plan_stranded(10.0).unwrap();
        let template = f.wallet.commit_send(&plan, &[]).unwrap();
        assert_eq!(change_index(&template, f.master_appkey), 0);

        f.wallet.broadcast_success(template.to_rust_bitcoin_tx());
        assert_eq!(
            f.wallet.gap_stranded_value(f.master_appkey, NUDGE_BAR),
            (0, 0),
            "the sweep clears the nudge"
        );
    }

    fn own_address(master_appkey: MasterAppkey, path: BitcoinBip32Path) -> bitcoin::Address {
        bitcoin::Address::from_script(&crate::bitcoin::peek_spk(master_appkey, path), NETWORK)
            .unwrap()
    }

    fn receive(index: u32) -> BitcoinBip32Path {
        BitcoinBip32Path::external(NormalIndex::new(index).unwrap())
    }

    fn change(index: u32) -> BitcoinBip32Path {
        BitcoinBip32Path::internal(NormalIndex::new(index).unwrap())
    }

    fn pay(f: &mut Fixture, recipients: Vec<(bitcoin::Address, u64)>) -> Result<SendPlan> {
        f.wallet.plan_send(
            f.master_appkey,
            SendRequest {
                recipients,
                drain: None,
            },
            1.0,
            None,
        )
    }

    fn is_reuse_refusal(err: &anyhow::Error) -> bool {
        err.downcast_ref::<SendToUsedAddressError>().is_some()
    }

    #[test]
    fn paying_our_used_receive_address_is_refused() {
        let mut f = Fixture::new();
        f.fund(0, 1_000_000, 100);
        f.fund(1, 50_000, 101);

        let used = own_address(f.master_appkey, receive(1));
        let err = pay(&mut f, vec![(used, 10_000)]).unwrap_err();
        assert!(is_reuse_refusal(&err), "got: {err}");
        assert_eq!(
            err.to_string(),
            "This address already received bitcoin, so Frostsnap won't pay it again. Ask for a \
             new address."
        );
    }

    #[test]
    fn paying_our_used_change_address_is_refused() {
        let mut f = Fixture::new();
        f.fund(0, 1_000_000, 100);
        f.fund_keychain(BitcoinAccountKeychain::internal(), 3, 50_000, 101);

        let used = own_address(f.master_appkey, change(3));
        let err = pay(&mut f, vec![(used, 10_000)]).unwrap_err();
        assert!(is_reuse_refusal(&err), "got: {err}");
    }

    /// Moving coins between two wallets of the same app is the usual way to pay an address of
    /// ours, so the other wallet's used addresses count too.
    #[test]
    fn paying_a_used_address_of_another_wallet_is_refused() {
        let mut f = Fixture::new();
        f.fund(0, 1_000_000, 100);
        let other = MasterAppkey::derive_from_rootkey(Point::random(&mut rand::thread_rng()));
        f.wallet.list_addresses(other);
        f.fund_key(other, BitcoinAccountKeychain::external(), 0, 50_000, 101);

        let used = own_address(other, receive(0));
        let err = pay(&mut f, vec![(used, 10_000)]).unwrap_err();
        assert!(is_reuse_refusal(&err), "got: {err}");

        let fresh = own_address(other, receive(1));
        pay(&mut f, vec![(fresh, 10_000)]).expect("the other wallet's next address is unused");
    }

    #[test]
    fn sending_max_to_our_used_address_is_refused() {
        let mut f = Fixture::new();
        f.fund(0, 1_000_000, 100);

        let used = own_address(f.master_appkey, receive(0));
        let err = f
            .wallet
            .plan_send(
                f.master_appkey,
                SendRequest {
                    recipients: vec![],
                    drain: Some(used),
                },
                1.0,
                None,
            )
            .unwrap_err();
        assert!(is_reuse_refusal(&err), "got: {err}");
    }

    #[test]
    fn paying_our_unused_address_is_allowed() {
        let mut f = Fixture::new();
        f.fund(0, 1_000_000, 100);

        let unused = own_address(f.master_appkey, receive(1));
        let plan = pay(&mut f, vec![(unused, 10_000)]).unwrap();
        f.wallet.commit_send(&plan, &[]).unwrap();
    }

    /// A plan outlives the moment it was made. If a payment reaches the recipient, an address of
    /// ours, before the send is committed, committing it would reuse that address.
    #[test]
    fn committing_to_an_address_of_ours_paid_since_planning_is_refused() {
        let mut f = Fixture::new();
        f.fund(0, 1_000_000, 100);
        let address = own_address(f.master_appkey, receive(5));
        let plan = pay(&mut f, vec![(address, 10_000)]).unwrap();

        f.fund(5, 20_000, 101);
        let err = f.wallet.commit_send(&plan, &[]).unwrap_err();
        assert!(is_reuse_refusal(&err), "got: {err}");
        assert_eq!(
            f.last_revealed_internal(),
            None,
            "a refused commit must not allocate"
        );
    }

    /// bdk derives scripts ahead of the frontier but does not rescan what it already stores when
    /// it derives more. A payment stored before its script was derived must count all the same
    /// once the script is ours.
    #[test]
    fn a_payment_stored_before_its_script_was_derived_still_counts() {
        let mut f = Fixture::new();
        let coin = f.fund(0, 100_000, 100);
        let beyond = crate::bitcoin::wallet::LOOKAHEAD + 5;
        f.spend_paying_unannounced_change(coin, beyond, 60_000, 101);
        let paid = own_address(f.master_appkey, change(beyond));
        assert_eq!(
            f.wallet.spk_path(f.master_appkey, paid.script_pubkey()),
            None,
            "not derived yet"
        );

        f.fund(1, 1_000_000, 102);
        let internal = (f.master_appkey, BitcoinAccountKeychain::internal());
        f.wallet.reveal_to([(internal, 10)].into()).unwrap();
        assert!(
            f.wallet
                .spk_path(f.master_appkey, paid.script_pubkey())
                .is_some(),
            "derived now, with nothing rescanned"
        );

        let err = pay(&mut f, vec![(paid, 10_000)]).unwrap_err();
        assert!(is_reuse_refusal(&err), "got: {err}");
    }

    /// Paying the next receive address of our own moves no receive frontier: a send that is never
    /// signed leaves nothing behind. While it is being signed, Receive skips the address.
    #[test]
    fn a_payment_to_our_next_receive_address_takes_it_out_of_circulation_only_while_in_flight() {
        let mut f = Fixture::new();
        f.fund(0, 1_000_000, 100);
        let next = f.wallet.peek_next_address(f.master_appkey, &[]).unwrap();
        assert_eq!(next.index, 1);

        let plan = pay(&mut f, vec![(next.address, 10_000)]).unwrap();
        let pending = f
            .wallet
            .commit_send(&plan, &[])
            .unwrap()
            .to_rust_bitcoin_tx();
        let external = (f.master_appkey, BitcoinAccountKeychain::external());
        assert_eq!(
            f.wallet.tx_graph.index.last_revealed_index(external),
            Some(0),
            "paying our next receive address does not reveal it"
        );

        let in_flight = [pending];
        assert_eq!(
            f.wallet
                .peek_next_address(f.master_appkey, &in_flight)
                .unwrap()
                .index,
            2
        );
        assert_eq!(
            f.wallet
                .peek_next_address(f.master_appkey, &[])
                .unwrap()
                .index,
            1,
            "abandoned, it is free again"
        );
        assert_eq!(
            f.wallet
                .share_next_address(f.master_appkey, &in_flight)
                .unwrap()
                .index,
            2
        );
    }

    /// Committing a payment to another wallet's far address and abandoning it moves neither
    /// wallet's frontier, so the other wallet's next deposit stays where a restore looks.
    #[test]
    fn an_abandoned_payment_to_another_wallet_moves_no_frontier() {
        let mut f = Fixture::new();
        f.fund(0, 1_000_000, 100);
        let other = MasterAppkey::derive_from_rootkey(Point::random(&mut rand::thread_rng()));
        f.wallet.list_addresses(other);

        let plan = pay(&mut f, vec![(own_address(other, receive(51)), 10_000)]).unwrap();
        let tx = f
            .wallet
            .commit_send(&plan, &[])
            .unwrap()
            .to_rust_bitcoin_tx();
        // An imported PSBT goes through the same check, which only reads.
        f.wallet.refuse_reuse_by(&tx, &HashSet::new(), &[]).unwrap();

        let db = f.wallet.db.clone();
        let (client, _handler) = chain_client(&db);
        let mut reloaded = CoordSuperWallet::load_or_init(db, NETWORK, client).unwrap();
        let theirs = (other, BitcoinAccountKeychain::external());
        assert_eq!(reloaded.tx_graph.index.last_revealed_index(theirs), None);
        assert_eq!(
            reloaded.share_next_address(other, &[]).unwrap().index,
            0,
            "the first deposit lands where a restore looks first"
        );
    }

    /// A forgotten transaction never reached the chain a restore reads, so it must not stand in
    /// for the move of a stranded coin. This one spends the coin and pays an address a restore
    /// would find, which would lead the restore on to the coin; but the coin has not moved, and
    /// the nudge stays.
    #[test]
    fn forgetting_a_signed_transaction_leaves_the_coin_it_spends_stranded() {
        let mut f = Fixture::new();
        f.fund_keychain(BitcoinAccountKeychain::internal(), 25, 500_000, 100);
        let within_reach = own_address(f.master_appkey, change(10));
        let plan = pay(&mut f, vec![(within_reach, 100_000)]).unwrap();
        let spends_the_coin = f.wallet.commit_send(&plan, &[]).unwrap();
        forget(&mut f, &spends_the_coin);

        assert_eq!(
            f.wallet.gap_stranded_value(f.master_appkey, NUDGE_BAR),
            (1, 500_000)
        );
        let plan = f.plan_stranded(10.0).unwrap();
        let template = f.wallet.commit_send(&plan, &[]).unwrap();
        assert_eq!(
            change_index(&template, f.master_appkey),
            1,
            "the forgotten transaction's change stays retired"
        );
    }

    /// The fee estimate learns from the wallet's history. A forgotten transaction is not history,
    /// however much it would have paid.
    #[test]
    fn forgetting_a_costly_transaction_does_not_change_later_fees() {
        let mut f = Fixture::new();
        f.fund(0, 1_000_000, 100);
        let plan_payment = |f: &mut Fixture| {
            let plan = f.plan(990_000);
            (plan.fee, plan.change_value)
        };
        let before = plan_payment(&mut f);

        let costly = f
            .wallet
            .plan_send(
                f.master_appkey,
                SendRequest {
                    recipients: vec![(f.recipient.clone(), 500_000)],
                    drain: None,
                },
                1_500.0,
                None,
            )
            .unwrap();
        assert!(costly.fee > 200_000);
        let costly = f.wallet.commit_send(&costly, &[]).unwrap();
        forget(&mut f, &costly);

        assert_eq!(plan_payment(&mut f), before);
    }

    /// A transaction that pays one address of ours twice reuses it on its own.
    #[test]
    fn paying_an_address_of_ours_twice_in_one_transaction_is_refused() {
        let mut f = Fixture::new();
        f.fund(0, 1_000_000, 100);
        let ours = own_address(f.master_appkey, receive(5));

        let plan = pay(&mut f, vec![(ours.clone(), 10_000), (ours, 20_000)]).unwrap();
        let err = f.wallet.commit_send(&plan, &[]).unwrap_err();
        assert!(is_reuse_refusal(&err), "got: {err}");
    }

    /// Two signing sessions paying one address of ours, spending different coins, could both
    /// confirm. The second is refused at the recipient and at the commit.
    #[test]
    fn a_second_payment_to_an_address_a_signing_session_pays_is_refused() {
        let mut f = Fixture::new();
        f.fund(0, 1_000_000, 100);
        let ours = own_address(f.master_appkey, receive(5));
        let plan = pay(&mut f, vec![(ours.clone(), 10_000)]).unwrap();
        let mut signing = f
            .wallet
            .commit_send(&plan, &[])
            .unwrap()
            .to_rust_bitcoin_tx();
        signing.input = vec![TxIn {
            previous_output: OutPoint::new(bitcoin::Txid::from_byte_array([9; 32]), 0),
            ..Default::default()
        }];
        let in_flight = [signing];

        assert!(f
            .wallet
            .refuse_used_own_addresses([ours.script_pubkey()], &in_flight)
            .is_err());
        let err = f.wallet.commit_send(&plan, &in_flight).unwrap_err();
        assert!(is_reuse_refusal(&err), "got: {err}");
    }

    /// Another wallet's transaction being signed may pay our change address as a plain recipient.
    /// Its session reserves the script even though it never named it as ours.
    #[test]
    fn change_skips_an_address_a_sibling_wallets_signing_session_pays() {
        let mut f = Fixture::new();
        f.fund(0, 1_000_000, 100);
        let other = MasterAppkey::derive_from_rootkey(Point::random(&mut rand::thread_rng()));
        f.wallet.list_addresses(other);
        f.fund_key(other, BitcoinAccountKeychain::external(), 0, 1_000_000, 101);
        let to_our_change = f
            .wallet
            .plan_send(
                other,
                SendRequest {
                    recipients: vec![(own_address(f.master_appkey, change(0)), 10_000)],
                    drain: None,
                },
                1.0,
                None,
            )
            .unwrap();
        let signing = f
            .wallet
            .commit_send(&to_our_change, &[])
            .unwrap()
            .to_rust_bitcoin_tx();

        let plan = f.plan(10_000);
        let template = f.wallet.commit_send(&plan, &[signing]).unwrap();
        assert_eq!(change_index(&template, f.master_appkey), 1);
    }

    /// Rebroadcasting a transaction is refused once something else has paid one of its
    /// addresses of ours since; sending it again would pay that address twice.
    #[test]
    fn a_rebroadcast_is_refused_once_another_transaction_pays_its_address() {
        let mut f = Fixture::new();
        f.fund(0, 1_000_000, 100);
        let ours = own_address(f.master_appkey, receive(5));
        let plan = pay(&mut f, vec![(ours.clone(), 10_000)]).unwrap();
        let original = f
            .wallet
            .commit_send(&plan, &[])
            .unwrap()
            .to_rust_bitcoin_tx();
        f.wallet.broadcast_success(original.clone());
        f.wallet
            .begin_broadcast(&original, &HashSet::new(), &[])
            .expect("nothing else pays it yet");
        f.wallet.end_broadcast(original.compute_txid());

        let mut unrelated = original.clone();
        unrelated.input = vec![TxIn {
            previous_output: OutPoint::new(bitcoin::Txid::from_byte_array([9; 32]), 0),
            ..Default::default()
        }];
        f.wallet.broadcast_success(unrelated);
        assert!(f
            .wallet
            .begin_broadcast(&original, &HashSet::new(), &[])
            .is_err());
    }

    /// Scripts a forgotten transaction paid, for a fixture that needs many addresses taken.
    fn retire_change(f: &mut Fixture, indices: impl IntoIterator<Item = u32>) {
        let forgotten = bitcoin::Txid::from_byte_array([7; 32]);
        let spks = indices
            .into_iter()
            .map(|index| crate::bitcoin::peek_spk(f.master_appkey, change(index)))
            .collect::<Vec<_>>();
        f.wallet
            .retire([Retiring {
                txid: forgotten,
                spends: vec![],
                pays: spks,
            }])
            .unwrap();
    }

    /// Change goes where the wallet can see it, however far past the frontier the first free
    /// index is: it is revealed before the template leaves the commit, so once broadcast the
    /// change is counted and spendable, and still is after a restart.
    #[test]
    fn change_past_a_thousand_taken_addresses_stays_spendable() {
        let mut f = Fixture::new();
        f.fund(0, 1_000_000, 100);
        retire_change(&mut f, 0..LOOKAHEAD);
        let plan = f.plan(10_000);
        let template = f.wallet.commit_send(&plan, &[]).unwrap();
        assert_eq!(change_index(&template, f.master_appkey), LOOKAHEAD);
        f.wallet.broadcast_success(template.to_rust_bitcoin_tx());

        let master_appkey = f.master_appkey;
        let change_held = |wallet: &mut CoordSuperWallet| {
            wallet
                .all_unspent(master_appkey)
                .iter()
                .any(|&(path, _, _)| path == change(LOOKAHEAD))
        };
        assert!(change_held(&mut f.wallet), "the change is spendable");
        let db = f.wallet.db.clone();
        let (client, _handler) = chain_client(&db);
        let mut reloaded = CoordSuperWallet::load_or_init(db, NETWORK, client).unwrap();
        assert!(change_held(&mut reloaded), "and still is after a restart");
    }

    /// A rescue moves stranded coins to change a restore finds. When every change address a
    /// restore checks first is taken, it cannot, so it is refused rather than charged for.
    #[test]
    fn a_rescue_with_no_findable_change_is_refused() {
        let mut f = Fixture::new();
        f.fund_keychain(BitcoinAccountKeychain::internal(), 25, 500_000, 100);
        retire_change(&mut f, 0..RISKY_GAP);

        let err = f.plan_stranded(10.0).unwrap_err();
        assert_eq!(
            err.downcast_ref::<ConsolidateError>(),
            Some(&ConsolidateError::NoFindableChange),
            "got: {err}"
        );
        assert_eq!(
            f.wallet.gap_stranded_value(f.master_appkey, NUDGE_BAR),
            (1, 500_000),
            "the coin is still stranded, and still reported"
        );
    }

    /// The plan saw a findable change address free, but by the commit a signing session pays
    /// it. The commit asks again and refuses.
    #[test]
    fn a_rescue_whose_findable_change_a_signing_session_holds_is_refused_at_commit() {
        let mut f = Fixture::new();
        f.fund_keychain(BitcoinAccountKeychain::internal(), 25, 500_000, 100);
        let last_findable = RISKY_GAP - 1;
        retire_change(&mut f, 0..last_findable);
        let plan = f.plan_stranded(10.0).unwrap();

        let session = bitcoin::Transaction {
            version: bitcoin::transaction::Version::TWO,
            lock_time: bitcoin::absolute::LockTime::ZERO,
            input: vec![TxIn::default()],
            output: vec![TxOut {
                value: Amount::from_sat(10_000),
                script_pubkey: crate::bitcoin::peek_spk(f.master_appkey, change(last_findable)),
            }],
        };
        let err = f.wallet.commit_send(&plan, &[session]).unwrap_err();
        assert_eq!(
            err.downcast_ref::<ConsolidateError>(),
            Some(&ConsolidateError::NoFindableChange),
            "got: {err}"
        );
    }

    /// A transaction that reached the wallet is retired too when its session is forgotten, with
    /// what it spends. So a replacement — a fee bump paying the same addresses — still passes,
    /// and so does the original.
    #[test]
    fn forgetting_a_broadcast_transaction_leaves_its_replacement_free() {
        let mut f = Fixture::new();
        f.fund(0, 1_000_000, 100);
        let plan = f.plan(10_000);
        let template = f.wallet.commit_send(&plan, &[]).unwrap();
        let original = template.to_rust_bitcoin_tx();
        f.wallet.broadcast_success(original.clone());
        forget(&mut f, &template);

        let change_spk = crate::bitcoin::peek_spk(
            f.master_appkey,
            change(change_index(&template, f.master_appkey)),
        );
        let mut bump = original.clone();
        bump.output
            .iter_mut()
            .find(|txout| txout.script_pubkey == change_spk)
            .expect("the send has change")
            .value -= Amount::from_sat(1_000);
        f.wallet
            .refuse_reuse_by(&bump, &claimed_own_spks(&template), &[])
            .expect("a replacement of the original");
        f.wallet
            .begin_broadcast(&original, &HashSet::new(), &[])
            .expect("the original again");
    }

    /// The graph takes a broadcast transaction in memory before it saves it. If the save fails
    /// and the session is then forgotten, the retirement is what still holds the change after a
    /// restart, while the transaction is out on the network.
    #[test]
    fn a_forgotten_transaction_the_graph_failed_to_save_keeps_its_change_after_a_restart() {
        let mut f = Fixture::new();
        f.fund(0, 1_000_000, 100);
        let plan = f.plan(10_000);
        let sent = f.wallet.commit_send(&plan, &[]).unwrap();
        assert_eq!(change_index(&sent, f.master_appkey), 0);

        let db = f.wallet.db.clone();
        db.lock()
            .unwrap()
            .pragma_update(None, "query_only", true)
            .unwrap();
        f.wallet.broadcast_success(sent.to_rust_bitcoin_tx());
        db.lock()
            .unwrap()
            .pragma_update(None, "query_only", false)
            .unwrap();
        assert!(
            f.wallet.get_tx(sent.txid()).is_some(),
            "held in memory only"
        );
        forget(&mut f, &sent);

        let (client, _handler) = chain_client(&db);
        f.wallet = CoordSuperWallet::load_or_init(db, NETWORK, client).unwrap();
        assert!(f.wallet.get_tx(sent.txid()).is_none(), "the save failed");
        let plan = f.plan(10_000);
        let next = f.wallet.commit_send(&plan, &[]).unwrap();
        assert_eq!(change_index(&next, f.master_appkey), 1);
    }

    /// A whole-wallet consolidation puts everything into its one change output, so that output
    /// must be where a restore looks, as for a rescue of stranded coins.
    #[test]
    fn a_whole_wallet_consolidation_with_no_findable_change_is_refused() {
        let no_findable_change = |err: anyhow::Error| {
            assert_eq!(
                err.downcast_ref::<ConsolidateError>(),
                Some(&ConsolidateError::NoFindableChange),
                "got: {err}"
            );
        };
        let mut f = Fixture::new();
        f.fund(0, 500_000, 100);
        f.fund(1, 500_000, 101);
        retire_change(&mut f, 0..RISKY_GAP);
        no_findable_change(f.plan_all(1.0).unwrap_err());

        let mut f = Fixture::new();
        f.fund(0, 500_000, 100);
        f.fund(1, 500_000, 101);
        let last_findable = RISKY_GAP - 1;
        retire_change(&mut f, 0..last_findable);
        let plan = f
            .plan_all(1.0)
            .expect("the last change address a restore checks is free");
        let template = f.wallet.commit_send(&plan, &[]).unwrap();
        assert_eq!(change_index(&template, f.master_appkey), last_findable);

        let session = bitcoin::Transaction {
            version: bitcoin::transaction::Version::TWO,
            lock_time: bitcoin::absolute::LockTime::ZERO,
            input: vec![TxIn::default()],
            output: vec![TxOut {
                value: Amount::from_sat(10_000),
                script_pubkey: crate::bitcoin::peek_spk(f.master_appkey, change(last_findable)),
            }],
        };
        no_findable_change(f.wallet.commit_send(&plan, &[session]).unwrap_err());
    }

    /// A bump of a signed transaction can go out while the original's session is still open.
    /// Forgetting the original then retires what it pays, which the bump pays too; but the bump
    /// spends the original's coin, so it replaces it, and sending it again is not reuse.
    #[test]
    fn a_replacement_is_rebroadcast_after_its_originals_session_is_forgotten() {
        let mut f = Fixture::new();
        f.fund(0, 1_000_000, 100);
        let plan = f.plan(10_000);
        let original = f.wallet.commit_send(&plan, &[]).unwrap();
        let change_spk = crate::bitcoin::peek_spk(
            f.master_appkey,
            change(change_index(&original, f.master_appkey)),
        );
        let mut bump = original.to_rust_bitcoin_tx();
        bump.output
            .iter_mut()
            .find(|txout| txout.script_pubkey == change_spk)
            .expect("the send has change")
            .value -= Amount::from_sat(500);
        let in_flight = f.wallet.in_flight([(SignSessionId([1; 32]), &original)]);
        f.wallet
            .begin_broadcast(&bump, &in_flight.claimed_own, &in_flight.txs)
            .unwrap();
        f.wallet.broadcast_success(bump.clone());
        f.wallet.end_broadcast(bump.compute_txid());

        forget(&mut f, &original);
        f.wallet
            .begin_broadcast(&bump, &HashSet::new(), &[])
            .expect("the bump again");
    }

    /// A forgotten transaction's addresses stay retired against any transaction that does not
    /// replace it, and only against those, also after a restart.
    #[test]
    fn retirement_spares_only_a_transaction_that_replaces_the_forgotten_one() {
        let mut f = Fixture::new();
        let coin = f.fund(0, 1_000_000, 100);
        let plan = f.plan(10_000);
        let forgotten = f.wallet.commit_send(&plan, &[]).unwrap();
        forget(&mut f, &forgotten);

        let tx = forgotten.to_rust_bitcoin_tx();
        let mut replacement = tx.clone();
        replacement.output[0].value -= Amount::from_sat(500);
        let mut independent = tx.clone();
        independent.input[0].previous_output =
            OutPoint::new(bitcoin::Txid::from_byte_array([9; 32]), 0);
        assert_eq!(tx.input[0].previous_output, coin);

        let db = f.wallet.db.clone();
        let (client, _handler) = chain_client(&db);
        let reloaded = CoordSuperWallet::load_or_init(db, NETWORK, client).unwrap();
        for wallet in [&f.wallet, &reloaded] {
            wallet
                .refuse_reuse_by(&replacement, &claimed_own_spks(&forgotten), &[])
                .expect("it replaces the forgotten transaction");
            assert!(wallet
                .refuse_reuse_by(&independent, &claimed_own_spks(&forgotten), &[])
                .is_err());
        }
    }

    /// A session's transaction never changes, so the wallet works it out once: the first read
    /// that meets the session builds it, and later reads use it until the session ends.
    #[test]
    fn a_signing_sessions_transaction_is_worked_out_once_while_the_session_lasts() {
        let mut f = Fixture::new();
        f.fund(0, 1_000_000, 100);
        let plan = f.plan(10_000);
        let first = f.wallet.commit_send(&plan, &[]).unwrap();
        let plan = f.plan(20_000);
        let second = f.wallet.commit_send(&plan, &[]).unwrap();
        let session = SignSessionId([1; 32]);
        let txids = |in_flight: InFlight| {
            in_flight
                .txs
                .iter()
                .map(bitcoin::Transaction::compute_txid)
                .collect::<Vec<_>>()
        };

        let read = f.wallet.in_flight([(session, &first)]);
        assert_eq!(txids(read), [first.txid()]);
        let read = f.wallet.in_flight([(session, &second)]);
        assert_eq!(
            txids(read),
            [first.txid()],
            "the session's own, worked out once"
        );
        assert!(f.wallet.in_flight([]).txs.is_empty(), "ended");
        let read = f.wallet.in_flight([(session, &second)]);
        assert_eq!(
            txids(read),
            [second.txid()],
            "worked out again for a new session"
        );
    }

    /// A finished session whose transaction reached the wallet pays nothing the graph does not
    /// already say it pays, so it is not rebuilt into every check; what it proved stays.
    #[test]
    fn a_signing_session_the_wallet_has_the_transaction_of_holds_nothing_more() {
        let mut f = Fixture::new();
        f.fund(0, 1_000_000, 100);
        let plan = f.plan(10_000);
        let template = f.wallet.commit_send(&plan, &[]).unwrap();
        let session = SignSessionId([1; 32]);
        assert_eq!(f.wallet.in_flight([(session, &template)]).txs.len(), 1);

        f.wallet.broadcast_success(template.to_rust_bitcoin_tx());
        let in_flight = f.wallet.in_flight([(session, &template)]);
        assert!(in_flight.txs.is_empty());
        assert_eq!(in_flight.claimed_own, claimed_own_spks(&template));
    }

    /// A forgotten transaction can pay an address of ours past the index, proved by its
    /// template. It is retired, and a new payment to it is refused although the index does not
    /// know it.
    #[test]
    fn a_retired_address_past_the_index_is_refused_as_a_recipient() {
        let mut f = Fixture::new();
        let far = receive(LOOKAHEAD + 5);
        let mut forgotten = TransactionTemplate::new();
        forgotten.push_imaginary_owned_input(
            LocalSpk {
                master_appkey: f.master_appkey,
                bip32_path: receive(0),
            },
            Amount::from_sat(100_000),
        );
        forgotten.push_owned_output(
            Amount::from_sat(50_000),
            LocalSpk {
                master_appkey: f.master_appkey,
                bip32_path: far,
            },
        );
        f.wallet.retire_forgotten([&forgotten]).unwrap();

        let far_spk = crate::bitcoin::peek_spk(f.master_appkey, far);
        assert!(!f.wallet.is_own_spk(&far_spk), "past the index");
        assert!(f.wallet.refuse_used_own_addresses([far_spk], &[]).is_err());
    }

    /// The transaction a broadcast sends is only a transaction; the ownership its signing session
    /// proved comes with it, so an address of ours past the index that something else pays is
    /// refused as it was at signing.
    #[test]
    fn a_broadcast_counts_the_ownership_its_session_proved() {
        let mut f = Fixture::new();
        f.fund(0, 1_000_000, 100);
        let far_spk = crate::bitcoin::peek_spk(f.master_appkey, receive(LOOKAHEAD + 5));
        let pays_far = |input: u8| bitcoin::Transaction {
            version: bitcoin::transaction::Version::TWO,
            lock_time: bitcoin::absolute::LockTime::ZERO,
            input: vec![TxIn {
                previous_output: OutPoint::new(bitcoin::Txid::from_byte_array([input; 32]), 0),
                ..Default::default()
            }],
            output: vec![TxOut {
                value: Amount::from_sat(10_000),
                script_pubkey: far_spk.clone(),
            }],
        };
        f.wallet.broadcast_success(pays_far(1));

        let ours = pays_far(2);
        let proved = HashSet::from([far_spk.clone()]);
        assert!(f.wallet.begin_broadcast(&ours, &proved, &[]).is_err());
    }

    /// An offline PSBT carries the coins it spends. One that pays the address a coin of ours sits
    /// at pays that address twice, though the wallet never saw the coin arrive.
    #[test]
    fn a_psbt_paying_the_address_of_a_coin_it_spends_is_refused() {
        let f = Fixture::new();
        let coin_spk = crate::bitcoin::peek_spk(f.master_appkey, receive(0));
        let tx = bitcoin::Transaction {
            version: bitcoin::transaction::Version::TWO,
            lock_time: bitcoin::absolute::LockTime::ZERO,
            input: vec![TxIn {
                previous_output: OutPoint::new(bitcoin::Txid::from_byte_array([3; 32]), 0),
                ..Default::default()
            }],
            output: vec![TxOut {
                value: Amount::from_sat(90_000),
                script_pubkey: coin_spk.clone(),
            }],
        };
        let mut psbt = bitcoin::Psbt::from_unsigned_tx(tx.clone()).unwrap();
        psbt.inputs[0].witness_utxo = Some(TxOut {
            value: Amount::from_sat(100_000),
            script_pubkey: coin_spk,
        });

        f.wallet
            .refuse_reuse_by(&tx, &HashSet::new(), &[])
            .expect("the graph has never seen the coin");
        assert!(f
            .wallet
            .refuse_paying_its_inputs(&psbt, &HashSet::new())
            .is_err());
    }

    /// Two broadcasts paying one address of ours can both pass a check made before either lands.
    /// The first one under way takes the address until it is over — every copy of it, when the
    /// same transaction is under way twice.
    #[test]
    fn a_broadcast_under_way_takes_its_addresses_until_it_is_over() {
        let mut f = Fixture::new();
        f.fund(0, 1_000_000, 100);
        let ours = own_address(f.master_appkey, receive(5));
        let plan = pay(&mut f, vec![(ours, 10_000)]).unwrap();
        let first = f
            .wallet
            .commit_send(&plan, &[])
            .unwrap()
            .to_rust_bitcoin_tx();
        let mut second = first.clone();
        second.input = vec![TxIn {
            previous_output: OutPoint::new(bitcoin::Txid::from_byte_array([9; 32]), 0),
            ..Default::default()
        }];

        f.wallet
            .begin_broadcast(&first, &HashSet::new(), &[])
            .unwrap();
        assert!(f
            .wallet
            .begin_broadcast(&second, &HashSet::new(), &[])
            .is_err());
        assert!(
            f.wallet
                .begin_broadcast(&first, &HashSet::new(), &[])
                .is_ok(),
            "the same transaction again is not reuse"
        );

        f.wallet.end_broadcast(first.compute_txid());
        assert!(
            f.wallet
                .begin_broadcast(&second, &HashSet::new(), &[])
                .is_err(),
            "the other copy of the first is still under way"
        );
        f.wallet.end_broadcast(first.compute_txid());
        f.wallet
            .begin_broadcast(&second, &HashSet::new(), &[])
            .expect("a failed broadcast pays nothing");
    }

    /// Paying a change address of our own must not give the same transaction its change there
    /// too, or the transaction pays one script twice.
    #[test]
    fn change_never_lands_on_an_address_the_same_transaction_pays() {
        let mut f = Fixture::new();
        f.fund(0, 1_000_000, 100);
        let next_change = own_address(f.master_appkey, change(0));

        let plan = pay(&mut f, vec![(next_change.clone(), 10_000)]).unwrap();
        let template = f.wallet.commit_send(&plan, &[]).unwrap();

        assert_eq!(change_index(&template, f.master_appkey), 1);
        let tx = template.to_rust_bitcoin_tx();
        let scripts = tx
            .output
            .iter()
            .map(|txout| &txout.script_pubkey)
            .collect::<BTreeSet<_>>();
        assert_eq!(scripts.len(), tx.output.len(), "no script is paid twice");
    }

    /// The conflict-aware check is for a transaction that exists. A payment by the transaction
    /// itself, or by one it replaces, is not reuse; a payment by anything else is.
    #[test]
    fn a_replacement_may_pay_what_the_transaction_it_replaces_paid() {
        let mut f = Fixture::new();
        f.fund(0, 1_000_000, 100);
        f.fund(1, 1_000_000, 101);
        let ours = own_address(f.master_appkey, receive(5));

        let plan = pay(&mut f, vec![(ours.clone(), 10_000)]).unwrap();
        let original = f
            .wallet
            .commit_send(&plan, &[])
            .unwrap()
            .to_rust_bitcoin_tx();
        f.wallet.broadcast_success(original.clone());
        f.wallet
            .refuse_reuse_by(&original, &HashSet::new(), &[])
            .expect("rebroadcasting the same transaction");

        let mut replacement = original.clone();
        replacement.output[0].value = Amount::from_sat(9_000);
        f.wallet
            .refuse_reuse_by(&replacement, &HashSet::new(), &[])
            .expect("a replacement spends the same coins");

        let mut unrelated = original.clone();
        unrelated.input = vec![TxIn {
            previous_output: OutPoint::new(bitcoin::Txid::from_byte_array([9; 32]), 0),
            ..Default::default()
        }];
        unrelated
            .output
            .retain(|txout| txout.script_pubkey == ours.script_pubkey());
        assert_eq!(
            f.wallet.refuse_reuse_by(&unrelated, &HashSet::new(), &[]),
            Err(SendToUsedAddressError {
                script_pubkey: ours.script_pubkey()
            })
        );
    }

    /// After a restart, a wallet is indexed again only when something touches it. The load
    /// indexes every key it is given, so the guard sees a sibling wallet nothing has opened.
    #[test]
    fn the_guard_sees_a_sibling_wallet_after_a_reload_without_opening_it() {
        let mut f = Fixture::new();
        f.fund(0, 1_000_000, 100);
        let other = MasterAppkey::derive_from_rootkey(Point::random(&mut rand::thread_rng()));
        f.wallet.list_addresses(other);
        f.fund_key(other, BitcoinAccountKeychain::external(), 0, 50_000, 101);

        let db = f.wallet.db.clone();
        let (client, _handler) = chain_client(&db);
        let mut reloaded = CoordSuperWallet::load_or_init(db, NETWORK, client).unwrap();
        reloaded.initialize_keys([f.master_appkey, other]).unwrap();

        let err = reloaded
            .plan_send(
                f.master_appkey,
                SendRequest {
                    recipients: vec![(own_address(other, receive(0)), 10_000)],
                    drain: None,
                },
                1.0,
                None,
            )
            .unwrap_err();
        assert!(is_reuse_refusal(&err), "got: {err}");
    }

    /// The external-keychain indices the policy would force-spend, straight off the fixture.
    fn stranded_external_indices(f: &Fixture) -> Vec<u32> {
        let w = &f.wallet;
        let (keychain_indices, _): (Vec<(KeychainId, u32)>, Vec<bdk_chain::FullTxOut<_>>) =
            w.tx_graph
                .graph()
                .filter_chain_unspents(
                    w.chain.as_ref(),
                    w.chain.tip().block_id(),
                    CanonicalizationParams::default(),
                    w.tx_graph.index.keychain_outpoints_in_range(
                        CoordSuperWallet::key_index_range(f.master_appkey),
                    ),
                )
                .unzip();
        w.gap_stranded(f.master_appkey, &keychain_indices)
            .into_iter()
            .map(|position| keychain_indices[position].1)
            .collect()
    }

    /// The first index a BIP44-window restore cannot discover is 21 past the last used one (20
    /// never-used below it) — an ordinary send must consolidate the coin sitting there even
    /// though the target needs nothing from it.
    #[test]
    fn an_ordinary_send_consolidates_gap_stranded_coins() {
        let mut f = Fixture::new();
        f.fund(0, 1_000_000, 100);
        let stranded = f.fund(21, 500_000, 101);

        let plan = f.plan(10_000);
        assert!(
            plan.selected_outpoints().any(|op| op == stranded),
            "the coin past the risky gap must be force-spent"
        );
        f.wallet.commit_send(&plan, &[]).unwrap();
    }

    /// One index closer and a restore still finds it: a gap of 19 forces nothing.
    #[test]
    fn a_lookahead_safe_gap_is_not_forced() {
        let mut f = Fixture::new();
        f.fund(0, 1_000_000, 100);
        f.fund(20, 500_000, 101);
        assert_eq!(stranded_external_indices(&f), Vec::<u32>::new());
    }

    /// Recovery is transitive: history a restore cannot reach extends nothing. With coins at 30
    /// and 45 above one wide gap, BOTH are invisible to a restore stalled at the gap — forcing
    /// only 30 (whose local run is wide) and not 45 (whose local run is 14) would leave 45
    /// stranded forever, since 30's spent history keeps 45's local run short after the sweep.
    #[test]
    fn gap_stranded_reports_a_whole_cluster() {
        let mut f = Fixture::new();
        f.fund(0, 1_000_000, 100);
        f.fund(30, 500_000, 101);
        f.fund(45, 500_000, 102);
        assert_eq!(stranded_external_indices(&f), vec![30, 45]);
    }

    /// A spent-through index still shows history to a restore's crawl, so it resets the gap
    /// here too: with index 13 spent, the crawl chains 0 → 13 → 26 in sub-window hops.
    #[test]
    fn spent_history_resets_the_gap() {
        let mut f = Fixture::new();
        f.fund(0, 1_000_000, 100);
        let spent = f.fund(13, 200_000, 101);
        let spend = bitcoin::Transaction {
            version: bitcoin::transaction::Version::TWO,
            lock_time: bitcoin::absolute::LockTime::ZERO,
            input: vec![TxIn {
                previous_output: spent,
                ..Default::default()
            }],
            output: vec![TxOut {
                value: Amount::from_sat(150_000),
                script_pubkey: bitcoin::ScriptBuf::new_op_return([]),
            }],
        };
        f.wallet.broadcast_success(spend);
        f.fund(26, 500_000, 102);
        assert_eq!(stranded_external_indices(&f), Vec::<u32>::new());
    }

    /// The internal keychain is where the burned change indices are, so scattered change is
    /// what a restore cannot reach. The policy has to defend it exactly as it defends receive
    /// addresses.
    #[test]
    fn a_stranded_change_coin_is_forced_too() {
        let mut f = Fixture::new();
        f.fund(0, 1_000_000, 100);
        let stranded_change = f.fund_keychain(BitcoinAccountKeychain::internal(), 21, 500_000, 101);

        let plan = f.plan(10_000);
        assert!(
            plan.selected_outpoints().any(|op| op == stranded_change),
            "change past the risky gap must be force-spent too"
        );
    }

    /// The nudge and the rescue must agree: the summary counts exactly the coins a plan would
    /// force, so a banner built on it can always be satisfied by one send.
    #[test]
    fn gap_stranded_value_counts_only_rescuable_coins() {
        let mut f = Fixture::new();
        f.fund(0, 1_000_000, 100);
        assert_eq!(
            f.wallet.gap_stranded_value(f.master_appkey, NUDGE_BAR),
            (0, 0)
        );

        f.fund(30, 500_000, 101);
        // Stranded and above its spend cost at the 1 sat/vB relay floor, but below it at the
        // summary's 10 sat/vB bar — pins that the bar is 10, not merely relayable.
        f.fund(45, 300, 102);
        assert_eq!(
            f.wallet.gap_stranded_value(f.master_appkey, NUDGE_BAR),
            (1, 500_000)
        );
    }

    /// The plan spends the nudge's exact coin set — nothing reachable, nothing extra — into a
    /// single output, and planning commits the wallet to nothing.
    #[test]
    fn consolidation_spends_exactly_the_nudged_coins_into_one_change_output() {
        let mut f = Fixture::new();
        f.fund(0, 1_000_000, 100);
        let stranded_ext = f.fund(30, 500_000, 101);
        let stranded_int = f.fund_keychain(BitcoinAccountKeychain::internal(), 25, 200_000, 102);
        let revealed_before = f.last_revealed_internal();

        let plan = f.plan_stranded(10.0).unwrap();

        let planned: BTreeSet<OutPoint> = plan.selected_outpoints().collect();
        assert_eq!(planned, BTreeSet::from([stranded_ext, stranded_int]));
        assert!(plan.recipients.is_empty());
        let change = plan.change_value.expect("the one output is change");
        assert_eq!(
            plan.fee + change,
            700_000,
            "every input sat is accounted for"
        );

        let candidates = [
            Candidate {
                input_count: 1,
                value: 500_000,
                weight: TR_KEYSPEND_TXIN_WEIGHT,
                is_segwit: true,
            },
            Candidate {
                input_count: 1,
                value: 200_000,
                weight: TR_KEYSPEND_TXIN_WEIGHT,
                is_segwit: true,
            },
        ];
        let mut cs = CoinSelector::new(&candidates);
        cs.select(0);
        cs.select(1);
        let implied = cs
            .implied_feerate(
                TargetOutputs::fund_outputs([]),
                Drain {
                    weights: DrainWeights::TR_KEYSPEND,
                    value: change,
                },
            )
            .expect("valid selection")
            .as_sat_vb();
        assert!(
            (10.0..10.5).contains(&implied),
            "the plan pays the requested feerate, got {implied} sat/vB"
        );

        assert_eq!(
            f.last_revealed_internal(),
            revealed_before,
            "planning must not reveal"
        );
    }

    fn refusal(err: &anyhow::Error) -> ConsolidateError {
        *err.downcast_ref::<ConsolidateError>()
            .expect("the planner refuses with a ConsolidateError")
    }

    #[test]
    fn capped_consolidation_moves_the_largest_coins() {
        let mut f = Fixture::new();
        f.fund(0, 100_000, 100);
        let large = f.fund(1, 3_000_000, 101);
        let medium = f.fund(2, 2_000_000, 102);

        let plan = f
            .wallet
            .plan_consolidate_wallet(f.master_appkey, 10.0, Some(2), &[])
            .unwrap();
        assert_eq!(
            plan.selected_outpoints().collect::<BTreeSet<_>>(),
            BTreeSet::from([large, medium])
        );

        let err = f
            .wallet
            .plan_consolidate_wallet(f.master_appkey, 10.0, Some(0), &[])
            .unwrap_err();
        assert_eq!(
            err.downcast_ref::<SelectCoinsError>(),
            Some(&SelectCoinsError::InputLimitExceeded { max_inputs: 0 })
        );
    }

    /// The user report: More showed "Consolidate (2)" and the sheet, at 3900 sat/vB, failed with
    /// "there are no coins to consolidate". Both coins cost more to spend than they hold at that
    /// rate, and the error has to say so.
    #[test]
    fn consolidating_coins_not_worth_moving_says_why() {
        let mut f = Fixture::new();
        f.fund(0, 100_000, 100);
        f.fund(1, 100_000, 101);
        assert_eq!(f.wallet.utxo_count(f.master_appkey), 2);

        let err = f.plan_all(3900.0).unwrap_err();
        assert_eq!(
            err.downcast_ref::<ConsolidateError>(),
            Some(&ConsolidateError::TooFewWorthMoving {
                held: 2,
                worth_moving: 0,
                input_cost: 224_250,
                feerate: 3900.0,
            })
        );
        assert_eq!(
            err.to_string(),
            "None of the 2 coins is worth more than the ~224,250 sat it costs to spend at 3900 \
             sat/vB. Pick a lower feerate."
        );
        assert!(refusal(&err).rate_dependent());
    }

    /// Merging one coin into one coin only pays a fee, whether the feerate or the devices' nonces
    /// leave it the only one.
    #[test]
    fn a_whole_wallet_consolidation_of_one_coin_is_refused() {
        let mut f = Fixture::new();
        f.fund(0, 100_000, 100);
        f.fund(1, 1_000_000, 101);

        let err = f.plan_all(2000.0).unwrap_err();
        assert_eq!(
            err.downcast_ref::<ConsolidateError>(),
            Some(&ConsolidateError::TooFewWorthMoving {
                held: 2,
                worth_moving: 1,
                input_cost: 115_000,
                feerate: 2000.0,
            })
        );
        assert!(err.to_string().contains("only pays a fee"), "got: {err}");
        assert!(refusal(&err).rate_dependent());

        let err = f
            .wallet
            .plan_consolidate_wallet(f.master_appkey, 10.0, Some(1), &[])
            .unwrap_err();
        assert_eq!(
            err.downcast_ref::<ConsolidateError>(),
            Some(&ConsolidateError::InputLimitTooLow { max_inputs: 1 })
        );
        assert!(!refusal(&err).rate_dependent());
    }

    /// At 3900 sat/vB neither coin is worth moving, but the cap already rules the merge out, and a
    /// lower feerate would not change that.
    #[test]
    fn a_cap_below_the_merge_is_not_blamed_on_the_feerate() {
        let mut f = Fixture::new();
        f.fund(0, 100_000, 100);
        f.fund(1, 100_000, 101);

        let err = f
            .wallet
            .plan_consolidate_wallet(f.master_appkey, 3900.0, Some(1), &[])
            .unwrap_err();
        assert_eq!(
            refusal(&err),
            ConsolidateError::InputLimitTooLow { max_inputs: 1 }
        );
        assert!(!refusal(&err).rate_dependent());
    }

    /// A lower feerate makes the coin worth moving either way. That is all a rescue needs, while
    /// a merge is still one coin short.
    #[test]
    fn one_coin_not_worth_moving_is_the_feerates_doing_only_for_a_rescue() {
        let mut f = Fixture::new();
        f.fund(0, 100_000, 100);
        let err = f.plan_all(3900.0).unwrap_err();
        assert_eq!(refusal(&err), ConsolidateError::TooFewCoins { held: 1 });
        assert!(!refusal(&err).rate_dependent());
        assert_eq!(
            err.to_string(),
            "There is only one coin, and merging one coin only pays a fee."
        );

        let mut f = Fixture::new();
        f.fund(30, 100_000, 100);
        let err = f.plan_stranded(3900.0).unwrap_err();
        assert_eq!(
            refusal(&err),
            ConsolidateError::TooFewWorthMoving {
                held: 1,
                worth_moving: 0,
                input_cost: 224_250,
                feerate: 3900.0,
            }
        );
        assert!(refusal(&err).rate_dependent());
        assert!(
            err.to_string().ends_with("Pick a lower feerate."),
            "got: {err}"
        );
    }

    #[test]
    fn an_amount_the_balance_covers_but_the_cap_does_not_is_an_input_limit_error() {
        let mut f = Fixture::new();
        for i in 0..3 {
            f.fund(i, 100_000, 100 + i);
        }

        for send_to in [
            SendRequest {
                recipients: vec![(f.recipient.clone(), 250_000)],
                drain: None,
            },
            SendRequest {
                recipients: vec![],
                drain: Some(f.recipient.clone()),
            },
        ] {
            let err = f
                .wallet
                .plan_send(f.master_appkey, send_to.clone(), 1.0, Some(0))
                .unwrap_err();
            assert_eq!(
                err.downcast_ref::<SelectCoinsError>(),
                Some(&SelectCoinsError::InputLimitExceeded { max_inputs: 0 }),
                "{send_to:?}"
            );
        }

        let err = f
            .wallet
            .plan_send(
                f.master_appkey,
                SendRequest {
                    recipients: vec![(f.recipient.clone(), 250_000)],
                    drain: None,
                },
                1.0,
                Some(2),
            )
            .unwrap_err();
        assert_eq!(
            err.downcast_ref::<SelectCoinsError>(),
            Some(&SelectCoinsError::InputLimitExceeded { max_inputs: 2 })
        );

        let err = f
            .wallet
            .plan_send(
                f.master_appkey,
                SendRequest {
                    recipients: vec![(f.recipient.clone(), 400_000)],
                    drain: None,
                },
                1.0,
                Some(2),
            )
            .unwrap_err();
        assert!(
            matches!(
                err.downcast_ref::<SelectCoinsError>(),
                Some(SelectCoinsError::InsufficientFunds(_))
            ),
            "{err}"
        );
    }

    /// Stranded coins are forced into every send, but a transaction the devices can't sign
    /// rescues nothing.
    #[test]
    fn forced_stranded_coins_give_way_to_the_input_cap() {
        let mut f = Fixture::new();
        f.fund(0, 1_000_000, 100);
        f.fund(50, 20_000, 101);
        f.fund(51, 20_000, 102);

        let uncapped = f
            .wallet
            .plan_send(
                f.master_appkey,
                SendRequest {
                    recipients: vec![(f.recipient.clone(), 100_000)],
                    drain: None,
                },
                1.0,
                None,
            )
            .unwrap();
        assert_eq!(
            uncapped.input_count(),
            3,
            "the stranded coins are forced in"
        );

        let capped = f
            .wallet
            .plan_send(
                f.master_appkey,
                SendRequest {
                    recipients: vec![(f.recipient.clone(), 100_000)],
                    drain: None,
                },
                1.0,
                Some(1),
            )
            .unwrap();
        assert_eq!(capped.input_count(), 1);
        assert_eq!(capped.input_total(), 1_000_000);
    }

    /// The first of two refusals: the coins cannot cover the fee at all.
    #[test]
    fn consolidation_refuses_when_the_coins_cannot_pay_the_fee() {
        let mut f = Fixture::new();
        f.fund(0, 1_000_000, 100);
        f.fund(21, 700, 101); // above the nudge bar, below one input+output of fee at 10 sat/vB

        assert_eq!(
            f.wallet.gap_stranded_value(f.master_appkey, NUDGE_BAR),
            (1, 700)
        );
        let err = f
            .plan_stranded(10.0)
            .expect_err("700 sats cannot fund the consolidation");
        assert!(err.to_string().contains("not enough"), "got: {err}");
    }

    /// The second: the coins do cover the fee, and what is left is under the dust floor. Its own
    /// test because the two refusals answer with one message, and the case above reaches this one's
    /// branch never — it fails the subtraction, so the floor could be deleted without it noticing.
    #[test]
    fn consolidation_refuses_a_dust_change_output() {
        let mut f = Fixture::new();
        f.fund(0, 1_000_000, 100);
        // Covers the 1,110 sat fee and leaves 290: a real output, under the 330 sat relay floor.
        f.fund(21, 1_400, 101);
        assert_eq!(
            f.wallet.gap_stranded_value(f.master_appkey, NUDGE_BAR),
            (1, 1_400)
        );

        let err = f
            .plan_stranded(10.0)
            .expect_err("290 sats of change is dust");
        assert!(err.to_string().contains("not enough"), "got: {err}");

        // Same coin, same fee, 490 left: the refusal above was the floor and not a shortfall.
        let mut f = Fixture::new();
        f.fund(0, 1_000_000, 100);
        f.fund(21, 1_600, 101);
        let plan = f.plan_stranded(10.0).unwrap();
        assert_eq!(plan.change_value, Some(490));
    }

    /// Committing flows through the ordinary change allocation, and broadcasting the result is
    /// the remedy the nudge promised: the stranded set empties.
    #[test]
    fn committed_consolidation_clears_the_nudge() {
        let mut f = Fixture::new();
        f.fund(0, 1_000_000, 100);
        f.fund(30, 500_000, 101);
        f.fund(60, 400_000, 102);
        assert_eq!(
            f.wallet.gap_stranded_value(f.master_appkey, NUDGE_BAR),
            (2, 900_000)
        );

        let plan = f.plan_stranded(10.0).unwrap();
        let template = f.wallet.commit_send(&plan, &[]).unwrap();
        assert_eq!(template.fee(), Some(plan.fee), "fee shown is fee paid");
        assert_eq!(
            change_index(&template, f.master_appkey),
            0,
            "the single output rides the ordinary change allocation"
        );

        let tx = template.to_rust_bitcoin_tx();
        assert_eq!(tx.output.len(), 1, "consolidation has exactly one output");
        assert_eq!(tx.output[0].value.to_sat(), plan.change_value.unwrap());
        let spent: BTreeSet<OutPoint> = tx.input.iter().map(|txin| txin.previous_output).collect();
        assert_eq!(spent, plan.selected_outpoints().collect::<BTreeSet<_>>());

        f.wallet.broadcast_success(tx);
        assert_eq!(
            f.wallet.gap_stranded_value(f.master_appkey, NUDGE_BAR),
            (0, 0),
            "the remedy clears the nudge"
        );
    }

    /// A coin the nudge mentioned but that costs more to move than it carries at the rate the user
    /// picked is left where it is. The nudge's bar is a hypothetical — worth telling you about — and
    /// this is the real price.
    ///
    /// The trade-off is deliberate and has a cost worth naming: the remedy does not clear the nudge
    /// here. The coin stays out of a restore's reach and the banner keeps saying so, correctly,
    /// because at this rate moving it would burn more than it holds. A later consolidation at a
    /// lower rate rescues it.
    #[test]
    fn a_coin_not_worth_moving_at_the_chosen_rate_is_left_where_it_is() {
        let mut f = Fixture::new();
        f.fund(0, 1_000_000, 100);
        let worth_moving = f.fund(30, 500_000, 101);
        // ~575 sats of input cost at 10 sat/vB, ~2,875 at 50: above the nudge's bar, under the
        // price of moving it at the rate this plan pays.
        f.fund(51, 1_500, 102);
        assert_eq!(
            f.wallet.gap_stranded_value(f.master_appkey, NUDGE_BAR),
            (2, 501_500),
            "the nudge counts it, because at an ordinary rate its rescue pays for itself"
        );

        let plan = f.plan_stranded(50.0).unwrap();
        assert_eq!(
            plan.selected_outpoints().collect::<BTreeSet<_>>(),
            BTreeSet::from([worth_moving]),
            "only the coin whose rescue is worth its own fee at this rate"
        );

        let template = f.wallet.commit_send(&plan, &[]).unwrap();
        f.wallet.broadcast_success(template.to_rust_bitcoin_tx());
        assert_eq!(
            f.wallet.gap_stranded_value(f.master_appkey, NUDGE_BAR),
            (1, 1_500),
            "so the nudge survives its own remedy, still naming the coin left behind"
        );
    }

    /// Whole-wallet consolidation: every coin worth moving at the chosen rate goes into one
    /// output, and one that is not stays where it is. Cleaning up should not cost more than the
    /// mess — a coin carrying less than its own input cost makes the user poorer by merging it, and
    /// forfeits spending it later at a rate where it pays.
    #[test]
    fn all_scope_leaves_behind_what_costs_more_than_it_carries() {
        let mut f = Fixture::new();
        let reachable = f.fund(0, 1_000_000, 100);
        let stranded = f.fund(30, 500_000, 101);
        let dust = f.fund(1, 1_500, 102); // ~2,875 sats of input cost at the plan rate
        assert_eq!(f.wallet.utxo_count(f.master_appkey), 3);
        let revealed_before = f.last_revealed_internal();

        let plan = f.plan_all(50.0).unwrap();
        assert_eq!(
            f.last_revealed_internal(),
            revealed_before,
            "planning must not reveal"
        );
        let planned: BTreeSet<OutPoint> = plan.selected_outpoints().collect();
        assert_eq!(planned, BTreeSet::from([reachable, stranded]));
        assert!(
            !planned.contains(&dust),
            "merging it would cost more than it carries"
        );
        assert!(plan.recipients.is_empty());
        assert_eq!(
            plan.fee + plan.change_value.unwrap(),
            1_500_000,
            "every input sat is accounted for"
        );
    }

    /// Moving one coin into one coin is a pure fee burn for a coin already within reach and the
    /// entire point for one a restore would miss.
    #[test]
    fn a_lone_coin_is_moved_only_when_it_is_stranded() {
        let mut f = Fixture::new();
        f.fund(0, 500_000, 100);
        let err = f.plan_all(10.0).unwrap_err();
        assert_eq!(
            err.to_string(),
            "There is only one coin, and merging one coin only pays a fee."
        );
        assert_eq!(refusal(&err), ConsolidateError::TooFewCoins { held: 1 });
        assert!(!refusal(&err).rate_dependent());

        let mut f = Fixture::new();
        f.fund(30, 500_000, 100);
        let plan = f
            .plan_stranded(10.0)
            .expect("past RISKY_GAP a restore would miss it, so moving it is the point");
        assert_eq!(plan.input_count(), 1);
    }

    /// The shortfall guard is scope-independent, and says so without calling reachable coins
    /// stranded.
    #[test]
    fn all_scope_refuses_when_the_coins_cannot_pay_the_fee() {
        let mut f = Fixture::new();
        // 700 each: above the ~575 sat cost of its own input at this rate, so both survive into
        // the set, and 1,400 together is still under the ~1,685 sat fee for two inputs.
        f.fund(0, 700, 100);
        f.fund(1, 700, 101);
        let err = f
            .plan_all(10.0)
            .expect_err("1,400 sats cannot fund two inputs and an output");
        assert!(err.to_string().contains("not enough"), "got: {err}");
        assert!(
            !err.to_string().contains("stranded"),
            "reachable coins must not be described as stranded: {err}"
        );
        assert!(refusal(&err).rate_dependent());
    }

    /// Rescue must not cost the user their send. A coin worth less than it costs to spend is
    /// left out of the spendable figure, so forcing it would set a target the selection cannot
    /// fund and send max would fail outright on a wallet with a full balance.
    #[test]
    fn a_stranded_coin_below_its_spend_cost_is_left_alone() {
        let mut f = Fixture::new();
        f.fund(0, 1_000_000, 100);
        let dust = f.fund(21, 300, 101); // past the risky gap, under its own spend cost here

        let available =
            f.wallet
                .calculate_avaliable_value(f.master_appkey, [f.recipient.clone()], 10.0, None);
        let plan = match f.wallet.plan_send(
            f.master_appkey,
            SendRequest {
                recipients: vec![],
                drain: Some(f.recipient.clone()),
            },
            10.0,
            None,
        ) {
            Ok(plan) => plan,
            Err(e) => panic!("wallet advertises {available} spendable but send max fails: {e}"),
        };
        assert!(
            !plan.selected_outpoints().any(|op| op == dust),
            "moving it costs more than it carries, so it stays where it is"
        );
    }

    #[test]
    fn send_max_plans_have_no_change_and_commit_allocates_nothing() {
        let mut f = Fixture::new();
        f.fund(0, 1_000_000, 100);

        let plan = f
            .wallet
            .plan_send(
                f.master_appkey,
                SendRequest {
                    recipients: vec![],
                    drain: Some(f.recipient.clone()),
                },
                1.0,
                None,
            )
            .unwrap();
        assert_eq!(plan.change_value, None);

        f.wallet.commit_send(&plan, &[]).unwrap();
        assert_eq!(f.last_revealed_internal(), None);
    }

    /// The app shows the available figure as Send Max's amount, so the plan must pay exactly it,
    /// capped or not.
    #[test]
    fn send_max_pays_exactly_what_is_available() {
        let mut f = Fixture::new();
        for (i, value) in [500_000, 20_000, 7_000, 300].into_iter().enumerate() {
            f.fund(i as u32, value, 100 + i as u32);
        }

        for max_inputs in [None, Some(2)] {
            let available = f.wallet.calculate_avaliable_value(
                f.master_appkey,
                [f.recipient.clone()],
                10.0,
                max_inputs,
            );
            let plan = f
                .wallet
                .plan_send(
                    f.master_appkey,
                    SendRequest {
                        recipients: vec![],
                        drain: Some(f.recipient.clone()),
                    },
                    10.0,
                    max_inputs,
                )
                .unwrap();
            assert_eq!(
                plan.recipient_value(0),
                Some(available as u64),
                "{max_inputs:?}"
            );
        }
    }

    /// A drain beside fixed recipients takes what they leave, with no change of its own.
    #[test]
    fn a_drain_takes_what_the_fixed_recipients_leave() {
        let mut f = Fixture::new();
        f.fund(0, 500_000, 100);
        f.fund(1, 20_000, 101);

        let available = f.wallet.calculate_avaliable_value(
            f.master_appkey,
            [f.recipient.clone(), f.recipient.clone()],
            10.0,
            None,
        );
        let plan = f
            .wallet
            .plan_send(
                f.master_appkey,
                SendRequest {
                    recipients: vec![(f.recipient.clone(), 100_000)],
                    drain: Some(f.recipient.clone()),
                },
                10.0,
                None,
            )
            .unwrap();
        assert_eq!(plan.change_value, None);
        assert_eq!(plan.recipient_value(0), Some(100_000));
        assert_eq!(plan.recipient_value(1), Some(available as u64 - 100_000));
    }

    /// A send-max plan's amount is fixed when the plan is. A deposit landing while the user picks
    /// signers must not move it, so the review screen has to read the amount from the plan — the
    /// wallet's live answer to "what is the max?" is a number this transaction does not pay.
    #[test]
    fn a_deposit_after_planning_does_not_move_a_send_max_amount() {
        let mut f = Fixture::new();
        f.fund(0, 1_000_000, 100);

        let plan = f
            .wallet
            .plan_send(
                f.master_appkey,
                SendRequest {
                    recipients: vec![],
                    drain: Some(f.recipient.clone()),
                },
                1.0,
                None,
            )
            .unwrap();
        let planned = plan.recipient_value(0).expect("the one recipient");

        f.fund(1, 5_000_000, 101);
        assert_eq!(
            plan.recipient_value(0),
            Some(planned),
            "the plan is a snapshot, not a view of the wallet"
        );

        let paid = f
            .wallet
            .commit_send(&plan, &[])
            .unwrap()
            .to_rust_bitcoin_tx()
            .output
            .iter()
            .find(|txo| txo.script_pubkey == f.recipient.script_pubkey())
            .expect("the recipient is paid")
            .value
            .to_sat();
        assert_eq!(paid, planned, "the amount shown is the amount paid");
    }

    /// A reveal the wallet only learned about from a sync must survive a restart, and the coin it
    /// makes visible must stay spendable. The reveal was the exact changeset `apply_update`
    /// discarded, so every reload re-indexed stored txs against a too-narrow window and the coin
    /// showed in the balance but never in coin selection.
    #[test]
    fn a_synced_reveal_survives_a_restart_and_its_coin_stays_spendable() {
        const VALUE: u64 = 1_000_000;

        let db = Arc::new(Mutex::new(rusqlite::Connection::open_in_memory().unwrap()));
        let master_appkey =
            MasterAppkey::derive_from_rootkey(Point::random(&mut rand::thread_rng()));
        let recipient = bitcoin::Address::from_str("bc1qw508d6qejxtdg4y5r3zarvary0c5xw7kv8f3t4")
            .unwrap()
            .require_network(NETWORK)
            .unwrap();
        let external = (master_appkey, BitcoinAccountKeychain::external());
        let blocks = [
            BlockId {
                height: 0,
                hash: bitcoin::constants::genesis_block(NETWORK).block_hash(),
            },
            BlockId {
                height: 100,
                hash: BlockHash::from_byte_array([100u8; 32]),
            },
        ];

        // First run: a sync reports activity at an index the wallet had not revealed itself.
        let far;
        {
            let (client, _handler) = chain_client(&db);
            let mut wallet = CoordSuperWallet::load_or_init(db.clone(), NETWORK, client).unwrap();
            wallet.list_addresses(master_appkey);

            // Past the window the wallet re-derives at load, so only the persisted reveal can
            // bring the coin back: inside it the load-time re-index finds the coin unaided and the
            // test would pass with or without the fix. Read off the wallet rather than written as
            // a literal, so widening the lookahead cannot quietly make this vacuous.
            far = wallet.lookahead() + 10;

            let tx = bitcoin::Transaction {
                version: bitcoin::transaction::Version::TWO,
                lock_time: bitcoin::absolute::LockTime::ZERO,
                input: vec![TxIn::default()],
                output: vec![TxOut {
                    value: Amount::from_sat(VALUE),
                    script_pubkey: crate::bitcoin::peek_spk(
                        master_appkey,
                        BitcoinBip32Path {
                            account_keychain: BitcoinAccountKeychain::external(),
                            index: NormalIndex::new(far)
                                .expect("far is lookahead + 10, well inside the normal range"),
                        },
                    ),
                }],
            };
            let mut tx_update = TxUpdate::default();
            tx_update.txs = vec![Arc::new(tx.clone())];
            tx_update.anchors = [(
                ConfirmationBlockTime {
                    block_id: blocks[1],
                    confirmation_time: 1_700_000_000,
                },
                tx.compute_txid(),
            )]
            .into();

            wallet
                .apply_update(bdk_electrum_streaming::Update {
                    tx_update,
                    last_active_indices: [(external, far)].into(),
                    chain_update: Some(CheckPoint::from_block_ids(blocks).unwrap()),
                })
                .unwrap();

            assert!(
                wallet.calculate_avaliable_value(master_appkey, [recipient.clone()], 1.0, None) > 0,
                "the coin is spendable in the session that discovered it"
            );
        }

        // Restart: same database, fresh wallet.
        let (client, _handler) = chain_client(&db);
        let mut wallet = CoordSuperWallet::load_or_init(db.clone(), NETWORK, client).unwrap();
        wallet.list_addresses(master_appkey);

        assert_eq!(
            wallet.tx_graph.index.last_revealed_index(external),
            Some(far),
            "the frontier the sync established must be on disk"
        );
        let available = wallet.calculate_avaliable_value(master_appkey, [recipient], 1.0, None);
        assert!(
            available > 0,
            "balance and send max must agree across a restart; send max saw {available}"
        );
    }

    #[test]
    fn a_plan_outlived_by_its_coins_errors_instead_of_committing() {
        let mut f = Fixture::new();
        f.fund(0, 1_000_000, 100);
        let plan = f.plan(10_000);

        // A sync spends the planned coin out from under the plan.
        let coin = f.wallet.get_tx(plan.selected[0].1.txid).unwrap();
        let spend = bitcoin::Transaction {
            version: bitcoin::transaction::Version::TWO,
            lock_time: bitcoin::absolute::LockTime::ZERO,
            input: vec![TxIn {
                previous_output: plan.selected[0].1,
                ..Default::default()
            }],
            output: vec![TxOut {
                value: coin.output[0].value - Amount::from_sat(500),
                script_pubkey: bitcoin::ScriptBuf::new_op_return([]),
            }],
        };
        let block = BlockId {
            height: 101,
            hash: BlockHash::from_byte_array([101u8; 32]),
        };
        let mut tx_update = TxUpdate::default();
        tx_update.txs = vec![Arc::new(spend.clone())];
        tx_update.anchors = [(
            ConfirmationBlockTime {
                block_id: block,
                confirmation_time: 1_700_000_100,
            },
            spend.compute_txid(),
        )]
        .into();
        f.blocks.push(block);
        f.wallet
            .apply_update(bdk_electrum_streaming::Update {
                tx_update,
                last_active_indices: Default::default(),
                chain_update: Some(CheckPoint::from_block_ids(f.blocks.iter().copied()).unwrap()),
            })
            .unwrap();

        let err = f.wallet.commit_send(&plan, &[]).unwrap_err();
        assert!(
            err.to_string().contains("no longer spendable"),
            "the one real failure mode is a spent planned input: {err}"
        );
        assert_eq!(
            f.last_revealed_internal(),
            None,
            "a failed commit must not allocate"
        );

        // Staleness is recoverable: a fresh plan over what is actually left commits fine.
        f.fund(1, 1_000_000, 102);
        let fresh = f.plan(10_000);
        let template = f.wallet.commit_send(&fresh, &[]).unwrap();
        assert_eq!(change_index(&template, f.master_appkey), 0);
    }

    /// The asymmetry's obligation. The indexer reaches a frontier the server was never asked
    /// about, so a reveal we derived locally has to become a subscription — otherwise the coin is
    /// spendable while its own spend goes unseen.
    #[test]
    fn a_frontier_reached_locally_is_pushed_to_the_chain_source() {
        use bdk_electrum_streaming::ClientAction;

        let mut f = Fixture::new();
        let keychain = BitcoinAccountKeychain::internal();
        let far = 400; // past SUBSCRIPTION_LOOKAHEAD, so only a fresh descriptor covers it
        f.fund_keychain(keychain, far, 60_000, 100);

        let asked = f.handler.drain_tracked().into_iter().fold(
            BTreeMap::<KeychainId, u32>::new(),
            |mut widest, action| {
                if let ClientAction::AddDescriptor {
                    keychain,
                    next_index,
                    ..
                } = action
                {
                    let entry = widest.entry(keychain).or_default();
                    *entry = (*entry).max(next_index);
                }
                widest
            },
        );

        assert_eq!(
            asked.get(&(f.master_appkey, keychain)).copied(),
            Some(far + 1),
            "the keychain that revealed locally is the one the server must be told about: {asked:?}"
        );
    }

    /// Pasting one of our own addresses is how a user moves coins between their own wallets. The
    /// app labels such a recipient off the same index the wallet derives it at, so a template
    /// that hands the device a bare foreign script leaves the two surfaces disagreeing about
    /// what is being approved.
    #[test]
    fn a_recipient_we_derive_is_claimed_so_the_device_can_name_it() {
        let mut f = Fixture::new();
        f.fund(0, 1_000_000, 100);
        let own_path = BitcoinBip32Path {
            account_keychain: BitcoinAccountKeychain::external(),
            index: NormalIndex::new(7).unwrap(),
        };
        let own_address = bitcoin::Address::from_script(
            &crate::bitcoin::peek_spk(f.master_appkey, own_path),
            NETWORK,
        )
        .unwrap();

        let plan = f
            .wallet
            .plan_send(
                f.master_appkey,
                SendRequest {
                    recipients: vec![(own_address, 500_000)],
                    drain: None,
                },
                1.0,
                None,
            )
            .unwrap();
        let template = f.wallet.commit_send(&plan, &[]).unwrap();
        let prompt = template.as_seen_by(f.master_appkey).user_prompt(NETWORK);

        // Change first, then the recipient, both ours: with nothing foreign left to contrast it
        // against, the change output stops being the skippable half of an ordinary send and is
        // disclosed too.
        assert_eq!(
            prompt
                .recipients
                .iter()
                .map(|r| (r.amount.to_sat(), r.owned))
                .collect::<Vec<_>>(),
            vec![
                (
                    plan.change_value.expect("send has change"),
                    Some(BitcoinBip32Path {
                        account_keychain: BitcoinAccountKeychain::internal(),
                        index: NormalIndex::ZERO,
                    })
                ),
                (500_000, Some(own_path)),
            ]
        );
        // Nothing leaves, so the fee warning measures itself against the self-spend total
        // instead of dividing by a foreign value of zero.
        assert_eq!(prompt.foreign_value(), None);
        assert_eq!(prompt.value_at_risk(), prompt.value_moved());
    }
}
