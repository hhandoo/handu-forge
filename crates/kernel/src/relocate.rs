//! Environments whose folder has moved with the app's data. Python calls
//! environments not movable, because their programs and settings hold their
//! own path. But making them anew needs the packages, and the app kept no
//! copy of those. So a copied environment is repaired, and checked at its
//! new place.
//!
//! The original is never touched, and matters: a program that still names
//! it, such as `bin/pip` of the copy, would change the original.

use std::fs;
use std::io::Write;
use std::path::Path;

use hds_core::fs_guard;

use crate::env::Package;
use crate::error::{KernelError, KernelResult};
use crate::ops;
use crate::record::{EnvRecord, canonical};
use crate::target::{Checked, Protected};

/// What became of an environment.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum Repair {
    Repaired,
    /// Notebooks can use it. Some of its programs, used in a terminal, still
    /// name the old folder; the text says which.
    ScriptsStale(String),
    /// It has to be made anew.
    Unusable(String),
}

/// Programs and settings are small texts; larger files are not touched.
const MAX_TEXT: u64 = 1024 * 1024;

/// Repair `staged_env`, a copy (links as links) of `old_env` that will be
/// moved to `final_env`. `map` gives the new place of a path inside the old
/// data folder, and `None` for any other path. Everything read and written
/// is below `staged_env`, and no Python runs. Doing it again changes
/// nothing.
pub fn repair_copy(
    staged_env: &Path,
    old_env: &Path,
    final_env: &Path,
    map: &dyn Fn(&str) -> Option<String>,
) -> KernelResult<Repair> {
    let unusable = |why: &str| Ok(Repair::Unusable(why.into()));
    if !is_folder(staged_env) {
        return unusable("it is a link or no folder");
    }
    let (Some(old), Some(new)) = (old_env.to_str(), final_env.to_str()) else {
        return unusable("its path has characters that are no text");
    };
    let config = staged_env.join("pyvenv.cfg");
    let Some(bytes) = read_text_file(&config)? else {
        return unusable("its pyvenv.cfg is missing or damaged");
    };
    let Ok(text) = String::from_utf8(bytes) else {
        return unusable("its pyvenv.cfg is no text");
    };
    let programs = staged_env.join(if cfg!(windows) { "Scripts" } else { "bin" });
    if !is_folder(&programs) {
        return unusable("its folder of programs is missing or a link");
    }
    let moved = |path: &str| {
        replace_path(path.as_bytes(), old.as_bytes(), new.as_bytes())
            .and_then(|b| String::from_utf8(b).ok())
            .or_else(|| map(path))
    };
    let repaired = repair_config(&text, old, new, &moved);
    if repaired != text {
        replace_file(&config, repaired.as_bytes())?;
    }
    if let Some(mut record) = EnvRecord::read(staged_env)
        && let Some(base) = record.base.path.to_str().and_then(map)
    {
        record.base.path = base.into();
        record.write(staged_env)?;
    }

    let mut stale = Vec::new();
    let entries = fs::read_dir(&programs).map_err(|e| KernelError::io(&programs, e))?;
    let mut entries = entries
        .collect::<Result<Vec<_>, _>>()
        .map_err(|e| KernelError::io(&programs, e))?;
    entries.sort_by_key(fs::DirEntry::file_name);
    for entry in entries {
        let path = entry.path();
        let name = entry.file_name().to_string_lossy().into_owned();
        let kind = entry.file_type().map_err(|e| KernelError::io(&path, e))?;
        if kind.is_symlink() {
            let target = fs::read_link(&path).map_err(|e| KernelError::io(&path, e))?;
            if let Some(to) = target.to_str().and_then(&moved) {
                replace_link(&path, &to)?;
            }
        } else if kind.is_file() && !repair_program(&path, &name, old, new)? {
            stale.push(name);
        }
    }
    Ok(if stale.is_empty() {
        Repair::Repaired
    } else {
        Repair::ScriptsStale(stale.join(", "))
    })
}

