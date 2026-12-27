//! Old path to new path. Always by whole folder names, never by a piece of
//! text: `/a/old2` is not below `/a/old`.

/// How a system writes paths. Chosen by hand in tests, so that each form is
/// tested on every system.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) enum Style {
    Unix,
    Windows,
}

impl Style {
    pub(crate) fn current() -> Self {
        if cfg!(windows) {
            Self::Windows
        } else {
            Self::Unix
        }
    }

    fn is_separator(self, c: char) -> bool {
        c == '/' || (self == Self::Windows && c == '\\')
    }

    fn separator(self) -> char {
        match self {
            Self::Unix => '/',
            Self::Windows => '\\',
        }
    }

    /// Windows does not tell `Data` from `data`.
    fn fold(self, name: &str) -> String {
        match self {
            Self::Unix => name.to_string(),
            Self::Windows => name.to_lowercase(),
        }
    }
}

/// `\\?\`, with which Windows writes the paths of `canonicalize`.
const VERBATIM: &str = r"\\?\";

/// The start of a network share in that form: `\\?\UNC\server\share`.
const SHARE: &str = r"UNC\";

/// What follows `\\?\UNC` in a path that starts with it, and what follows
/// `\\?\` in any other.
fn after_verbatim(path: &str) -> Option<(bool, &str)> {
    let rest = path.strip_prefix(VERBATIM)?;
    let share = rest
        .get(..SHARE.len())
        .is_some_and(|s| s.eq_ignore_ascii_case(SHARE));
    Some((
        share,
        if share {
            &rest[SHARE.len() - 1..]
        } else {
            rest
        },
    ))
}

/// Whether `path` begins with a drive, as in `C:\`.
fn has_drive(path: &str) -> bool {
    let b = path.as_bytes();
    b.first().is_some_and(u8::is_ascii_alphabetic)
        && b.get(1) == Some(&b':')
        && matches!(b.get(2), Some(b'\\' | b'/'))
}

/// The Windows path `path` as people write it, without `\\?\`. What can
/// only be written with it (`\\?\Volume{…}\`) keeps it.
pub(crate) fn plain(path: &str) -> String {
    match after_verbatim(path) {
        Some((true, share)) => format!(r"\{share}"),
        Some((false, rest)) if has_drive(rest) => rest.to_string(),
        _ => path.to_string(),
    }
}

/// The opposite of [`plain`].
fn verbatim(path: &str) -> String {
    if path.starts_with(VERBATIM) {
        return path.to_string();
    }
    match path.strip_prefix(r"\\") {
        Some(share) => format!("{VERBATIM}{SHARE}{share}"),
        None => format!("{VERBATIM}{path}"),
    }
}

/// A full path in its parts.
struct Split<'a> {
    verbatim: bool,
    /// Folder names, the drive or the server first. `..` is worked out.
    names: Vec<&'a str>,
    /// What follows each name in the text, unless the path had `.` or `..`.
    tails: Option<Vec<&'a str>>,
}

fn split(style: Style, path: &str) -> Option<Split<'_>> {
    let (verbatim, share, rest) = match after_verbatim(path) {
        Some((share, rest)) if style == Style::Windows => (true, share, rest),
        _ => {
            let mut start = path.chars().take(2);
            let two = |c: Option<char>| c.is_some_and(|c| style.is_separator(c));
            (false, two(start.next()) && two(start.next()), path)
        }
    };
    match style {
        Style::Unix if !rest.starts_with('/') => return None,
        Style::Unix => {}
        Style::Windows if !share && !has_drive(rest) => return None,
        Style::Windows => {}
    }
    let mut names = Vec::new();
    let mut tails = Some(Vec::new());
    let mut at = 0;
    for piece in rest.split(|c| style.is_separator(c)) {
        let end = at + piece.len();
        match piece {
            "" => {}
            "." => tails = None,
            ".." => {
                tails = None;
                names.pop();
            }
            name => {
                names.push(name);
                if let Some(t) = &mut tails {
                    t.push(&rest[end..]);
                }
            }
        }
        at = end + 1;
    }
    Some(Split {
        verbatim,
        names,
        tails,
    })
}

struct Move {
    /// Folded names.
    from: Vec<String>,
    /// As it was given, without `\\?\`.
    text: String,
    /// None: it stays where it is.
    to: Option<String>,
}

