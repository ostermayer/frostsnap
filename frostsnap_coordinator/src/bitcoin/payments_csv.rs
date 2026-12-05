//! A table of payments, read from a CSV file or pasted out of a spreadsheet: one payment per
//! line, as an address, an amount and a label. Every line is checked here, the same way the send
//! form checks a payment typed into it, and a table with any bad line gives no payments at all,
//! only the list of what is wrong and where. Nothing is half-imported.

use super::csv_records::{is_blank, records, separator, Record};
use super::labels::{stored_label, MAX_LABEL_CHARS};
use bdk_chain::bitcoin::{self, address::NetworkUnchecked, Address, Amount, Denomination};
use std::collections::HashMap;

/// The most payments one send makes. Every device shows each payment for the user to check, and
/// holds the whole transaction while it signs.
pub const MAX_PAYMENTS: usize = 100;

/// The largest table read, far past what [`MAX_PAYMENTS`] payments take.
pub const MAX_TABLE_BYTES: usize = 1 << 20;

/// One line of the table, checked.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct TablePayment {
    pub line: u32,
    pub address: Address,
    pub amount: Amount,
    /// As the wallet keeps it: on one line and trimmed.
    pub label: String,
}

/// Something wrong with the table, at a line counted from 1, or with the table as a whole.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct TableProblem {
    pub line: Option<u32>,
    pub message: String,
}

impl TableProblem {
    fn at(line: u32, message: impl Into<String>) -> Self {
        Self {
            line: Some(line),
            message: message.into(),
        }
    }

    fn whole(message: impl Into<String>) -> Self {
        Self {
            line: None,
            message: message.into(),
        }
    }
}

/// Read the payments in `table` for a send on `network`. `unit` is what the amounts are in,
/// unless the table's header names a unit of its own (a column called "amount (BTC)" or
/// "sats", say). `paid` are the addresses the send pays already, which the table must not pay
/// again, and `kept` is how many payments the send keeps beside the table's, which the cap
/// counts.
///
/// The table may start with a byte order mark and a header line. Blank lines are skipped. Any
/// problem anywhere means no payments: every problem found comes back instead, in line order.
pub fn read_payments(
    table: &[u8],
    network: bitcoin::Network,
    unit: Denomination,
    paid: &[Address],
    kept: usize,
) -> Result<Vec<TablePayment>, Vec<TableProblem>> {
    if table.len() > MAX_TABLE_BYTES {
        return Err(vec![TableProblem::whole("The file is larger than 1 MB.")]);
    }
    let text = std::str::from_utf8(table)
        .map_err(|_| vec![TableProblem::whole("The file isn't UTF-8 text.")])?;
    let text = text.strip_prefix('\u{FEFF}').unwrap_or(text);
    let separator = separator(text);
    let records = records(text, separator).map_err(|unclosed| {
        vec![TableProblem::at(
            unclosed.line,
            format!("Line {} has a quote that never closes.", unclosed.line),
        )]
    })?;
    let mut lines = records.into_iter().filter(|r| !is_blank(r)).peekable();
    let unit = match lines.peek() {
        Some(first) if is_header(first) => {
            let header = lines.next().unwrap();
            header_unit(&header)
                .map_err(|problem| vec![problem])?
                .unwrap_or(unit)
        }
        _ => unit,
    };
    let lines: Vec<Record> = lines.collect();
    check_count(lines.len(), kept.max(paid.len()))?;
    let mut reader = TableReader::new(network, unit, paid);
    // A semicolon table comes from a spreadsheet that writes bitcoin decimals with a comma.
    reader.decimal_comma = separator == ';' && unit == Denomination::Bitcoin;
    let payments: Vec<_> = lines.iter().filter_map(|r| reader.read(r)).collect();
    if reader.problems.is_empty() {
        Ok(payments)
    } else {
        Err(reader.problems)
    }
}

/// Words a header names its address column with, as in "Address" or "Pay to".
const ADDRESS_WORDS: [&str; 9] = [
    "address",
    "addr",
    "bitcoin",
    "btc",
    "pay",
    "to",
    "payee",
    "recipient",
    "destination",
];
/// Words a header names its amount column with besides its unit, as in "Amount in sats".
const AMOUNT_WORDS: [&str; 6] = ["amount", "value", "sum", "total", "in", "of"];
const BTC_WORDS: [&str; 4] = ["btc", "bitcoin", "bitcoins", "₿"];
const SAT_WORDS: [&str; 4] = ["sat", "sats", "satoshi", "satoshis"];

