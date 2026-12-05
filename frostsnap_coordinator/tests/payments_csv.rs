//! Tables of payments as people actually save them: exported from spreadsheets, edited by hand,
//! pasted from elsewhere.

use bdk_chain::bitcoin::{Address, Denomination, Network};
use frostsnap_coordinator::bitcoin::payments_csv::{
    read_payments, TablePayment, TableProblem, MAX_PAYMENTS,
};
use std::str::FromStr;

const RENT: &str = "bc1qw508d6qejxtdg4y5r3zarvary0c5xw7kv8f3t4";
const GYM: &str = "bc1qar0srrr7xfkvy5l643lydnw9re59gtzzwf5mdq";
const TAPROOT: &str = "bc1p5cyxnuxmeuwuvkwfem96lqzszd02n6xdcjrs20cac6yqjjwudpxqkedrcr";
const TESTNET: &str = "tb1qrp33g0q5c5txsp9arysrx4k6zdkfs4nce4xj0gdcccefvpysxf3q0sl5k7";

fn read(table: &str) -> Result<Vec<TablePayment>, Vec<TableProblem>> {
    read_in(table, Denomination::Satoshi)
}

fn read_in(table: &str, unit: Denomination) -> Result<Vec<TablePayment>, Vec<TableProblem>> {
    read_payments(table.as_bytes(), Network::Bitcoin, unit, &[], 0)
}

/// Each payment as (line, address, sats, label).
fn payments(table: &str) -> Vec<(u32, String, u64, String)> {
    read(table)
        .unwrap()
        .into_iter()
        .map(|p| (p.line, p.address.to_string(), p.amount.to_sat(), p.label))
        .collect()
}

fn problems(table: &str) -> Vec<String> {
    read(table)
        .unwrap_err()
        .into_iter()
        .map(|p| p.message)
        .collect()
}

#[test]
fn a_spreadsheet_export_with_a_bom_crlf_and_a_header_reads() {
    let table = format!("\u{FEFF}Address,Amount,Label\r\n{RENT},50000,Rent\r\n{GYM},1200,Gym\r\n");
    assert_eq!(
        payments(&table),
        vec![
            (2, RENT.to_string(), 50_000, "Rent".to_string()),
            (3, GYM.to_string(), 1_200, "Gym".to_string()),
        ]
    );
}

#[test]
fn quoted_fields_keep_commas_quotes_and_line_breaks_in_a_label() {
    let table = format!(
        "{RENT},50000,\"Rent, March\"\n\"{GYM}\",\"1200\",\"The \"\"good\"\" gym\nmembership\"\n"
    );
    assert_eq!(
        payments(&table),
        vec![
            (1, RENT.to_string(), 50_000, "Rent, March".to_string()),
            (
                2,
                GYM.to_string(),
                1_200,
                "The \"good\" gym membership".to_string()
            ),
        ]
    );
}

#[test]
fn blank_lines_and_spaces_around_fields_are_skipped() {
    let table = format!("\n  \n{RENT} , 50000 ,  Rent \n,,\n\n{GYM},1200,Gym");
    assert_eq!(
        payments(&table),
        vec![
            (3, RENT.to_string(), 50_000, "Rent".to_string()),
            (6, GYM.to_string(), 1_200, "Gym".to_string()),
        ]
    );
}

#[test]
fn rows_pasted_from_a_spreadsheet_are_tab_separated() {
    let table = format!("{RENT}\t50000\tRent, March\n{GYM}\t1200\tGym");
    assert_eq!(payments(&table).len(), 2);
    assert_eq!(payments(&table)[0].3, "Rent, March");
}

#[test]
fn a_semicolon_separated_export_reads() {
    let table = format!("{RENT};50000;Rent\n{GYM};1200;Gym");
    assert_eq!(payments(&table).len(), 2);
}

#[test]
fn amounts_are_read_in_the_unit_asked_for_or_the_one_the_header_names() {
    let plain = format!("{RENT},0.0005,Rent");
    assert_eq!(
        read_in(&plain, Denomination::Bitcoin).unwrap()[0]
            .amount
            .to_sat(),
        50_000
    );
    let named = format!("address,amount (BTC),label\n{RENT},0.0005,Rent");
    assert_eq!(payments(&named)[0].2, 50_000);
    let sats = format!("address,sats,label\n{RENT},50000,Rent");
    assert_eq!(
        read_in(&sats, Denomination::Bitcoin).unwrap()[0]
            .amount
            .to_sat(),
        50_000
    );
}

