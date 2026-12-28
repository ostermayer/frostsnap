use alloc::string::String;
use alloc::vec::Vec;
use core::fmt::{self, Write};

use schnorr_fun::fun::{marker::EvenY, Point};
use schnorr_fun::Signature;
use sha2::{Digest, Sha256};

#[derive(
    Debug, Clone, serde::Serialize, serde::Deserialize, PartialEq, Eq, Hash, Ord, PartialOrd,
)]
pub struct UnsignedEvent {
    pub id: String,
    pubkey: Point<EvenY>,
    created_at: i64,
    kind: u64,
    tags: Vec<Vec<String>>,
    pub content: String,
    pub hash_bytes: Vec<u8>,
}

impl UnsignedEvent {
    /// HACK: we only need `new` on the coordinator and serde_json doesn't work with no_std so we feature gate `new`.
    #[cfg(feature = "serde_json")]
    pub fn new(
        pubkey: Point<EvenY>,
        kind: u64,
        tags: Vec<Vec<String>>,
        content: String,
        created_at: i64,
    ) -> Self {
        use alloc::string::ToString;

        let serialized_event = serde_json::json!([
            0,
            pubkey,
            created_at,
            kind,
            serde_json::json!(tags),
            content
        ]);

        let mut hash = Sha256::default();
        hash.update(serialized_event.to_string().as_bytes());
        let hash_result = hash.finalize();
        let hash_result_str = format!("{hash_result:x}");

        Self {
            id: hash_result_str,
            pubkey,
            created_at,
            kind,
            tags,
            content,
            hash_bytes: hash_result.to_vec(),
        }
    }

    /// Whether `id` and `hash_bytes` are the NIP-01 digest of the other fields. `hash_bytes` is
    /// what gets signed, so an event from the wire can't be trusted to say what it signs until
    /// this has been checked.
    pub fn has_valid_digest(&self) -> bool {
        let mut hash = HashWriter(Sha256::default());
        self.write_nip01(&mut hash)
            .expect("writing to a hash can't fail");
        let digest = hash.0.finalize();
        self.hash_bytes == digest.as_slice() && self.id == format!("{digest:x}")
    }

    /// The bytes [`Self::new`] hashes, written without serde_json so the device can do it.
    fn write_nip01(&self, out: &mut impl Write) -> fmt::Result {
        out.write_str("[0,\"")?;
        for byte in self.pubkey.to_xonly_bytes() {
            write!(out, "{byte:02x}")?;
        }
        write!(out, "\",{},{},[", self.created_at, self.kind)?;
        for (i, tag) in self.tags.iter().enumerate() {
            out.write_str(if i == 0 { "[" } else { ",[" })?;
            for (j, item) in tag.iter().enumerate() {
                if j > 0 {
                    out.write_char(',')?;
                }
                write_json_string(out, item)?;
            }
            out.write_char(']')?;
        }
        out.write_str("],")?;
        write_json_string(out, &self.content)?;
        out.write_char(']')
    }

    pub fn add_signature(self, signature: Signature) -> Event {
        Event {
            id: self.id,
            pubkey: self.pubkey,
            created_at: self.created_at,
            kind: self.kind,
            tags: self.tags,
            content: self.content,
            sig: signature,
        }
    }
}

struct HashWriter(Sha256);

impl Write for HashWriter {
    fn write_str(&mut self, s: &str) -> fmt::Result {
        self.0.update(s.as_bytes());
        Ok(())
    }
}

/// Escapes exactly what serde_json does: any other choice would change the digest.
fn write_json_string(out: &mut impl Write, s: &str) -> fmt::Result {
    out.write_char('"')?;
    for c in s.chars() {
        match c {
            '"' => out.write_str("\\\"")?,
            '\\' => out.write_str("\\\\")?,
            '\n' => out.write_str("\\n")?,
            '\r' => out.write_str("\\r")?,
            '\t' => out.write_str("\\t")?,
            '\u{08}' => out.write_str("\\b")?,
            '\u{0c}' => out.write_str("\\f")?,
            '\0'..='\u{1f}' => write!(out, "\\u{:04x}", c as u32)?,
            _ => out.write_char(c)?,
        }
    }
    out.write_char('"')
}

#[derive(Debug, Clone, serde::Serialize, serde::Deserialize)]
pub struct Event {
    pub id: String,
    pubkey: Point<EvenY>,
    created_at: i64,
    kind: u64,
    tags: Vec<Vec<String>>,
    pub content: String,
    sig: Signature,
}

#[cfg(all(test, feature = "serde_json"))]
mod test {
    use super::*;
    use alloc::string::ToString;
    use schnorr_fun::fun::G;

    fn assert_same_bytes_as_serde_json(
        kind: u64,
        tags: Vec<Vec<String>>,
        content: &str,
        created_at: i64,
    ) {
        let (pubkey, _) = G.normalize().into_point_with_even_y();
        let event = UnsignedEvent::new(pubkey, kind, tags.clone(), content.into(), created_at);
        let mut written = String::new();
        event.write_nip01(&mut written).unwrap();

        assert_eq!(
            written,
            serde_json::json!([0, pubkey, created_at, kind, tags, content]).to_string()
        );
        assert!(event.has_valid_digest());
    }

    /// Any difference here would make the device refuse an honest event.
    #[test]
    fn nip01_serialization_matches_serde_json() {
        let every_low_char = ('\0'..='\u{2fff}').collect::<String>();
        let strings = [
            "",
            "plain",
            r#""quoted" \ back\\slash / slash \n \u0041"#,
            "line\nreturn\r\ntab\tbackspace\u{08}feed\u{0c}nul\0escape\u{1b}delete\u{7f}",
            "caf\u{e9} e\u{301} \u{65e5}\u{672c} \u{2028}\u{2029} \u{202e} \u{feff}",
            "\u{1f468}\u{200d}\u{1f469} \u{d7ff}\u{e000}\u{ffff}\u{10ffff}",
            "<script>&amp;</script>",
            &every_low_char,
        ];
        for s in strings {
            assert_same_bytes_as_serde_json(1, vec![vec![s.into(), s.into()]], s, 1_700_000_000);
        }

        let tag_shapes = [
            vec![],
            vec![vec![]],
            vec![vec![], vec![]],
            vec![vec!["e".into()], vec![], vec!["p".into(), "".into()]],
        ];
        for tags in tag_shapes {
            assert_same_bytes_as_serde_json(1, tags, "tags", 0);
        }

        for (kind, created_at) in [
            (0, -1),
            (1 << 53, 1 << 53),
            (u64::MAX, i64::MAX),
            (1, i64::MIN),
        ] {
            assert_same_bytes_as_serde_json(kind, vec![], "integers", created_at);
        }
    }
}
