//! A private copy of the bundled Python for an app that runs from an
//! AppImage. Its own Python is in a folder that exists only while the app
//! runs, and has another name at each start, so an environment made from it
//! would break when the app closes. The copy is in
//! `<data>/runtimes/python/<manifest id>`, is as protected as the original
//! ([`Protected`]), and holds exactly what the manifest lists.

use std::fs;
use std::io::ErrorKind;
use std::path::{Path, PathBuf};

use crate::env::bytes_below;
use crate::error::{KernelError, KernelResult};
use crate::integrity::{self, Integrity, MANIFEST, Manifest};
use crate::lock::EnvLock;
use crate::ops::{OpCtx, Phase, Progress, copy_hashed};
use crate::target::Protected;

/// The name the copies are locked under while they are changed.
const COPIES: &str = "copies";

/// A private copy, and who needs it.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct RuntimeCopy {
    pub id: String,
    pub path: PathBuf,
    pub bytes: u64,
    /// The environments made from it, deleted ones included.
    pub used_by: Vec<String>,
}

/// Whether `path` is inside the folder an AppImage is mounted at
/// (`/tmp/.mount_…`).
pub fn is_temporary(path: &Path) -> bool {
    path.components()
        .any(|c| c.as_os_str().to_string_lossy().starts_with(".mount_"))
}

fn manifest(runtime: &Path) -> KernelResult<Manifest> {
    Manifest::read(runtime).ok_or_else(|| {
        KernelError::Unsupported(
            "this build's Python has no list of its files, so it cannot be copied to a lasting \
             place: choose a Python installed on this computer"
                .into(),
        )
    })
}

/// How large a copy of `runtime` is.
pub fn bytes(runtime: &Path) -> KernelResult<u64> {
    Ok(manifest(runtime)?.bytes())
}

/// The copy of `runtime` below `copies`, if there is one that kernels start
/// on: files that were added to it are no reason for another one, unless
/// Python runs them at every start ([`integrity::Damage::blocks_kernels`]).
pub fn existing(runtime: &Path, copies: &Path) -> Option<PathBuf> {
    let id = integrity::id(runtime)?;
    let copy = copies.join(&id);
    let good = match integrity::quick(&copy) {
        Integrity::Ok { id: found } => found == id,
        Integrity::Changed(damage) => {
            !damage.blocks_kernels() && integrity::id(&copy).as_deref() == Some(&id)
        }
        Integrity::NotBundled | Integrity::NoManifest => false,
    };
    good.then_some(copy)
}

/// Copy `runtime` below `copies`, unless it is there. Every file is
/// compared with the manifest while it is copied, and the copy gets its
/// name only when it is complete.
pub fn ensure(runtime: &Path, copies: &Path, ctx: &mut OpCtx) -> KernelResult<PathBuf> {
    if let Some(copy) = existing(runtime, copies) {
        return Ok(copy);
    }
    let manifest = manifest(runtime)?;
    fs::create_dir_all(copies).map_err(|e| KernelError::io(copies, e))?;
    let _lock = lock(copies)?;
    // Someone else may just have made it.
    if let Some(copy) = existing(runtime, copies) {
        return Ok(copy);
    }
    remove_unfinished(copies)?;
    let part = copies.join(format!(".{}.part", manifest.id));
    let copy = copies.join(&manifest.id);
    ctx.phase(Phase::CopyingRuntime);
    let done = fill(runtime, &part, &manifest, ctx).and_then(|()| {
        // A damaged copy makes way: the new one has the same files.
        let old = copies.join(format!(".{}.old.part", manifest.id));
        let damaged = fs::symlink_metadata(&copy).is_ok();
        let _in_use = if damaged {
            Some(lock_one(&copy)?)
        } else {
            None
        };
        if damaged {
            fs::rename(&copy, &old).map_err(|e| KernelError::io(&copy, e))?;
        }
        fs::rename(&part, &copy).map_err(|e| KernelError::io(&copy, e))
    });
    // The unfinished copy, or the damaged one. What cannot be removed now
    // is removed before the next copy.
    let _ = remove_unfinished(copies);
    done.map(|()| copy)
}

