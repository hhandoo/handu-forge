//! Column types: reading them, comparing them and their spelling in each
//! dialect.
//!
//! A column's type is one of two things.
//!
//! * **Native** ([`Column::native`] is set): the text a database reported,
//!   used unchanged in that dialect's DDL. For another dialect it is read,
//!   understood ([`Kind`]) and spelled anew, and what gets lost is said
//!   ([`Rendered::loss`]).
//! * **Portable**: one of the names below (case-insensitive, with optional
//!   arguments), or any other type, which is passed through.
//!
//! | Portable | SQLite | PostgreSQL | MySQL | DuckDB |
//! | --- | --- | --- | --- | --- |
//! | `integer` | INTEGER | INTEGER | INT | INTEGER |
//! | `bigint` | INTEGER | BIGINT | BIGINT | BIGINT |
//! | `smallint` | INTEGER | SMALLINT | SMALLINT | SMALLINT |
//! | `decimal(p,s)` | NUMERIC(p,s) | NUMERIC(p,s) | DECIMAL(p,s) | DECIMAL(p,s) |
//! | `real` | REAL | REAL | FLOAT | REAL |
//! | `float(p)` | REAL | REAL to 24, else DOUBLE PRECISION | FLOAT to 24, else DOUBLE | REAL to 24, else DOUBLE |
//! | `double` | REAL | DOUBLE PRECISION | DOUBLE | DOUBLE |
//! | `varchar(n)` | VARCHAR(n) | VARCHAR(n) | VARCHAR(n), 255 if omitted | VARCHAR |
//! | `char(n)` | CHAR(n) | CHAR(n) | CHAR(n) | VARCHAR |
//! | `text` | TEXT | TEXT | TEXT | VARCHAR |
//! | `boolean` | BOOLEAN | BOOLEAN | BOOLEAN | BOOLEAN |
//! | `date` | DATE | DATE | DATE | DATE |
//! | `time(p)` | TIME | TIME(p) | TIME(p) | TIME |
//! | `timestamp(p)` | TIMESTAMP | TIMESTAMP(p) | DATETIME(p) | TIMESTAMP, or _S, _MS, _NS for 0, 1 to 3, 7 to 9 |
//! | `timestamptz(p)` | TIMESTAMP | TIMESTAMPTZ(p) | TIMESTAMP(p) | TIMESTAMPTZ |
//! | `uuid` | TEXT | UUID | CHAR(36) | UUID |
//! | `json` | TEXT | JSONB | JSON | JSON |
//! | `blob` | BLOB | BYTEA | BLOB | BLOB |
//!
//! Models come from shared projects and a type is pasted into DDL, so every
//! type must pass [`parse_type`]: it cannot carry a clause, a second column
//! or a second statement (security scan C103).

use hds_file_engine::sql_text::{self, TokenKind};

use crate::model::{Column, Dialect};

/// Longest type text that is read. Long lists of enum values are real.
const MAX_LENGTH: usize = 4_000;
/// Deepest nesting of `STRUCT(…)`, `MAP(…)` and the like.
const MAX_DEPTH: usize = 8;

// ---- reading -------------------------------------------------------------------------