#[test]
fn a_bad_address_is_named_by_its_line() {
    let table = format!(
        "{RENT},50000,Rent\n{}x,1200,Gym\n{TESTNET},1200,Test\n,1200,None",
        &GYM[..20]
    );
    assert_eq!(
        problems(&table),
        vec![
            "Line 2 doesn't have a valid bitcoin address.",
            "Line 3 has an address for another network.",
            "Line 4 has no address.",
        ]
    );
}

#[test]
fn negative_overflowing_and_malformed_amounts_are_refused() {
    let table = [
        format!("{RENT},-500,Negative"),
        format!("{RENT},99999999999999999999999,Overflow"),
        format!("{RENT},2100000000000001,Past the cap"),
        format!("{RENT},12.5,Fraction"),
        format!("{RENT},1e5,Exponent"),
        format!("{RENT},,Missing"),
        format!("{RENT},0,Zero"),
        format!("{TAPROOT},329,Dust"),
    ]
    .join("\n");
    assert_eq!(
        problems(&table),
        vec![
            "Line 1 has a negative amount.",
            "Line 2 has an amount over 21 million bitcoin.",
            "Line 3 has an amount over 21 million bitcoin.",
            "Line 4 has a fraction of a sat.",
            "Line 5 has an amount that isn't a number.",
            "Line 6 has no amount.",
            "Line 7 pays less than the 294 sat minimum for its address.",
            "Line 8 pays less than the 330 sat minimum for its address.",
        ]
    );
    let precise = format!("{RENT},0.000000001,Too precise");
    assert_eq!(
        read_in(&precise, Denomination::Bitcoin).unwrap_err()[0].message,
        "Line 1 has more than 8 decimal places."
    );
}

#[test]
fn a_second_payment_to_one_address_is_refused() {
    let table = format!("{RENT},50000,Rent\n{GYM},1200,Gym\n{RENT},700,Rent again");
    assert_eq!(
        problems(&table),
        vec!["Line 3 pays the same address as line 1."]
    );
    let paid = [Address::from_str(GYM).unwrap().assume_checked()];
    let err = read_payments(
        format!("{GYM},1200,Gym").as_bytes(),
        Network::Bitcoin,
        Denomination::Satoshi,
        &paid,
        1,
    )
    .unwrap_err();
    assert_eq!(
        err[0].message,
        "Line 1 pays an address the send pays already."
    );
}

#[test]
fn every_payment_needs_a_label_the_wallet_keeps() {
    let long = "x".repeat(256);
    let table =
        format!("{RENT},50000,\n{GYM},1200, \u{200b} \n{TAPROOT},1200,{long}\n{RENT},50000");
    assert_eq!(
        problems(&table),
        vec![
            "Line 1 needs a label.",
            "Line 2 needs a label.",
            "Line 3 has a label longer than 255 characters.",
            "Line 4 needs a label.",
        ]
    );
    let longest = "y".repeat(255);
    assert_eq!(payments(&format!("{RENT},50000,{longest}"))[0].3, longest);
}

#[test]
fn every_bad_line_is_listed_and_nothing_is_imported() {
    let table = format!("{RENT},50000,Rent\nnope,1200,Gym\n{GYM},1200,Gym\n{GYM},-1,Again");
    let problems = read(&table).unwrap_err();
    assert_eq!(
        problems.iter().map(|p| p.line).collect::<Vec<_>>(),
        vec![Some(2), Some(4)]
    );
}

#[test]
fn extra_columns_are_refused_unless_empty() {
    assert_eq!(payments(&format!("{RENT},50000,Rent,,")).len(), 1);
    assert_eq!(
        problems(&format!("{RENT},50000,Rent,extra")),
        vec!["Line 1 has more than three columns."]
    );
}

#[test]
fn a_payment_missing_its_amount_on_the_first_line_is_no_header() {
    assert_eq!(
        problems(&format!("{RENT},,Rent\n{GYM},1200,Gym")),
        vec!["Line 1 has no amount."]
    );
}

#[test]
fn whole_file_problems() {
    let message = |table: &[u8]| {
        read_payments(table, Network::Bitcoin, Denomination::Satoshi, &[], 0).unwrap_err()[0]
            .message
            .clone()
    };
    assert_eq!(message(b"\xff\xfe\x00a"), "The file isn't UTF-8 text.");
    assert_eq!(
        message(b"address,amount,label\n\n"),
        "No payments were found."
    );
    assert_eq!(message(b""), "No payments were found.");
    assert_eq!(
        message(format!("{RENT},\"50000,Rent\n{GYM},1,x").as_bytes()),
        "Line 1 has a quote that never closes."
    );
    let too_many: String = (0..=MAX_PAYMENTS)
        .map(|i| format!("{RENT},{},Rent {i}\n", 1000 + i))
        .collect();
    assert_eq!(
        message(too_many.as_bytes()),
        "The send would make 101 payments, and one send makes at most 100."
    );
    assert_eq!(
        message(&vec![b' '; (1 << 20) + 1]),
        "The file is larger than 1 MB."
    );
}