/// Look at the environment at its new place: its Python works, is its own,
/// and sees the packages that were `expected`.
pub fn verify_moved(final_env: &Path, expected: &[Package]) -> KernelResult<Repair> {
    let (Some(root), Some(name)) = (
        final_env.parent(),
        final_env.file_name().and_then(|n| n.to_str()),
    ) else {
        return Err(KernelError::Invalid(format!(
            "{} is not an environment's folder",
            final_env.display()
        )));
    };
    let looked = Checked::check(root, name, &Protected::default())
        .and_then(|env| Ok((ops::list_packages(&env.python)?, env)));
    let (packages, env) = match looked {
        Ok(found) => found,
        Err(e) => return Ok(Repair::Unusable(e.to_string())),
    };
    let names = |list: &[Package]| {
        let mut out: Vec<String> = list
            .iter()
            .map(|p| format!("{}=={}", canonical(&p.name), p.version))
            .collect();
        out.sort();
        out
    };
    let (now, then) = (names(&packages), names(expected));
    let missing: Vec<&str> = then
        .iter()
        .filter(|p| !now.contains(p))
        .map(String::as_str)
        .collect();
    if !missing.is_empty() {
        return Ok(Repair::Unusable(format!(
            "it does not find {}",
            missing.join(", ")
        )));
    }
    if let Some(more) = now.iter().find(|p| !then.contains(p)) {
        return Ok(Repair::Unusable(format!(
            "it finds {more}, which it did not before"
        )));
    }
    let stale = foreign_programs(&env)?;
    Ok(if stale.is_empty() {
        Repair::Repaired
    } else {
        Repair::ScriptsStale(stale.join(", "))
    })
}

/// The environment's own pip programs that start another Python.
fn foreign_programs(env: &Checked) -> KernelResult<Vec<String>> {
    if cfg!(windows) {
        // Their path is inside a program and cannot be read here.
        return Ok(vec!["the programs in Scripts".into()]);
    }
    let bin = env.dir.join("bin");
    let mut out = Vec::new();
    let entries = fs::read_dir(&bin).map_err(|e| KernelError::io(&bin, e))?;
    for entry in entries.flatten() {
        let name = entry.file_name().to_string_lossy().into_owned();
        if !name.starts_with("pip") || !entry.file_type().is_ok_and(|t| t.is_file()) {
            continue;
        }
        let own = read_text_file(&entry.path())?
            .and_then(|b| Header::read(&b).map(|h| h.python))
            .is_some_and(|p| Path::new(&p).starts_with(&env.dir));
        if !own {
            out.push(name);
        }
    }
    out.sort();
    Ok(out)
}

fn is_folder(path: &Path) -> bool {
    fs::symlink_metadata(path).is_ok_and(|m| m.is_dir())
}

/// A regular file of at most [`MAX_TEXT`] bytes; `None` for anything else.
fn read_text_file(path: &Path) -> KernelResult<Option<Vec<u8>>> {
    match fs::symlink_metadata(path) {
        Ok(m) if m.is_file() => {}
        Ok(_) => return Ok(None),
        Err(e) if e.kind() == std::io::ErrorKind::NotFound => return Ok(None),
        Err(e) => return Err(KernelError::io(path, e)),
    }
    fs_guard::open_regular_nofollow(path)
        .and_then(|f| fs_guard::read_bounded(f, MAX_TEXT))
        .map_err(|e| KernelError::io(path, e))
}

/// Replace a file in one step. It keeps its permissions.
fn replace_file(path: &Path, bytes: &[u8]) -> KernelResult<()> {
    let fail = |e| KernelError::io(path, e);
    let folder = path.parent().unwrap_or(path);
    let permissions = fs::symlink_metadata(path).map_err(fail)?.permissions();
    let mut file = tempfile::NamedTempFile::new_in(folder).map_err(fail)?;
    file.write_all(bytes).map_err(fail)?;
    file.as_file().set_permissions(permissions).map_err(fail)?;
    file.as_file().sync_all().map_err(fail)?;
    file.persist(path).map_err(|e| fail(e.error))?;
    Ok(())
}

#[cfg(unix)]
fn replace_link(path: &Path, to: &str) -> KernelResult<()> {
    let folder = path.parent().unwrap_or(path);
    let fail = |e| KernelError::io(path, e);
    // Made in a folder of its own and moved: the name always leads
    // somewhere.
    let work = tempfile::tempdir_in(folder).map_err(fail)?;
    let new = work.path().join("link");
    std::os::unix::fs::symlink(to, &new).map_err(fail)?;
    fs::rename(&new, path).map_err(fail)
}

/// Environments on Windows have copies of the interpreter, not links.
#[cfg(not(unix))]
fn replace_link(path: &Path, _to: &str) -> KernelResult<()> {
    Err(KernelError::Unsupported(format!(
        "{} is a link, which is not repaired on this system",
        path.display()
    )))
}