fn lock(copies: &Path) -> KernelResult<EnvLock> {
    EnvLock::exclusive(copies, COPIES).map_err(|e| match e {
        KernelError::Busy(_) => KernelError::Busy(
            "the bundled Python is being copied; try again when that has finished.".into(),
        ),
        other => other,
    })
}

/// Hold one copy for its removal or replacement: no kernel runs on it, and
/// no environment is being made from it.
pub(crate) fn lock_one(copy: &Path) -> KernelResult<EnvLock> {
    let (Some(copies), Some(id)) = (copy.parent(), copy.file_name()) else {
        return Err(KernelError::NotFound(copy.display().to_string()));
    };
    EnvLock::exclusive(copies, &id.to_string_lossy()).map_err(|e| match e {
        KernelError::Busy(_) => KernelError::Busy(
            "this copy of Python is in use. Stop the kernels that run on it and try again.".into(),
        ),
        other => other,
    })
}

/// Delete `.….part` folders. The lock is held, so nobody works on them.
fn remove_unfinished(copies: &Path) -> KernelResult<()> {
    let entries = fs::read_dir(copies).map_err(|e| KernelError::io(copies, e))?;
    for entry in entries.flatten() {
        let name = entry.file_name().to_string_lossy().into_owned();
        let is_dir = entry.file_type().is_ok_and(|t| t.is_dir());
        if is_dir && name.starts_with('.') && name.ends_with(".part") {
            fs::remove_dir_all(entry.path()).map_err(|e| KernelError::io(entry.path(), e))?;
        }
    }
    Ok(())
}

fn fill(from: &Path, to: &Path, manifest: &Manifest, ctx: &mut OpCtx) -> KernelResult<()> {
    let total = manifest.bytes();
    let mut done = 0;
    let folder = |path: &Path| {
        let parent = path.parent().unwrap_or(to);
        fs::create_dir_all(parent).map_err(|e| KernelError::io(parent, e))
    };
    fs::create_dir(to).map_err(|e| KernelError::io(to, e))?;
    // The manifest's paths are plain names below the folder; reading it
    // made sure of that.
    for (rel, (_, sha)) in &manifest.files {
        ctx.check()?;
        let (source, target) = (from.join(rel), to.join(rel));
        folder(&target)?;
        let cancel = ctx.cancel.clone();
        let copied = copy_hashed(&source, &target, &cancel, &mut |n| {
            done += n;
            ctx.report(Progress::Item {
                name: String::new(),
                done,
                total: Some(total),
            });
        })?;
        if copied != *sha {
            return Err(damaged(rel));
        }
        seal(&source, &target)?;
    }
    for (rel, target) in &manifest.links {
        let path = to.join(rel);
        folder(&path)?;
        link(target, &path).map_err(|e| KernelError::io(&path, e))?;
    }
    let cancel = ctx.cancel.clone();
    let (source, target) = (from.join(MANIFEST), to.join(MANIFEST));
    copy_hashed(&source, &target, &cancel, &mut |_| {})?;
    seal(&source, &target)?;
    // Names, sizes and links once more, as they are on the disk now.
    match integrity::quick(to) {
        Integrity::Ok { id } if id == manifest.id => Ok(()),
        _ => Err(damaged("a file")),
    }
}

fn damaged(what: &str) -> KernelError {
    KernelError::Python(format!(
        "the bundled Python is damaged ({what} is changed). Reinstall handuFORGE, or choose \
         another Python"
    ))
}