/// Only a line made of the words for its columns is a header. A first payment with a bad
/// address and a missing or wordy amount is a payment with mistakes, reported by its line, never
/// dropped as a header while the rest imports.
#[test]
fn a_bad_first_payment_is_never_taken_for_a_header() {
    for first in [
        "oops,,Rent",
        ",,Gym",
        "nope,fifty,Rent",
        "nope,btc,Rent",
        "bc1qaddressxyz,fifty,Rent",
        "not-an-address,fifty,Rent",
        "to,fifty,Rent",
    ] {
        let table = format!("{first}\n{GYM},1200,Gym");
        let problems = read(&table).unwrap_err();
        assert_eq!(problems[0].line, Some(1), "{first}");
    }
    for header in [
        "Address,Amount,Label",
        "Pay to,Sats,Note",
        "recipient address,value,memo",
        "Bitcoin Address,Amount (₿),Label",
        "BTC_address,amount in sats,note",
    ] {
        assert_eq!(
            payments(&format!("{header}\n{GYM},1200,Gym")).len(),
            1,
            "{header}"
        );
    }
}

/// A header's unit is read from whole words, so mBTC is never read as BTC, nor msat as sat. A
/// unit other than sat or BTC is refused, not guessed.
#[test]
fn a_header_names_its_unit_in_whole_words() {
    let amount_with = |header: &str, amount: &str| {
        read(&format!("address,{header},label\n{RENT},{amount},Rent"))
            .map(|payments| payments[0].amount.to_sat())
            .map_err(|problems| problems[0].message.clone())
    };
    assert_eq!(amount_with("amount (bitcoin)", "0.0005"), Ok(50_000));
    assert_eq!(amount_with("Amount (satoshis)", "50000"), Ok(50_000));
    for unknown in ["amount (mBTC)", "msat", "amount in bits", "sat/btc"] {
        assert_eq!(
            amount_with(unknown, "1"),
            Err("Line 1 names the amounts in a unit other than sat or BTC.".to_string()),
            "{unknown}"
        );
    }
}

/// A spreadsheet that writes decimals with a comma exports with semicolons, so a semicolon
/// table's amounts may use a comma for the decimal point. A comma table can't, since the comma
/// splits its columns.
#[test]
fn a_semicolon_table_writes_its_decimals_with_a_comma() {
    let table = format!("{RENT};0,0005;Rent\r{GYM};0,00012;Gym, monthly");
    let read = read_in(&table, Denomination::Bitcoin).unwrap();
    assert_eq!(read[0].amount.to_sat(), 50_000);
    assert_eq!(read[1].amount.to_sat(), 12_000);
    assert_eq!(read[1].label, "Gym, monthly");
    assert_eq!(
        read_in(&format!("{RENT};1,000,5;Rent"), Denomination::Bitcoin).unwrap_err()[0].message,
        "Line 1 has an amount that isn't a number."
    );
}

/// The cap counts every payment the send keeps beside the table, those still missing an
/// address among them.
#[test]
fn the_cap_counts_every_payment_the_send_keeps() {
    let table: String = (0..MAX_PAYMENTS)
        .map(|i| format!("{RENT},{},Rent {i}\n", 1000 + i))
        .collect();
    let kept_one = read_payments(
        table.as_bytes(),
        Network::Bitcoin,
        Denomination::Satoshi,
        &[],
        1,
    );
    assert_eq!(
        kept_one.unwrap_err()[0].message,
        "The send would make 101 payments, and one send makes at most 100."
    );
}

/// However many lines repeat an address, each is told the first line that pays it.
#[test]
fn every_repeat_names_the_first_payment_of_the_address() {
    let table = format!("{RENT},1000,a\n{RENT},2000,b\n{RENT},3000,c");
    assert_eq!(
        problems(&table),
        vec![
            "Line 2 pays the same address as line 1.",
            "Line 3 pays the same address as line 1.",
        ]
    );
}