/// Why a type was refused, for the user.
#[derive(Debug, Clone, PartialEq, Eq, thiserror::Error)]
#[error("{0}")]
pub struct TypeError(String);

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct TypeName {
    /// `public.mood` has two; quotes are taken off.
    pub parts: Vec<String>,
    /// One of the parts was quoted, so its case counts.
    pub quoted: bool,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum TypeArg {
    Number(i64),
    /// `varchar(max)`, `geometry(Point,4326)`
    Word(String),
    /// A value of `enum` or `set`, without its quotes.
    Text(String),
    /// `MAP(VARCHAR, INTEGER)`
    Nested(Box<ParsedType>),
    /// `STRUCT(a INTEGER)`
    Field(String, Box<ParsedType>),
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct ParsedType {
    pub name: TypeName,
    pub args: Vec<TypeArg>,
    /// The words after the name, in lower case: `unsigned`, `varying`,
    /// `without`, `time`, `zone`.
    pub modifiers: Vec<String>,
    /// `[]` and `[3]`, from left to right.
    pub arrays: Vec<Option<u32>>,
}

/// Words that start a clause of a column definition or of `ALTER COLUMN …
/// TYPE` rather than name a type: a type such as `geometry USING other`
/// would fill the column from another one when it is changed (security scan
/// C103).
const CLAUSE_WORDS: [&str; 33] = [
    "add",
    "after",
    "alter",
    "always",
    "as",
    "auto_increment",
    "autoincrement",
    "cascade",
    "check",
    "collate",
    "comment",
    "constraint",
    "default",
    "drop",
    "first",
    "foreign",
    "generated",
    "identity",
    "index",
    "key",
    "not",
    "null",
    "on",
    "primary",
    "references",
    "restrict",
    "set",
    "stored",
    "unique",
    "using",
    "virtual",
    "visible",
    "invisible",
];

/// Whether `word` may follow a type's name. `None` and SQLite, where any
/// words name a type (`UNSIGNED BIG INT`), take all that start no clause.
fn is_modifier(word: &str, dialect: Option<Dialect>) -> bool {
    let words: &[&str] = match dialect {
        None | Some(Dialect::Sqlite) => return !CLAUSE_WORDS.contains(&word),
        Some(Dialect::Postgres) => &[
            "varying",
            "precision",
            "with",
            "without",
            "time",
            "zone",
            "year",
            "month",
            "day",
            "hour",
            "minute",
            "second",
            "to",
        ],
        Some(Dialect::Mysql) => &["unsigned", "signed", "zerofill", "varying", "precision"],
        Some(Dialect::Duckdb) => &["varying", "precision", "with", "without", "time", "zone"],
    };
    words.contains(&word)
}

struct Parser<'a> {
    rest: &'a str,
    dialect: Option<Dialect>,
}

type Parsed<T> = Result<T, TypeError>;

fn error<T>(message: impl Into<String>) -> Parsed<T> {
    Err(TypeError(message.into()))
}

impl Parser<'_> {
    fn spaces(&mut self) {
        self.rest = self.rest.trim_start_matches(' ');
    }

    /// The next character after spaces.
    fn peek(&mut self) -> Option<char> {
        self.spaces();
        self.rest.chars().next()
    }

    fn eat(&mut self, c: char) -> bool {
        let found = self.peek() == Some(c);
        if found {
            self.rest = &self.rest[c.len_utf8()..];
        }
        found
    }

    /// The text up to the closing `quote`, which is doubled inside it.
    fn quoted(&mut self, quote: char) -> Parsed<String> {
        let mut out = String::new();
        self.eat(quote);
        loop {
            let Some(end) = self.rest.find(quote) else {
                return error("has a quote that is not closed");
            };
            out.push_str(&self.rest[..end]);
            self.rest = &self.rest[end + quote.len_utf8()..];
            if !self.rest.starts_with(quote) {
                return Ok(out);
            }
            out.push(quote);
            self.rest = &self.rest[quote.len_utf8()..];
        }
    }

    fn word(&mut self) -> Option<String> {
        self.spaces();
        let end = self
            .rest
            .find(|c: char| !(c.is_ascii_alphanumeric() || c == '_'))
            .unwrap_or(self.rest.len());
        if end == 0 || self.rest.starts_with(|c: char| c.is_ascii_digit()) {
            return None;
        }
        let word = self.rest[..end].to_string();
        self.rest = &self.rest[end..];
        Some(word)
    }

    /// A bare or quoted name.
    fn name(&mut self) -> Parsed<(String, bool)> {
        if self.peek() == Some('"') {
            let name = self.quoted('"')?;
            return if name.is_empty() {
                error("has an empty name")
            } else {
                Ok((name, true))
            };
        }
        match self.word() {
            Some(w) => Ok((w, false)),
            None if self.rest.is_empty() => error("is incomplete"),
            None => error(format!(
                "has {:?} where a type's name is expected",
                self.rest.chars().next().unwrap_or_default()
            )),
        }
    }

    fn type_name(&mut self) -> Parsed<TypeName> {
        let mut name = TypeName {
            parts: Vec::new(),
            quoted: false,
        };
        loop {
            let (part, quoted) = self.name()?;
            name.parts.push(part);
            name.quoted |= quoted;
            if !self.rest.starts_with('.') {
                return Ok(name);
            }
            self.rest = &self.rest[1..];
        }
    }

    fn parse(&mut self, depth: usize) -> Parsed<ParsedType> {
        if depth > MAX_DEPTH {
            return error("is nested too deeply");
        }
        let name = self.type_name()?;
        let plain = match name.parts.as_slice() {
            [word] if !name.quoted => word.to_ascii_lowercase(),
            _ => String::new(),
        };
        let values = plain == "set" && self.peek() == Some('(');
        if CLAUSE_WORDS.contains(&plain.as_str()) && !values {
            return error(format!("contains the word {plain}"));
        }
        let mut out = ParsedType {
            name,
            args: Vec::new(),
            modifiers: Vec::new(),
            arrays: Vec::new(),
        };
        loop {
            match self.peek() {
                Some('(') if out.args.is_empty() => {
                    self.eat('(');
                    out.args = self.args(&plain, depth)?;
                }
                Some(c) if c.is_ascii_alphabetic() || c == '_' => {
                    let word = self.word().unwrap_or_default().to_ascii_lowercase();
                    if word == "character" && self.dialect.is_none_or(|d| d == Dialect::Mysql) {
                        let set = self.word().is_some_and(|w| w.eq_ignore_ascii_case("set"));
                        let Some(charset) = self.word().filter(|_| set) else {
                            return error("has an incomplete character set");
                        };
                        out.modifiers
                            .extend([word, "set".into(), charset.to_ascii_lowercase()]);
                    } else if is_modifier(&word, self.dialect) {
                        out.modifiers.push(word);
                    } else {
                        return error(format!("contains the word {word}"));
                    }
                }
                _ => break,
            }
        }
        while self.eat('[') {
            let size = match self.peek() {
                Some(']') => None,
                _ => match u32::try_from(self.number()?) {
                    Ok(n) => Some(n),
                    Err(_) => return error("has an array size that is not valid"),
                },
            };
            if !self.eat(']') {
                return error("has a square bracket that is not closed");
            }
            out.arrays.push(size);
        }
        Ok(out)
    }

    fn number(&mut self) -> Parsed<i64> {
        self.spaces();
        let digits_from = usize::from(self.rest.starts_with('-'));
        let end = self.rest[digits_from..]
            .find(|c: char| !c.is_ascii_digit())
            .map_or(self.rest.len(), |i| i + digits_from);
        let number = self.rest[..end].parse();
        self.rest = &self.rest[end..];
        number.map_err(|_| TypeError("has an argument that is not a number".into()))
    }

    /// The arguments of the type `name`, after the opening parenthesis.
    fn args(&mut self, name: &str, depth: usize) -> Parsed<Vec<TypeArg>> {
        let nested = self.dialect.is_none_or(|d| d == Dialect::Duckdb);
        let values = nested || self.dialect == Some(Dialect::Mysql);
        let mut args = Vec::new();
        loop {
            let first = self.peek();
            args.push(match name {
                "enum" | "set" if values && first == Some('\'') => {
                    TypeArg::Text(self.quoted('\'')?)
                }
                "enum" | "set" => return error("needs a list of quoted values"),
                "struct" | "union" if nested => {
                    let (field, _) = self.name()?;
                    TypeArg::Field(field, Box::new(self.parse(depth + 1)?))
                }
                "map" if nested => TypeArg::Nested(Box::new(self.parse(depth + 1)?)),
                "geometry" | "geography" if first.is_some_and(|c| c.is_ascii_alphabetic()) => {
                    TypeArg::Word(self.word().unwrap_or_default())
                }
                "varchar" | "nvarchar" | "varbinary"
                    if first.is_some_and(|c| c.is_ascii_alphabetic()) =>
                {
                    match self.word() {
                        Some(w) if w.eq_ignore_ascii_case("max") => TypeArg::Word("max".into()),
                        _ => return error("has an argument that is not a number"),
                    }
                }
                _ => TypeArg::Number(self.number()?),
            });
            if self.eat(')') {
                return Ok(args);
            }
            if !self.eat(',') {
                return error("has parentheses that are not closed");
            }
        }
    }
}

/// Read a type as `dialect` spells it, or, for `None`, as any of them does.
pub fn parse_type(text: &str, dialect: Option<Dialect>) -> Result<ParsedType, TypeError> {
    let text = text.trim();
    if text.is_empty() {
        return error("is empty");
    }
    if text.chars().count() > MAX_LENGTH {
        return error(format!("is longer than {MAX_LENGTH} characters"));
    }
    if text.chars().any(char::is_control) {
        return error("contains a control character");
    }
    if text.contains('\\') {
        return error("contains a backslash");
    }
    if text.contains(';') {
        return error("contains ';'");
    }
    // The text must end, for every engine, outside any quote or comment,
    // whatever the parser below makes of it.
    for d in sql_text::Dialect::COMMON {
        let safe = |t: &sql_text::Token| {
            t.closed
                && !matches!(
                    t.kind,
                    TokenKind::LineComment
                        | TokenKind::BlockComment
                        | TokenKind::DollarStr
                        | TokenKind::EscapeStr
                        | TokenKind::Semicolon
                )
        };
        if !sql_text::tokenize(text, d).iter().all(safe) {
            return error("contains a comment, or a quote not closed for every database");
        }
    }
    let mut parser = Parser {
        rest: text,
        dialect,
    };
    let parsed = parser.parse(0)?;
    match parser.peek() {
        None => Ok(parsed),
        Some(c) => error(format!("has {c:?} where it should end")),
    }
}