/// Give the copy the original's time, and make it read-only.
fn seal(source: &Path, target: &Path) -> KernelResult<()> {
    let fail = |e| KernelError::io(target, e);
    let meta = fs::metadata(source).map_err(|e| KernelError::io(source, e))?;
    let file = fs::OpenOptions::new()
        .write(true)
        .open(target)
        .map_err(fail)?;
    if let Ok(time) = meta.modified() {
        file.set_modified(time).map_err(fail)?;
    }
    #[cfg(unix)]
    let permissions = {
        use std::os::unix::fs::PermissionsExt;
        let run = meta.permissions().mode() & 0o111 != 0;
        fs::Permissions::from_mode(if run { 0o555 } else { 0o444 })
    };
    #[cfg(not(unix))]
    let permissions = {
        let mut p = meta.permissions();
        p.set_readonly(true);
        p
    };
    file.set_permissions(permissions).map_err(fail)
}

#[cfg(unix)]
fn link(to: &str, path: &Path) -> std::io::Result<()> {
    std::os::unix::fs::symlink(to, path)
}

/// AppImages are for Linux only.
#[cfg(not(unix))]
fn link(_to: &str, _path: &Path) -> std::io::Result<()> {
    Err(ErrorKind::Unsupported.into())
}

/// The copies below `copies`. `environments` are the names and folders of
/// everything that may have been made from one.
pub(crate) fn list(
    copies: &Path,
    environments: &[(String, PathBuf)],
    protected: &Protected,
) -> KernelResult<Vec<RuntimeCopy>> {
    let entries = match fs::read_dir(copies) {
        Ok(e) => e,
        Err(e) if e.kind() == ErrorKind::NotFound => return Ok(Vec::new()),
        Err(e) => return Err(KernelError::io(copies, e)),
    };
    let mut out = Vec::new();
    for entry in entries {
        let entry = entry.map_err(|e| KernelError::io(copies, e))?;
        let id = entry.file_name().to_string_lossy().into_owned();
        if id.starts_with('.') || !entry.file_type().is_ok_and(|t| t.is_dir()) {
            continue;
        }
        let path = entry.path();
        let real = crate::target::real_path(&path);
        let needs = |env: &Path| {
            protected.runtime_of(&crate::python::interpreter_in(env)) == Some(real.clone())
                || crate::target::venv_home(&env.join("pyvenv.cfg"))
                    .is_some_and(|home| crate::target::real_path(&home).starts_with(&real))
        };
        out.push(RuntimeCopy {
            bytes: bytes_below(&path),
            used_by: environments
                .iter()
                .filter(|(_, env)| needs(env))
                .map(|(name, _)| name.clone())
                .collect(),
            id,
            path,
        });
    }
    out.sort_by(|a, b| a.id.cmp(&b.id));
    Ok(out)
}

pub(crate) fn remove(copy: &RuntimeCopy) -> KernelResult<()> {
    let copies = copy.path.parent().unwrap_or(&copy.path);
    let _lock = lock(copies)?;
    // Away under its name first: half a copy is never taken for one.
    let part = copies.join(format!(".{}.part", copy.id));
    fs::rename(&copy.path, &part).map_err(|e| KernelError::io(&copy.path, e))?;
    remove_unfinished(copies)
}

#[cfg(all(test, unix))]
mod tests {
    use super::*;
    use crate::process::CancelToken;
    use sha2::{Digest, Sha256};
    use std::os::unix::fs::{PermissionsExt, symlink};

