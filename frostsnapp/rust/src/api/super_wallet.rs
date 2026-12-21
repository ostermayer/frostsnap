use super::bitcoin::BitcoinNetworkExt as _;
use super::coordinator::Coordinator;
use super::signer_selection::SignerSelection;
use super::transaction::BuildTxState;
use super::{bitcoin::Transaction, signing::UnsignedTx};
use crate::api::broadcast::Broadcast;
use crate::frb_generated::{RustAutoOpaque, StreamSink};
use crate::sink_wrap::SinkWrap;
use anyhow::{Context as _, Result};
use bitcoin::Transaction as RTransaction;
use bitcoin::Txid;
pub use bitcoin::{Address, Network as BitcoinNetwork, Psbt};
use flutter_rust_bridge::frb;
pub use frostsnap_coordinator::bitcoin::wallet::AddressInfo;
pub use frostsnap_coordinator::bitcoin::wallet::PsbtValidationError;
pub use frostsnap_coordinator::bitcoin::{chain_sync::ChainClient, wallet::CoordSuperWallet};
pub use frostsnap_coordinator::verify_address::VerifyAddressProtocolState;

use frostsnap_coordinator::bitcoin::in_flight::InFlight;
use frostsnap_coordinator::bitcoin::send::claimed_own_spks;
use frostsnap_coordinator::frostsnap_core::coordinator::FrostCoordinator;
use frostsnap_coordinator::persist::Persisted;
use frostsnap_core::bitcoin_transaction::TransactionTemplate;
use frostsnap_core::{DeviceId, KeyId, MasterAppkey};
use std::collections::HashSet;
use std::str::FromStr;
use std::sync::atomic::AtomicBool;
use std::sync::RwLock;
use std::{
    collections::BTreeMap,
    path::Path,
    sync::{Arc, Mutex},
};
use tracing::{event, Level};

pub type WalletStreams = BTreeMap<MasterAppkey, StreamSink<TxState>>;

/// The coordinator state the wallet reads its signing sessions from: every transaction being
/// signed, or signed and not yet broadcast, may reach the network, so the addresses it pays are
/// taken.
pub(crate) type SigningSessions = Arc<Mutex<Persisted<FrostCoordinator>>>;

pub struct TxState {
    pub txs: Vec<Transaction>,
    pub balance: i64,
    pub untrusted_pending_balance: i64,
}

#[frb(external)]
impl PsbtValidationError {
    #[frb(sync)]
    pub fn to_string(&self) -> String {}
}

#[derive(Clone)]
#[frb(opaque)]
pub struct SuperWallet {
    pub(crate) inner: Arc<Mutex<CoordSuperWallet>>,
    pub(crate) wallet_streams: Arc<Mutex<WalletStreams>>,
    chain_sync: ChainClient,
    signing_sessions: SigningSessions,
    pub network: BitcoinNetwork,
}

impl SuperWallet {
    #[allow(unused)]
    pub(crate) fn load_or_new(
        app_dir: impl AsRef<Path>,
        network: BitcoinNetwork,
        chain_sync: ChainClient,
        signing_sessions: SigningSessions,
    ) -> Result<SuperWallet> {
        let db_file = network.bdk_file(app_dir);
        let db = rusqlite::Connection::open(&db_file).context(format!(
            "failed to load database from {}",
            db_file.display()
        ))?;

        let db = Arc::new(Mutex::new(db));

        let super_wallet = CoordSuperWallet::load_or_init(db.clone(), network, chain_sync.clone())
            .with_context(|| format!("loading wallet from data in {}", db_file.display()))?;

        let wallet = SuperWallet {
            inner: Arc::new(Mutex::new(super_wallet)),
            chain_sync,
            wallet_streams: Default::default(),
            signing_sessions,
            network,
        };

        Ok(wallet)
    }

    pub fn sub_tx_state(
        &self,
        master_appkey: MasterAppkey,
        stream: StreamSink<TxState>,
    ) -> Result<()> {
        stream.add(self.tx_state(master_appkey)).unwrap();
        self.wallet_streams
            .lock()
            .unwrap()
            .insert(master_appkey, stream);

        Ok(())
    }

    #[frb(sync)]
    pub fn height(&self) -> u32 {
        self.inner.lock().unwrap().chain_tip().height()
    }

