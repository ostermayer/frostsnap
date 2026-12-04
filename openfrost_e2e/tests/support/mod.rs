//! The pieces the end-to-end tests build on: the places where people sign, the USB cable to an
//! OpenFROST signer, the person at that signer, and the app's Nostr flows.

pub mod frostsnap;
pub mod keygen;
pub mod signing;
pub mod site;
pub mod usb;
pub mod user;

use frostsnap_nostr::{NostrIdentity, Nsec, ToBech32};
use tokio::sync::mpsc;

/// A sink that tags each event with the site that saw the event.
pub struct Tagged<E> {
    site: usize,
    tx: mpsc::UnboundedSender<(usize, E)>,
}

impl<E> Tagged<E> {
    pub fn new(site: usize, tx: &mpsc::UnboundedSender<(usize, E)>) -> Self {
        Tagged {
            site,
            tx: tx.clone(),
        }
    }
}

impl<E> Clone for Tagged<E> {
    fn clone(&self) -> Self {
        Tagged::new(self.site, &self.tx)
    }
}

/// The app's Nostr identity for a site, made from the key the site already holds. The keygen
/// derives each coordinator's id from this key, so a fresh one won't do.
pub fn identity(keys: &nostr_sdk::Keys, name: &str) -> NostrIdentity {
    NostrIdentity::Generated {
        nsec: Nsec(keys.secret_key().to_bech32().expect("a valid key")),
        name: name.into(),
        created_at: 1_700_000_000,
    }
}
