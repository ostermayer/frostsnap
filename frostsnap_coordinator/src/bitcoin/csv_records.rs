//! Comma-separated records as spreadsheets write them (RFC 4180), read leniently: any of CRLF,
//! LF or CR ends a record, a field in double quotes can hold the separator, a line break or a
//! doubled `""` for a quote, and a quote inside an unquoted field is kept as text.

/// One record and the line it starts on, counted from 1. A quoted field can run over several
/// lines, so the next record can start further down than the next line.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Record {
    pub line: u32,
    pub fields: Vec<String>,
}

/// A quoted field that the text ends inside, so nothing after its opening quote can be read.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct UnclosedQuote {
    /// The line the quote opens on.
    pub line: u32,
}

/// The separator a table of payments uses, read from its first non-blank record in one
/// quote-aware pass, so a separator inside quotes, in a later column or on a later line can't
/// decide the separator: a tab when the first unquoted separator is a tab and the record holds at
/// least three columns, a semicolon on the same terms, and a comma otherwise.
pub fn separator(text: &str) -> char {
    let mut chars = text.chars().peekable();
    let mut quoted = false;
    let mut at_field_start = true;
    let mut has_content = false;
    let mut first_sep: Option<char> = None;
    let mut tabs = 0usize;
    let mut semis = 0usize;

    while let Some(c) = chars.next() {
        match (quoted, c) {
            (true, '"') if chars.peek() == Some(&'"') => {
                chars.next();
                has_content = true;
            }
            (true, '"') => quoted = false,
            (false, '"') if at_field_start => {
                quoted = true;
                at_field_start = false;
            }
            (false, '\r' | '\n') => {
                if c == '\r' && chars.peek() == Some(&'\n') {
                    chars.next();
                }
                if has_content {
                    break;
                }
                at_field_start = true;
                first_sep = None;
                tabs = 0;
                semis = 0;
            }
            (true, '\r' | '\n') => {
                if c == '\r' && chars.peek() == Some(&'\n') {
                    chars.next();
                }
            }
            (false, '\t' | ';' | ',') => {
                first_sep.get_or_insert(c);
                if c == '\t' {
                    tabs += 1;
                } else if c == ';' {
                    semis += 1;
                }
                at_field_start = true;
            }
            (false, c) if c.is_whitespace() => {}
            (_, c) => {
                if !c.is_whitespace() && c != ',' && c != ';' {
                    has_content = true;
                }
                if !quoted {
                    at_field_start = false;
                }
            }
        }
    }

    match first_sep {
        Some('\t') if tabs >= 2 => '\t',
        Some(';') if semis >= 2 => ';',
        _ => ',',
    }
}

/// Whether `record` holds nothing but spaces, as a blank line does, or a line of bare separators
/// read with the separator it uses.
pub fn is_blank(record: &Record) -> bool {
    record.fields.iter().all(|field| field.trim().is_empty())
}

/// Every record in `text`, separated by `separator`, blank lines included as records of one
/// empty field.
pub fn records(text: &str, separator: char) -> Result<Vec<Record>, UnclosedQuote> {
    let mut reader = Reader {
        records: Vec::new(),
        fields: Vec::new(),
        field: String::new(),
        line: 1,
        start: 1,
        quoted: false,
        quote_line: 1,
    };
    let mut chars = text.chars().peekable();
    while let Some(c) = chars.next() {
        match (reader.quoted, c) {
            (true, '"') if chars.peek() == Some(&'"') => {
                chars.next();
                reader.field.push('"');
            }
            (true, '"') => reader.quoted = false,
            (false, '"') if reader.field.trim().is_empty() => {
                reader.field.clear();
                reader.quoted = true;
                reader.quote_line = reader.line;
            }
            (_, '\r' | '\n') => {
                if c == '\r' && chars.peek() == Some(&'\n') {
                    chars.next();
                }
                if reader.quoted {
                    reader.field.push('\n');
                    reader.line += 1;
                } else {
                    reader.end_record();
                }
            }
            (false, c) if c == separator => reader.end_field(),
            (_, c) => reader.field.push(c),
        }
    }
    if reader.quoted {
        return Err(UnclosedQuote {
            line: reader.quote_line,
        });
    }
    if !reader.field.is_empty() || !reader.fields.is_empty() {
        reader.end_record();
    }
    Ok(reader.records)
}