    #[frb(sync)]
    pub fn tx_state(&self, master_appkey: MasterAppkey) -> TxState {
        let txs = self.inner.lock().unwrap().list_transactions(master_appkey);
        txs.into()
    }

    pub fn reconnect(&self) {
        self.chain_sync.reconnect();
    }

    /// Runs `f` on the wallet with what the signing sessions hold, read under the same locks —
    /// the coordinator's, then the wallet's — so no session starts or ends between the read and
    /// `f`. The coordinator is locked first wherever both are.
    pub(crate) fn with_sessions<R>(
        &self,
        f: impl FnOnce(&mut CoordSuperWallet, &InFlight) -> R,
    ) -> R {
        let coordinator = self.signing_sessions.lock().unwrap();
        let mut wallet = self.inner.lock().unwrap();
        let in_flight = wallet.in_flight(coordinator.in_flight_templates(self.network));
        f(&mut wallet, &in_flight)
    }

    /// Push every wallet's transaction state to its stream. Called after anything that changes
    /// which addresses are taken, so a screen showing one hears of it whichever wallet acted.
    pub(crate) fn notify_all(&self) {
        let mut inner = self.inner.lock().unwrap();
        let wallet_streams = self.wallet_streams.lock().unwrap();
        for (&master_appkey, stream) in wallet_streams.iter() {
            let txs = inner.list_transactions(master_appkey);
            if let Err(err) = stream.add(txs.into()) {
                event!(
                    Level::ERROR,
                    error = err.to_string(),
                    "failed to update a wallet"
                );
            }
        }
    }