    /// A small runtime with a manifest, as the packager makes.
    fn runtime(dir: &Path) -> String {
        let files = [("bin/python3.12", "#!/bin/sh\n"), ("lib/a.py", "x = 1\n")];
        let mut lines = String::new();
        let mut list = serde_json::Map::new();
        for (rel, text) in files {
            let path = dir.join(rel);
            fs::create_dir_all(path.parent().expect("parent")).expect("dir");
            fs::write(&path, text).expect("write");
            let sha = hex::encode(Sha256::digest(text));
            lines.push_str(&format!("file\t{rel}\t{}\t{sha}\n", text.len()));
            list.insert(rel.into(), serde_json::json!([text.len(), sha]));
        }
        fs::set_permissions(
            dir.join("bin/python3.12"),
            fs::Permissions::from_mode(0o755),
        )
        .expect("mode");
        symlink("python3.12", dir.join("bin/python3")).expect("link");
        lines.push_str("link\tbin/python3\tpython3.12\n");
        let id = hex::encode(Sha256::digest(&lines));
        let manifest = serde_json::json!({
            "schema": 1, "id": id, "python": "3.12.1", "platform": "test",
            "files": list, "links": {"bin/python3": "python3.12"},
        });
        fs::write(dir.join(MANIFEST), manifest.to_string()).expect("manifest");
        id
    }

    #[test]
    fn a_copy_is_complete_read_only_and_made_once() {
        let dir = tempfile::tempdir().expect("tempdir");
        let from = dir.path().join(".mount_x/python");
        assert!(is_temporary(&from) && !is_temporary(dir.path()));
        let id = runtime(&from);
        let copies = dir.path().join("runtimes/python");
        assert_eq!(existing(&from, &copies), None);
        // What a copy that was cut short left.
        fs::create_dir_all(copies.join(".old.part/bin")).expect("part");
        let mut seen = Vec::new();
        let copy = {
            let mut ctx = OpCtx::new(CancelToken::new(), |p| seen.push(p));
            ensure(&from, &copies, &mut ctx).expect("copy")
        };
        assert_eq!(copy, copies.join(&id));
        assert_eq!(seen.first(), Some(&Progress::Phase(Phase::CopyingRuntime)));
        let total = bytes(&from).expect("bytes");
        assert!(matches!(seen.last(), Some(Progress::Item { done, .. }) if *done == total));
        let mode = |p: &str| {
            let m = fs::symlink_metadata(copy.join(p)).expect("stat");
            m.permissions().mode() & 0o777
        };
        assert_eq!((mode("bin/python3.12"), mode("lib/a.py")), (0o555, 0o444));
        assert_eq!(
            integrity::full(&copy, &CancelToken::new(), &mut |_, _| {}).expect("full"),
            Integrity::Ok { id: id.clone() }
        );
        assert!(!copies.join(".old.part").exists());

        // The second time there is nothing to copy, even without the source.
        let mut count = 0;
        ensure(
            &from,
            &copies,
            &mut OpCtx::new(CancelToken::new(), |_| count += 1),
        )
        .expect("there");
        assert_eq!(count, 0);

        // A damaged copy is replaced.
        fs::remove_file(copy.join("lib/a.py")).expect("damage");
        assert_eq!(existing(&from, &copies), None);
        ensure(&from, &copies, &mut OpCtx::default()).expect("again");
        assert!(copy.join("lib/a.py").is_file());
        let parts = fs::read_dir(&copies).expect("dir").flatten();
        assert_eq!(
            parts
                .filter(|e| e.file_name().to_string_lossy().ends_with(".part"))
                .count(),
            0
        );
    }

