use super::super_wallet::SuperWallet;
use bitcoin::Address;
use flutter_rust_bridge::frb;
use frostsnap_coordinator::bitcoin::address_search::{self, ADDRESS_SEARCH_STEP};
use frostsnap_coordinator::bitcoin::wallet::AddressInfo;
use frostsnap_core::MasterAppkey;

#[frb(sync)]
pub fn address_search_step() -> u32 {
    ADDRESS_SEARCH_STEP
}

impl SuperWallet {
    /// Searches the receive and change addresses from index `start` for one
    /// [`address_search_step`]. An address found that this app never handed out is retired, so
    /// Receive never offers it: the user holds it already.
    pub fn search_for_address(
        &self,
        master_appkey: MasterAppkey,
        address: &Address,
        start: u32,
    ) -> anyhow::Result<Option<AddressInfo>> {
        let Some(path) =
            address_search::search_for_address(master_appkey, &address.script_pubkey(), start)
        else {
            return Ok(None);
        };
        let found = self
            .inner
            .lock()
            .unwrap()
            .address_found_by_lookup(master_appkey, path)?;
        self.notify_all();
        Ok(Some(found))
    }
}
