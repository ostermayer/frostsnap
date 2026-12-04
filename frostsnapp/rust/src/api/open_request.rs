//! What the desktop app is asked to open: a file dropped on its window or opened with it, or a
//! `bitcoin:` link. The app hands over the file's bytes or the link's text as they came, and
//! everything about what they hold is decided here.

use bitcoin::{address::NetworkUnchecked, consensus, hex::FromHex, Transaction};
use flutter_rust_bridge::frb;
use frostsnap_coordinator::bitcoin::labels::stored_label;

use super::bitcoin::parse_imported_psbt;

/// What an opened file holds, decided by its bytes, never its name.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum OpenedFile {
    /// A PSBT in binary or base64, the forms the Sign PSBT page reads, that reads as one.
    Psbt,
    /// A whole transaction in binary or hex, named by its txid.
    Transaction { txid: String },
    /// Neither.
    Unknown,
}

/// Says what a dropped or opened file holds.
#[frb(sync)]
pub fn read_opened_file(bytes: &[u8]) -> OpenedFile {
    // Only a file that starts like a PSBT is read as one, so others cost nothing to rule out.
    if looks_like_psbt(bytes) {
        return match parse_imported_psbt(bytes) {
            Ok(_) => OpenedFile::Psbt,
            Err(_) => OpenedFile::Unknown,
        };
    }
    let decoded = consensus::deserialize::<Transaction>(bytes)
        .ok()
        .or_else(|| hex_bytes(bytes).and_then(|raw| consensus::deserialize(&raw).ok()));
    match decoded {
        Some(tx) => OpenedFile::Transaction {
            txid: tx.compute_txid().to_string(),
        },
        None => OpenedFile::Unknown,
    }
}

/// The label a `bitcoin:` link asks for, as a label is kept, or `None` for a link without one.
/// A label too long to keep is left out rather than cut, so the user writes their own.
#[frb(sync)]
pub fn payment_link_label(link: &str) -> Option<String> {
    let link = link.trim();
    // The bip21 crate slices the first eight bytes unchecked and panics when that cuts a
    // character, so it only ever sees a link that starts with the scheme.
    if !link
        .get(..8)
        .is_some_and(|scheme| scheme.eq_ignore_ascii_case("bitcoin:"))
    {
        return None;
    }
    let uri = link.parse::<bip21::Uri<'_, NetworkUnchecked>>().ok()?;
    let label = String::try_from(uri.label?).ok()?;
    stored_label(&label).ok().flatten()
}

/// Whether the file starts the way a binary PSBT, or a base64 one, does.
fn looks_like_psbt(bytes: &[u8]) -> bool {
    bytes.starts_with(b"psbt\xff") || text_of(bytes).starts_with(b"cHNidP")
}

/// The file as text: without the byte-order mark Notepad writes, and trimmed.
fn text_of(bytes: &[u8]) -> &[u8] {
    bytes
        .strip_prefix(b"\xEF\xBB\xBF")
        .unwrap_or(bytes)
        .trim_ascii()
}

/// The bytes a hex file spells, whitespace and line breaks aside.
fn hex_bytes(bytes: &[u8]) -> Option<Vec<u8>> {
    let compact = text_of(bytes)
        .iter()
        .copied()
        .filter(|b| !b.is_ascii_whitespace())
        .collect::<Vec<_>>();
    Vec::<u8>::from_hex(core::str::from_utf8(&compact).ok()?).ok()
}

#[cfg(test)]
mod test {
    use super::*;
    use base64::prelude::*;
    use bitcoin::{absolute::LockTime, transaction::Version, Amount, ScriptBuf, TxOut};

    fn tx() -> Transaction {
        Transaction {
            version: Version::TWO,
            lock_time: LockTime::ZERO,
            input: vec![],
            output: vec![TxOut {
                value: Amount::from_sat(1000),
                script_pubkey: ScriptBuf::new(),
            }],
        }
    }

    fn psbt() -> Vec<u8> {
        let mut tx = tx();
        tx.input.push(Default::default());
        bitcoin::Psbt::from_unsigned_tx(tx).unwrap().serialize()
    }

    #[test]
    fn psbts_in_binary_and_base64_are_told_apart_from_transactions() {
        let binary = psbt();
        let base64 = format!("\u{feff}  {}\n", BASE64_STANDARD.encode(&binary));
        assert_eq!(read_opened_file(&binary), OpenedFile::Psbt);
        assert_eq!(read_opened_file(base64.as_bytes()), OpenedFile::Psbt);
    }

    #[test]
    fn transactions_in_binary_and_wrapped_hex_are_named_by_txid() {
        let tx = tx();
        let txid = tx.compute_txid().to_string();
        let raw = consensus::serialize(&tx);
        let hex = consensus::encode::serialize_hex(&tx);
        let wrapped = format!("{}\r\n{}\n", &hex[..20], &hex[20..]);
        for bytes in [raw, hex.into_bytes(), wrapped.into_bytes()] {
            assert_eq!(
                read_opened_file(&bytes),
                OpenedFile::Transaction { txid: txid.clone() }
            );
        }
    }

    #[test]
    fn anything_else_is_unknown() {
        for bytes in [
            &b""[..],
            b"hello",
            b"psbt",
            b"psbt\xff\x00",
            b"cHNidPnot really",
            b"deadbeef",
            "caf\u{e9}".as_bytes(),
            &[0xff; 64],
        ] {
            assert_eq!(read_opened_file(bytes), OpenedFile::Unknown, "{bytes:?}");
        }
    }

    #[test]
    fn a_link_label_is_kept_as_a_label_is() {
        let address = "bc1qw508d6qejxtdg4y5r3zarvary0c5xw7kv8f3t4";
        let label = |query: &str| payment_link_label(&format!("bitcoin:{address}?{query}"));
        assert_eq!(
            label("amount=0.1&label=Rent%20for%0AMay"),
            Some("Rent for May".into())
        );
        assert_eq!(label("amount=0.1"), None);
        assert_eq!(label("label=%20%20"), None);
        assert_eq!(label(&format!("label={}", "a".repeat(256))), None);
        assert_eq!(payment_link_label("not a link"), None);
        // A character across the eighth byte, which the bip21 crate would panic on.
        assert_eq!(payment_link_label("bitcoin\u{2236}x"), None);
        assert_eq!(payment_link_label("1234567\u{e9}"), None);
    }
}