/// Whether `data_type` is safe to paste into DDL, see [`parse_type`].
pub fn is_valid_type(data_type: &str) -> bool {
    parse_type(data_type, None).is_ok()
}

/// Whether `text` is the name of something, a collation for example: words
/// or quoted names, with dots between them.
pub(crate) fn is_sql_name(text: &str) -> bool {
    let mut parser = Parser {
        rest: text,
        dialect: None,
    };
    !text.contains(['\\', ';'])
        && !text.chars().any(char::is_control)
        && parser.type_name().is_ok()
        && parser.rest.is_empty()
}

// ---- understanding -------------------------------------------------------------------

/// Broad family of a type, used to warn about mismatched key columns.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum TypeFamily {
    Integer,
    Decimal,
    Float,
    Text,
    Boolean,
    Temporal,
    Binary,
    Uuid,
    Json,
    Other,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) enum TextStyle {
    /// `char(n)`
    Fixed,
    /// `varchar(n)`
    Varying,
    /// `text`
    Long,
}

/// What a type means in its dialect. Two spellings are the same type there
/// exactly when their kinds are equal.
#[derive(Debug, Clone, PartialEq, Eq)]
pub(crate) enum Kind {
    Int {
        bytes: u8,
        unsigned: bool,
        /// MySQL's display width where it means something: `tinyint(1)`
        /// and `zerofill`.
        shown: Option<i64>,
    },
    /// Digits in all and after the point; `None`: no limit.
    Decimal(Option<(i64, i64)>),
    Money,
    Float {
        double: bool,
        /// MySQL's `float(7,4)`
        shape: Option<(i64, i64)>,
    },
    /// The most characters (of MySQL's `text` types: bytes) it holds.
    Text {
        style: TextStyle,
        max: Option<i64>,
    },
    Boolean,
    Bits {
        varying: bool,
        max: Option<i64>,
    },
    Date,
    Year,
    /// Digits after the second.
    Time {
        digits: i64,
        zone: bool,
    },
    Timestamp {
        digits: i64,
        zone: bool,
    },
    Interval(String),
    Binary {
        fixed: bool,
        max: Option<i64>,
    },
    Uuid,
    Json {
        binary: bool,
    },
    Enum(Vec<String>),
    Set(Vec<String>),
    Spatial(String),
    Nested {
        name: String,
        fields: Vec<(String, Kind)>,
    },
    Array {
        item: Box<Kind>,
        sizes: Vec<Option<u32>>,
    },
    /// Not known here: its text, with case and spaces made uniform.
    Other(String),
}

impl Kind {
    /// The type of a column as `dialect` spells it.
    pub(crate) fn of(text: &str, dialect: Option<Dialect>) -> Kind {
        match parse_type(text, dialect).or_else(|_| parse_type(text, None)) {
            Ok(parsed) => classify(&parsed, dialect),
            Err(_) => Kind::Other(text.trim().to_lowercase()),
        }
    }

    /// The type of a column of a model in its own words.
    pub(crate) fn of_column(c: &Column) -> Kind {
        Kind::of(&c.data_type, c.native)
    }

    pub(crate) fn family(&self) -> TypeFamily {
        match self {
            Kind::Int { .. } => TypeFamily::Integer,
            Kind::Decimal(_) | Kind::Money => TypeFamily::Decimal,
            Kind::Float { .. } => TypeFamily::Float,
            Kind::Text { .. } => TypeFamily::Text,
            Kind::Boolean | Kind::Bits { .. } => TypeFamily::Boolean,
            Kind::Date
            | Kind::Year
            | Kind::Time { .. }
            | Kind::Timestamp { .. }
            | Kind::Interval(_) => TypeFamily::Temporal,
            Kind::Binary { .. } => TypeFamily::Binary,
            Kind::Uuid => TypeFamily::Uuid,
            Kind::Json { .. } => TypeFamily::Json,
            Kind::Enum(_)
            | Kind::Set(_)
            | Kind::Spatial(_)
            | Kind::Nested { .. }
            | Kind::Array { .. }
            | Kind::Other(_) => TypeFamily::Other,
        }
    }

    pub(crate) fn is_text(&self) -> bool {
        matches!(self, Kind::Text { .. } | Kind::Enum(_) | Kind::Set(_))
    }

    /// MySQL cannot put it into a key without saying how much of it.
    pub(crate) fn is_large_object(&self) -> bool {
        matches!(
            self,
            Kind::Text {
                style: TextStyle::Long,
                ..
            } | Kind::Binary {
                fixed: false,
                max: None | Some(65_535..)
            } | Kind::Json { .. }
                | Kind::Spatial(_)
        )
    }
}

fn uniform(p: &ParsedType) -> String {
    let arg = |a: &TypeArg| match a {
        TypeArg::Number(n) => n.to_string(),
        TypeArg::Word(w) => w.to_lowercase(),
        TypeArg::Text(t) => sql_text::quote_literal(t),
        TypeArg::Nested(p) => uniform(p),
        TypeArg::Field(n, p) => format!("{n} {}", uniform(p)),
    };
    let mut out = if p.name.quoted {
        let parts: Vec<String> = p
            .name
            .parts
            .iter()
            .map(|n| sql_text::quote_ident(n))
            .collect();
        parts.join(".")
    } else {
        p.name.parts.join(".").to_lowercase()
    };
    if !p.args.is_empty() {
        let args: Vec<String> = p.args.iter().map(arg).collect();
        out.push_str(&format!("({})", args.join(",")));
    }
    for m in &p.modifiers {
        out.push(' ');
        out.push_str(m);
    }
    out
}

