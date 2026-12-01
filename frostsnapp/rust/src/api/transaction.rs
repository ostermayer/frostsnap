use std::collections::HashSet;
use std::sync::atomic::AtomicBool;
use std::sync::{Arc, RwLock};

use bitcoin::{Address, OutPoint};
use flutter_rust_bridge::frb;
use frostsnap_coordinator::bitcoin::send::{CoinChoice, UnspendableCoin};
use frostsnap_core::{AccessStructureId, DeviceId, MasterAppkey};

use crate::api::bitcoin::BitcoinNetworkExt;
use crate::api::broadcast::Broadcast;
use crate::api::send::SendPlan;
use crate::frb_generated::RustAutoOpaque;
use frostsnapp_macros::broadcast_handle;

use super::{
    coordinator::{AccessStructure, Coordinator, FrostKey},
    super_wallet::SuperWallet,
};

#[derive(Default, Clone, Copy, PartialEq)]
pub enum ConfirmationTarget {
    Low,
    #[default]
    Medium,
    High,
    /// Custom feerate.
    Custom(f32),
}

impl ConfirmationTarget {
    #[frb(sync)]
    pub fn feerate(self, estimates: Option<ConfirmationEstimates>) -> Option<f32> {
        Some(match self {
            ConfirmationTarget::Low => estimates?.low,
            ConfirmationTarget::Medium => estimates?.medium,
            ConfirmationTarget::High => estimates?.high,
            ConfirmationTarget::Custom(feerate) => feerate,
        })
    }

    #[frb(sync)]
    pub fn is_low(&self) -> bool {
        matches!(self, Self::Low)
    }

    #[frb(sync)]
    pub fn is_medium(&self) -> bool {
        matches!(self, Self::Medium)
    }

    #[frb(sync)]
    pub fn is_high(&self) -> bool {
        matches!(self, Self::High)
    }

    #[frb(sync)]
    pub fn is_custom(&self) -> bool {
        matches!(self, Self::Custom(_))
    }
}

#[derive(Clone, Copy, PartialEq)]
#[frb(type_64bit_int)]
pub struct ConfirmationEstimates {
    /// Unix timestamp of last refresh.
    pub last_refresh: u64,
    /// 1 confirmation.
    pub low: f32,
    /// 2 confirmations.
    pub medium: f32,
    /// 3 confirmations.
    pub high: f32,
}

#[derive(Clone, Copy, PartialEq, Eq)]
#[frb(type_64bit_int)]
pub enum AmountType {
    /// Send all.
    SendMax,
    /// Value in satoshis.
    Value(u64),
}

impl AmountType {
    #[frb(sync, type_64bit_int)]
    pub fn from_value(value: u64) -> Self {
        Self::Value(value)
    }

    #[frb(sync, type_64bit_int)]
    pub fn value(&self) -> Option<u64> {
        match self {
            Self::SendMax => None,
            Self::Value(v) => Some(*v),
        }
    }

    #[frb(sync)]
    pub fn is_send_max(&self) -> bool {
        matches!(self, Self::SendMax)
    }
}

#[derive(Clone, Default)]
pub struct Recipient {
    pub address: Option<Address>,
    pub amount: Option<AmountType>,
}

impl Recipient {
    #[frb(sync)]
    pub fn new(address: Option<Address>, amount: Option<AmountType>) -> Self {
        Self { address, amount }
    }
}

pub(crate) struct BuildTxInner {
    /// Confirmation estimates.
    pub(crate) confirmation_estimates: Option<ConfirmationEstimates>,
    /// Feerate in sats/vb.
    pub(crate) confirmation_target: ConfirmationTarget,
    /// Recipients to send to and amounts.
    pub(crate) recipients: Vec<Recipient>,
    /// The selected access structure.
    pub(crate) access_id: Option<AccessStructureId>,
    /// Selected devices to sign the transaction.
    pub(crate) signers: HashSet<DeviceId>,
    /// Which coins the send spends.
    pub(crate) coins: CoinChoice,
}

impl BuildTxInner {
    fn get_or_create_recipient(&mut self, recipient: u32) -> &mut Recipient {
        let i: usize = recipient.try_into().expect("recipient index too large");
        while self.recipients.len() <= i {
            self.recipients.push(Recipient::default());
        }
        self.recipients.get_mut(i).expect("must exist")
    }