/// `text` with every mention of the folder `old` made one of `new`, or
/// `None` when there is none. `/envs/etl` is not mentioned in
/// `/envs/etl2`, nor in `/mnt/envs/etl`.
fn replace_path(text: &[u8], old: &[u8], new: &[u8]) -> Option<Vec<u8>> {
    if old.is_empty() || old == new {
        return None;
    }
    let in_name = |b: &u8| b.is_ascii_alphanumeric() || b"-_.".contains(b) || !b.is_ascii();
    let mut out = Vec::with_capacity(text.len());
    let (mut at, mut found) = (0, false);
    while at < text.len() {
        let rest = &text[at..];
        let whole = rest.starts_with(old)
            && !rest.get(old.len()).is_some_and(in_name)
            && !at.checked_sub(1).is_some_and(|i| in_name(&text[i]));
        if whole {
            out.extend_from_slice(new);
            at += old.len();
            found = true;
        } else {
            out.push(text[at]);
            at += 1;
        }
    }
    found.then_some(out)
}

/// `pyvenv.cfg` with the paths as they will be.
fn repair_config(
    text: &str,
    old: &str,
    new: &str,
    moved: &dyn Fn(&str) -> Option<String>,
) -> String {
    let line = |l: &str| -> Option<String> {
        let (key, value) = l.split_once('=')?;
        let value = value.trim();
        let repaired = if key.trim().eq_ignore_ascii_case("command") {
            // `<python> -m venv [options] <environment>`
            let (python, rest) = value.split_once(" -m venv")?;
            let rest = replace_path(rest.as_bytes(), old.as_bytes(), new.as_bytes())
                .and_then(|b| String::from_utf8(b).ok())
                .unwrap_or_else(|| rest.to_string());
            let python = moved(python).unwrap_or_else(|| python.to_string());
            format!("{python} -m venv{rest}")
        } else {
            moved(value)?
        };
        Some(format!("{}= {repaired}", key.trim_end().to_string() + " "))
    };
    text.split_inclusive('\n')
        .map(|l| {
            let body = l.trim_end_matches(['\r', '\n']);
            match line(body) {
                Some(new) => new + &l[body.len()..],
                None => l.to_string(),
            }
        })
        .collect()
}

/// The start of a Python program: which Python runs it. Written by pip in
/// two forms: `#!<python>`, or, when the path has a space or is too long
/// for the system, as a shell script that starts Python with itself.
struct Header {
    python: String,
    arguments: String,
    /// Where the program itself starts.
    end: usize,
}

const SH: &[u8] = b"#!/bin/sh\n'''exec' ";
const SH_END: &str = " \"$0\" \"$@\"\n' '''\n";

impl Header {
    fn read(bytes: &[u8]) -> Option<Self> {
        if let Some(rest) = bytes.strip_prefix(SH) {
            // Only the start is text for certain.
            let line = rest.iter().position(|b| *b == b'\n')?;
            let end = line + 1 + "' '''\n".len();
            let command = std::str::from_utf8(rest.get(..end)?)
                .ok()?
                .strip_suffix(SH_END)?;
            let (python, arguments) = match command.strip_prefix('"') {
                Some(quoted) => quoted.split_once('"')?,
                None => command.split_at(command.find(' ').unwrap_or(command.len())),
            };
            return Some(Self {
                python: python.into(),
                arguments: arguments.into(),
                end: SH.len() + end,
            });
        }
        let rest = bytes.strip_prefix(b"#!")?;
        let line = rest.iter().position(|b| *b == b'\n')?;
        let text = std::str::from_utf8(&rest[..line]).ok()?;
        let text = text.trim_end_matches('\r');
        let (python, arguments) = text.split_at(text.find(' ').unwrap_or(text.len()));
        Some(Self {
            python: python.into(),
            arguments: arguments.into(),
            end: 2 + line + 1,
        })
    }

    /// As pip's `distlib` writes it.
    fn write(python: &str, arguments: &str) -> String {
        let longest = if cfg!(target_os = "macos") { 512 } else { 127 };
        if !python.contains(' ') && python.len() + arguments.len() + 3 <= longest {
            return format!("#!{python}{arguments}\n");
        }
        let quoted = if python.contains(' ') {
            format!("\"{python}\"")
        } else {
            python.to_string()
        };
        format!("#!/bin/sh\n'''exec' {quoted}{arguments}{SH_END}")
    }
}

