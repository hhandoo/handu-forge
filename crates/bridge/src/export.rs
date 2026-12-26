//! Files a person exports to a place of their choice: written beside it and
//! moved there whole. A file that is there is replaced only when the person
//! agreed to that one.

use std::io::Write;
use std::path::Path;

use anyhow::{Context, Result};
use hds_file_engine::export::Target;

pub(crate) fn write(dest: &str, overwrite: bool, bytes: &[u8]) -> Result<()> {
    let target = Target::prepare(Path::new(dest), overwrite)?
        .with_context(|| format!("{dest} already exists"))?;
    let mut out = target.writer()?;
    out.write_all(bytes)
        .and_then(|()| out.flush())
        .with_context(|| format!("could not write {dest}"))?;
    // As safe as the disk allows: macOS refuses this on some mounts, where
    // the export must work too.
    let _ = out.get_ref().sync_all();
    target.commit()?;
    Ok(())
}

/// The same with what `make` writes to the new file it is given.
pub(crate) fn write_with(
    dest: &str,
    overwrite: bool,
    make: impl FnOnce(&Path) -> Result<()>,
) -> Result<()> {
    let dir = tempfile::tempdir()?;
    let made = dir.path().join("export");
    make(&made)?;
    write(dest, overwrite, &std::fs::read(&made)?)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn a_file_is_replaced_whole_and_only_when_agreed() {
        let dir = tempfile::tempdir().expect("tmp");
        let file = dir.path().join("out.json");
        let dest = file.display().to_string();
        let text = || std::fs::read_to_string(&file).expect("read");
        write(&dest, false, b"one").expect("new");
        let refused = write(&dest, false, b"two").expect_err("exists");
        assert!(refused.to_string().contains("already exists"), "{refused}");
        assert_eq!(text(), "one");
        let failed = write_with(&dest, true, |p| {
            std::fs::write(p, "half")?;
            anyhow::bail!("no more")
        });
        assert!(failed.is_err());
        assert_eq!(text(), "one", "what failed costs nothing");
        write_with(&dest, true, |p| Ok(std::fs::write(p, "two")?)).expect("agreed to");
        assert_eq!(text(), "two");
        assert_eq!(std::fs::read_dir(dir.path()).expect("ls").count(), 1);
    }
}