/// Which folders moved where.
pub(crate) struct PathMap {
    style: Style,
    /// The deepest folder first.
    moves: Vec<Move>,
}

impl PathMap {
    /// `moves` are full paths, old and new; `None` for a folder that stays
    /// although the one it is in moved.
    pub(crate) fn new<A: AsRef<str>, B: Into<String>>(
        style: Style,
        moves: impl IntoIterator<Item = (A, Option<B>)>,
    ) -> Self {
        let plain = |s: String| match style {
            Style::Unix => s,
            Style::Windows => plain(&s),
        };
        let mut out: Vec<Move> = Vec::new();
        for (from, to) in moves {
            let Some(parts) = split(style, from.as_ref()) else {
                continue;
            };
            let folded: Vec<String> = parts.names.iter().map(|n| style.fold(n)).collect();
            if folded.is_empty() || out.iter().any(|m| m.from == folded) {
                continue;
            }
            out.push(Move {
                from: folded,
                text: plain(from.as_ref().to_string()),
                to: to.map(|t| plain(t.into())),
            });
        }
        out.sort_by_key(|m| std::cmp::Reverse(m.from.len()));
        Self { style, moves: out }
    }

    /// The new place of the full path `path`, or `None` when it did not
    /// move.
    pub(crate) fn map(&self, path: &str) -> Option<String> {
        let parts = split(self.style, path)?;
        let folded: Vec<String> = parts.names.iter().map(|n| self.style.fold(n)).collect();
        let hit = self.moves.iter().find(|m| folded.starts_with(&m.from))?;
        let to = hit.to.as_ref()?;
        let depth = hit.from.len();
        let mut out = match parts.verbatim {
            true => verbatim(to),
            false => to.clone(),
        };
        match &parts.tails {
            Some(tails) => out.push_str(tails[depth - 1]),
            None => {
                for name in &parts.names[depth..] {
                    out.push(self.style.separator());
                    out.push_str(name);
                }
            }
        }
        Some(out)
    }

    /// [`Self::map`] for text that is a path or a `file:` address.
    pub(crate) fn map_url(&self, url: &str) -> Option<String> {
        let is_address = url
            .get(..7)
            .is_some_and(|s| s.eq_ignore_ascii_case("file://"));
        if !is_address {
            return self.map(url);
        }
        let rest = &url[7..];
        let slash = rest.find('/')?;
        let (host, path) = rest.split_at(slash);
        let server = !host.is_empty() && !host.eq_ignore_ascii_case("localhost");
        let path = percent_decoded(path)?;
        let (host, path) = match self.style {
            Style::Unix if server => return None,
            Style::Unix => (host, path),
            // Also written `file:////server/share`.
            Style::Windows if server => ("", format!("//{host}{path}")),
            Style::Windows if path.starts_with("//") => ("", path),
            Style::Windows => (host, path.strip_prefix('/')?.to_string()),
        };
        let to = self.map(&path)?;
        Some(match self.style {
            Style::Unix => format!("file://{host}{}", percent_encoded(&to)),
            Style::Windows => {
                let to = percent_encoded(&plain(&to).replace('\\', "/"));
                match to.starts_with("//") {
                    // The server's name is the host.
                    true => format!("file:{to}"),
                    false => format!("file://{host}/{to}"),
                }
            }
        })
    }

    /// Whether `text` names a folder that moved, anywhere in it. For
    /// reports only: it can be wrong about a folder whose name continues
    /// after a space.
    pub(crate) fn mentions(&self, text: &str) -> bool {
        let text = self.searchable(text);
        let forms = |m: &Move| {
            let plain = self.searchable(&m.text);
            // `searchable` made the text small, `%C3` too.
            let encoded = self.searchable(&percent_encoded(&plain));
            if encoded == plain {
                vec![plain]
            } else {
                vec![plain, encoded]
            }
        };
        let (moved, stays): (Vec<&Move>, Vec<&Move>) =
            self.moves.iter().partition(|m| m.to.is_some());
        let stays: Vec<String> = stays.into_iter().flat_map(forms).collect();
        moved.into_iter().flat_map(forms).any(|needle| {
            text.match_indices(&needle).any(|(at, _)| {
                whole(&text, at, needle.len())
                    && !stays
                        .iter()
                        .any(|s| text[at..].starts_with(s) && whole(&text, at, s.len()))
            })
        })
    }