fn classify(p: &ParsedType, d: Option<Dialect>) -> Kind {
    if !p.arrays.is_empty() {
        let item = ParsedType {
            arrays: Vec::new(),
            ..p.clone()
        };
        return Kind::Array {
            item: Box::new(classify(&item, d)),
            // PostgreSQL does not keep the sizes, nor how many there are.
            sizes: if d == Some(Dialect::Postgres) {
                vec![None]
            } else {
                p.arrays.clone()
            },
        };
    }
    let other = || Kind::Other(uniform(p));
    let name = match p.name.parts.as_slice() {
        [name] if !p.name.quoted => name.to_ascii_lowercase(),
        // Also PostgreSQL's `"char"`, which is not `char`.
        _ => return other(),
    };
    let (mysql, duckdb) = (d == Some(Dialect::Mysql), d == Some(Dialect::Duckdb));
    let numbers: Vec<i64> = p
        .args
        .iter()
        .filter_map(|a| match a {
            TypeArg::Number(n) => Some(*n),
            _ => None,
        })
        .collect();
    let first = numbers.first().copied();
    let has = |word: &str| p.modifiers.iter().any(|m| m == word);
    let zerofill = has("zerofill");
    // The words that belong to the name; a character set does not.
    let mut words = vec![name.as_str()];
    let mut skip = 0;
    for m in &p.modifiers {
        if skip > 0 {
            skip -= 1;
        } else if m == "character" {
            skip = 2;
        } else if !matches!(m.as_str(), "unsigned" | "signed" | "zerofill") {
            words.push(m);
        }
    }
    let words = words.join(" ");

    let int = |bytes: u8, unsigned: bool| Kind::Int {
        // SQLite's integers all have eight bytes.
        bytes: if d == Some(Dialect::Sqlite) { 8 } else { bytes },
        unsigned: unsigned || has("unsigned") || zerofill,
        shown: first.filter(|&n| mysql && (zerofill || (bytes == 1 && n == 1 && !unsigned))),
    };
    let text = |style: TextStyle, max: Option<i64>| {
        if duckdb {
            // One type, whatever it is called and whatever length is given.
            Kind::Text {
                style: TextStyle::Long,
                max: None,
            }
        } else {
            Kind::Text { style, max }
        }
    };
    // Digits after the second when none are given.
    let digits = first.unwrap_or(if mysql { 0 } else { 6 });
    match words.as_str() {
        "tinyint" | "int1" => int(1, false),
        "smallint" | "int2" | "smallserial" | "short" => int(2, false),
        "mediumint" | "int3" | "middleint" => int(3, false),
        "integer" | "int" | "int4" | "serial" => int(4, false),
        "bigint" | "int8" | "bigserial" | "long" => int(8, false),
        "hugeint" => int(16, false),
        "utinyint" => int(1, true),
        "usmallint" => int(2, true),
        "uinteger" => int(4, true),
        "ubigint" => int(8, true),
        "uhugeint" => int(16, true),
        "decimal" | "numeric" | "dec" | "fixed" | "number" => Kind::Decimal(match first {
            Some(p) => Some((p, numbers.get(1).copied().unwrap_or(0))),
            None if mysql => Some((10, 0)),
            None if duckdb => Some((18, 3)),
            None => None,
        }),
        "money" | "smallmoney" => Kind::Money,
        "real" | "float4" => Kind::Float {
            double: words == "real" && mysql,
            shape: None,
        },
        "float" => Kind::Float {
            double: match (first, d) {
                (Some(p), _) if numbers.len() == 1 => p > 24,
                (_, Some(Dialect::Postgres | Dialect::Sqlite)) => true,
                _ => false,
            },
            shape: first.zip(numbers.get(1).copied()),
        },
        "double" | "double precision" | "float8" => Kind::Float {
            double: true,
            shape: first.zip(numbers.get(1).copied()),
        },
        "char" | "character" | "nchar" => text(TextStyle::Fixed, Some(first.unwrap_or(1))),
        "bpchar" => text(TextStyle::Fixed, first),
        "varchar" | "character varying" | "char varying" | "nvarchar" | "string" => {
            text(TextStyle::Varying, first)
        }
        "tinytext" => text(TextStyle::Long, Some(255)),
        "text" if mysql => text(TextStyle::Long, Some(65_535)),
        "mediumtext" => text(TextStyle::Long, Some(16_777_215)),
        "text" | "longtext" | "clob" => text(TextStyle::Long, None),
        "name" if d == Some(Dialect::Postgres) => other(),
        "name" => text(TextStyle::Varying, Some(63)),
        // MySQL has no type of its own for it.
        "boolean" | "bool" if mysql => Kind::Int {
            bytes: 1,
            unsigned: false,
            shown: Some(1),
        },
        "boolean" | "bool" | "logical" => Kind::Boolean,
        "bit" if duckdb => Kind::Bits {
            varying: true,
            max: None,
        },
        "bit" => Kind::Bits {
            varying: false,
            max: Some(first.unwrap_or(1)),
        },
        "bit varying" | "varbit" | "bitstring" => Kind::Bits {
            varying: true,
            max: first,
        },
        "date" => Kind::Date,
        "year" => Kind::Year,
        "time" | "time without time zone" => Kind::Time {
            digits,
            zone: false,
        },
        "timetz" | "time with time zone" => Kind::Time { digits, zone: true },
        // MySQL's TIMESTAMP is a moment, its DATETIME is not.
        "timestamp" if mysql => Kind::Timestamp { digits, zone: true },
        "timestamp" if duckdb && first.is_some() => Kind::Timestamp {
            digits: duckdb_digits(digits),
            zone: false,
        },
        "timestamp" | "timestamp without time zone" | "datetime" | "timestamp_us" => {
            Kind::Timestamp {
                digits,
                zone: false,
            }
        }
        "timestamp_s" => Kind::Timestamp {
            digits: 0,
            zone: false,
        },
        "timestamp_ms" => Kind::Timestamp {
            digits: 3,
            zone: false,
        },
        "timestamp_ns" => Kind::Timestamp {
            digits: 9,
            zone: false,
        },
        "timestamptz" | "timestamp with time zone" => Kind::Timestamp { digits, zone: true },
        _ if name == "interval" => Kind::Interval(uniform(p)),
        "bytea" | "longblob" | "image" => Kind::Binary {
            fixed: false,
            max: None,
        },
        "blob" => Kind::Binary {
            fixed: false,
            max: mysql.then_some(65_535),
        },
        "tinyblob" => Kind::Binary {
            fixed: false,
            max: Some(255),
        },
        "mediumblob" => Kind::Binary {
            fixed: false,
            max: Some(16_777_215),
        },
        "binary" | "varbinary" if duckdb => Kind::Binary {
            fixed: false,
            max: None,
        },
        "binary" => Kind::Binary {
            fixed: true,
            max: Some(first.unwrap_or(1)),
        },
        "varbinary" => Kind::Binary {
            fixed: false,
            max: first,
        },
        "uuid" | "guid" => Kind::Uuid,
        // SQLite and MySQL have one; MySQL's is a binary format.
        "json" => Kind::Json { binary: mysql },
        "jsonb" => Kind::Json { binary: true },
        "enum" | "set" => {
            let values = p.args.iter().filter_map(|a| match a {
                TypeArg::Text(t) => Some(t.clone()),
                _ => None,
            });
            if name == "enum" {
                Kind::Enum(values.collect())
            } else {
                Kind::Set(values.collect())
            }
        }
        "geometry" | "geography" => Kind::Spatial(uniform(p)),
        "point" | "linestring" | "polygon" | "multipoint" | "multilinestring" | "multipolygon"
        | "geometrycollection" | "geomcollection"
            if mysql =>
        {
            Kind::Spatial(uniform(p))
        }
        "struct" | "union" | "map" => Kind::Nested {
            name: name.clone(),
            fields: p
                .args
                .iter()
                .filter_map(|a| match a {
                    TypeArg::Field(n, t) => Some((n.clone(), classify(t, d))),
                    TypeArg::Nested(t) => Some((String::new(), classify(t, d))),
                    _ => None,
                })
                .collect(),
        },
        // SQLite takes any words and looks for parts of them.
        w if d == Some(Dialect::Sqlite) && w.contains("int") => int(8, false),
        w if d == Some(Dialect::Sqlite) && (w.contains("char") || w.contains("text")) => {
            text(TextStyle::Varying, first)
        }
        _ => other(),
    }
}