struct Reader {
    records: Vec<Record>,
    fields: Vec<String>,
    field: String,
    /// The line the reader is on.
    line: u32,
    /// The line the record being read starts on.
    start: u32,
    quoted: bool,
    /// The line the quote open now opened on.
    quote_line: u32,
}

impl Reader {
    fn end_field(&mut self) {
        self.fields.push(std::mem::take(&mut self.field));
    }

    fn end_record(&mut self) {
        self.end_field();
        self.records.push(Record {
            line: self.start,
            fields: std::mem::take(&mut self.fields),
        });
        self.line += 1;
        self.start = self.line;
    }
}

#[cfg(test)]
mod test {
    use super::*;

    fn fields(text: &str) -> Vec<(u32, Vec<&'static str>)> {
        records(text, ',')
            .unwrap()
            .into_iter()
            .map(|r| {
                let leaked: Vec<&'static str> = r
                    .fields
                    .into_iter()
                    .map(|f| &*Box::leak(f.into_boxed_str()))
                    .collect();
                (r.line, leaked)
            })
            .collect()
    }

    #[test]
    fn every_kind_of_line_break_ends_a_record() {
        assert_eq!(
            fields("a,1\r\nb,2\nc,3\rd,4"),
            vec![
                (1, vec!["a", "1"]),
                (2, vec!["b", "2"]),
                (3, vec!["c", "3"]),
                (4, vec!["d", "4"]),
            ]
        );
    }

    #[test]
    fn a_quoted_field_holds_separators_quotes_and_line_breaks() {
        assert_eq!(
            fields("\"a,b\",\"say \"\"hi\"\"\"\r\n\"two\r\nlines\",x\nnext,y"),
            vec![
                (1, vec!["a,b", "say \"hi\""]),
                (2, vec!["two\nlines", "x"]),
                (4, vec!["next", "y"]),
            ]
        );
    }

    #[test]
    fn a_blank_line_is_a_record_of_one_empty_field() {
        assert_eq!(
            fields("a,1\n\nb,2\n"),
            vec![(1, vec!["a", "1"]), (2, vec![""]), (3, vec!["b", "2"])]
        );
    }

    #[test]
    fn a_quote_that_never_closes_is_found_on_the_line_it_opens() {
        assert_eq!(
            records("a,1\nb,\"2\nc,3", ','),
            Err(UnclosedQuote { line: 2 })
        );
        // An earlier quoted field of the same record closes. The one on line 2 never does.
        assert_eq!(
            records("a,1,\"ok\ncontinued\",\"bad", ','),
            Err(UnclosedQuote { line: 2 })
        );
    }

    #[test]
    fn the_separator_follows_the_first_record() {
        assert_eq!(separator("\n\na\t1\tx"), '\t');
        assert_eq!(separator("a;1;x"), ';');
        // A semicolon export writes decimals with a comma.
        assert_eq!(separator("a;0,5;x"), ';');
        assert_eq!(separator("a,1,x"), ',');
        // Two or more separators inside quotes, or in a label, still don't override the first
        // column's separator.
        assert_eq!(separator("a,1,\"Rent\tMarch\t2026\""), ',');
        assert_eq!(separator("a,1,\"Rent; utilities; parking\""), ',');
        assert_eq!(separator("a,1,Rent; utilities; parking"), ',');
        assert_eq!(separator("a;1;\"Rent, March, 2026\""), ';');
        assert_eq!(separator("\"a,b\";1;x"), ';');
        // Later lines don't decide the separator, even with CR line endings or an unclosed quote.
        assert_eq!(separator("a,1,x\rb;2;y"), ',');
        assert_eq!(separator("a,1,x\rb\t2\ty"), ',');
        assert_eq!(separator("Address;Amount;Label\na;1;\"Unclosed"), ';');
        assert_eq!(separator("Address\tAmount\tLabel\na\t1\t\"Unclosed"), '\t');
        assert_eq!(separator(",,\na;1;x"), ';');
    }
}
