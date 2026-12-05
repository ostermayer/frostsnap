use std::sync::atomic::AtomicBool;
use std::sync::{Arc, RwLock};

use bitcoin::{Address, OutPoint};
use flutter_rust_bridge::frb;
use frostsnap_coordinator::bitcoin::coin_select::SelectCoinsError;
use frostsnap_coordinator::bitcoin::payments_csv::MAX_PAYMENTS;
use frostsnap_coordinator::bitcoin::send::{CoinChoice, SendRequest, UnspendableCoin};
use frostsnap_core::{AccessStructureId, MasterAppkey};

use crate::api::bitcoin::BitcoinNetworkExt;
use crate::api::broadcast::Broadcast;
use crate::api::send::SendPlan;
use crate::frb_generated::RustAutoOpaque;
use frostsnapp_macros::broadcast_handle;

use super::{
    coordinator::{AccessStructure, FrostKey},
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

    /// Send max takes what the other recipients leave, so at most one recipient has it. Returns
    /// whether the form changed.
    fn set_send_max(&mut self, recipient: u32) -> bool {
        let mut changed = false;
        for (i, r) in self.recipients.iter_mut().enumerate() {
            if i != recipient as usize && r.amount == Some(AmountType::SendMax) {
                r.amount = None;
                changed = true;
            }
        }
        let r = self.get_or_create_recipient(recipient);
        if r.amount != Some(AmountType::SendMax) {
            r.amount = Some(AmountType::SendMax);
            changed = true;
        }
        changed
    }

    /// Whether `recipient` was send max before toggling, or `None` when there is no such
    /// recipient.
    fn toggle_send_max(&mut self, recipient: u32, fallback_amount: Option<u64>) -> Option<bool> {
        let r = self.recipients.get_mut(recipient as usize)?;
        let was_send_max = r.amount == Some(AmountType::SendMax);
        if was_send_max {
            r.amount = fallback_amount.map(AmountType::Value);
        } else {
            self.set_send_max(recipient);
        }
        Some(was_send_max)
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
        max_inputs: Option<u32>,
    ) -> Option<u64> {
        let feerate = self.feerate()?;
        let available = super_wallet
            .inner
            .lock()
            .unwrap()
            .calculate_avaliable_value(
                master_appkey,
                self.addresses(),
                feerate,
                max_inputs.map(|n| n as usize),
                &self.coins,
            );
        Some(self.left_for(recipient, available))
    }

    /// What automatic send max could pay `recipient` if no coin were frozen and nothing capped
    /// the inputs.
    fn available_amount_if_unfrozen(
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
            .calculate_avaliable_value_if_unfrozen(master_appkey, self.addresses(), feerate);
        Some(self.left_for(recipient, available))
    }

    /// Every address the send pays. Each one's output adds to the fee, whoever's amount is asked
    /// about.
    fn addresses(&self) -> Vec<Address> {
        self.recipients
            .iter()
            .filter_map(|r| r.address.clone())
            .collect()
    }

    /// What `available`, the most the coins pay once the fee is met, leaves for `recipient`
    /// after the other recipients' fixed amounts. Send max takes the rest, so it takes nothing
    /// from the others.
    fn left_for(&self, recipient: u32, available: i64) -> u64 {
        let others = i64::try_from(self.others_fixed(recipient)).unwrap_or(i64::MAX);
        available.saturating_sub(others).max(0) as u64
    }

    /// What the recipients other than `recipient` pay in fixed amounts.
    fn others_fixed(&self, recipient: u32) -> u64 {
        self.recipients
            .iter()
            .enumerate()
            .filter(|(i, _)| *i != recipient as usize)
            .filter_map(|(_, r)| r.amount?.value())
            .fold(0, u64::saturating_add)
    }
}

broadcast_handle! { pub struct UnitBcast(pub Broadcast<()>); }

pub struct BuildTxState {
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

    /// Remaining amount that is available for recipient, no more than a transaction of
    /// `max_inputs` inputs can spend.
    ///
    /// Returns `None` if no feerate is specified.
    #[frb(sync)]
    pub fn available_amount(&self, recipient: u32, max_inputs: u32) -> Option<u64> {
        let inner = self.inner.read().unwrap();
        inner.available_amount(
            &self.super_wallet,
            self.frost_key.master_appkey(),
            recipient,
            Some(max_inputs),
        )
    }