/// A first line is a header when its first two cells are made only of the words for an address
/// and an amount column, as in "Pay to" and "Amount (sats)". Anything else is a payment and gets
/// checked like one, so a first payment with mistakes in it is never taken for a header and
/// dropped.
fn is_header(record: &Record) -> bool {
    let named = |i: usize, word_of_name: fn(&str) -> bool| {
        let words = cell_words(record, i);
        !words.is_empty() && words.iter().all(|word| word_of_name(word))
    };
    named(0, |word| ADDRESS_WORDS.contains(&word))
        && named(1, |word| {
            AMOUNT_WORDS.contains(&word)
                || BTC_WORDS.contains(&word)
                || SAT_WORDS.contains(&word)
                || is_other_unit(word)
        })
}

/// A cell's words in lower case: its runs of letters and digits, and ₿.
fn cell_words(record: &Record, i: usize) -> Vec<String> {
    record
        .fields
        .get(i)
        .map_or(String::new(), |f| f.to_lowercase())
        .split(|c: char| !(c.is_alphanumeric() || c == '₿'))
        .filter(|word| !word.is_empty())
        .map(str::to_string)
        .collect()
}

/// Whether a word names a unit other than sat or BTC, such as mBTC, msat or bits.
fn is_other_unit(word: &str) -> bool {
    let unit_like = ["btc", "sat", "sats"]
        .iter()
        .any(|unit| word.ends_with(unit));
    (unit_like || word == "bits") && !BTC_WORDS.contains(&word) && !SAT_WORDS.contains(&word)
}

/// The unit a header names for its amount column, if it names one. Only sat and BTC are read: a
/// header naming another unit, such as mBTC, is refused rather than read 1000 times out.
fn header_unit(header: &Record) -> Result<Option<Denomination>, TableProblem> {
    let words = cell_words(header, 1);
    let btc = words.iter().any(|word| BTC_WORDS.contains(&word.as_str()));
    let sat = words.iter().any(|word| SAT_WORDS.contains(&word.as_str()));
    let other = words.iter().any(|word| is_other_unit(word));
    match (btc, sat, other) {
        (true, false, false) => Ok(Some(Denomination::Bitcoin)),
        (false, true, false) => Ok(Some(Denomination::Satoshi)),
        (false, false, false) => Ok(None),
        _ => Err(TableProblem::at(
            header.line,
            format!(
                "Line {} names the amounts in a unit other than sat or BTC.",
                header.line
            ),
        )),
    }
}

fn check_count(lines: usize, paid: usize) -> Result<(), Vec<TableProblem>> {
    if lines == 0 {
        return Err(vec![TableProblem::whole("No payments were found.")]);
    }
    if lines + paid > MAX_PAYMENTS {
        return Err(vec![TableProblem::whole(format!(
            "The send would make {} payments, and one send makes at most {MAX_PAYMENTS}.",
            lines + paid
        ))]);
    }
    Ok(())
}

struct TableReader {
    network: bitcoin::Network,
    unit: Denomination,
    /// Whether a bitcoin amount may write its decimals with a comma.
    decimal_comma: bool,
    /// The decimal mark first seen in a semicolon bitcoin table, so mixing dots and commas in one
    /// table is refused rather than guessed.
    decimal_mark: Option<char>,
    /// Each address paid so far, by the line that pays it, or `None` for one the send paid
    /// before the table.
    paid: HashMap<Address, Option<u32>>,
    problems: Vec<TableProblem>,
}

impl TableReader {
    fn new(network: bitcoin::Network, unit: Denomination, paid: &[Address]) -> Self {
        Self {
            network,
            unit,
            decimal_comma: false,
            decimal_mark: None,
            paid: paid.iter().map(|address| (address.clone(), None)).collect(),
            problems: Vec::new(),
        }
    }

    /// The payment on `record`'s line, or `None` after noting what is wrong with it.
    fn read(&mut self, record: &Record) -> Option<TablePayment> {
        match self.payment(record) {
            Ok(payment) => Some(payment),
            Err(message) => {
                self.problems.push(TableProblem::at(record.line, message));
                None
            }
        }
    }

    fn payment(&mut self, record: &Record) -> Result<TablePayment, String> {
        let line = record.line;
        let field = |i: usize| record.fields.get(i).map_or("", |f| f.trim());
        if record.fields.iter().skip(3).any(|f| !f.trim().is_empty()) {
            return Err(format!("Line {line} has more than three columns."));
        }
        let address = self.address(line, field(0))?;
        let earlier = self.record_address(line, &address);
        let amount = self.amount(line, field(1))?;
        let minimum = address.script_pubkey().minimal_non_dust();
        if amount < minimum {
            return Err(format!(
                "Line {line} pays less than the {} sat minimum for its address.",
                minimum.to_sat()
            ));
        }
        let label = label(line, field(2))?;
        if let Some(first) = earlier {
            return Err(match first {
                Some(first) => format!("Line {line} pays the same address as line {first}."),
                None => format!("Line {line} pays an address the send pays already."),
            });
        }
        Ok(TablePayment {
            line,
            address,
            amount,
            label,
        })
    }