    /// Returns `None` if confirmation target is set to low/medium/high but we don't have confirmation estimates.
    fn feerate(&self) -> Option<f32> {
        self.confirmation_target
            .feerate(self.confirmation_estimates)
    }

    /// Returns `None` if no feerate is specified.
    fn available_amount(
        &self,
        super_wallet: &SuperWallet,
        master_appkey: MasterAppkey,
        recipient: u32,
    ) -> Option<u64> {
        let feerate = self.feerate()?;
        let available = super_wallet
            .inner
            .lock()
            .unwrap()
            .calculate_avaliable_value(
                master_appkey,
                self.recipients
                    .iter()
                    .skip(recipient.saturating_sub(1) as usize)
                    .filter_map(|r| r.address.clone()),
                feerate,
                &self.coins,
            );
        Some(available.max(0) as u64)
    }
}

broadcast_handle! { pub struct UnitBcast(pub Broadcast<()>); }

pub struct BuildTxState {
    pub(crate) coord: RustAutoOpaque<Coordinator>,
    pub(crate) super_wallet: SuperWallet,
    pub(crate) frost_key: FrostKey,
    pub(crate) broadcast: Broadcast<()>,
    pub(crate) is_refreshing: Arc<AtomicBool>,
    pub(crate) inner: Arc<RwLock<BuildTxInner>>,
}

impl BuildTxState {
    #[frb(sync)]
    pub fn changes(&self) -> UnitBcast {
        UnitBcast::new(self.broadcast.clone())
    }

    #[frb(sync)]
    pub fn master_appkey(&self) -> MasterAppkey {
        self.frost_key.master_appkey()
    }

    #[frb(sync)]
    pub fn confirmation_estimates(&self) -> Option<ConfirmationEstimates> {
        self.inner.read().unwrap().confirmation_estimates
    }

    #[frb(sync)]
    pub fn is_refreshing_confirmation_estimates(&self) -> bool {
        use std::sync::atomic::Ordering;

        self.is_refreshing.load(Ordering::Relaxed)
    }

    /// Refresh confirmation estimates.
    ///
    /// Returns `None` if a previous refresh request has not completed yet.
    pub fn refresh_confirmation_estimates(&self) -> anyhow::Result<Option<ConfirmationEstimates>> {
        use std::sync::atomic::Ordering;

        if self
            .is_refreshing
            .compare_exchange(false, true, Ordering::Acquire, Ordering::Relaxed)
            .is_err()
        {
            return Ok(None);
        }
        self._trigger_changed();

        let estimates = self._refresh_confirmation_estimates()?;

        self.is_refreshing.store(false, Ordering::Release);
        self._trigger_changed();

        Ok(Some(estimates))
    }

    fn _refresh_confirmation_estimates(&self) -> anyhow::Result<ConfirmationEstimates> {
        let estimates = self.super_wallet.estimate_fee(vec![3, 2, 1])?;
        let confirmation_estimates = ConfirmationEstimates {
            last_refresh: std::time::UNIX_EPOCH.elapsed()?.as_secs(),
            low: estimates[0].1 as _,
            medium: estimates[1].1 as _,
            high: estimates[2].1 as _,
        };
        let mut inner = self.inner.write().unwrap();
        if inner.confirmation_estimates != Some(confirmation_estimates) {
            inner.confirmation_estimates = Some(confirmation_estimates);
        }
        Ok(confirmation_estimates)
    }

    #[frb(sync)]
    pub fn confirmation_blocks_of_feerate(&self) -> Option<u32> {
        let inner = self.inner.read().unwrap();
        match inner.confirmation_target {
            ConfirmationTarget::Low => return Some(3),
            ConfirmationTarget::Medium => return Some(2),
            ConfirmationTarget::High => return Some(1),
            ConfirmationTarget::Custom(feerate) => {
                let targets = inner.confirmation_estimates?;
                if feerate <= targets.high {
                    return Some(1);
                }
                if feerate <= targets.medium {
                    return Some(2);
                }
                if feerate <= targets.low {
                    return Some(3);
                }
                return None;
            }
        };
    }