    /// Never hand out or pay again the addresses of ours that `signed` pays: each is signed and
    /// can still reach the network after its session is forgotten, so this runs first, and a
    /// failure leaves the caller free to stop. One the wallet already has needs nothing. Saved in
    /// one database transaction; the caller notifies the screens once its session is gone.
    pub(crate) fn retire_forgotten<'a>(
        &self,
        signed: impl IntoIterator<Item = &'a TransactionTemplate>,
    ) -> Result<()> {
        self.inner.lock().unwrap().retire_forgotten(signed)
    }

    /// Refused when sending `psbt` would pay an address of ours twice: one another transaction
    /// pays, retired, or paid by another signing session or broadcast, or one a coin it spends
    /// sits at. The check before a PSBT leaves the app. Outputs the PSBT proves are
    /// `master_appkey`'s, or another key's of this network, count as ours even past the wallet's
    /// derived window.
    #[frb(sync)]
    pub fn check_psbt_pays_no_used_address(
        &self,
        psbt: &Psbt,
        master_appkey: MasterAppkey,
    ) -> Result<()> {
        self.with_sessions(|wallet, in_flight| {
            let claimed = Self::psbt_claims(wallet, psbt, master_appkey, in_flight, HashSet::new());
            Self::refuse_psbt(wallet, psbt, &claimed, in_flight)
        })?;
        Ok(())
    }

    /// The outputs of `psbt` that `master_appkey` or any other key of this network proves are
    /// ours, with what the signing sessions proved and `known`. Every key counts: an output can
    /// be another wallet's.
    fn psbt_claims(
        wallet: &CoordSuperWallet,
        psbt: &Psbt,
        master_appkey: MasterAppkey,
        in_flight: &InFlight,
        mut known: HashSet<bitcoin::ScriptBuf>,
    ) -> HashSet<bitcoin::ScriptBuf> {
        let mut keys = wallet.master_appkeys();
        keys.insert(master_appkey);
        let keys = keys.into_iter().collect::<Vec<_>>();
        if let Ok(template) = TransactionTemplate::from_psbt(psbt, &keys) {
            known.extend(claimed_own_spks(&template));
        }
        known.extend(in_flight.claimed_own.iter().cloned());
        known
    }

    fn refuse_psbt(
        wallet: &CoordSuperWallet,
        psbt: &Psbt,
        claimed: &HashSet<bitcoin::ScriptBuf>,
        in_flight: &InFlight,
    ) -> Result<(), frostsnap_coordinator::bitcoin::send::SendToUsedAddressError> {
        wallet.refuse_reuse_by(&psbt.unsigned_tx, claimed, &in_flight.txs)?;
        wallet.refuse_paying_its_inputs(psbt, claimed)
    }

    /// Refused when sending `template` would pay an address of ours twice (see
    /// [`Self::check_psbt_pays_no_used_address`]), for a caller that holds the coordinator.
    pub(crate) fn refuse_reuse_with<S>(
        &self,
        template: &TransactionTemplate<S>,
        coordinator: &FrostCoordinator,
    ) -> Result<()> {
        let mut wallet = self.inner.lock().unwrap();
        let in_flight = wallet.in_flight(coordinator.in_flight_templates(self.network));
        let mut claimed = claimed_own_spks(template);
        claimed.extend(in_flight.claimed_own.iter().cloned());
        wallet.refuse_reuse_by(&template.to_rust_bitcoin_tx(), &claimed, &in_flight.txs)?;
        Ok(())
    }

    /// A receive address nobody has been given before, revealed and saved before it is returned,
    /// so no later call returns it again. The only way the app gets an address to receive on.
    #[frb(sync)]
    pub fn share_next_address(&self, master_appkey: MasterAppkey) -> Result<AddressInfo> {
        self.with_sessions(|wallet, in_flight| {
            wallet.share_next_address(master_appkey, &in_flight.txs)
        })
    }

    /// The address [`Self::share_next_address`] would return now. Reveals nothing, so a screen
    /// may hold it, hidden, until the user shares it.
    #[frb(sync)]
    pub fn peek_next_address(&self, master_appkey: MasterAppkey) -> Result<AddressInfo> {
        self.with_sessions(|wallet, in_flight| {
            wallet.peek_next_address(master_appkey, &in_flight.txs)
        })
    }

    /// Whether `spk` is an address of any wallet on this network. Each was handed out once
    /// already, so no screen offers to copy one.
    #[frb(sync)]
    pub fn is_own_address(&self, spk: &bitcoin::ScriptBuf) -> bool {
        self.inner.lock().unwrap().is_own_spk(spk)
    }

    #[frb(sync)]
    pub fn get_address_info(&self, master_appkey: MasterAppkey, index: u32) -> Option<AddressInfo> {
        self.with_sessions(|wallet, in_flight| {
            let info = wallet.address(master_appkey, index)?;
            Some(Self::mark_in_flight(vec![info], in_flight).remove(0))
        })
    }

    #[frb(sync)]
    pub fn addresses_state(&self, master_appkey: MasterAppkey) -> Vec<AddressInfo> {
        self.with_sessions(|wallet, in_flight| {
            Self::mark_in_flight(wallet.list_addresses(master_appkey), in_flight)
        })
    }

    /// Marks each address a signing session pays as taken; the wallet cannot see sessions.
    fn mark_in_flight(mut infos: Vec<AddressInfo>, in_flight: &InFlight) -> Vec<AddressInfo> {
        let paid = in_flight
            .txs
            .iter()
            .flat_map(|tx| &tx.output)
            .map(|txout| &txout.script_pubkey)
            .collect::<HashSet<_>>();
        for info in &mut infos {
            info.taken |= paid.contains(&info.address.script_pubkey());
        }
        infos
    }

    #[frb(sync)]
    pub fn test_address_info() -> AddressInfo {
        AddressInfo {
            index: 24,
            address: bitcoin::Address::from_str(
                "bc1pp7w6kxnj7lzgm29pmuhezwl0vjdlcrthqukll5gn9xuqfq5n673smy4m63",
            )
            .unwrap()
            .assume_checked(),
            external: true,
            used: false,
            taken: false,
            revealed: false,
            derivation_path: vec![],
        }
    }

    /// How this wallet names `address_str` if it derives it — "Receive #3", "Change #2" —
    /// or `None` when the address is not ours, not this network's, or not an address.
    /// The wording is core's, the same the device's own footnote is built from, so one
    /// output reads identically in the app and on the screen that signs it.
    #[frb(sync)]
    pub fn owned_address_label(
        &self,
        master_appkey: MasterAppkey,
        address_str: String,
    ) -> Option<String> {
        let address = address_str.trim().parse::<bitcoin::Address<_>>().ok()?;
        let address = address.require_network(self.network).ok()?;
        self.inner
            .lock()
            .unwrap()
            .spk_path(master_appkey, address.script_pubkey())
            .map(|path| path.label())
    }

    /// Refused when another transaction has paid one of its addresses of ours since: sending it
    /// again would pay that address twice.
    pub fn rebroadcast(&self, txid: String) -> Result<()> {
        let txid = Txid::from_str(&txid).expect("Txid must be valid");
        let (tx, _under_way) = self.with_sessions(|wallet, in_flight| -> Result<_> {
            let tx = wallet
                .get_tx(txid)
                .ok_or(anyhow::anyhow!("Transaction {txid} does not exist"))?;
            wallet.begin_broadcast(&tx, &in_flight.claimed_own, &in_flight.txs)?;
            Ok((tx, BroadcastUnderWay::new(&self.inner, txid)))
        })?;
        self.chain_sync
            .broadcast(tx.as_ref().clone())
            .context("Rebroadcasting failed")?;
        Ok(())
    }

    /// Returns feerate in sat/vB.
    #[frb(type_64bit_int)]
    pub fn estimate_fee(&self, target_blocks: Vec<u64>) -> Result<Vec<(u64, u64)>> {
        let fee_rate_map = self
            .chain_sync
            .estimate_fee(target_blocks.into_iter().map(|v| v as usize))?;
        Ok(fee_rate_map
            .into_iter()
            .map(|(target, fee_rate)| (target as u64, fee_rate.to_sat_per_vb_ceil()))
            .collect())
    }

    #[frb(sync)]
    pub fn calculate_available(
        &self,
        master_appkey: MasterAppkey,
        target_addresses: Vec<RustAutoOpaque<Address>>,
        feerate: f32,
        max_inputs: Option<u32>,
    ) -> u64 {
        let mut wallet = self.inner.lock().unwrap();
        wallet
            .calculate_avaliable_value(
                master_appkey,
                target_addresses
                    .into_iter()
                    .map(|a| a.blocking_read().clone()),
                feerate,
                max_inputs.map(|n| n as usize),
            )
            .max(0) as u64
    }

    /// Start building transaction.
    ///
    /// Returns `None` if wallet under `master_appkey` is incomplete.
    #[frb(sync)]
    pub fn build_tx(
        &self,
        coord: RustAutoOpaque<Coordinator>,
        master_appkey: MasterAppkey,
    ) -> Option<BuildTxState> {
        let coord = coord.blocking_read();
        let frost_key = coord.get_frost_key(master_appkey.key_id())?;
        // The used-address guard only sees keys the wallet has indexed. The app indexes every
        // key as it loads, so this finds nothing to do unless a key was added since.
        let same_network = coord
            .0
            .frost_keys()
            .into_iter()
            .filter(|key| key.purpose.bitcoin_network() == Some(self.network))
            .map(|key| key.complete_key.master_appkey)
            .collect::<Vec<_>>();
        drop(coord);
        if let Err(error) = self.inner.lock().unwrap().initialize_keys(same_network) {
            event!(
                Level::ERROR,
                error = error.to_string(),
                "could not save what indexing the wallets found"
            );
        }
        let state = BuildTxState {
            super_wallet: self.clone(),
            frost_key,
            broadcast: Broadcast::default(),
            is_refreshing: Arc::new(AtomicBool::new(false)),
            inner: Arc::new(RwLock::new(super::transaction::BuildTxInner {
                confirmation_estimates: None,
                confirmation_target: super::transaction::ConfirmationTarget::default(),
                recipients: Vec::new(),
                access_id: None,
            })),
        };
        Some(state)
    }

    /// Refused when `tx` pays an address of ours that another transaction, signing session or
    /// broadcast pays. Sending the same transaction again, or one that replaces it, is not
    /// refused. From the check until the broadcast is over, `tx` counts as paying its outputs,
    /// so a second broadcast to one of them is refused even before this one lands.
    pub fn broadcast_tx(&self, tx: RTransaction) -> Result<()> {
        let txid = tx.compute_txid();
        let under_way = self.with_sessions(|wallet, in_flight| {
            wallet.begin_broadcast(&tx, &in_flight.claimed_own, &in_flight.txs)?;
            anyhow::Ok(BroadcastUnderWay::new(&self.inner, txid))
        })?;
        let result = self.chain_sync.broadcast(tx.clone());
        if result.is_ok() {
            self.inner.lock().unwrap().broadcast_success(tx.clone());
        }
        drop(under_way);
        match result {
            Ok(_) => {
                event!(
                    Level::INFO,
                    tx = txid.to_string(),
                    "transaction successfully broadcast"
                );
                self.notify_all();
                Ok(())
            }
            Err(e) => {
                use bitcoin::consensus::Encodable;
                use frostsnap_core::schnorr_fun::fun::hex;
                let mut buf = vec![];
                tx.consensus_encode(&mut buf).unwrap();
                let hex_tx = hex::encode(&buf);
                event!(
                    Level::ERROR,
                    tx = tx.compute_txid().to_string(),
                    hex = hex_tx,
                    error = e.to_string(),
                    "unable to broadcast"
                );
                Err(e)
            }
        }
    }

    /// How many spendable coins a standard restore could miss and would be worth rescuing at
    /// `feerate`, and their total sats — the wallet's next outgoing transaction consolidates them
    /// automatically.
    ///
    /// `feerate` is the bar for mentioning a coin at all, not a price: nothing is spent here, and
    /// the caller decides what counts as worth rescuing. What a rescue actually moves is decided
    /// later, at the rate the user picks.
    /// Not `sync`: it walks every unspent coin of the key and simulates a restore's crawl per
    /// keychain, which is sub-millisecond on an ordinary wallet and long enough on a large one to
    /// drop a frame if the render thread waits for it — or to wait on the wallet mutex behind a
    /// sync.
    #[frb(type_64bit_int)]
    pub fn gap_stranded_value(&self, master_appkey: MasterAppkey, feerate: f32) -> (u64, u64) {
        self.inner
            .lock()
            .unwrap()
            .gap_stranded_value(master_appkey, feerate)
    }

    /// Also requires each of `signers` to have a nonce for every input the wallet signs.
    ///
    /// Refused when the PSBT would pay an address of ours twice (see
    /// [`Self::check_psbt_pays_no_used_address`]); a replacement of a transaction that paid it
    /// still passes. Nothing is revealed or kept: an import the user abandons leaves no trace,
    /// and while the PSBT is being signed its session takes the addresses it pays.
    pub fn psbt_to_unsigned_tx(
        &self,
        psbt: &Psbt,
        master_appkey: MasterAppkey,
        signers: &mut SignerSelection,
    ) -> Result<UnsignedTx, PsbtValidationError> {
        let unsigned_tx = UnsignedTx::from_psbt(psbt, master_appkey, signers)?;
        self.with_sessions(|wallet, in_flight| {
            if let Err(error) = wallet.initialize_keys([master_appkey]) {
                event!(
                    Level::ERROR,
                    error = error.to_string(),
                    "could not save what indexing the wallet found"
                );
            }
            let claimed = Self::psbt_claims(
                wallet,
                psbt,
                master_appkey,
                in_flight,
                claimed_own_spks(unsigned_tx.template()),
            );
            Self::refuse_psbt(wallet, psbt, &claimed, in_flight)
        })
        .map_err(|_| PsbtValidationError::PaysUsedAddress)?;
        Ok(unsigned_tx)
    }
}

