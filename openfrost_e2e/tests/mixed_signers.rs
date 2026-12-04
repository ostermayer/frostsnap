//! Frostsnap devices and an OpenFROST signer hold one 2-of-3 wallet. A Frostsnap device and an
//! OpenFROST signer sit at home, plugged into one computer. A second Frostsnap device sits away,
//! at another computer. A coordinator at each place makes a signet wallet over Nostr, and the
//! signers sign two spends from it, one with signers at both places and one with both signers at
//! home.
//!
//! The OpenFROST signer runs OpenFROST's own `signer-core`, the code a Raspberry Pi signer runs. It
//! reaches the coordinator through the app's USB manager, as Signer Protocol v1 (#696) sets out.
//! The Frostsnap devices are `FrostSigner`s that the coordinator reaches in memory, as the core and
//! Nostr tests reach their devices, so only the signer's messages cross the USB manager. The
//! keygen lobby, the keygen messages and the signing rounds travel over a Nostr relay, as in #509's
//! remote wallets.
//!
//! Each coordinator is `frostsnap_core`'s `FrostCoordinator`, driven by this test the way the app
//! drives it, with the app's lobby, keygen and signing clients from `frostsnap_nostr`. The test
//! doesn't run the app's `FfiCoordinator`, its Nostr session handles or its screens.

mod support;

use bitcoin::hashes::Hash;
use bitcoin::{Address, Amount, Network, ScriptBuf, TxOut, WPubkeyHash};
use frostsnap_coordinator::signer_identity::SignerIdentity;
use frostsnap_coordinator::DeviceChange;
use frostsnap_core::bitcoin_transaction::{LocalSpk, TransactionTemplate};
use frostsnap_core::device::KeyPurpose;
use frostsnap_core::schnorr_fun::{Schnorr, Signature};
use frostsnap_core::tweak::{BitcoinBip32Path, NormalIndex};
use frostsnap_core::{AccessStructureRef, DeviceId, MasterAppkey, WireSignTask};
use nostr_relay_builder::MockRelay;
use signer_core::ui::SignSummary;
use std::collections::BTreeSet;
use support::keygen::keygen;
use support::signing::WalletChannel;
use support::site::Site;

const THRESHOLD: u16 = 2;
const NETWORK: Network = Network::Signet;
const PURPOSE: KeyPurpose = KeyPurpose::Bitcoin(NETWORK);
const HOME: usize = 0;
const AWAY: usize = 1;

#[tokio::test]
async fn frostsnap_devices_and_an_openfrost_signer_share_a_wallet_over_nostr() {
    let relay = MockRelay::run().await.unwrap();
    let relay_url = relay.url().await.to_string();
    let signer_state = tempfile::tempdir().unwrap();

    let mut home = Site::new(1);
    let mut away = Site::new(2);
    let frostsnap_at_home = home.add_frostsnap();
    let (pi, pi_user) = home.plug_openfrost_signer(signer_state.path(), "Pi");
    let frostsnap_away = away.add_frostsnap();

    home.run_until("the app asks the signer for a name", |site| {
        changes(
            site,
            |c| matches!(c, DeviceChange::NeedsName { id } if *id == pi),
        )
    });
    let announced = home.usb_changes.iter().find_map(|change| match change {
        DeviceChange::Connected { id, identity, .. } if *id == pi => Some(identity.clone()),
        _ => None,
    });
    let reference_signer = signer_core::identity::announcement();
    assert_eq!(
        announced,
        Some(SignerIdentity::ThirdParty(reference_signer))
    );

    // The app tops up every device's nonces before it registers the devices in the lobby.
    let mut sites = [home, away];
    for site in &mut sites {
        site.replenish_nonces();
    }
    keygen(&mut sites, &relay_url, "Home and away", PURPOSE, THRESHOLD).await;
    let access = the_one_wallet(&sites);
    // Each coordinator records the shares of its own devices only. Together they hold all three.
    let mut shares = Vec::new();
    for site in &sites {
        let structure = site.coordinator.get_access_structure(access).unwrap();
        assert_eq!(structure.threshold(), THRESHOLD);
        let mine = structure.device_to_share_indicies();
        assert_eq!(
            mine.keys().copied().collect::<BTreeSet<_>>(),
            site.local_devices()
        );
        shares.extend(mine);
    }
    let holders: BTreeSet<DeviceId> = shares.iter().map(|(device, _)| *device).collect();
    let indices: BTreeSet<_> = shares.iter().map(|(_, index)| *index).collect();
    assert_eq!(holders, [frostsnap_at_home, pi, frostsnap_away].into());
    assert_eq!(indices.len(), 3, "each signer holds its own share");
    assert_eq!(
        pi_user.keygen_checks(),
        1,
        "the signer showed its check code"
    );
    assert!(!pi_user.told_app_too_old());
    // The signer keeps the name the app showed it once the keygen finishes, and the app then
    // registers it under that name.
    assert_eq!(pi_user.names(), ["Pi"]);
    let registered = changes(
        &sites[HOME],
        |c| matches!(c, DeviceChange::Registered { id, name } if *id == pi && name == "Pi"),
    );
    assert!(registered, "the app registered the signer");

    let mut channel = WalletChannel::open(&sites, &relay_url, access).await;
    let master_appkey = sites[HOME]
        .coordinator
        .get_frost_key(access.key_id)
        .unwrap()
        .complete_key
        .master_appkey;

    // The Pi at home and the Frostsnap device away sign a spend with change.
    let apart = Spend {
        inputs: &[100_000, 50_000],
        pay: 120_000,
        change: Some(29_000),
    };
    let signers = [(HOME, pi), (AWAY, frostsnap_away)];
    let task = apart.task(master_appkey);
    let signatures = channel.sign(&mut sites, &signers, task.clone()).await;
    assert_valid(master_appkey, task, &signatures);

    // The Pi and the Frostsnap device, both at home, sign a spend without change.
    let together = Spend {
        inputs: &[80_000],
        pay: 79_000,
        change: None,
    };
    let signers = [(HOME, frostsnap_at_home), (HOME, pi)];
    let task = together.task(master_appkey);
    let signatures = channel.sign(&mut sites, &signers, task.clone()).await;
    assert_valid(master_appkey, task, &signatures);

    let shown = pi_user.signed();
    assert_eq!(shown.len(), 2, "the signer asked about each spend");
    for (summary, spend) in shown.iter().zip([apart, together]) {
        spend.assert_shown(summary);
    }
}

