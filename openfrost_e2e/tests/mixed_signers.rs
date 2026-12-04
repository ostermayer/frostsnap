//! Frostsnap devices and an OpenFROST signer hold one 2-of-3 wallet. A Frostsnap device and an
//! OpenFROST signer sit at home, plugged into one computer. A second Frostsnap device sits away,
//! at another computer. A coordinator at each place makes the wallet and signs with it over
//! Nostr.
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

use frostsnap_coordinator::signer_identity::SignerIdentity;
use frostsnap_coordinator::DeviceChange;
use frostsnap_core::device::KeyPurpose;
use frostsnap_core::schnorr_fun::{Schnorr, Signature};
use frostsnap_core::{AccessStructureRef, DeviceId, WireSignTask};
use nostr_relay_builder::MockRelay;
use signer_core::ui::SignSummary;
use std::collections::BTreeSet;
use support::keygen::keygen;
use support::signing::WalletChannel;
use support::site::Site;

const THRESHOLD: u16 = 2;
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
    keygen(&mut sites, &relay_url, "Home and away", THRESHOLD).await;
    let access = the_one_wallet(&sites);
    // Each app records the shares of its own devices only. Together they hold all three.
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

    let apart = test_task("the Pi at home and the Frostsnap away");
    let signers = [(HOME, pi), (AWAY, frostsnap_away)];
    let signatures = channel.sign(&mut sites, &signers, apart.clone()).await;
    assert_valid(&sites, access, apart, &signatures);

    let together = test_task("the Pi and the Frostsnap, both at home");
    let signers = [(HOME, frostsnap_at_home), (HOME, pi)];
    let signatures = channel.sign(&mut sites, &signers, together.clone()).await;
    assert_valid(&sites, access, together, &signatures);

    let shown: Vec<_> = pi_user.signed();
    let expected = [
        "the Pi at home and the Frostsnap away",
        "the Pi and the Frostsnap, both at home",
    ];
    let expected: Vec<_> = expected
        .iter()
        .map(|message| SignSummary::Test {
            message: message.to_string(),
        })
        .collect();
    assert_eq!(shown, expected, "the signer showed what it signed");
}

fn changes(site: &Site, wanted: impl Fn(&DeviceChange) -> bool) -> bool {
    site.usb_changes.iter().any(wanted)
}

fn test_task(message: &str) -> WireSignTask {
    WireSignTask::Test {
        message: message.into(),
    }
}

/// The wallet the keygen made. Both apps must hold the same one.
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

fn assert_valid(
    sites: &[Site],
    access: AccessStructureRef,
    task: WireSignTask,
    sigs: &[Signature],
) {
    let key = sites[HOME]
        .coordinator
        .get_frost_key(access.key_id)
        .unwrap();
    let checked = task.check(key.complete_key.master_appkey, KeyPurpose::Test);
    let schnorr = Schnorr::<sha2::Sha256>::verify_only();
    assert!(checked.unwrap().verify_final_signatures(&schnorr, sigs));
}