/// A broadcast under way. Dropping it ends it, so neither an error nor an unwind can leave its
/// addresses held.
struct BroadcastUnderWay<'a> {
    wallet: &'a Mutex<CoordSuperWallet>,
    txid: Txid,
}

impl<'a> BroadcastUnderWay<'a> {
    fn new(wallet: &'a Mutex<CoordSuperWallet>, txid: Txid) -> Self {
        Self { wallet, txid }
    }
}

impl Drop for BroadcastUnderWay<'_> {
    fn drop(&mut self) {
        self.wallet
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner)
            .end_broadcast(self.txid);
    }
}

#[frb(mirror(AddressInfo), unignore, opaque)]
pub struct _AddressInfo {
    pub index: u32,
    pub address: bitcoin::Address,
    pub external: bool,
    pub used: bool,
    pub taken: bool,
    pub revealed: bool,
    pub derivation_path: Vec<u32>,
}

#[frb(mirror(VerifyAddressProtocolState), unignore)]
pub struct _VerifyAddressProtocolState {
    pub target_devices: Vec<DeviceId>,
    pub connected_devices: std::collections::HashSet<DeviceId>,
}

impl super::coordinator::Coordinator {
    pub fn verify_address(
        &self,
        key_id: KeyId,
        address_index: u32,
        sink: StreamSink<VerifyAddressProtocolState>,
    ) -> Result<()> {
        self.0
            .verify_address(key_id, address_index, SinkWrap(sink))?;
        Ok(())
    }
}