/// Whether a shell takes `path` as it is, without quotes.
fn needs_no_quotes(path: &str) -> bool {
    path.chars()
        .all(|c| c.is_ascii_alphanumeric() || "@%+=:,./_-".contains(c))
}

/// Repair one regular file in the folder of programs. `false`: it names the
/// old folder and was left as it is.
fn repair_program(path: &Path, name: &str, old: &str, new: &str) -> KernelResult<bool> {
    let mentions = |text: &[u8]| replace_path(text, old.as_bytes(), new.as_bytes());
    let Some(bytes) = read_text_file(path)? else {
        // Larger than a script: a program of its own. Only pip's scripts
        // and Windows' launchers name the environment.
        return Ok(true);
    };
    let Some(replaced) = mentions(&bytes) else {
        return Ok(true);
    };
    if cfg!(windows) {
        // The path is inside a program file, with its length.
        return Ok(false);
    }
    if name.starts_with("activate") {
        // Python quotes the path here only when it has to. One that did not
        // need quotes cannot make way for one that does.
        let special = |p: &str| !needs_no_quotes(&p.replace(' ', "_"));
        let fits = needs_no_quotes(new) || (old.contains(' ') && !special(old) && !special(new));
        if fits {
            replace_file(path, &replaced)?;
        }
        return Ok(fits);
    }
    let Some(header) = Header::read(&bytes) else {
        return Ok(false);
    };
    let Some(python) = mentions(header.python.as_bytes()).and_then(|b| String::from_utf8(b).ok())
    else {
        // It runs on another Python and mentions the folder for some
        // reason of its own.
        return Ok(false);
    };
    // Only the start is rewritten: the rest is the package's.
    let mut out = Header::write(&python, &header.arguments).into_bytes();
    out.extend_from_slice(&bytes[header.end..]);
    replace_file(path, &out)?;
    Ok(mentions(&out).is_none())
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn only_whole_folders_are_replaced() {
        let r = |t: &str| {
            replace_path(t.as_bytes(), b"/d/etl", b"/n/etl")
                .map(|b| String::from_utf8(b).expect("text"))
        };
        assert_eq!(r("/d/etl/bin").as_deref(), Some("/n/etl/bin"));
        assert_eq!(
            r("'/d/etl' \"/d/etl\"").as_deref(),
            Some("'/n/etl' \"/n/etl\"")
        );
        for other in [
            "/d/etl2/bin",
            "/d/etl-x",
            "/mnt/d/etl.old",
            "x/d/etl",
            "d/etl",
        ] {
            assert_eq!(r(other), None, "{other}");
        }
    }

    #[test]
    fn both_forms_of_a_program_s_start_are_read_and_written() {
        let long = format!("/{}/bin/python3", "x".repeat(130));
        for (python, arguments, first) in [
            ("/d/etl/bin/python3", "", "#!/d/etl/bin/python3\n"),
            ("/d/etl/bin/python3", " -E", "#!/d/etl/bin/python3 -E\n"),
            (
                "/d d/bin/python3",
                "",
                "#!/bin/sh\n'''exec' \"/d d/bin/python3\" \"$0\" \"$@\"\n",
            ),
            (
                "/d d/bin/python3",
                " -E",
                "#!/bin/sh\n'''exec' \"/d d/bin/python3\" -E \"$0\"",
            ),
        ] {
            let text = Header::write(python, arguments);
            assert!(text.starts_with(first), "{text}");
            let mut bytes = text.clone().into_bytes();
            bytes.extend_from_slice(b"import sys\n\xff");
            let h = Header::read(&bytes).expect("header");
            assert_eq!(
                (h.python.as_str(), h.arguments.as_str()),
                (python, arguments)
            );
            assert_eq!(h.end, text.len());
        }
        if cfg!(target_os = "linux") {
            let text = Header::write(&long, "");
            assert!(text.starts_with("#!/bin/sh\n'''exec' /x"), "{text}");
            assert_eq!(Header::read(text.as_bytes()).expect("header").python, long);
        }
        assert!(Header::read(b"\x7fELF").is_none());
    }

    #[test]
    fn a_config_names_the_new_places() {
        let map = |p: &str| p.strip_prefix("/old/").map(|r| format!("/new/{r}"));
        let moved = |p: &str| map(p);
        let text = "home = /old/runtimes/python/1/bin\r\ninclude-system-site-packages = true\r\n\
                    version = 3.12.1\nexecutable = /usr/bin/python3.12\n\
                    command = /old/runtimes/python/1/bin/python3 -m venv --x /old/python-envs/a b";
        let out = repair_config(text, "/old/python-envs/a b", "/new/python-envs/a b", &moved);
        assert_eq!(
            out,
            "home = /new/runtimes/python/1/bin\r\ninclude-system-site-packages = true\r\n\
             version = 3.12.1\nexecutable = /usr/bin/python3.12\n\
             command = /new/runtimes/python/1/bin/python3 -m venv --x /new/python-envs/a b"
        );
        assert_eq!(
            repair_config(&out, "/old/python-envs/a b", "/new/python-envs/a b", &moved),
            out
        );
    }

    #[cfg(unix)]
    mod unix {
        use super::super::*;
        use std::os::unix::fs::{PermissionsExt, symlink};
        use std::path::PathBuf;

        fn environment(dir: &Path, data: &str) -> PathBuf {
            let env = dir.join("staged");
            let bin = env.join("bin");
            fs::create_dir_all(&bin).expect("bin");
            let old = format!("{data}/python-envs/etl");
            fs::write(env.join("pyvenv.cfg"), "home = /usr/bin\n").expect("cfg");
            for (name, text) in [
                ("pip", format!("#!{old}/bin/python3\nimport sys\n")),
                ("activate", format!("VIRTUAL_ENV={old}\n")),
                ("other", "#!/usr/bin/python3\n".to_string()),
            ] {
                fs::write(bin.join(name), text).expect("write");
            }
            fs::set_permissions(bin.join("pip"), fs::Permissions::from_mode(0o755)).expect("mode");
            symlink("/usr/bin/python3", bin.join("python3")).expect("link");
            symlink(
                format!("{data}/runtimes/python/1/bin/python3"),
                bin.join("python3.12"),
            )
            .expect("link");
            env
        }

        #[test]
        fn links_and_programs_of_a_copy_are_repaired() {
            let dir = tempfile::tempdir().expect("tempdir");
            let env = environment(dir.path(), "/old data");
            // As pip writes it for a folder with a space.
            let old_python = "/old data/python-envs/etl/bin/python3";
            fs::write(env.join("bin/pip"), Header::write(old_python, "") + "x\n").expect("pip");
            let map = |p: &str| p.strip_prefix("/old data/").map(|r| format!("/new/{r}"));
            let repair = || {
                repair_copy(
                    &env,
                    Path::new("/old data/python-envs/etl"),
                    Path::new("/new/python-envs/etl"),
                    &map,
                )
                .expect("repair")
            };
            for _ in 0..2 {
                assert_eq!(repair(), Repair::Repaired);
                let read = |n: &str| fs::read_to_string(env.join("bin").join(n)).expect("read");
                assert_eq!(read("pip"), "#!/new/python-envs/etl/bin/python3\nx\n");
                assert_eq!(read("activate"), "VIRTUAL_ENV=/new/python-envs/etl\n");
                assert_eq!(read("other"), "#!/usr/bin/python3\n");
                let link = |n: &str| fs::read_link(env.join("bin").join(n)).expect("link");
                assert_eq!(link("python3"), Path::new("/usr/bin/python3"));
                assert_eq!(
                    link("python3.12"),
                    Path::new("/new/runtimes/python/1/bin/python3")
                );
                let mode = fs::metadata(env.join("bin/pip"))
                    .expect("stat")
                    .permissions();
                assert_eq!(mode.mode() & 0o777, 0o755);
                assert_eq!(fs::read_dir(env.join("bin")).expect("dir").count(), 5);
            }
        }

        /// A path that did not need quotes, moved to one that does.
        #[test]
        fn what_cannot_be_repaired_is_named() {
            let dir = tempfile::tempdir().expect("tempdir");
            let env = environment(dir.path(), "/old");
            let map = |_: &str| None;
            let old = Path::new("/old/python-envs/etl");
            let new = Path::new("/new data/python-envs/etl");
            assert_eq!(
                repair_copy(&env, old, new, &map).expect("repair"),
                Repair::ScriptsStale("activate".into())
            );
            let pip = fs::read_to_string(env.join("bin/pip")).expect("pip");
            assert!(pip.starts_with("#!/bin/sh\n'''exec' \"/new data/"), "{pip}");

            fs::remove_file(env.join("pyvenv.cfg")).expect("rm");
            for broken in [env.as_path(), &dir.path().join("nothing")] {
                assert!(matches!(
                    repair_copy(broken, old, new, &map).expect("repair"),
                    Repair::Unusable(_)
                ));
            }
        }
    }
}