    /// Remaining amount that is available for recipient.
    ///
    /// Returns `None` if no feerate is specified.
    #[frb(sync)]
    pub fn available_amount(&self, recipient: u32) -> Option<u64> {
        let inner = self.inner.read().unwrap();
        inner.available_amount(
            &self.super_wallet,
            self.frost_key.master_appkey(),
            recipient,
        )
    }

    #[frb(sync)]
    pub fn access_structures(&self) -> Vec<AccessStructure> {
        self.frost_key.access_structures()
    }

    #[frb(sync)]
    pub fn available_signers(&self) -> Vec<(DeviceId, Option<String>)> {
        let access_id_opt = self.inner.read().unwrap().access_id;
        let coord_lock = self.coord.blocking_read();
        access_id_opt
            .and_then(|a_id| self.frost_key.get_access_structure(a_id))
            .map_or(Vec::new(), |access| {
                access
                    .devices()
                    .map(move |d_id| {
                        let name = coord_lock.get_device_name(d_id);
                        (d_id, name)
                    })
                    .collect::<Vec<_>>()
            })
    }

    #[frb(sync)]
    pub fn selected_signers(&self) -> Vec<DeviceId> {
        self.inner.read().unwrap().signers.iter().copied().collect()
    }

    #[frb(sync)]
    pub fn access_struct(&self) -> Option<AccessStructure> {
        let inner = self.inner.read().unwrap();
        let access_id = inner.access_id?;
        self.frost_key.get_access_structure(access_id)
    }

    #[frb(sync)]
    pub fn access_id(&self) -> Option<AccessStructureId> {
        self.inner.read().unwrap().access_id
    }

    #[frb(sync)]
    pub fn set_access_id(&self, access_id: &AccessStructureId) {
        let mut inner = self.inner.write().unwrap();
        if inner.access_id.as_ref() != Some(access_id) {
            inner.access_id = Some(*access_id);
            inner.signers.clear();
            self._trigger_changed();
        }
    }

    #[frb(sync)]
    pub fn select_signer(&self, d_id: DeviceId) {
        let mut inner = self.inner.write().unwrap();
        if inner.signers.insert(d_id) {
            self._trigger_changed();
        }
    }

    #[frb(sync)]
    pub fn deselect_signer(&self, d_id: DeviceId) {
        let mut inner = self.inner.write().unwrap();
        if inner.signers.remove(&d_id) {
            self._trigger_changed();
        }
    }

    #[frb(sync)]
    pub fn is_signer_selected(&self, d_id: DeviceId) -> bool {
        let inner = self.inner.read().unwrap();
        inner.signers.contains(&d_id)
    }

    #[frb(sync)]
    pub fn recipient_count(&self) -> u64 {
        let inner = self.inner.read().unwrap();
        inner.recipients.len() as u64
    }

    #[frb(sync)]
    pub fn recipient(&self, recipient: u32) -> Option<Recipient> {
        let inner = self.inner.read().unwrap();
        inner.recipients.get(recipient as usize).cloned()
    }

    /// Determines the target feerate.
    ///
    /// If confirmation target is not `Custom`, this value uses the `ConfirmationEstimates` to
    /// determine the feerate.
    #[frb(sync)]
    pub fn feerate(&self) -> Option<f32> {
        let inner = self.inner.read().unwrap();
        inner
            .confirmation_target
            .feerate(inner.confirmation_estimates)
    }

    #[frb(sync)]
    pub fn confirmation_target(&self) -> ConfirmationTarget {
        let inner = self.inner.read().unwrap();
        inner.confirmation_target
    }

    #[frb(sync)]
    pub fn set_confirmation_target(&self, target: ConfirmationTarget) {
        let mut inner = self.inner.write().unwrap();
        if inner.confirmation_target != target {
            inner.confirmation_target = target;
            self._trigger_changed();
        }
    }

    /// The coins this send is limited to, or `None` when the wallet chooses.
    #[frb(sync)]
    pub fn selected_coins(&self) -> Option<Vec<OutPoint>> {
        match &self.inner.read().unwrap().coins {
            CoinChoice::Automatic => None,
            CoinChoice::Manual(outpoints) => Some(outpoints.iter().copied().collect()),
        }
    }

