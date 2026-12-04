//! How the user left each desktop table of each wallet: the columns they resized and the column
//! the table sorts by. Kept in the app's global settings, so it survives a restart.

use core::str::FromStr;
use serde::{Deserialize, Serialize};

/// The desktop tables whose layout the app keeps.
#[derive(Debug, Clone, Copy, PartialEq, Eq, PartialOrd, Ord)]
pub enum DesktopTable {
    Transactions,
    Coins,
    Addresses,
}

impl DesktopTable {
    pub const ALL: [DesktopTable; 3] = [
        DesktopTable::Transactions,
        DesktopTable::Coins,
        DesktopTable::Addresses,
    ];
}

impl std::fmt::Display for DesktopTable {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        match self {
            DesktopTable::Transactions => write!(f, "transactions"),
            DesktopTable::Coins => write!(f, "coins"),
            DesktopTable::Addresses => write!(f, "addresses"),
        }
    }
}

impl FromStr for DesktopTable {
    type Err = anyhow::Error;

    fn from_str(s: &str) -> Result<Self, Self::Err> {
        DesktopTable::ALL
            .into_iter()
            .find(|table| table.to_string() == s)
            .ok_or_else(|| anyhow::anyhow!("invalid desktop table: {}", s))
    }
}

/// A column the user resized, and its width in logical pixels at the default text size.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct ColumnWidth {
    pub column: String,
    pub width: f64,
}

/// The column a table sorts by, and which way.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct ColumnSort {
    pub column: String,
    pub ascending: bool,
}

/// One table's layout. A column without a width keeps the app's default for it, and a table
/// without a sort keeps its own order.
#[derive(Debug, Clone, PartialEq, Default, Serialize, Deserialize)]
pub struct TableLayout {
    pub widths: Vec<ColumnWidth>,
    pub sort: Option<ColumnSort>,
}

/// More columns than any table has. A layout with more was not written by this app.
const MAX_COLUMNS: usize = 32;

/// Longer than any column id the app uses.
const MAX_COLUMN_ID_LEN: usize = 32;

/// Wider than any screen, so a width past it was not set by a drag.
const MAX_COLUMN_WIDTH: f64 = 10_000.0;

impl TableLayout {
    /// Whether every column id is a short lowercase name and every width a size a drag could
    /// set. A layout that fails was written by another build or edited by hand, and is dropped
    /// rather than trusted.
    pub fn is_valid(&self) -> bool {
        let widths_ok = self.widths.len() <= MAX_COLUMNS
            && self.widths.iter().all(|column| {
                is_column_id(&column.column)
                    && column.width.is_finite()
                    && column.width > 0.0
                    && column.width <= MAX_COLUMN_WIDTH
            });
        let sort_ok = self
            .sort
            .as_ref()
            .is_none_or(|sort| is_column_id(&sort.column));
        widths_ok && sort_ok
    }

    pub(crate) fn encode(&self) -> String {
        serde_json::to_string(self).expect("a layout always serializes")
    }

    /// The stored layout, or `None` when it is not one this app could have written.
    pub(crate) fn decode(value: &str) -> Option<Self> {
        serde_json::from_str::<TableLayout>(value)
            .ok()
            .filter(TableLayout::is_valid)
    }
}

fn is_column_id(id: &str) -> bool {
    !id.is_empty()
        && id.len() <= MAX_COLUMN_ID_LEN
        && id.bytes().all(|b| b.is_ascii_lowercase() || b == b'_')
}

#[cfg(test)]
mod test {
    use super::*;

    fn layout() -> TableLayout {
        TableLayout {
            widths: vec![ColumnWidth {
                column: "amount".into(),
                width: 180.5,
            }],
            sort: Some(ColumnSort {
                column: "date".into(),
                ascending: false,
            }),
        }
    }

    #[test]
    fn a_layout_round_trips() {
        assert_eq!(TableLayout::decode(&layout().encode()), Some(layout()));
    }

    #[test]
    fn a_layout_this_app_could_not_write_is_dropped() {
        let mut bad_width = layout();
        bad_width.widths[0].width = f64::NAN;
        let mut negative = layout();
        negative.widths[0].width = -1.0;
        let mut huge = layout();
        huge.widths[0].width = MAX_COLUMN_WIDTH + 1.0;
        let mut bad_id = layout();
        bad_id.widths[0].column = "Amount; DROP".into();
        let mut bad_sort = layout();
        bad_sort.sort.as_mut().unwrap().column = String::new();
        for bad in [bad_width, negative, huge, bad_id, bad_sort] {
            assert!(!bad.is_valid(), "{bad:?}");
        }
        assert_eq!(TableLayout::decode("not json"), None);
        assert_eq!(
            TableLayout::decode(r#"{"widths":[{"column":"amount"}]}"#),
            None
        );
    }

    #[test]
    fn tables_round_trip_by_name() {
        for table in DesktopTable::ALL {
            assert_eq!(table.to_string().parse::<DesktopTable>().unwrap(), table);
        }
        assert!("sideways".parse::<DesktopTable>().is_err());
    }
}