/// DuckDB has timestamps of 0, 3, 6 and 9 digits.
fn duckdb_digits(digits: i64) -> i64 {
    match digits {
        ..=0 => 0,
        1..=3 => 3,
        4..=6 => 6,
        _ => 9,
    }
}

pub fn family(data_type: &str) -> TypeFamily {
    Kind::of(data_type, None).family()
}

/// Whether a foreign key column of type `a` can reference a key of type `b`.
pub fn compatible(a: &str, b: &str) -> bool {
    let (fa, fb) = (family(a), family(b));
    fa == fb || fa == TypeFamily::Other || fb == TypeFamily::Other
}

/// [`compatible`] for two columns, each in its own dialect's words.
pub(crate) fn compatible_columns(a: &Column, b: &Column) -> bool {
    let (a, b) = (Kind::of_column(a), Kind::of_column(b));
    let (fa, fb) = (a.family(), b.family());
    fa == fb || fa == TypeFamily::Other || fb == TypeFamily::Other
}

/// Whether `c` is a moment in time in `dialect`: with a time zone.
pub(crate) fn is_moment(c: &Column, dialect: Dialect) -> bool {
    let sql = render_column(c, dialect).sql;
    matches!(
        Kind::of(&sql, Some(dialect)),
        Kind::Timestamp { zone: true, .. }
    )
}

/// Whether two spellings are one type in `dialect`.
pub(crate) fn same_type(a: &str, b: &str, dialect: Dialect) -> bool {
    Kind::of(a, Some(dialect)) == Kind::of(b, Some(dialect))
}

/// Whether moving from type `from` to type `to`, both as `d` spells them,
/// can lose values: a different family, a smaller type of the same family
/// (`bigint` → `integer`, `double` → `real`, `timestamp` → `date`), or a
/// shorter length, precision or scale (security scan C88). Only changes
/// known to widen are not marked.
pub(crate) fn narrows(from: &str, to: &str, d: Dialect) -> bool {
    let (from, to) = (Kind::of(from, Some(d)), Kind::of(to, Some(d)));
    if from == to {
        return false;
    }
    // Room as a number: `None` is unlimited.
    let smaller = |from: Option<i64>, to: Option<i64>| match (from, to) {
        (_, None) => false,
        (None, Some(_)) => true,
        (Some(from), Some(to)) => to < from,
    };
    match (&from, &to) {
        (
            Kind::Int {
                bytes: a,
                unsigned: ua,
                ..
            },
            Kind::Int {
                bytes: b,
                unsigned: ub,
                ..
            },
        ) => b < a || ua != ub,
        (Kind::Decimal(a), Kind::Decimal(b)) => match (a, b) {
            (_, None) => false,
            (None, Some(_)) => true,
            (Some((pa, sa)), Some((pb, sb))) => pb - sb < pa - sa || sb < sa,
        },
        (
            Kind::Float {
                double: a,
                shape: None,
            },
            Kind::Float {
                double: b,
                shape: None,
            },
        ) => *a && !*b,
        (Kind::Text { max: a, .. }, Kind::Text { style, max: b }) => {
            let default = (d == Dialect::Mysql && *style == TextStyle::Varying).then_some(255);
            smaller(*a, b.or(default))
        }
        (Kind::Binary { max: a, .. }, Kind::Binary { max: b, .. }) => smaller(*a, *b),
        (Kind::Bits { max: a, .. }, Kind::Bits { varying, max: b }) => !varying || smaller(*a, *b),
        // A value taken out of the list is lost.
        (Kind::Enum(a), Kind::Enum(b)) | (Kind::Set(a), Kind::Set(b)) => {
            !a.iter().all(|v| b.contains(v))
        }
        (
            Kind::Time {
                digits: a,
                zone: za,
            },
            Kind::Time {
                digits: b,
                zone: zb,
            },
        ) => b < a || za != zb,
        (
            Kind::Timestamp {
                digits: a,
                zone: za,
            },
            Kind::Timestamp {
                digits: b,
                zone: zb,
            },
        ) => {
            // MySQL's TIMESTAMP holds 1970–2038 only. More digits after the
            // second leave DuckDB fewer years.
            let zones = za == zb || (*zb && d != Dialect::Mysql);
            b < a || !zones || *b > 6
        }
        (Kind::Date, Kind::Timestamp { zone, .. }) => *zone && d == Dialect::Mysql,
        // Everything else is another family, or not known to widen.
        _ => true,
    }
}

// ---- spelling ------------------------------------------------------------------------

/// A type as a dialect's DDL writes it.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Rendered {
    pub sql: String,
    /// What this spelling cannot hold of the column's native type.
    pub loss: Option<String>,
    /// The target has nothing like the type: `sql` is the unchanged text,
    /// which it will not accept.
    pub unavailable: bool,
}

/// The type of `c` for `target`. See the module's description.
pub fn render_column(c: &Column, target: Dialect) -> Rendered {
    let as_is = |sql: String| Rendered {
        sql,
        loss: None,
        unavailable: false,
    };
    match c.native {
        None => as_is(render(&c.data_type, target)),
        Some(own) if own == target => as_is(c.data_type.trim().to_string()),
        Some(other) => {
            let kind = Kind::of(&c.data_type, Some(other));
            match spell(&kind, other, target) {
                Some((sql, loss)) => Rendered {
                    sql,
                    loss,
                    unavailable: false,
                },
                None => Rendered {
                    unavailable: true,
                    ..as_is(c.data_type.trim().to_string())
                },
            }
        }
    }
}

/// How `target`'s DDL writes a type of a column whose `native` dialect is
/// that one, or which is portable. `None` when the text is not a type.
pub fn spelling(data_type: &str, native: Option<Dialect>, target: Dialect) -> Option<Rendered> {
    parse_type(data_type, native).ok()?;
    Some(render_column(
        &Column {
            native,
            ..Column::new("", "", data_type)
        },
        target,
    ))
}