    /// Spend exactly `outpoints` — every one of them, and no other coin. An empty list hands the
    /// choice back to the wallet: spending nothing is not a send, and leaving the form holding a
    /// choice it can never plan would only fail later and less clearly.
    ///
    /// Shared handles rather than owned outpoints, so the caller's coins survive the call: the
    /// bridge moves an owned opaque argument out of Dart.
    #[frb(sync)]
    pub fn set_selected_coins(&self, outpoints: Vec<RustAutoOpaque<OutPoint>>) {
        self.set_coins(if outpoints.is_empty() {
            CoinChoice::Automatic
        } else {
            CoinChoice::Manual(
                outpoints
                    .iter()
                    .map(|outpoint| *outpoint.blocking_read())
                    .collect(),
            )
        });
    }

    /// Let the wallet choose which coins the send spends.
    #[frb(sync)]
    pub fn use_automatic_coins(&self) {
        self.set_coins(CoinChoice::Automatic);
    }

    fn set_coins(&self, coins: CoinChoice) {
        let mut inner = self.inner.write().unwrap();
        if inner.coins != coins {
            inner.coins = coins;
            self._trigger_changed();
        }
    }

    /// Whether a coin this send is limited to can no longer be spent: spent since it was chosen,
    /// or frozen. Always false when the wallet chooses.
    ///
    /// Asked while the form is still open. The spendable figure quietly skips such a coin, so
    /// without this the amount step would blame the amount — "exceeds the selected coins" — for
    /// what is really a coin gone missing.
    #[frb(sync)]
    pub fn selected_coins_unavailable(&self) -> bool {
        let coins = self.inner.read().unwrap().coins.clone();
        // Nothing to check when the wallet chooses, and no reason to wait on its lock to say so.
        if coins == CoinChoice::Automatic {
            return false;
        }
        self.super_wallet
            .inner
            .lock()
            .unwrap()
            .check_coin_choice(self.frost_key.master_appkey(), &coins)
            .is_err()
    }

    /// Coin-select the form into a [`SendPlan`] — the moment the amount is confirmed. The plan
    /// is a pure value the flow holds and interrogates; nothing about the wallet changes until
    /// it is passed back through `SuperWallet::commit_send`.
    #[frb(sync)]
    pub fn try_finish(&self) -> Result<SendPlan, TryFinishTxError> {
        let (recipients, feerate, coins) = {
            let inner = self.inner.read().unwrap();
            let feerate = inner.feerate().ok_or(TryFinishTxError::MissingFeerate)?;
            let recipients = inner
                .recipients
                .iter()
                .filter_map(|r| Some((r.address.clone()?, r.amount?.value())))
                .collect::<Vec<_>>();
            if recipients.len() != inner.recipients.len() {
                return Err(TryFinishTxError::IncompleteRecipientValues);
            }
            (recipients, feerate, inner.coins.clone())
        };
        let plan = self
            .super_wallet
            .inner
            .lock()
            .unwrap()
            .plan_send(self.frost_key.master_appkey(), recipients, feerate, &coins)
            .map_err(|err| TryFinishTxError::from_plan_error(&err))?;
        Ok(SendPlan(plan))
    }

    #[frb(sync)]
    pub fn set_recipient_with_uri(&self, recipient: u32, uri: &str) -> Result<(), String> {
        let info = self
            .super_wallet
            .network
            .validate_destination_address(uri)?;

        let mut inner = self.inner.write().unwrap();
        let r = inner.get_or_create_recipient(recipient);

        let mut changed = false;
        if r.address.as_ref() != Some(&info.address) {
            r.address = Some(info.address);
            changed = true;
        }
        if r.amount != info.amount.map(AmountType::Value) {
            r.amount = info.amount.map(AmountType::Value);
            changed = true;
        }
        if changed {
            self._trigger_changed();
        }

        Ok(())
    }

    #[frb(sync)]
    pub fn remove_recipient(&self, recipient: u32) -> bool {
        let i: usize = recipient
            .try_into()
            .expect("recipient index must fit into usize");
        let mut inner = self.inner.write().unwrap();
        if inner.recipients.len() <= i {
            false
        } else {
            inner.recipients.remove(i);
            self._trigger_changed();
            true
        }
    }