    /// What [`Self::available_amount`] would be if signing nonces were plentiful.
    #[frb(sync)]
    pub fn available_amount_ignoring_nonces(&self, recipient: u32) -> Option<u64> {
        let inner = self.inner.read().unwrap();
        inner.available_amount(
            &self.super_wallet,
            self.frost_key.master_appkey(),
            recipient,
            None,
        )
    }

    /// What [`Self::available_amount_ignoring_nonces`] would be for an automatic send if no coin
    /// were frozen. The difference is what freezing holds back.
    #[frb(sync)]
    pub fn available_amount_if_unfrozen(&self, recipient: u32) -> Option<u64> {
        let inner = self.inner.read().unwrap();
        inner.available_amount_if_unfrozen(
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
            self._trigger_changed();
        }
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

    /// Add an empty recipient at the end of the form, and return its index. Planning waits for
    /// it like any other, so a form never pays fewer recipients than it shows.
    #[frb(sync)]
    pub fn add_recipient(&self) -> u32 {
        let mut inner = self.inner.write().unwrap();
        inner.recipients.push(Recipient::default());
        self._trigger_changed();
        (inner.recipients.len() - 1) as u32
    }

    /// The first recipient before `recipient` that pays the same address, if any. Paying one
    /// address twice in a send is almost always a slip, so the form flags the later payment.
    #[frb(sync)]
    pub fn address_paid_before(&self, recipient: u32) -> Option<u32> {
        let inner = self.inner.read().unwrap();
        let address = inner.recipients.get(recipient as usize)?.address.as_ref()?;
        inner.recipients[..recipient as usize]
            .iter()
            .position(|r| r.address.as_ref() == Some(address))
            .map(|i| i as u32)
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
    pub fn try_finish(&self, max_inputs: u32) -> Result<SendPlan, TryFinishTxError> {
        let (request, feerate, places) = {
            let inner = self.inner.read().unwrap();
            // Every device shows each payment for the user to check, so a send makes no more
            // than this, however its recipients were added.
            if inner.recipients.len() > MAX_PAYMENTS {
                return Err(TryFinishTxError::TooManyPayments);
            }
            let feerate = inner.feerate().ok_or(TryFinishTxError::MissingFeerate)?;
            let recipients = inner
                .recipients
                .iter()
                .filter_map(|r| Some((r.address.clone()?, r.amount?.value())))
                .collect::<Vec<_>>();
            // The amount field says so too, but a form that shows every field at once must not
            // be able to plan past it: a payment below dust makes a transaction no node relays.
            let below_dust = recipients.iter().any(|(address, value)| {
                value.is_some_and(|value| {
                    value < address.script_pubkey().minimal_non_dust().to_sat()
                })
            });
            if below_dust {
                return Err(TryFinishTxError::AmountBelowDust);
            }
            // A form that pays nobody is not finished. Planning it would move a coin to change
            // and call that a send.
            if recipients.len() != inner.recipients.len() || recipients.is_empty() {
                return Err(TryFinishTxError::IncompleteRecipientValues);
            }
            let mut request = SendRequest {
                coins: inner.coins.clone(),
                ..Default::default()
            };
            // Planning pays send max after every fixed amount, so each recipient's place among
            // the plan's is kept for the review and the labels to find it.
            let last = recipients.len().saturating_sub(1);
            let mut places = Vec::with_capacity(recipients.len());
            for (address, value) in recipients {
                match value {
                    Some(value) => {
                        places.push(request.recipients.len());
                        request.recipients.push((address, value));
                    }
                    None => {
                        places.push(last);
                        let previous = request.drain.replace(address);
                        debug_assert!(
                            previous.is_none(),
                            "set_send_max keeps the form to one send-max recipient"
                        );
                    }
                }
            }
            (request, feerate, places)
        };
        let plan = self
            .super_wallet
            .inner
            .lock()
            .unwrap()
            .plan_send(
                self.frost_key.master_appkey(),
                request,
                feerate,
                Some(max_inputs as usize),
            )
            .map_err(|err| TryFinishTxError::from_plan_error(&err))?;
        Ok(SendPlan::new(plan, places))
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

    /// Set `recipient`'s address from what the user typed or pasted: an address, or a `bitcoin:`
    /// URI. The amount is left alone, so a form showing every field at once keeps the amount it
    /// shows. The URI's amount, if it names one, is returned for the form to put in its amount
    /// field.
    ///
    /// Text that names no address clears the recipient's address. A form that checks the text as
    /// it changes can then never plan a payment to an address its field no longer shows.
    #[frb(sync)]
    pub fn set_address_text(&self, recipient: u32, text: &str) -> Result<Option<u64>, String> {
        let parsed = self
            .super_wallet
            .network
            .validate_destination_address(text)
            .and_then(|info| match info.amount {
                Some(sats) if sats > bitcoin::Amount::MAX_MONEY.to_sat() => {
                    Err("Invalid BIP21 URI: the amount is over 21 million bitcoin".to_string())
                }
                _ => Ok(info),
            });
        let address = parsed.as_ref().ok().map(|info| info.address.clone());
        let mut inner = self.inner.write().unwrap();
        let r = inner.get_or_create_recipient(recipient);
        if r.address != address {
            r.address = address;
            self._trigger_changed();
        }
        parsed.map(|info| info.amount)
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
        if self.inner.write().unwrap().set_send_max(recipient) {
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
    pub fn amount(&self, recipient: u32, max_inputs: u32) -> Result<u64, AmountError> {
        let available = self
            .available_amount(recipient, max_inputs)
            .ok_or(AmountError::UnspecifiedFeerate)?;
        // Named before the amount is measured: against a choice the devices can't sign, every amount
        // would read as too large.
        if let CoinChoice::Manual(chosen) = &self.inner.read().unwrap().coins {
            if chosen.len() > max_inputs as usize {
                return Err(AmountError::TooManyCoinsChosen {
                    chosen: chosen.len() as u32,
                    max_inputs,
                });
            }
        }
        let uncapped = self
            .available_amount_ignoring_nonces(recipient)
            .unwrap_or(0);
        // Automatic selection never spends a frozen coin, so an amount only frozen coins could
        // cover is named as such rather than as a short balance. A manual choice can't hold a
        // frozen coin, so it has nothing to name.
        let automatic = matches!(self.inner.read().unwrap().coins, CoinChoice::Automatic);
        let if_unfrozen = || {
            if automatic {
                self.available_amount_if_unfrozen(recipient).unwrap_or(0)
            } else {
                0
            }
        };
        // Nothing left once the other recipients are paid says nothing about the wallet, so only
        // a recipient that pays alone, or beside send max, learns the wallet has nothing.
        let others = self.inner.read().unwrap().others_fixed(recipient);
        // A wallet whose devices can't sign anything still has a balance to measure a typed amount
        // against.
        if available == 0 && uncapped == 0 && others == 0 {
            if if_unfrozen() > 0 {
                return Err(AmountError::OnlyFrozenCoins);
            }
            // TODO: Have amount below dust error.
            return Err(AmountError::NoAmountAvailable);
        }

        let r = self.recipient(recipient);

        let amount = match r
            .as_ref()
            .and_then(|r| r.amount)
            .ok_or(AmountError::UnspecifiedAmount)?
        {
            AmountType::SendMax if available == 0 && uncapped == 0 => {
                return Err(AmountError::TakenByOtherPayments)
            }
            AmountType::SendMax => available,
            AmountType::Value(target) => {
                if target > uncapped && target <= if_unfrozen() {
                    return Err(AmountError::NeedsFrozenCoins);
                }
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
        let toggled = self
            .inner
            .write()
            .unwrap()
            .toggle_send_max(recipient, fallback_amount);
        if toggled.is_some() {
            self._trigger_changed();
        }
        toggled.unwrap_or(false)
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
    AmountBelowDust {
        min_non_dust: u64,
    },
    TargetExceedsAvailable {
        target: u64,
        available: u64,
    },
    /// The user chose more coins than the devices can sign at once. A manual choice is spent
    /// whole, so no amount fits until the choice changes.
    TooManyCoinsChosen {
        chosen: u32,
        max_inputs: u32,
    },
    /// Every coin worth spending is frozen, and automatic selection never spends a frozen one.
    OnlyFrozenCoins,
    /// The unfrozen coins can't cover the amount, and the frozen ones would.
    NeedsFrozenCoins,
    /// Send max has nothing to pay once the form's other recipients take their fixed amounts.
    TakenByOtherPayments,
}

#[derive(Debug)]
pub enum TryFinishTxError {
    /// Occurs when feerate target set to low/medium/high, however, we do not have feerate estimates.
    MissingFeerate,
    IncompleteRecipientValues,
    InsufficientBalance,
    /// The balance covers the amount but no threshold of devices has the nonces to sign the
    /// inputs it takes. Under a manual choice, the chosen coins are more than they can sign.
    NonceLimitExceeded,
    /// A coin the user selected can no longer be spent: it was spent since they chose it, or it
    /// has been frozen. The selection needs fixing, not the amount.
    SelectedCoinsUnavailable,
    /// A fixed amount is below the dust limit of the address it pays.
    AmountBelowDust,
    /// More recipients than one send pays.
    TooManyPayments,
}

impl TryFinishTxError {
    /// What a refusal from planning means for the form. A coin choice that cannot be spent and an
    /// input limit arrive typed; every other refusal is a balance the outputs and the fee outrun.
    /// The whole chain is searched, so context or a wrapping error added later cannot hide the
    /// type.
    fn from_plan_error(err: &anyhow::Error) -> Self {
        let input_limit = |cause: &(dyn std::error::Error + 'static)| {
            matches!(
                cause.downcast_ref::<SelectCoinsError>(),
                Some(SelectCoinsError::InputLimitExceeded { .. })
            )
        };
        if err
            .chain()
            .any(|cause| cause.downcast_ref::<UnspendableCoin>().is_some())
        {
            Self::SelectedCoinsUnavailable
        } else if err.chain().any(input_limit) {
            Self::NonceLimitExceeded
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

    fn form(recipients: usize) -> BuildTxInner {
        BuildTxInner {
            confirmation_estimates: None,
            confirmation_target: ConfirmationTarget::default(),
            recipients: vec![Recipient::default(); recipients],
            access_id: None,
            coins: CoinChoice::Automatic,
        }
    }

    #[test]
    fn send_max_moves_rather_than_spreads() {
        let mut inner = form(2);
        inner.set_send_max(0);
        assert_eq!(inner.toggle_send_max(1, None), Some(false));
        assert!(inner.recipients[0].amount.is_none());
        assert!(inner.recipients[1].amount == Some(AmountType::SendMax));
    }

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

    /// The send form for `w`'s key, at 1 sat/vB, paying one recipient.
    fn send_form(
        signer: crate::test_signer::TestSigner,
        w: &crate::test_wallet::TestWallet,
    ) -> BuildTxState {
        use crate::frb_generated::RustAutoOpaque;
        use std::str::FromStr;
        let state = w
            .super_wallet
            .build_tx(
                RustAutoOpaque::new(signer.coordinator),
                signer.master_appkey,
            )
            .expect("the coordinator holds the key");
        state.set_confirmation_target(ConfirmationTarget::Custom(1.0));
        let recipient = Address::from_str("bc1qw508d6qejxtdg4y5r3zarvary0c5xw7kv8f3t4")
            .unwrap()
            .assume_checked();
        state.set_address(0, &recipient);
        state
    }

    /// Automatic selection never spends a frozen coin, so when the frozen coins are what an
    /// amount needs the form says so, rather than calling the balance short. An amount the
    /// unfrozen coins cover is unaffected, one beyond even the frozen coins is the usual
    /// shortfall, and with every coin frozen there is nothing else to say.
    #[test]
    fn the_form_names_frozen_coins_when_only_they_could_pay() {
        use crate::test_signer::TestSigner;
        use crate::test_wallet::{TestWallet, NETWORK};
        let signer = TestSigner::new(NETWORK);
        let w = TestWallet::with_key(signer.master_appkey);
        let unfrozen = w.fund(3, 100_000);
        w.set_frozen(w.fund(5, 1_000_000), true);
        let state = send_form(signer, &w);
        assert!(state.available_amount_if_unfrozen(0).unwrap() > 1_000_000);

        state.set_amount(0, 50_000);
        assert!(matches!(state.amount(0, 100), Ok(50_000)));
        state.set_amount(0, 500_000);
        assert!(matches!(
            state.amount(0, 100),
            Err(AmountError::NeedsFrozenCoins)
        ));
        state.set_amount(0, 5_000_000);
        assert!(matches!(
            state.amount(0, 100),
            Err(AmountError::TargetExceedsAvailable { .. })
        ));

        w.set_frozen(unfrozen, true);
        assert!(matches!(
            state.amount(0, 100),
            Err(AmountError::OnlyFrozenCoins)
        ));
    }

    /// The send form through its own entry points, as the amount step and ✓ call them. A manual
    /// choice is spent whole, so more chosen coins than the devices can sign is named as such by
    /// the amount check and refused as the input limit by `try_finish`, for a fixed amount and for
    /// send max, and nothing is offered to send. At the cap the same choice plans, every coin of
    /// it. A frozen coin is in neither figure, the capped one or the one ignoring nonces.
    #[test]
    fn a_manual_choice_over_the_cap_is_refused_by_the_form() {
        use crate::frb_generated::RustAutoOpaque;
        use crate::test_signer::TestSigner;
        use crate::test_wallet::{TestWallet, NETWORK};
        let signer = TestSigner::new(NETWORK);
        let w = TestWallet::with_key(signer.master_appkey);
        let chosen = [w.fund(3, 500_000), w.fund(5, 400_000), w.fund(6, 300_000)];
        let frozen = w.fund(7, 2_000_000);
        w.set_frozen(frozen, true);
        let state = send_form(signer, &w);

        let automatic = state.available_amount_ignoring_nonces(0).unwrap();
        assert!(
            automatic < 1_200_000,
            "the frozen coin is left out: {automatic}"
        );

        state.set_selected_coins(chosen.map(RustAutoOpaque::new).to_vec());
        for send_max in [false, true] {
            if send_max {
                state.set_send_max(0);
            } else {
                state.set_amount(0, 10_000);
            }
            assert!(
                matches!(
                    state.amount(0, 2),
                    Err(AmountError::TooManyCoinsChosen {
                        chosen: 3,
                        max_inputs: 2
                    })
                ),
                "send max {send_max}"
            );
            assert!(
                matches!(
                    state.try_finish(2),
                    Err(TryFinishTxError::NonceLimitExceeded)
                ),
                "send max {send_max}"
            );
            assert_eq!(state.available_amount(0, 2), Some(0));
            assert!(state.available_amount_ignoring_nonces(0).unwrap() > 1_000_000);
            let plan = state.try_finish(3).expect("at the cap it plans");
            assert_eq!(plan.input_count(), 3, "send max {send_max}");
        }
    }

    /// The desktop form shows the address and the amount together. Typing an address keeps the
    /// amount already entered, and a URI's amount comes back for the amount field rather than
    /// replacing it behind the field's back.
    #[test]
    fn an_address_typed_beside_an_amount_keeps_the_amount() {
        use crate::test_signer::TestSigner;
        use crate::test_wallet::{TestWallet, NETWORK};
        let signer = TestSigner::new(NETWORK);
        let w = TestWallet::with_key(signer.master_appkey);
        w.fund(3, 100_000);
        let state = send_form(signer, &w);
        state.set_amount(0, 20_000);

        let other = "bc1qar0srrr7xfkvy5l643lydnw9re59gtzzwf5mdq";
        assert_eq!(state.set_address_text(0, other), Ok(None));
        let recipient = state.recipient(0).unwrap();
        assert_eq!(recipient.address.unwrap().to_string(), other);
        assert!(recipient.amount == Some(AmountType::Value(20_000)));

        let uri = format!("bitcoin:{other}?amount=0.0005");
        assert_eq!(state.set_address_text(0, &uri), Ok(Some(50_000)));
        assert!(state.recipient(0).unwrap().amount == Some(AmountType::Value(20_000)));
    }

    /// While the user edits an address, the text in between names no address. The form forgets the
    /// address it had, so ✓ can't plan a payment to the address the field showed before the edit.
    #[test]
    fn an_address_edited_into_nothing_valid_is_forgotten() {
        use crate::test_signer::TestSigner;
        use crate::test_wallet::{TestWallet, NETWORK};
        let signer = TestSigner::new(NETWORK);
        let w = TestWallet::with_key(signer.master_appkey);
        w.fund(3, 100_000);
        let state = send_form(signer, &w);
        state.set_amount(0, 20_000);
        assert!(state.recipient(0).unwrap().address.is_some());

        let edited = "bc1qw508d6qejxtdg4y5r3zarvary0c5xw7kv8f3t";
        assert_eq!(
            state.set_address_text(0, edited),
            Err("Invalid address".to_string())
        );
        assert!(state.recipient(0).unwrap().address.is_none());
        assert!(matches!(
            state.try_finish(100),
            Err(TryFinishTxError::IncompleteRecipientValues)
        ));
    }

    /// A form nobody has filled in pays nobody, and planning refuses it. A plan of no recipients
    /// would move a coin to change, and a form that shows every field at once could sign that
    /// with nothing but a label typed.
    #[test]
    fn a_form_that_pays_nobody_does_not_plan() {
        use crate::frb_generated::RustAutoOpaque;
        use crate::test_signer::TestSigner;
        use crate::test_wallet::{TestWallet, NETWORK};
        let signer = TestSigner::new(NETWORK);
        let w = TestWallet::with_key(signer.master_appkey);
        w.fund(3, 100_000);
        let state = w
            .super_wallet
            .build_tx(
                RustAutoOpaque::new(signer.coordinator),
                signer.master_appkey,
            )
            .unwrap();
        state.set_confirmation_target(ConfirmationTarget::Custom(1.0));
        assert_eq!(state.recipient_count(), 0);
        assert!(matches!(
            state.try_finish(100),
            Err(TryFinishTxError::IncompleteRecipientValues)
        ));
    }

    /// The amount field shows a payment below dust as an error, and planning refuses it too, so a
    /// form that shows every field at once can't sign a transaction no node relays.
    #[test]
    fn a_payment_below_dust_does_not_plan() {
        use crate::test_signer::TestSigner;
        use crate::test_wallet::{TestWallet, NETWORK};
        let signer = TestSigner::new(NETWORK);
        let w = TestWallet::with_key(signer.master_appkey);
        w.fund(3, 100_000);
        let state = send_form(signer, &w);
        let address = state.recipient(0).unwrap().address.unwrap();
        let minimum = address.script_pubkey().minimal_non_dust().to_sat();
        state.set_amount(0, minimum - 1);
        assert!(matches!(
            state.amount(0, 100),
            Err(AmountError::AmountBelowDust { .. })
        ));
        assert!(matches!(
            state.try_finish(100),
            Err(TryFinishTxError::AmountBelowDust)
        ));
        state.set_amount(0, minimum);
        assert!(state.try_finish(100).is_ok());
    }

    /// A link asking for more than there can ever be is no payment request. The address it names
    /// is not taken either.
    #[test]
    fn a_link_for_more_than_all_bitcoin_is_refused() {
        use crate::test_signer::TestSigner;
        use crate::test_wallet::{TestWallet, NETWORK};
        let signer = TestSigner::new(NETWORK);
        let w = TestWallet::with_key(signer.master_appkey);
        let state = send_form(signer, &w);
        let address = "bc1qar0srrr7xfkvy5l643lydnw9re59gtzzwf5mdq";
        let uri = format!("bitcoin:{address}?amount=21000000.00000001");
        assert!(state.set_address_text(0, &uri).is_err());
        assert!(state.recipient(0).unwrap().address.is_none());
        let uri = format!("bitcoin:{address}?amount=21000000");
        assert_eq!(
            state.set_address_text(0, &uri),
            Ok(Some(2_100_000_000_000_000))
        );
    }

    /// The desktop form adds its first recipient as it opens, so Send Max works before anything
    /// is typed, and the plan waits for the recipient like any other.
    #[test]
    fn an_added_recipient_holds_planning_back_until_it_is_complete() {
        use crate::frb_generated::RustAutoOpaque;
        use crate::test_signer::TestSigner;
        use crate::test_wallet::{TestWallet, NETWORK};
        let signer = TestSigner::new(NETWORK);
        let w = TestWallet::with_key(signer.master_appkey);
        w.fund(3, 100_000);
        let state = w
            .super_wallet
            .build_tx(
                RustAutoOpaque::new(signer.coordinator),
                signer.master_appkey,
            )
            .unwrap();
        state.set_confirmation_target(ConfirmationTarget::Custom(1.0));
        assert_eq!(state.add_recipient(), 0);
        assert!(!state.toggle_send_max(0, None), "it was not send max");
        assert!(state.is_send_max(0));
        assert!(matches!(
            state.try_finish(100),
            Err(TryFinishTxError::IncompleteRecipientValues)
        ));
        let address = second_address();
        state.set_address(0, &address);
        assert!(state.try_finish(100).is_ok());
    }

    /// Every device shows each payment of a send, so planning refuses a form of more than a send
    /// makes, however its recipients came to be there.
    #[test]
    fn a_form_of_more_payments_than_a_send_makes_does_not_plan() {
        use crate::test_signer::TestSigner;
        use crate::test_wallet::{TestWallet, NETWORK};
        let signer = TestSigner::new(NETWORK);
        let w = TestWallet::with_key(signer.master_appkey);
        w.fund(3, 1_000_000);
        let state = send_form(signer, &w);
        state.set_amount(0, 1_000);
        for _ in 1..MAX_PAYMENTS {
            let index = state.add_recipient();
            state.set_address(index, &second_address());
            state.set_amount(index, 1_000);
        }
        assert!(state.try_finish(100).is_ok(), "the most a send makes plans");
        state.add_recipient();
        assert!(matches!(
            state.try_finish(100),
            Err(TryFinishTxError::TooManyPayments)
        ));
    }

    /// A second address the form can pay beside [`send_form`]'s.
    fn second_address() -> Address {
        use std::str::FromStr;
        Address::from_str("bc1qar0srrr7xfkvy5l643lydnw9re59gtzzwf5mdq")
            .unwrap()
            .assume_checked()
    }

    /// With several recipients, each one can have what the coins pay once the fee and the other
    /// recipients' fixed amounts are met. Without this every row offered the whole balance and
    /// only planning found the shortfall.
    #[test]
    fn each_recipient_can_have_what_the_others_leave() {
        use crate::test_signer::TestSigner;
        use crate::test_wallet::{TestWallet, NETWORK};
        let signer = TestSigner::new(NETWORK);
        let w = TestWallet::with_key(signer.master_appkey);
        w.fund(3, 100_000);
        let state = send_form(signer, &w);
        state.set_address(1, &second_address());
        let whole = state.available_amount(0, 100).unwrap();
        assert_eq!(state.available_amount(1, 100), Some(whole));

        state.set_amount(0, 30_000);
        assert_eq!(state.available_amount(1, 100), Some(whole - 30_000));
        assert_eq!(
            state.available_amount(0, 100),
            Some(whole),
            "its own amount"
        );
        state.set_amount(1, whole - 30_000 + 1);
        assert!(matches!(
            state.amount(1, 100),
            Err(AmountError::TargetExceedsAvailable { .. })
        ));
        state.set_amount(1, whole - 30_000);
        assert!(state.amount(1, 100).is_ok());
        assert!(state.try_finish(100).is_ok(), "the two together fit");
    }

    /// A recipient the others leave nothing for is told what the others take, not that the
    /// wallet is empty or its coins all frozen: the wallet has coins, the other payments spend
    /// them.
    #[test]
    fn a_payment_the_others_leave_nothing_for_says_so() {
        use crate::test_signer::TestSigner;
        use crate::test_wallet::{TestWallet, NETWORK};
        let signer = TestSigner::new(NETWORK);
        let w = TestWallet::with_key(signer.master_appkey);
        w.fund(3, 100_000);
        let state = send_form(signer, &w);
        state.set_address(1, &second_address());
        let whole = state.available_amount(0, 100).unwrap();
        state.set_amount(0, whole);
        state.set_amount(1, 1_000);
        assert!(matches!(
            state.amount(1, 100),
            Err(AmountError::TargetExceedsAvailable {
                target: 1_000,
                available: 0
            })
        ));
        state.set_send_max(1);
        assert!(matches!(
            state.amount(1, 100),
            Err(AmountError::TakenByOtherPayments)
        ));

        w.set_frozen(w.fund(5, 50_000), true);
        state.set_amount(1, 1_000);
        assert!(matches!(
            state.amount(1, 100),
            Err(AmountError::NeedsFrozenCoins)
        ));
    }

    /// Planning pays send max after the fixed amounts, wherever the form has it. The review reads
    /// each recipient's amount by its place in the form, so send max in the first row must not
    /// read the second row's amount.
    #[test]
    fn a_plan_reads_each_recipient_back_by_its_place_in_the_form() {
        use crate::test_signer::TestSigner;
        use crate::test_wallet::{TestWallet, NETWORK};
        let signer = TestSigner::new(NETWORK);
        let w = TestWallet::with_key(signer.master_appkey);
        w.fund(3, 100_000);
        let state = send_form(signer, &w);
        state.set_address(1, &second_address());
        state.set_send_max(0);
        state.set_amount(1, 30_000);
        let max = state.available_amount(0, 100).unwrap();

        let plan = state.try_finish(100).unwrap();
        assert_eq!(plan.recipient_value(0), Some(max));
        assert_eq!(plan.recipient_value(1), Some(30_000));
        assert_eq!(plan.recipient_value(2), None);
    }

    /// A second row the user added and hasn't filled in yet holds the plan back, so Sign never
    /// pays fewer recipients than the form shows.
    #[test]
    fn an_added_second_recipient_holds_planning_back_until_it_is_complete() {
        use crate::test_signer::TestSigner;
        use crate::test_wallet::{TestWallet, NETWORK};
        let signer = TestSigner::new(NETWORK);
        let w = TestWallet::with_key(signer.master_appkey);
        w.fund(3, 100_000);
        let state = send_form(signer, &w);
        state.set_amount(0, 20_000);
        assert!(state.try_finish(100).is_ok());

        assert_eq!(state.add_recipient(), 1);
        assert_eq!(state.recipient_count(), 2);
        assert!(matches!(
            state.try_finish(100),
            Err(TryFinishTxError::IncompleteRecipientValues)
        ));
        state.set_address(1, &second_address());
        state.set_amount(1, 10_000);
        assert!(state.try_finish(100).is_ok());
    }

    /// The second payment to an address is flagged against the first, and a payment to its own
    /// address is not flagged at all.
    #[test]
    fn a_second_payment_to_one_address_is_flagged() {
        use crate::test_signer::TestSigner;
        use crate::test_wallet::{TestWallet, NETWORK};
        let signer = TestSigner::new(NETWORK);
        let w = TestWallet::with_key(signer.master_appkey);
        w.fund(3, 100_000);
        let state = send_form(signer, &w);
        let first = state.recipient(0).unwrap().address.unwrap();
        state.set_address(1, &second_address());
        state.set_address(2, &first);

        assert_eq!(state.address_paid_before(0), None);
        assert_eq!(state.address_paid_before(1), None);
        assert_eq!(state.address_paid_before(2), Some(0));
        assert_eq!(state.address_paid_before(3), None, "no such recipient");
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
        let other = w.fund(5, 100_000);
        w.set_frozen(frozen, true);
        let stale = OutPoint::new(bitcoin::Txid::from_byte_array([9; 32]), 0);
        let recipient = Address::from_str("bc1qw508d6qejxtdg4y5r3zarvary0c5xw7kv8f3t4")
            .unwrap()
            .assume_checked();
        let refusal = |coins: CoinChoice, sats: u64, max_inputs: Option<usize>| {
            let request = SendRequest {
                recipients: vec![(recipient.clone(), sats)],
                drain: None,
                coins,
            };
            let err = w
                .super_wallet
                .inner
                .lock()
                .unwrap()
                .plan_send(w.master_appkey, request, 1.0, max_inputs)
                .expect_err("each case is refused");
            TryFinishTxError::from_plan_error(&err)
        };
        let manual = |coins: &[OutPoint]| CoinChoice::Manual(coins.iter().copied().collect());

        assert!(matches!(
            refusal(manual(&[kept, frozen]), 10_000, None),
            TryFinishTxError::SelectedCoinsUnavailable
        ));
        assert!(matches!(
            refusal(manual(&[kept, stale]), 10_000, None),
            TryFinishTxError::SelectedCoinsUnavailable
        ));
        assert!(matches!(
            refusal(manual(&[kept]), 600_000, None),
            TryFinishTxError::InsufficientBalance
        ));
        assert!(matches!(
            refusal(CoinChoice::Automatic, 600_000, None),
            TryFinishTxError::InsufficientBalance
        ));
        assert!(matches!(
            refusal(manual(&[kept, other]), 10_000, Some(1)),
            TryFinishTxError::NonceLimitExceeded
        ));
        assert!(matches!(
            refusal(CoinChoice::Automatic, 550_000, Some(1)),
            TryFinishTxError::NonceLimitExceeded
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