    /// Windows paths are written in many ways: in capitals or not, with
    /// either separator, and with `\` doubled in JSON and in code.
    fn searchable(&self, text: &str) -> String {
        match self.style {
            Style::Unix => text.to_string(),
            Style::Windows => text
                .replace("\\\\", "\\")
                .replace('\\', "/")
                .to_lowercase()
                .replace("/?/unc/", "/?//"),
        }
    }
}

/// Whether the path at `at` ends there, and starts there.
fn whole(text: &str, at: usize, len: usize) -> bool {
    let in_name = |c: char| c.is_alphanumeric() || c == '-' || c == '_';
    let before = text[..at].chars().next_back();
    let mut after = text[at + len..].chars();
    let ends = match after.next() {
        // The end of a sentence, or `/a/old.bak`.
        Some('.') => !after.next().is_some_and(in_name),
        Some(c) => !in_name(c),
        None => true,
    };
    ends && !before.is_some_and(|c| in_name(c) || c == '.')
}

fn percent_decoded(text: &str) -> Option<String> {
    let mut out = Vec::with_capacity(text.len());
    let mut bytes = text.bytes();
    while let Some(b) = bytes.next() {
        if b == b'%' {
            let digits = [bytes.next()?, bytes.next()?];
            out.extend(hex::decode(digits).ok()?);
        } else {
            out.push(b);
        }
    }
    String::from_utf8(out).ok()
}

fn percent_encoded(path: &str) -> String {
    let mut out = String::with_capacity(path.len());
    for b in path.bytes() {
        if b.is_ascii_alphanumeric() || b"/-_.~:!$&'()*+,;=@".contains(&b) {
            out.push(b as char);
        } else {
            out.push_str(&format!("%{b:02X}"));
        }
    }
    out
}

#[cfg(test)]
mod tests {
    use super::*;

    fn unix() -> PathMap {
        PathMap::new(
            Style::Unix,
            [
                ("/home/u/old", Some("/home/u/new")),
                ("/home/u/old/projects/A b.hdw", Some("/home/u/F/A b.hdw")),
                ("/home/u/old/projects", Some("/home/u/F")),
                ("/home/u/old/projects/Kept.hdw", None),
            ],
        )
    }

    #[test]
    fn whole_folder_names_decide() {
        let m = unix();
        for (from, to) in [
            ("/home/u/old", "/home/u/new"),
            ("/home/u/old/", "/home/u/new/"),
            ("/home/u/old/x y/ä.db", "/home/u/new/x y/ä.db"),
            (
                "/home/u/old/projects/A b.hdw/q.csv",
                "/home/u/F/A b.hdw/q.csv",
            ),
            ("/home/u/old/projects/B.hdw", "/home/u/F/B.hdw"),
            ("/home/u/old/projects/*.csv", "/home/u/F/*.csv"),
            ("//home//u/old//x", "/home/u/new//x"),
            ("/home/u/x/../old/./w/../v", "/home/u/new/v"),
        ] {
            assert_eq!(m.map(from).as_deref(), Some(to), "{from}");
        }
        for stays in [
            "",
            "old",
            "home/u/old/x",
            "/home/u/old2/x",
            "/home/u/old.bak",
            "/home/u/older",
            "/home/u",
            "/home/u/Old/x",
            "/mnt/home/u/old/x",
            "/home/u/old/../other",
            "/home/u/old/projects/Kept.hdw/data.csv",
            "/home/u/new/x",
            "file:///home/u/old/x",
        ] {
            assert_eq!(m.map(stays), None, "{stays}");
        }
    }