/// The spelling of `kind`, a type of `from`, in `to`, and what it loses.
/// `None`: nothing there is like it.
fn spell(kind: &Kind, from: Dialect, to: Dialect) -> Option<(String, Option<String>)> {
    use Dialect::*;
    let exact = |sql: &str| Some((sql.to_string(), None));
    let lossy = |sql: &str, loss: &str| Some((sql.to_string(), Some(loss.to_string())));
    match kind {
        Kind::Int {
            bytes: 1,
            unsigned: false,
            shown: Some(1),
        } => lossy("BOOLEAN", "tinyint(1) is taken as true or false"),
        Kind::Int {
            bytes, unsigned, ..
        } => match (to, bytes, unsigned) {
            (Sqlite, ..=7, _) | (Sqlite, 8, false) => exact("INTEGER"),
            (Sqlite, ..) => lossy("INTEGER", "values over 64 bits with a sign do not fit"),
            (Duckdb, 1, false) => exact("TINYINT"),
            (Duckdb, 2, false) => exact("SMALLINT"),
            (Duckdb, 3..=4, false) => exact("INTEGER"),
            (Duckdb, 5..=8, false) => exact("BIGINT"),
            (Duckdb, _, false) => exact("HUGEINT"),
            (Duckdb, 1, true) => exact("UTINYINT"),
            (Duckdb, 2, true) => exact("USMALLINT"),
            (Duckdb, 3..=4, true) => exact("UINTEGER"),
            (Duckdb, 5..=8, true) => exact("UBIGINT"),
            (Duckdb, _, true) => exact("UHUGEINT"),
            (Postgres, ..=2, false) | (Postgres, 1, true) => exact("SMALLINT"),
            (Postgres, 3..=4, false) | (Postgres, 2..=3, true) => exact("INTEGER"),
            (Postgres, 5..=8, false) | (Postgres, 4, true) => exact("BIGINT"),
            (Postgres, 5..=8, true) => {
                lossy("NUMERIC(20,0)", "there is no unsigned 64-bit whole number")
            }
            (Postgres, ..) => lossy("NUMERIC(39,0)", "there is no 128-bit whole number"),
            (Mysql, 9.., _) => lossy("DECIMAL(39,0)", "there is no 128-bit whole number"),
            (Mysql, bytes, unsigned) => {
                let name = match bytes {
                    1 => "TINYINT",
                    2 => "SMALLINT",
                    3 => "MEDIUMINT",
                    4 => "INT",
                    _ => "BIGINT",
                };
                Some((
                    format!("{name}{}", if *unsigned { " UNSIGNED" } else { "" }),
                    None,
                ))
            }
        },
        Kind::Decimal(limits) => {
            // A negative scale rounds before the point.
            let limits = limits.map(|(p, s)| if s < 0 { (p - s, 0) } else { (p, s) });
            // PostgreSQL's `numeric(2,5)` is 0.00099 at most.
            let limits = limits.map(|(p, s)| match to {
                Mysql | Duckdb => (p.max(s), s),
                Sqlite | Postgres => (p, s),
            });
            let name = match to {
                Sqlite | Postgres => "NUMERIC",
                Mysql | Duckdb => "DECIMAL",
            };
            // The most digits in all and after the point.
            let (all, after) = match to {
                Sqlite | Postgres => (1_000, 1_000),
                Mysql => (65, 30),
                Duckdb => (38, 38),
            };
            match limits {
                Some((p, s)) if p <= all && s <= after => Some((format!("{name}({p},{s})"), None)),
                Some((p, s)) => {
                    let s = s.min(after).min(all);
                    lossy(
                        &format!("{name}({},{s})", p.min(all)),
                        &format!("at most {all} digits, {after} of them after the point, are kept"),
                    )
                }
                None if matches!(to, Sqlite | Postgres) => exact(name),
                None => {
                    let s = if to == Mysql { 30 } else { 10 };
                    lossy(
                        &format!("{name}({all},{s})"),
                        "there is no number without a limit of digits",
                    )
                }
            }
        }
        Kind::Money => {
            let name = match to {
                Sqlite | Postgres => "NUMERIC(19,2)",
                Mysql | Duckdb => "DECIMAL(19,2)",
            };
            lossy(name, "the currency is not kept")
        }
        Kind::Float { double, .. } => exact(match (to, double) {
            (Sqlite, _) | (Postgres | Duckdb, false) => "REAL",
            (Mysql, false) => "FLOAT",
            (Postgres, true) => "DOUBLE PRECISION",
            (Mysql | Duckdb, true) => "DOUBLE",
        }),
        Kind::Text { style, max } => Some((spell_text(*style, *max, to), None)),
        Kind::Boolean => exact("BOOLEAN"),
        Kind::Bits { varying, max } => match (to, max) {
            (Sqlite, _) => None,
            (Duckdb, _) => exact("BIT"),
            (Postgres, Some(n)) if *varying => Some((format!("BIT VARYING({n})"), None)),
            (Postgres, None) => exact("BIT VARYING"),
            (Postgres, Some(n)) => Some((format!("BIT({n})"), None)),
            (Mysql, Some(n @ 1..=64)) if !varying => Some((format!("BIT({n})"), None)),
            (Mysql, _) => None,
        },
        Kind::Date => exact("DATE"),
        Kind::Year => exact(if to == Sqlite { "INTEGER" } else { "SMALLINT" }),
        Kind::Time { digits, zone } => match to {
            Sqlite => exact("TIME"),
            Postgres => Some((
                format!(
                    "TIME{}{}",
                    in_parentheses(*digits, 6),
                    if *zone { " WITH TIME ZONE" } else { "" }
                ),
                None,
            )),
            Mysql => {
                let sql = format!("TIME{}", in_parentheses((*digits).min(6), 0));
                Some((sql, zone.then(|| "the time zone is not kept".to_string())))
            }
            Duckdb => exact(if *zone { "TIME WITH TIME ZONE" } else { "TIME" }),
        },
        Kind::Timestamp { digits, zone } => {
            let mut loss = (*digits > 6 && !matches!(to, Sqlite) && (to != Duckdb || *zone))
                .then(|| "six digits after the second are kept".to_string());
            let digits = (*digits).min(6);
            let sql = match to {
                Sqlite => "TIMESTAMP".into(),
                Postgres => format!(
                    "TIMESTAMP{}{}",
                    in_parentheses(digits, 6),
                    if *zone { " WITH TIME ZONE" } else { "" }
                ),
                Mysql if *zone => {
                    loss = Some("it holds the years 1970 to 2038 only".into());
                    format!("TIMESTAMP{}", in_parentheses(digits, 0))
                }
                Mysql => format!("DATETIME{}", in_parentheses(digits, 0)),
                Duckdb if *zone => "TIMESTAMP WITH TIME ZONE".into(),
                Duckdb
                    if *kind
                        == (Kind::Timestamp {
                            digits: 9,
                            zone: false,
                        }) =>
                {
                    "TIMESTAMP_NS".into()
                }
                Duckdb => "TIMESTAMP".into(),
            };
            Some((sql, loss))
        }
        Kind::Interval(_) => match to {
            Postgres | Duckdb => exact("INTERVAL"),
            Sqlite | Mysql => None,
        },
        Kind::Binary { fixed, max } => match (to, max) {
            (Sqlite | Duckdb, _) => exact("BLOB"),
            (Postgres, _) => exact("BYTEA"),
            (Mysql, Some(n @ ..=255)) if *fixed => Some((format!("BINARY({n})"), None)),
            (Mysql, Some(n @ ..=65_535)) => Some((format!("VARBINARY({n})"), None)),
            (Mysql, _) => exact("LONGBLOB"),
        },
        Kind::Uuid => exact(match to {
            Sqlite => "TEXT",
            Mysql => "CHAR(36)",
            Postgres | Duckdb => "UUID",
        }),
        Kind::Json { binary } => exact(match to {
            Sqlite => "TEXT",
            Postgres if *binary => "JSONB",
            Postgres | Mysql | Duckdb => "JSON",
        }),
        Kind::Enum(values) | Kind::Set(values) => {
            let list: Vec<String> = values.iter().map(|v| sql_text::quote_literal(v)).collect();
            let list = list.join(",");
            let several = matches!(kind, Kind::Set(_));
            match to {
                Mysql if several => Some((format!("SET({list})"), None)),
                Mysql => Some((format!("ENUM({list})"), None)),
                Duckdb if !several => Some((format!("ENUM({list})"), None)),
                Sqlite | Postgres | Duckdb => {
                    let longest = values.iter().map(|v| v.chars().count() as i64);
                    let room = if several {
                        longest.map(|n| n + 1).sum()
                    } else {
                        longest.max().unwrap_or(1).max(1)
                    };
                    lossy(
                        &spell_text(TextStyle::Varying, Some(room), to),
                        "the list of allowed values is not kept",
                    )
                }
            }
        }
        Kind::Spatial(_) => {
            let loss = "the kind of shape and its coordinate system are not kept";
            match to {
                Sqlite => lossy("BLOB", loss),
                Postgres | Mysql | Duckdb => lossy("GEOMETRY", loss),
            }
        }
        Kind::Nested { .. } => lossy(
            json_or_text(to),
            "the fields and their types are not checked any more",
        ),
        Kind::Array { item, sizes } => match (from, to) {
            (Postgres | Duckdb, Postgres | Duckdb) => {
                let (item, loss) = spell(item, from, to)?;
                let sizes: String = sizes
                    .iter()
                    .map(|s| s.map_or("[]".to_string(), |n| format!("[{n}]")))
                    .collect();
                Some((format!("{item}{sizes}"), loss))
            }
            _ => lossy(json_or_text(to), "there are no lists; it becomes JSON"),
        },
        Kind::Other(_) => None,
    }
}