    fn address(&self, line: u32, text: &str) -> Result<Address, String> {
        if text.is_empty() {
            return Err(format!("Line {line} has no address."));
        }
        let unchecked: Address<NetworkUnchecked> = text
            .parse()
            .map_err(|_| format!("Line {line} doesn't have a valid bitcoin address."))?;
        unchecked
            .require_network(self.network)
            .map_err(|_| format!("Line {line} has an address for another network."))
    }

    fn amount(&mut self, line: u32, text: &str) -> Result<Amount, String> {
        use bitcoin::amount::ParseAmountError as E;
        if text.is_empty() {
            return Err(format!("Line {line} has no amount."));
        }
        if text.starts_with('-') {
            return Err(format!("Line {line} has a negative amount."));
        }
        let too_large = || format!("Line {line} has an amount over 21 million bitcoin.");
        if self.decimal_comma && looks_like_thousands_dot(text) {
            return Err(format!(
                "Line {line} has an amount that can be read two ways."
            ));
        }
        let mark = if self.decimal_comma {
            match (text.contains(','), text.contains('.')) {
                (true, false) => Some(','),
                (false, true) => Some('.'),
                _ => None,
            }
        } else {
            None
        };
        let normalized =
            match self.decimal_comma && text.matches(',').count() == 1 && !text.contains('.') {
                true => text.replace(',', "."),
                false => text.to_owned(),
            };
        let amount = Amount::from_str_in(&normalized, self.unit).map_err(|e| match e {
            E::OutOfRange(_) | E::InputTooLarge(_) => too_large(),
            E::TooPrecise(_) if self.unit == Denomination::Satoshi => {
                format!("Line {line} has a fraction of a sat.")
            }
            E::TooPrecise(_) => format!("Line {line} has more than 8 decimal places."),
            _ if self.unit == Denomination::Satoshi && is_grouped_digits(text) => {
                format!("Line {line} has a dot or comma in a sat amount.")
            }
            _ => format!("Line {line} has an amount that isn't a number."),
        })?;
        // bitcoin::Amount accepts trailing zeros or a trailing dot for satoshis (such as
        // "500.000" or "500."), which would silently read thousands-grouped sats 1,000x too small.
        if self.unit == Denomination::Satoshi && text.contains('.') {
            return Err(format!("Line {line} has a dot or comma in a sat amount."));
        }
        if let Some(mark) = mark {
            if let Some(first) = self.decimal_mark {
                if first != mark {
                    return Err(format!(
                        "Line {line} has an amount that can be read two ways."
                    ));
                }
            } else {
                self.decimal_mark = Some(mark);
            }
        }
        if amount > Amount::MAX_MONEY {
            return Err(too_large());
        }
        Ok(amount)
    }

    /// Record `line` as the first payment of `address` unless another payment already claimed that
    /// address. Returns the earlier payment when one exists: `Some(line)` for an earlier table
    /// line, or `None` for the send form. Recording the address before checking amount and label
    /// ensures a later repeat still names the first line even when that line has other errors.
    fn record_address(&mut self, line: u32, address: &Address) -> Option<Option<u32>> {
        match self.paid.get(address).copied() {
            Some(first) => Some(first),
            None => {
                self.paid.insert(address.clone(), Some(line));
                None
            }
        }
    }
}

/// Whether `text` is digits with at least one dot or comma, such as thousands grouping (`500,000`)
/// or a decimal comma (`12,5`).
fn is_grouped_digits(text: &str) -> bool {
    text.bytes().any(|b| b.is_ascii_digit())
        && text
            .bytes()
            .all(|b| b.is_ascii_digit() || b == b'.' || b == b',')
        && (text.contains('.') || text.contains(','))
}

/// Whether `text` matches thousands grouping with a dot, such as `1.000` or `500.000`. In a
/// semicolon bitcoin table, where decimals may use a comma, such an amount can be read two ways.
fn looks_like_thousands_dot(text: &str) -> bool {
    let Some((whole, rest)) = text.split_once('.') else {
        return false;
    };
    (1..=3).contains(&whole.len())
        && !whole.starts_with('0')
        && whole.bytes().all(|b| b.is_ascii_digit())
        && rest.len() == 3
        && rest.bytes().all(|b| b.is_ascii_digit())
}

fn label(line: u32, text: &str) -> Result<String, String> {
    match stored_label(text) {
        Ok(Some(label)) => Ok(label),
        Ok(None) => Err(format!("Line {line} needs a label.")),
        Err(_) => Err(format!(
            "Line {line} has a label longer than {MAX_LABEL_CHARS} characters."
        )),
    }
}