    #[frb(sync)]
    pub fn set_address(&self, recipient: u32, address: &Address) {
        let mut inner = self.inner.write().unwrap();
        let r = inner.get_or_create_recipient(recipient);
        if r.address.as_ref() != Some(address) {
            r.address = Some(address.clone());
            self._trigger_changed();
        }
    }

    #[frb(sync)]
    pub fn clear_address(&self, recipient: u64) {
        let i: usize = recipient
            .try_into()
            .expect("recipient index must fit in usize");
        let mut inner = self.inner.write().unwrap();
        let addr_opt = inner.recipients.get_mut(i).map(|r| &mut r.address);
        if let Some(addr) = addr_opt {
            if addr.is_some() {
                *addr = None;
                self._trigger_changed();
            }
        }
    }

    #[frb(sync)]
    pub fn set_amount(&self, recipient: u32, amount: u64) {
        let mut inner = self.inner.write().unwrap();
        let r = inner.get_or_create_recipient(recipient);
        if r.amount != Some(AmountType::Value(amount)) {
            r.amount = Some(AmountType::Value(amount));
            self._trigger_changed();
        }
    }

    #[frb(sync)]
    pub fn set_send_max(&self, recipient: u32) {
        let mut inner = self.inner.write().unwrap();
        let r = inner.get_or_create_recipient(recipient);
        if r.amount != Some(AmountType::SendMax) {
            r.amount = Some(AmountType::SendMax);
            self._trigger_changed();
        }
    }

    #[frb(sync)]
    pub fn clear_amount(&self, recipient: u32) {
        let mut inner = self.inner.write().unwrap();
        if let Some(r) = inner.recipients.get_mut(recipient as usize) {
            if r.amount.is_some() {
                r.amount = None;
                self._trigger_changed();
            }
        }
    }

    /// Only returns `Some` if the amount is valid and a recipient address is provided.
    #[frb(sync)]
    pub fn amount(&self, recipient: u32) -> Result<u64, AmountError> {
        let available = self
            .available_amount(recipient)
            .ok_or(AmountError::UnspecifiedFeerate)?;
        if available == 0 {
            // TODO: Have amount below dust error.
            return Err(AmountError::NoAmountAvailable);
        }

        let r = self.recipient(recipient);

        let amount = match r
            .as_ref()
            .and_then(|r| r.amount)
            .ok_or(AmountError::UnspecifiedAmount)?
        {
            AmountType::SendMax => available,
            AmountType::Value(target) => {
                if target > available {
                    return Err(AmountError::TargetExceedsAvailable { target, available });
                }
                target
            }
        };

        let addr = r
            .and_then(|r| r.address.clone())
            .ok_or(AmountError::UnspecifiedAddress)?;

        let min_non_dust = addr.script_pubkey().minimal_non_dust().to_sat();
        if amount < min_non_dust {
            return Err(AmountError::AmountBelowDust { min_non_dust });
        }

        Ok(amount)
    }

    #[frb(sync)]
    pub fn is_send_max(&self, recipient: u32) -> bool {
        let inner = self.inner.read().unwrap();
        inner
            .recipients
            .get(recipient as usize)
            .map_or(false, |r| match r.amount {
                None => false,
                Some(t) => t.is_send_max(),
            })
    }

    #[frb(sync)]
    pub fn toggle_send_max(&self, recipient: u32, fallback_amount: Option<u64>) -> bool {
        let mut is_send_max = false;
        let mut inner = self.inner.write().unwrap();
        if let Some(r) = inner.recipients.get_mut(recipient as usize) {
            is_send_max = r.amount == Some(AmountType::SendMax);
            r.amount = if is_send_max {
                fallback_amount.map(AmountType::Value)
            } else {
                Some(AmountType::SendMax)
            };
            self._trigger_changed();
        }
        is_send_max
    }

    fn _trigger_changed(&self) {
        self.broadcast.add(&());
    }
}

#[derive(Debug)]
pub enum AmountError {
    UnspecifiedFeerate,
    UnspecifiedAmount,
    UnspecifiedAddress,
    NoAmountAvailable,
    AmountBelowDust { min_non_dust: u64 },
    TargetExceedsAvailable { target: u64, available: u64 },
}