fn json_or_text(to: Dialect) -> &'static str {
    match to {
        Dialect::Sqlite => "TEXT",
        Dialect::Postgres => "JSONB",
        Dialect::Mysql | Dialect::Duckdb => "JSON",
    }
}

/// `(3)`, or nothing when that is what the type means anyway.
fn in_parentheses(digits: i64, default: i64) -> String {
    if digits == default {
        String::new()
    } else {
        format!("({digits})")
    }
}

fn spell_text(style: TextStyle, max: Option<i64>, to: Dialect) -> String {
    let mysql = to == Dialect::Mysql;
    match (style, max) {
        _ if to == Dialect::Duckdb => "VARCHAR".into(),
        (TextStyle::Fixed, Some(n)) if !mysql || n <= 255 => format!("CHAR({n})"),
        // A row holds 65,535 bytes, and a character takes up to four.
        (TextStyle::Fixed | TextStyle::Varying, Some(n)) if !mysql || n <= 16_383 => {
            format!("VARCHAR({n})")
        }
        _ if mysql => "LONGTEXT".into(),
        (TextStyle::Varying, None) => "VARCHAR".into(),
        _ => "TEXT".into(),
    }
}

/// A portable type as written in `dialect`'s DDL. Other types pass through
/// as written (they must satisfy [`is_valid_type`]).
pub fn render(data_type: &str, dialect: Dialect) -> String {
    use Dialect::*;
    let unchanged = || data_type.trim().to_string();
    let Ok(parsed) = parse_type(data_type, None) else {
        return unchanged();
    };
    let (Some(name), [], []) = (
        parsed
            .name
            .parts
            .first()
            .filter(|_| parsed.name.parts.len() == 1 && !parsed.name.quoted),
        parsed.modifiers.as_slice(),
        parsed.arrays.as_slice(),
    ) else {
        return unchanged();
    };
    let mut args = Vec::new();
    for a in &parsed.args {
        match a {
            TypeArg::Number(n) => args.push(n.to_string()),
            _ => return unchanged(),
        }
    }
    let first: Option<i64> = args.first().and_then(|a| a.parse().ok());
    let with = |base: &str| {
        if args.is_empty() {
            base.to_string()
        } else {
            format!("{base}({})", args.join(","))
        }
    };
    let double = first.is_some_and(|p| p > 24);
    match (name.to_ascii_lowercase().as_str(), dialect) {
        ("integer" | "int", Mysql) => "INT".into(),
        ("integer" | "int", _) => "INTEGER".into(),
        ("bigint", Sqlite) => "INTEGER".into(),
        ("bigint", _) => "BIGINT".into(),
        ("smallint", Sqlite) => "INTEGER".into(),
        ("smallint", _) => "SMALLINT".into(),
        ("decimal" | "numeric", Sqlite | Postgres) => with("NUMERIC"),
        ("decimal" | "numeric", _) => with("DECIMAL"),
        ("float", Mysql) if args.len() == 2 => with("FLOAT"),
        ("float", Mysql | Duckdb) if double => "DOUBLE".into(),
        ("float", Postgres) if double => "DOUBLE PRECISION".into(),
        ("real" | "float", Mysql) => "FLOAT".into(),
        ("real" | "float", _) => "REAL".into(),
        ("double", Sqlite) => "REAL".into(),
        ("double", Postgres) => "DOUBLE PRECISION".into(),
        ("double", _) => "DOUBLE".into(),
        ("varchar" | "string", Duckdb) => "VARCHAR".into(),
        ("varchar" | "string", Mysql) if args.is_empty() => "VARCHAR(255)".into(),
        ("varchar" | "string", _) => with("VARCHAR"),
        ("char", Duckdb) => "VARCHAR".into(),
        ("char", _) => with("CHAR"),
        ("text", Duckdb) => "VARCHAR".into(),
        ("text", _) => "TEXT".into(),
        ("boolean" | "bool", _) => "BOOLEAN".into(),
        ("date", _) => "DATE".into(),
        ("time", Postgres | Mysql) => with("TIME"),
        ("time", _) => "TIME".into(),
        ("timestamp", Mysql) => with("DATETIME"),
        ("timestamp", Postgres) => with("TIMESTAMP"),
        ("timestamp", Duckdb) => match first.map(duckdb_digits) {
            Some(0) => "TIMESTAMP_S".into(),
            Some(3) => "TIMESTAMP_MS".into(),
            Some(9) => "TIMESTAMP_NS".into(),
            _ => "TIMESTAMP".into(),
        },
        ("timestamptz", Postgres) => with("TIMESTAMPTZ"),
        ("timestamptz", Mysql) => with("TIMESTAMP"),
        ("timestamptz", Duckdb) => "TIMESTAMPTZ".into(),
        ("timestamp" | "timestamptz", Sqlite) => "TIMESTAMP".into(),
        ("uuid", Sqlite) => "TEXT".into(),
        ("uuid", Mysql) => "CHAR(36)".into(),
        ("uuid", _) => "UUID".into(),
        ("json", Sqlite) => "TEXT".into(),
        ("json", Postgres) => "JSONB".into(),
        ("json", _) => "JSON".into(),
        ("blob", Postgres) => "BYTEA".into(),
        ("blob", _) => "BLOB".into(),
        _ => unchanged(),
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn validates_type_syntax() {
        for ok in [
            "integer",
            "varchar(20)",
            "decimal(10, 2)",
            "character varying(5)",
            "int[]",
            "TIMESTAMP WITH TIME ZONE",
            "double precision",
            "timestamp with time zone",
            "time without time zone",
            "int unsigned",
            "interval day to second",
            "bit varying(8)",
        ] {
            assert!(is_valid_type(ok), "{ok}");
        }
        for bad in [
            "",
            "int; DROP TABLE x",
            "varchar(",
            "text)",
            "x(abc)",
            "1int",
            "int -- c",
            "geometry using name",
            "integer DEFAULT 5",
            "text not null",
            "integer primary key",
            "varchar collate nocase",
        ] {
            assert!(!is_valid_type(bad), "{bad}");
        }
    }

    #[test]
    fn renders_per_dialect() {
        assert_eq!(render("varchar", Dialect::Mysql), "VARCHAR(255)");
        assert_eq!(render("varchar(20)", Dialect::Postgres), "VARCHAR(20)");
        assert_eq!(render("decimal(10, 2)", Dialect::Mysql), "DECIMAL(10,2)");
        assert_eq!(render("json", Dialect::Postgres), "JSONB");
        assert_eq!(render("timestamp", Dialect::Mysql), "DATETIME");
        assert_eq!(render("uuid", Dialect::Sqlite), "TEXT");
        assert_eq!(
            render("character varying(9)", Dialect::Postgres),
            "character varying(9)"
        );
    }

    /// HDS-158: digits were dropped without a word.
    #[test]
    fn portable_types_keep_their_digits() {
        for (portable, dialect, sql) in [
            ("timestamp(3)", Dialect::Postgres, "TIMESTAMP(3)"),
            ("timestamp(3)", Dialect::Mysql, "DATETIME(3)"),
            ("timestamp(3)", Dialect::Duckdb, "TIMESTAMP_MS"),
            ("timestamp(3)", Dialect::Sqlite, "TIMESTAMP"),
            ("timestamptz(2)", Dialect::Postgres, "TIMESTAMPTZ(2)"),
            ("time(3)", Dialect::Mysql, "TIME(3)"),
            ("time(3)", Dialect::Duckdb, "TIME"),
            ("float(53)", Dialect::Postgres, "DOUBLE PRECISION"),
            ("float(53)", Dialect::Mysql, "DOUBLE"),
            ("float(10)", Dialect::Postgres, "REAL"),
            ("float", Dialect::Postgres, "REAL"),
        ] {
            assert_eq!(render(portable, dialect), sql, "{portable}");
        }
    }

    #[test]
    fn families_drive_compatibility() {
        assert!(compatible("integer", "BIGINT"));
        assert!(compatible("int(11)", "integer"));
        assert!(compatible("int unsigned", "bigint"));
        assert!(!compatible("text", "integer"));
        assert!(
            compatible("geometry", "integer"),
            "unknown types are not flagged"
        );
    }

    /// Only true aliases are one type; `json` and `jsonb` are not.
    #[test]
    fn aliases_are_the_same_type_and_nothing_else_is() {
        use Dialect::*;
        for (d, a, b) in [
            (Postgres, "int4", "INTEGER"),
            (Postgres, "character varying(5)", "VARCHAR(5)"),
            (Postgres, "timestamp(3) without time zone", "TIMESTAMP(3)"),
            (Postgres, "timestamp(3) with time zone", "TIMESTAMPTZ(3)"),
            (Postgres, "numeric(5,0)", "decimal(5)"),
            (Postgres, "character(1)", "char"),
            (Postgres, "integer[]", "int[3]"),
            (Mysql, "int(11)", "INT"),
            (Mysql, "int(10) unsigned", "int unsigned"),
            (Mysql, "tinyint(1)", "BOOLEAN"),
            (Mysql, "enum('a','b')", "ENUM('a', 'b')"),
            (Mysql, "decimal(10,0)", "DECIMAL"),
            (Duckdb, "VARCHAR", "text"),
            (Duckdb, "FLOAT", "REAL"),
            (Duckdb, "TIMESTAMP WITH TIME ZONE", "TIMESTAMPTZ"),
            (
                Duckdb,
                "STRUCT(a INTEGER, b VARCHAR)",
                "struct(a int, b text)",
            ),
            (Sqlite, "BIGINT", "INTEGER"),
        ] {
            assert!(same_type(a, b, d), "{d:?}: {a} and {b}");
        }
        for (d, a, b) in [
            (Postgres, "json", "jsonb"),
            (Postgres, "timestamp(3)", "timestamp"),
            (Postgres, "\"Mood\"", "mood"),
            (Postgres, "varchar", "text"),
            (Mysql, "timestamp", "datetime"),
            (Mysql, "mediumint", "int"),
            (Mysql, "int", "int unsigned"),
            (Mysql, "tinyint(1)", "tinyint"),
            (
                Mysql,
                "int(5) unsigned zerofill",
                "int(6) unsigned zerofill",
            ),
            (Mysql, "enum('a','b')", "enum('a','B')"),
            (Mysql, "text", "longtext"),
            (Duckdb, "INTEGER[]", "INTEGER[3]"),
            (Duckdb, "TIMESTAMP_MS", "TIMESTAMP"),
        ] {
            assert!(!same_type(a, b, d), "{d:?}: {a} and {b}");
        }
    }
}