    /// Files that were added and that Python does not run by itself do no
    /// harm: kernels start on such a copy, so it is also good for
    /// environments.
    #[test]
    fn a_copy_with_harmless_added_files_is_used() {
        let dir = tempfile::tempdir().expect("tempdir");
        let from = dir.path().join("python");
        let copies = dir.path().join("copies");
        runtime(&from);
        let copy = ensure(&from, &copies, &mut OpCtx::default()).expect("copy");
        fs::write(copy.join("lib/a.pyc"), "x").expect("add");
        assert_eq!(existing(&from, &copies), Some(copy.clone()));
        let mut count = 0;
        let mut ctx = OpCtx::new(CancelToken::new(), |_| count += 1);
        ensure(&from, &copies, &mut ctx).expect("there");
        drop(ctx);
        assert_eq!(count, 0, "nothing is copied");
        assert!(copy.join("lib/a.pyc").is_file());

        // One that Python runs at every start is not harmless.
        fs::write(copy.join("lib/sitecustomize.py"), "x").expect("add");
        assert_eq!(existing(&from, &copies), None);
        ensure(&from, &copies, &mut OpCtx::default()).expect("again");
        assert!(!copy.join("lib/sitecustomize.py").exists());

        // Nor is a whole runtime of another version under this name.
        let other = dir.path().join("other");
        runtime(&other);
        let text = fs::read_to_string(other.join(MANIFEST)).expect("manifest");
        let mut json: serde_json::Value = serde_json::from_str(&text).expect("json");
        json["links"] = serde_json::json!({});
        fs::remove_file(other.join("bin/python3")).expect("rm");
        let mut lines = String::new();
        for (rel, entry) in json["files"].as_object().expect("files") {
            let sha = entry[1].as_str().expect("sha");
            lines.push_str(&format!("file\t{rel}\t{}\t{sha}\n", entry[0]));
        }
        json["id"] = hex::encode(Sha256::digest(lines)).into();
        fs::write(other.join(MANIFEST), json.to_string()).expect("manifest");
        assert!(matches!(integrity::quick(&other), Integrity::Ok { .. }));
        fs::remove_dir_all(&copy).expect("rm");
        fs::rename(&other, &copy).expect("in its place");
        assert_eq!(existing(&from, &copies), None);
    }

    /// A kernel locks the copy it runs on also when the folder of the locks
    /// is not there, say after the data was moved.
    #[test]
    fn a_kernel_locks_its_copy_without_the_folder_of_the_locks() {
        let dir = tempfile::tempdir().expect("tempdir");
        let from = dir.path().join("python");
        let copies = dir.path().join("copies");
        runtime(&from);
        let copy = ensure(&from, &copies, &mut OpCtx::default()).expect("copy");
        fs::remove_dir_all(copies.join(crate::lock::LOCKS)).expect("rm");
        let lease = crate::lock::for_kernel(&copy.join("bin/python3")).expect("lock");
        assert!(lease.is_some());
        let e = lock_one(&copy).expect_err("in use");
        assert!(e.to_string().contains("in use"), "{e}");
        drop(lease);
        lock_one(&copy).expect("free");

        // The installed runtime itself is no copy, and nothing is made
        // beside it.
        let lease = crate::lock::for_kernel(&from.join("bin/python3")).expect("no lock");
        assert!(lease.is_none());
        assert!(!dir.path().join(crate::lock::LOCKS).exists());
    }

    #[test]
    fn a_damaged_or_unlisted_runtime_is_not_copied() {
        let dir = tempfile::tempdir().expect("tempdir");
        let from = dir.path().join("python");
        let copies = dir.path().join("copies");
        runtime(&from);
        let cancel = CancelToken::new();
        cancel.cancel();
        let e = ensure(&from, &copies, &mut OpCtx::new(cancel, |_| {})).expect_err("cancelled");
        assert!(matches!(e, KernelError::Cancelled), "{e:?}");
        fs::write(from.join("lib/a.py"), "x = 2\n").expect("change");
        let e = ensure(&from, &copies, &mut OpCtx::default()).expect_err("damaged");
        assert!(e.to_string().contains("lib/a.py is changed"), "{e}");
        let left: Vec<_> = fs::read_dir(&copies)
            .expect("dir")
            .flatten()
            .map(|e| e.file_name())
            .filter(|n| n != crate::lock::LOCKS)
            .collect();
        assert!(left.is_empty(), "{left:?}");
        fs::remove_file(from.join(MANIFEST)).expect("rm");
        let e = ensure(&from, &copies, &mut OpCtx::default()).expect_err("no manifest");
        assert!(matches!(e, KernelError::Unsupported(_)), "{e:?}");
    }
}