    #[test]
    fn windows_paths_in_every_form() {
        let m = PathMap::new(
            Style::Windows,
            [(
                r"C:\Users\Zoë\AppData\Roaming\Some Company\handuFORGE\data",
                Some(r"\\?\C:\Users\Zoë\AppData\Local\handuFORGE\data"),
            )],
        );
        for (from, to) in [
            (
                r"c:\users\zoË\appdata\roaming\SOME company\handuforge\Data\w\X.db",
                r"C:\Users\Zoë\AppData\Local\handuFORGE\data\w\X.db",
            ),
            (
                "C:/Users/Zoë/AppData/Roaming/Some Company/handuFORGE/data/a/b",
                r"C:\Users\Zoë\AppData\Local\handuFORGE\data/a/b",
            ),
            (
                r"\\?\C:\Users\Zoë\AppData\Roaming\Some Company\handuFORGE\data\n.ipynb",
                r"\\?\C:\Users\Zoë\AppData\Local\handuFORGE\data\n.ipynb",
            ),
        ] {
            assert_eq!(m.map(from).as_deref(), Some(to), "{from}");
        }
        for stays in [
            r"D:\Users\Zoë\AppData\Roaming\Some Company\handuFORGE\data\x",
            r"C:\Users\Zoë\AppData\Roaming\Some Company\handuFORGE\data2",
            r"\\server\C$\Users",
            "/Users/x",
            r"C:relative",
        ] {
            assert_eq!(m.map(stays), None, "{stays}");
        }
        let url = "file:///C:/Users/Zo%C3%AB/AppData/Roaming/Some%20Company/handuFORGE/data/r";
        assert_eq!(
            m.map_url(url).as_deref(),
            Some("file:///C:/Users/Zo%C3%AB/AppData/Local/handuFORGE/data/r")
        );
        // As JSON and Python write it.
        assert!(m.mentions(
            r#"open("C:\\Users\\Zoë\\AppData\\Roaming\\Some Company\\handuFORGE\\data\\x")"#
        ));
        assert!(!m.mentions(r"C:\Users\Zoë\AppData\Local\handuFORGE\data"));
    }

    /// Roaming data of a company's computers is often on a server, and the
    /// folder for projects can be.
    #[test]
    fn folders_on_a_server() {
        let m = PathMap::new(
            Style::Windows,
            [
                (r"\\srv\people$\zoë\old", Some(r"C:\Users\zoë\new")),
                (
                    r"\\?\UNC\srv\people$\zoë\old",
                    Some(r"\\?\C:\Users\zoë\new"),
                ),
                (r"C:\old\projects", Some(r"\\?\UNC\srv\team\F")),
            ],
        );
        for (from, to) in [
            (r"\\SRV\people$\zoë\old\x.db", r"C:\Users\zoë\new\x.db"),
            (
                r"\\?\UNC\srv\people$\zoë\old\x.db",
                r"\\?\C:\Users\zoë\new\x.db",
            ),
            (r"C:\old\projects\a.hdw", r"\\srv\team\F\a.hdw"),
            (r"\\?\C:\old\projects\a.hdw", r"\\?\UNC\srv\team\F\a.hdw"),
            ("//srv/people$/zoë/old/x.db", r"C:\Users\zoë\new/x.db"),
        ] {
            assert_eq!(m.map(from).as_deref(), Some(to), "{from}");
        }
        for stays in [
            r"\\srv\people$\zoë\old2",
            r"\\other\people$\zoë\old\x.db",
            r"UNC\srv\people$\zoë\old",
        ] {
            assert_eq!(m.map(stays), None, "{stays}");
        }
        assert_eq!(
            m.map_url("file:///C:/old/projects/r").as_deref(),
            Some("file://srv/team/F/r")
        );
        // Git takes the address of a folder on a server in both forms.
        for url in [
            "file://SRV/people$/zo%C3%AB/old/r.git",
            "file:////srv/people$/zo%C3%AB/old/r.git",
        ] {
            assert_eq!(
                m.map_url(url).as_deref(),
                Some("file:///C:/Users/zo%C3%AB/new/r.git"),
                "{url}"
            );
        }
        assert_eq!(m.map_url("file://other/people$/zo%C3%AB/old/r"), None);
        for yes in [
            r"open('\\srv\people$\zoë\old\x')",
            r"open('\\?\UNC\srv\people$\zoë\old\x')",
            r#"{"a": "\\\\srv\\people$\\zoë\\old"}"#,
        ] {
            assert!(m.mentions(yes), "{yes}");
        }
    }