/// A spend from the wallet's first receive address, paying `pay` to an address outside the
/// wallet and `change` back to it. Whatever the inputs leave over is the fee.
struct Spend {
    inputs: &'static [u64],
    pay: u64,
    change: Option<u64>,
}

impl Spend {
    fn task(&self, master_appkey: MasterAppkey) -> WireSignTask {
        let owned = |bip32_path| LocalSpk {
            master_appkey,
            bip32_path,
        };
        let receive = BitcoinBip32Path::external(NormalIndex::new(0).unwrap());
        let mut template = TransactionTemplate::new();
        for value in self.inputs {
            template.push_imaginary_owned_input(owned(receive), Amount::from_sat(*value));
        }
        template.push_foreign_output(TxOut {
            value: Amount::from_sat(self.pay),
            script_pubkey: outside_script(),
        });
        if let Some(change) = self.change {
            let path = BitcoinBip32Path::internal(NormalIndex::new(0).unwrap());
            template.push_owned_output(Amount::from_sat(change), owned(path));
        }
        WireSignTask::BitcoinTransaction(template)
    }

    fn fee(&self) -> Amount {
        let spent: u64 = self.inputs.iter().sum();
        Amount::from_sat(spent - self.pay - self.change.unwrap_or(0))
    }

    /// Checks that the signer showed this spend: the network, the payment and the fee.
    fn assert_shown(&self, summary: &SignSummary) {
        let SignSummary::Bitcoin {
            network,
            outputs,
            fee,
            ..
        } = summary
        else {
            panic!("the signer showed something other than a transaction: {summary:?}");
        };
        assert_eq!(network, &NETWORK.to_string());
        assert_eq!(*fee, self.fee());
        let outside = Address::from_script(&outside_script(), NETWORK).unwrap();
        assert_eq!(outputs[0].destination, outside.to_string());
        assert_eq!(outputs[0].amount, Amount::from_sat(self.pay));
        assert_eq!(outputs[0].ours, None);
        // The signer pays change back to the wallet without asking, so only the payment shows.
        assert_eq!(outputs.len(), 1);
    }
}

/// An address outside the wallet.
fn outside_script() -> ScriptBuf {
    ScriptBuf::new_p2wpkh(&WPubkeyHash::from_byte_array([7; 20]))
}

fn changes(site: &Site, wanted: impl Fn(&DeviceChange) -> bool) -> bool {
    site.usb_changes.iter().any(wanted)
}

/// The wallet the keygen made. Both coordinators must hold the same wallet.
fn the_one_wallet(sites: &[Site]) -> AccessStructureRef {
    let wallets: BTreeSet<AccessStructureRef> = sites
        .iter()
        .flat_map(|site| site.coordinator.iter_keys())
        .flat_map(|key| key.access_structures())
        .map(|structure| structure.access_structure_ref())
        .collect();
    assert_eq!(wallets.len(), 1, "both apps hold the same wallet");
    wallets.into_iter().next().unwrap()
}

fn assert_valid(master_appkey: MasterAppkey, task: WireSignTask, signatures: &[Signature]) {
    let checked = task.check(master_appkey, PURPOSE).unwrap();
    let schnorr = Schnorr::<sha2::Sha256>::verify_only();
    assert!(checked.verify_final_signatures(&schnorr, signatures));
}
