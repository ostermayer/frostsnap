//! Payments read from a table, as the desktop Send pane imports a CSV file or takes rows pasted
//! from a spreadsheet. The reading and every check are
//! [`frostsnap_coordinator::bitcoin::payments_csv`]'s.

use flutter_rust_bridge::frb;
use frostsnap_coordinator::bitcoin::payments_csv;

use super::transaction::{AmountDenomination, BuildTxState};

/// One payment of the table, checked.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct TablePayment {
    /// The line it is on, counted from 1.
    pub line: u32,
    pub address: String,
    pub amount: u64,
    /// As the wallet keeps it: on one line and trimmed.
    pub label: String,
}

/// Something wrong with the table, at a line counted from 1, or with the table as a whole.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct TableProblem {
    pub line: Option<u32>,
    pub message: String,
}

/// What a table holds: its payments, or what is wrong with it, never both. A table with any
/// problem gives no payments, so nothing is half-imported.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct PaymentsTable {
    pub payments: Vec<TablePayment>,
    pub problems: Vec<TableProblem>,
}

/// The most payments one send makes.
#[frb(sync)]
pub fn max_payments() -> u32 {
    payments_csv::MAX_PAYMENTS as u32
}

impl BuildTxState {
    /// Read the payments in `table`, the bytes of a CSV file or of rows pasted from a
    /// spreadsheet, as payments for this form to add. Amounts are in `unit` unless the table's
    /// header names one. A payment to an address the form pays already is a problem, like two
    /// payments to one address in the table, and so is a table that would take the form past
    /// [`max_payments`] beside the `kept` payments the form keeps, whether or not they have an
    /// address yet.
    #[frb(sync)]
    pub fn read_payments_table(
        &self,
        table: Vec<u8>,
        unit: AmountDenomination,
        kept: u32,
    ) -> PaymentsTable {
        let unit = match unit {
            AmountDenomination::Bitcoin => bitcoin::Denomination::Bitcoin,
            AmountDenomination::Satoshi => bitcoin::Denomination::Satoshi,
        };
        let paid: Vec<_> = self
            .inner
            .read()
            .unwrap()
            .recipients
            .iter()
            .filter_map(|r| r.address.clone())
            .collect();
        let network = self.super_wallet.network;
        match payments_csv::read_payments(&table, network, unit, &paid, kept as usize) {
            Ok(payments) => PaymentsTable {
                payments: payments
                    .into_iter()
                    .map(|p| TablePayment {
                        line: p.line,
                        address: p.address.to_string(),
                        amount: p.amount.to_sat(),
                        label: p.label,
                    })
                    .collect(),
                problems: Vec::new(),
            },
            Err(problems) => PaymentsTable {
                payments: Vec::new(),
                problems: problems
                    .into_iter()
                    .map(|p| TableProblem {
                        line: p.line,
                        message: p.message,
                    })
                    .collect(),
            },
        }
    }
}

#[cfg(test)]
mod test {
    use super::*;
    use crate::frb_generated::RustAutoOpaque;
    use crate::test_signer::TestSigner;
    use crate::test_wallet::{TestWallet, NETWORK};
    use std::str::FromStr;

    const RENT: &str = "bc1qw508d6qejxtdg4y5r3zarvary0c5xw7kv8f3t4";
    const GYM: &str = "bc1qar0srrr7xfkvy5l643lydnw9re59gtzzwf5mdq";

    fn form() -> (TestWallet, BuildTxState) {
        let signer = TestSigner::new(NETWORK);
        let w = TestWallet::with_key(signer.master_appkey);
        let state = w
            .super_wallet
            .build_tx(
                RustAutoOpaque::new(signer.coordinator),
                signer.master_appkey,
            )
            .unwrap();
        (w, state)
    }

    /// A table's payments come back as the form adds them, in the unit asked for.
    #[test]
    fn a_table_reads_into_payments() {
        let (_w, state) = form();
        let table = format!("{RENT},0.0005,Rent\r\n{GYM},0.00012,Gym\r\n");
        let read = state.read_payments_table(table.into_bytes(), AmountDenomination::Bitcoin, 0);
        assert_eq!(read.problems, vec![]);
        assert_eq!(
            read.payments,
            vec![
                TablePayment {
                    line: 1,
                    address: RENT.into(),
                    amount: 50_000,
                    label: "Rent".into(),
                },
                TablePayment {
                    line: 2,
                    address: GYM.into(),
                    amount: 12_000,
                    label: "Gym".into(),
                },
            ]
        );
    }

    /// The form pays its own addresses already, so a table that pays one of them again is
    /// refused at that line, and nothing is read.
    #[test]
    fn a_table_paying_an_address_the_form_pays_is_refused() {
        let (_w, state) = form();
        let rent = bitcoin::Address::from_str(RENT).unwrap().assume_checked();
        state.set_address(0, &rent);
        let table = format!("{GYM},12000,Gym\n{RENT},50000,Rent\n");
        let read = state.read_payments_table(table.into_bytes(), AmountDenomination::Satoshi, 1);
        assert_eq!(read.payments, vec![]);
        assert_eq!(
            read.problems,
            vec![TableProblem {
                line: Some(2),
                message: "Line 2 pays an address the send pays already.".into(),
            }]
        );
    }
}