/// Satoshi amounts must be plain digits, never guessed as decimals or thousands grouping.
/// Semicolon bitcoin tables also refuse dot-grouped values that can be read two ways.
#[test]
fn ambiguous_grouped_and_dotted_amounts_are_refused() {
    for (name, table) in [
        ("comma csv dot thousands", format!("{RENT},500.000,Rent")),
        (
            "comma csv small dot thousands",
            format!("{RENT},1.000,Rent"),
        ),
        ("comma csv trailing dot", format!("{RENT},500.,Rent")),
        ("comma csv zero decimal", format!("{RENT},500.0,Rent")),
        ("tab tsv dot thousands", format!("{RENT}\t500.000\tRent")),
        (
            "semicolon csv comma thousands",
            format!("{RENT};500,000;Rent"),
        ),
        (
            "semicolon csv small comma thousands",
            format!("{RENT};1,000;Rent"),
        ),
        (
            "semicolon csv dot thousands",
            format!("{RENT};500.000;Rent"),
        ),
        (
            "semicolon csv with sats header",
            format!("Address;Amount (sats);Label\n{RENT};500,000;Rent"),
        ),
    ] {
        let errs = read(&table).unwrap_err();
        let expected_line = if table.starts_with("Address") { 2 } else { 1 };
        assert_eq!(
            errs,
            vec![TableProblem {
                line: Some(expected_line),
                message: format!("Line {expected_line} has a dot or comma in a sat amount."),
            }],
            "{name}"
        );
    }
    // Even if the caller defaults to BTC, a sats header refuses comma-grouped satoshi amounts.
    let sats_header = format!("Address;Amount (sats);Label\n{RENT};500,000;Rent");
    assert_eq!(
        read_in(&sats_header, Denomination::Bitcoin).unwrap_err(),
        vec![TableProblem {
            line: Some(2),
            message: "Line 2 has a dot or comma in a sat amount.".to_string(),
        }]
    );
    // In a semicolon bitcoin table, a dot with three trailing digits can mean thousands grouping.
    for amount in ["1.000", "500.000", "12.500"] {
        let table = format!("{RENT};{amount};Rent");
        assert_eq!(
            read_in(&table, Denomination::Bitcoin).unwrap_err(),
            vec![TableProblem {
                line: Some(1),
                message: "Line 1 has an amount that can be read two ways.".to_string(),
            }],
            "{amount}"
        );
    }
    // Mixing dots and commas across rows of a semicolon bitcoin table is refused too.
    let mixed = format!("{RENT};0.0005;Rent\n{GYM};1,000;Gym");
    assert_eq!(
        read_in(&mixed, Denomination::Bitcoin).unwrap_err(),
        vec![TableProblem {
            line: Some(2),
            message: "Line 2 has an amount that can be read two ways.".to_string(),
        }]
    );
}

/// Commas split a comma CSV even when a label holds several semicolons or tabs, and an unclosed
/// quote in a semicolon or tab file reports that unclosed quote instead of falling back to commas.
#[test]
fn separator_detection_handles_label_separators_and_unclosed_quotes() {
    let quoted_semis = format!("{RENT},50000,\"Rent; utilities; parking\"");
    assert_eq!(
        payments(&quoted_semis),
        vec![(
            1,
            RENT.to_string(),
            50_000,
            "Rent; utilities; parking".to_string()
        )]
    );
    let quoted_tabs = format!("{RENT},50000,\"Rent\tMarch\t2026\"");
    assert_eq!(
        payments(&quoted_tabs),
        vec![(1, RENT.to_string(), 50_000, "Rent March 2026".to_string())]
    );
    let unquoted_semis = format!("{RENT},50000,Rent; utilities; parking");
    assert_eq!(
        payments(&unquoted_semis),
        vec![(
            1,
            RENT.to_string(),
            50_000,
            "Rent; utilities; parking".to_string()
        )]
    );
    let unclosed_semi = format!("Address;Amount;Label\n{RENT};50000;\"Unclosed");
    assert_eq!(
        problems(&unclosed_semi),
        vec!["Line 2 has a quote that never closes."]
    );
    let unclosed_tab = format!("Address\tAmount\tLabel\n{RENT}\t50000\t\"Unclosed");
    assert_eq!(
        problems(&unclosed_tab),
        vec!["Line 2 has a quote that never closes."]
    );
}

/// A later line repeating an address is still reported against line 1 even when line 1 failed
/// amount, dust or label validation.
#[test]
fn duplicate_after_malformed_first_line_still_names_first_line() {
    let missing_label = format!("{RENT},50000,\n{RENT},50000,Rent\n{RENT},60000,Rent 2");
    assert_eq!(
        problems(&missing_label),
        vec![
            "Line 1 needs a label.",
            "Line 2 pays the same address as line 1.",
            "Line 3 pays the same address as line 1.",
        ]
    );
    let bad_amount = format!("{RENT},-10,Rent\n{RENT},50000,Rent");
    assert_eq!(
        problems(&bad_amount),
        vec![
            "Line 1 has a negative amount.",
            "Line 2 pays the same address as line 1.",
        ]
    );
    let dust = format!("{RENT},100,Rent\n{RENT},50000,Rent");
    assert_eq!(
        problems(&dust),
        vec![
            "Line 1 pays less than the 294 sat minimum for its address.",
            "Line 2 pays the same address as line 1.",
        ]
    );
}