    /// A disk that is a folder has no letter: a link to it names the disk
    /// itself, which only works with `\\?\`.
    #[test]
    fn a_disk_without_a_letter_keeps_its_form() {
        let disk = r"\\?\Volume{0f1e2d3c-0000-0000-0000-100000000000}\w";
        assert_eq!(plain(disk), disk);
        assert_eq!(plain(r"\\?\C:\a"), r"C:\a");
        assert_eq!(plain(r"\\?\UNC\srv\a"), r"\\srv\a");
        assert_eq!(verbatim(disk), disk);
        let m = PathMap::new(Style::Windows, [(r"C:\old", Some(disk))]);
        for from in [r"C:\old\x", r"\\?\C:\old\x"] {
            assert_eq!(m.map(from), Some(format!(r"{disk}\x")), "{from}");
        }
    }

    #[test]
    fn addresses_of_files() {
        let m = unix();
        for (from, to) in [
            ("/home/u/old/r.git", "/home/u/new/r.git"),
            (
                "file:///home/u/old/r%20x.git",
                "file:///home/u/new/r%20x.git",
            ),
            (
                "FILE://localhost/home/u/old/r",
                "file://localhost/home/u/new/r",
            ),
            ("file:///home/u/old/a b", "file:///home/u/new/a%20b"),
        ] {
            assert_eq!(m.map_url(from).as_deref(), Some(to), "{from}");
        }
        for stays in [
            "file://server/home/u/old/r",
            "https://example.com/home/u/old/r",
            "file:///home/u/old%2",
            "file://",
            "git@host:/home/u/old",
        ] {
            assert_eq!(m.map_url(stays), None, "{stays}");
        }
    }

    #[test]
    fn mentions_of_a_folder_that_moved() {
        let m = unix();
        for yes in [
            "COPY t FROM '/home/u/old/x.csv'",
            "/home/u/old",
            "It is in /home/u/old.",
            "file:///home/u/old/projects/A%20b.hdw",
            "/home/u/old/projects/Kept.hdw and /home/u/old/x",
        ] {
            assert!(m.mentions(yes), "{yes}");
        }
        for no in [
            "",
            "/home/u/old2/x",
            "/home/u/old.bak",
            "/mnt/home/u/old/x",
            "/home/u/new/x",
            "/home/u/old/projects/Kept.hdw/x",
        ] {
            assert!(!m.mentions(no), "{no}");
        }
    }

    /// An address holds a letter outside ASCII, and a space, as `%C3%BC`.
    #[test]
    fn mentions_in_addresses_with_encoded_letters() {
        let old = r"C:\Users\Alexandra Müller\AppData\Roaming\A Company\old";
        let m = PathMap::new(Style::Windows, [(old, Some(r"C:\new"))]);
        let user = "C:/Users/Alexandra%20M%C3%BCller/AppData/Roaming/A%20Company";
        assert!(m.mentions(&format!("read('file:///{user}/old/x.csv')")));
        assert!(m.mentions(&format!(
            "read('file:///{}/OLD/x.csv')",
            user.to_lowercase()
        )));
        assert!(m.mentions(&format!("read('{old}\\x.csv')")));
        assert!(!m.mentions(&format!("read('file:///{user}/older/x.csv')")));
        let m = PathMap::new(Style::Unix, [("/home/müller/old", Some("/new"))]);
        assert!(m.mentions("read('file:///home/m%C3%BCller/old/x.csv')"));
    }

    /// Many made-up paths against the rule itself: a path moves only when
    /// its names start with those of the old folder.
    #[test]
    fn unrelated_paths_never_change() {
        let m = PathMap::new(Style::Unix, [("/a/old", Some("/b/new"))]);
        let names = [
            "a", "old", "old2", "ol", "b", "new", "A", "old ", "é", "..", ".", "",
        ];
        let n = names.len();
        for i in 0..n.pow(4) {
            let picked = [i, i / n, i / n / n, i / n / n / n].map(|k| names[k % n]);
            let path = format!("/{}", picked.join("/"));
            let mut real: Vec<&str> = Vec::new();
            for name in picked {
                match name {
                    "" | "." => {}
                    ".." => {
                        real.pop();
                    }
                    name => real.push(name),
                }
            }
            match m.map(&path) {
                None => assert!(!real.starts_with(&["a", "old"]), "{path}"),
                Some(to) => {
                    assert!(real.starts_with(&["a", "old"]), "{path} to {to}");
                    let to: Vec<&str> = to.split('/').filter(|s| !s.is_empty()).collect();
                    assert_eq!(to[..2], ["b", "new"], "{path}");
                    assert_eq!(to[2..], real[2..], "{path}");
                }
            }
        }
    }
}
