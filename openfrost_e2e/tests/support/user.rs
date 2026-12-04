//! The person at an OpenFROST signer. They confirm every prompt and remember each screen the
//! signer showed.

use signer_core::ui::{
    AddressSummary, Answer, BackupWords, KeygenSummary, RestoredSummary, SignSummary, SignerUi,
};
use std::sync::{Arc, Mutex};

#[derive(Default)]
struct Seen {
    prompt_open: bool,
    names: Vec<String>,
    keygen_checks: usize,
    signed: Vec<SignSummary>,
    told_app_too_old: bool,
}

/// A handle to the user, shared between the signer's session and the test.
#[derive(Clone, Default)]
pub struct ConfirmingUser(Arc<Mutex<Seen>>);

impl ConfirmingUser {
    /// The names the app showed on the signer while the user named the signer.
    pub fn names(&self) -> Vec<String> {
        self.0.lock().unwrap().names.clone()
    }

    /// How many keygen check codes the signer showed.
    pub fn keygen_checks(&self) -> usize {
        self.0.lock().unwrap().keygen_checks
    }

    /// Every task the signer asked the user to sign.
    pub fn signed(&self) -> Vec<SignSummary> {
        self.0.lock().unwrap().signed.clone()
    }

    /// Whether the signer gave up on the app and said the app was too old.
    pub fn told_app_too_old(&self) -> bool {
        self.0.lock().unwrap().told_app_too_old
    }

    fn open_prompt(&self) {
        self.0.lock().unwrap().prompt_open = true;
    }
}

impl SignerUi for ConfirmingUser {
    fn name_preview(&mut self, name: &str) {
        self.0.lock().unwrap().names.push(name.into());
    }
    fn keygen_check(&mut self, _check: &KeygenSummary) {
        self.0.lock().unwrap().keygen_checks += 1;
        self.open_prompt();
    }
    fn sign(&mut self, task: &SignSummary) {
        self.0.lock().unwrap().signed.push(task.clone());
        self.open_prompt();
    }
    fn verify_address(&mut self, _address: &AddressSummary) {
        self.open_prompt();
    }
    fn reveal_backup(&mut self, _key_name: &str) {
        self.open_prompt();
    }
    fn show_backup(&mut self, _backup: &BackupWords) {
        self.open_prompt();
    }
    fn check_backup(&mut self, _key_name: &str) {
        panic!("nothing in these tests checks a backup");
    }
    fn backup_checked(&mut self, _matches: bool) {}
    fn enter_backup(&mut self) {
        panic!("nothing in these tests restores a backup");
    }
    fn backup_saved(&mut self, _restored: &RestoredSummary) {}
    fn confirm_erase(&mut self) {
        panic!("nothing in these tests erases the signer");
    }
    fn dismiss(&mut self) {
        self.0.lock().unwrap().prompt_open = false;
    }
    fn app_too_old(&mut self) {
        self.0.lock().unwrap().told_app_too_old = true;
    }
    fn poll(&mut self) -> Option<Answer> {
        let mut seen = self.0.lock().unwrap();
        std::mem::take(&mut seen.prompt_open).then_some(Answer::Confirm)
    }
}