#[derive(Debug)]
pub enum TryFinishTxError {
    /// Occurs when feerate target set to low/medium/high, however, we do not have feerate estimates.
    MissingFeerate,
    IncompleteRecipientValues,
    InsufficientBalance,
    /// A coin the user selected can no longer be spent: it was spent since they chose it, or it
    /// has been frozen. The selection needs fixing, not the amount.
    SelectedCoinsUnavailable,
}

impl TryFinishTxError {
    /// What a refusal from planning means for the form. Only a coin choice that cannot be spent
    /// arrives typed; every other refusal is a balance the outputs and the fee outrun. The whole
    /// chain is searched, so context or a wrapping error added later cannot hide the type.
    fn from_plan_error(err: &anyhow::Error) -> Self {
        if err
            .chain()
            .any(|cause| cause.downcast_ref::<UnspendableCoin>().is_some())
        {
            Self::SelectedCoinsUnavailable
        } else {
            Self::InsufficientBalance
        }
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum AmountDenomination {
    Bitcoin,
    Satoshi,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum ParseAmountError {
    TooPrecise,
    TooLarge,
    Invalid,
}

#[frb(sync)]
pub fn parse_amount(text: &str, denomination: AmountDenomination) -> Result<u64, ParseAmountError> {
    use bitcoin::amount::{Denomination, ParseAmountError as E};
    let denomination = match denomination {
        AmountDenomination::Bitcoin => Denomination::Bitcoin,
        AmountDenomination::Satoshi => Denomination::Satoshi,
    };
    let amount = bitcoin::Amount::from_str_in(text, denomination).map_err(|e| match e {
        E::TooPrecise(_) => ParseAmountError::TooPrecise,
        E::OutOfRange(e) if e.is_above_max() => ParseAmountError::TooLarge,
        E::InputTooLarge(_) => ParseAmountError::TooLarge,
        _ => ParseAmountError::Invalid,
    })?;
    // Also keeps the result inside Dart's int, which the bridge would otherwise saturate.
    if amount > bitcoin::Amount::MAX_MONEY {
        return Err(ParseAmountError::TooLarge);
    }
    Ok(amount.to_sat())
}

#[cfg(test)]
mod test {
    use super::*;

    fn btc(text: &str) -> Result<u64, ParseAmountError> {
        parse_amount(text, AmountDenomination::Bitcoin)
    }

    fn sat(text: &str) -> Result<u64, ParseAmountError> {
        parse_amount(text, AmountDenomination::Satoshi)
    }

    /// A chosen coin that went away sends the user back to choose coins; any other refusal from
    /// planning is a balance that falls short. Telling them apart is the whole job of the typed
    /// error, so a wrapped or stringified one must not slip through as a short balance.
    #[test]
    fn a_coin_problem_is_told_apart_from_a_short_balance() {
        use bitcoin::hashes::Hash;
        let coin = OutPoint::new(bitcoin::Txid::from_byte_array([7; 32]), 0);

        for unspendable in [
            UnspendableCoin::Frozen(coin),
            UnspendableCoin::NotHeld(coin),
        ] {
            assert!(matches!(
                TryFinishTxError::from_plan_error(&anyhow::Error::from(unspendable)),
                TryFinishTxError::SelectedCoinsUnavailable
            ));
        }
        assert!(matches!(
            TryFinishTxError::from_plan_error(&anyhow::anyhow!(
                "Insufficient balance: -100sats left for recipient 0"
            )),
            TryFinishTxError::InsufficientBalance
        ));
    }

    /// The typed refusal is found wherever it sits in the error's chain: wrapped in context, or as
    /// the source of another error, it is still a coin to choose again.
    #[test]
    fn a_coin_problem_is_found_under_context_and_as_a_source() {
        use bitcoin::hashes::Hash;
        #[derive(Debug)]
        struct Wrapper(UnspendableCoin);
        impl std::fmt::Display for Wrapper {
            fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
                write!(f, "planning failed")
            }
        }
        impl std::error::Error for Wrapper {
            fn source(&self) -> Option<&(dyn std::error::Error + 'static)> {
                Some(&self.0)
            }
        }
        let coin = OutPoint::new(bitcoin::Txid::from_byte_array([7; 32]), 0);

        let in_context = anyhow::Error::from(UnspendableCoin::Frozen(coin)).context("planning");
        let as_source = anyhow::Error::from(Wrapper(UnspendableCoin::Frozen(coin)));
        for err in [in_context, as_source] {
            assert!(
                matches!(
                    TryFinishTxError::from_plan_error(&err),
                    TryFinishTxError::SelectedCoinsUnavailable
                ),
                "{err:#}"
            );
        }
    }

    /// The same classification from what `plan_send` actually returns, not from errors built to
    /// look like it.
    #[test]
    fn planning_refusals_are_classified_as_the_wallet_gives_them() {
        use crate::test_wallet::TestWallet;
        use bitcoin::hashes::Hash;
        use std::str::FromStr;
        let w = TestWallet::new();
        let kept = w.fund(3, 500_000);
        let frozen = w.fund(4, 200_000);
        w.set_frozen(frozen, true);
        let stale = OutPoint::new(bitcoin::Txid::from_byte_array([9; 32]), 0);
        let recipient = Address::from_str("bc1qw508d6qejxtdg4y5r3zarvary0c5xw7kv8f3t4")
            .unwrap()
            .assume_checked();
        let refusal = |coins: CoinChoice, sats: u64| {
            let err = w
                .super_wallet
                .inner
                .lock()
                .unwrap()
                .plan_send(
                    w.master_appkey,
                    [(recipient.clone(), Some(sats))],
                    1.0,
                    &coins,
                )
                .expect_err("each case is refused");
            TryFinishTxError::from_plan_error(&err)
        };
        let manual = |coins: &[OutPoint]| CoinChoice::Manual(coins.iter().copied().collect());

        assert!(matches!(
            refusal(manual(&[kept, frozen]), 10_000),
            TryFinishTxError::SelectedCoinsUnavailable
        ));
        assert!(matches!(
            refusal(manual(&[kept, stale]), 10_000),
            TryFinishTxError::SelectedCoinsUnavailable
        ));
        assert!(matches!(
            refusal(manual(&[kept]), 600_000),
            TryFinishTxError::InsufficientBalance
        ));
        assert!(matches!(
            refusal(CoinChoice::Automatic, 600_000),
            TryFinishTxError::InsufficientBalance
        ));
    }

    #[test]
    fn bitcoin_amounts() {
        assert_eq!(btc("0.00000001"), Ok(1));
        assert_eq!(btc("0.0000001"), Ok(10));
        assert_eq!(btc("1.5"), Ok(150_000_000));
        assert_eq!(btc("1."), Ok(100_000_000));
        assert_eq!(btc(".5"), Ok(50_000_000));
        assert_eq!(btc("."), Ok(0));
    }

    #[test]
    fn sub_satoshi_bitcoin_amounts_are_too_precise() {
        assert_eq!(btc("0.000000001"), Err(ParseAmountError::TooPrecise));
        assert_eq!(btc("0.000000019"), Err(ParseAmountError::TooPrecise));
        assert_eq!(btc("0.00000012345"), Err(ParseAmountError::TooPrecise));
    }

    #[test]
    fn satoshi_amounts() {
        assert_eq!(sat("123"), Ok(123));
        assert_eq!(sat("1.5"), Err(ParseAmountError::TooPrecise));
    }

    #[test]
    fn too_large_amounts() {
        assert_eq!(btc("21000000"), Ok(2_100_000_000_000_000));
        assert_eq!(btc("21000000.00000001"), Err(ParseAmountError::TooLarge));
        assert_eq!(sat("2100000000000000"), Ok(2_100_000_000_000_000));
        assert_eq!(sat("2100000000000001"), Err(ParseAmountError::TooLarge));
        assert_eq!(sat("9223372036854775808"), Err(ParseAmountError::TooLarge));
        assert_eq!(sat("18446744073709551616"), Err(ParseAmountError::TooLarge));
        assert_eq!(
            btc("184467440737.09551616"),
            Err(ParseAmountError::TooLarge)
        );
    }

    #[test]
    fn malformed_amounts_are_invalid() {
        for text in ["", "abc", "1,5", "-1", " 1"] {
            assert_eq!(btc(text), Err(ParseAmountError::Invalid), "{text:?}");
            assert_eq!(sat(text), Err(ParseAmountError::Invalid), "{text:?}");
        }
    }
}
