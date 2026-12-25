//! Shared helpers for connectors.

use crate::{CancelHandle, ConnectorResult, DescribedTable};
use hds_file_engine::cells::MAX_CELL_CHARS;
use std::sync::Arc;
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::mpsc::{self, RecvTimeoutError};
use std::thread::JoinHandle;
use std::time::Duration;

/// Cancels a query through its cancel handle when a deadline passes.
pub(crate) struct Watchdog {
    done: mpsc::Sender<()>,
    fired: Arc<AtomicBool>,
    thread: Option<JoinHandle<()>>,
}

impl Watchdog {
    pub(crate) fn start(handle: Arc<dyn CancelHandle>, after: Duration) -> Self {
        let (tx, rx) = mpsc::channel::<()>();
        let fired = Arc::new(AtomicBool::new(false));
        let flag = fired.clone();
        let thread = std::thread::Builder::new()
            .name("hds-query-timeout".into())
            .spawn(move || {
                if let Err(RecvTimeoutError::Timeout) = rx.recv_timeout(after) {
                    flag.store(true, Ordering::SeqCst);
                    if let Err(e) = handle.cancel() {
                        tracing::warn!(error = %e, "query timeout: cancel request failed");
                    }
                }
            })
            .ok();
        Self {
            done: tx,
            fired,
            thread,
        }
    }

    /// Stop the watchdog; returns whether it cancelled the query.
    pub(crate) fn finish(mut self) -> bool {
        let _ = self.done.send(());
        if let Some(t) = self.thread.take() {
            let _ = t.join();
        }
        self.fired.load(Ordering::SeqCst)
    }
}

/// How many tables one set of metadata queries reads.
const DESCRIBE_BATCH: usize = 500;

/// [`crate::Connector::describe_many`] over `read`, which describes the
/// tables it is given with one set of queries. When those fail for a reason
/// that may lie with one table, each table of the batch is read alone, so
/// the others are still described.
pub(crate) fn describe_in_batches(
    names: &[String],
    mut read: impl FnMut(&[String]) -> ConnectorResult<Vec<DescribedTable>>,
) -> ConnectorResult<Vec<DescribedTable>> {
    let mut out = Vec::with_capacity(names.len());
    for batch in names.chunks(DESCRIBE_BATCH) {
        match read(batch) {
            Ok(tables) => out.extend(tables),
            Err(e) if e.stops_everything() => return Err(e),
            Err(e) => {
                tracing::debug!(error = %e, tables = batch.len(), "reading tables one by one");
                for name in batch {
                    match read(std::slice::from_ref(name)) {
                        Ok(tables) => out.extend(tables),
                        Err(e) if e.stops_everything() => return Err(e),
                        Err(e) => out.push(DescribedTable {
                            name: name.clone(),
                            result: Err(e),
                        }),
                    }
                }
            }
        }
    }
    Ok(out)
}

/// `ON UPDATE …/ON DELETE …` for actions other than the default.
pub(crate) fn fk_actions(on_update: Option<&str>, on_delete: Option<&str>) -> String {
    let mut parts = Vec::new();
    if let Some(a) = on_update.filter(|a| !a.eq_ignore_ascii_case("NO ACTION")) {
        parts.push(format!("ON UPDATE {a}"));
    }
    if let Some(a) = on_delete.filter(|a| !a.eq_ignore_ascii_case("NO ACTION")) {
        parts.push(format!("ON DELETE {a}"));
    }
    parts.join(" ")
}

/// Truncate overly long cell text for display.
pub(crate) fn cell(mut s: String) -> String {
    if s.len() > MAX_CELL_CHARS {
        let mut cut = MAX_CELL_CHARS;
        while !s.is_char_boundary(cut) {
            cut -= 1;
        }
        s.truncate(cut);
        s.push('…');
    }
    s
}

/// Display bytes as text when they are valid UTF-8, otherwise as a hex prefix.
pub(crate) fn bytes_cell(b: &[u8]) -> String {
    match std::str::from_utf8(b) {
        Ok(s) => cell(s.to_string()),
        Err(_) => {
            let shown: String = b.iter().take(32).map(|x| format!("{x:02x}")).collect();
            let more = if b.len() > 32 { "…" } else { "" };
            format!("\\x{shown}{more} ({} bytes)", b.len())
        }
    }
}

/// Bytes as streamed and exported: the text when it is valid UTF-8,
/// otherwise every byte as hex (`\x…`). Never shortened.
pub(crate) fn bytes_exact(b: &[u8]) -> String {
    match std::str::from_utf8(b) {
        Ok(s) => s.to_string(),
        Err(_) => {
            let mut out = String::with_capacity(2 + b.len() * 2);
            out.push_str("\\x");
            for x in b {
                out.push_str(&format!("{x:02x}"));
            }
            out
        }
    }
}

/// Quote a MySQL identifier.
pub(crate) fn quote_mysql_ident(name: &str) -> String {
    format!("`{}`", name.replace('`', "``"))
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::{ConnectorError, TableDetails};
    use std::sync::atomic::AtomicUsize;

    struct Count(AtomicUsize);
    impl CancelHandle for Count {
        fn cancel(&self) -> ConnectorResult<()> {
            self.0.fetch_add(1, Ordering::SeqCst);
            Ok(())
        }
    }

    #[test]
    fn watchdog_fires_only_after_deadline() {
        let c = Arc::new(Count(AtomicUsize::new(0)));
        let w = Watchdog::start(c.clone(), Duration::from_secs(30));
        assert!(!w.finish());
        assert_eq!(c.0.load(Ordering::SeqCst), 0);
        let w = Watchdog::start(c.clone(), Duration::from_millis(10));
        std::thread::sleep(Duration::from_millis(80));
        assert!(w.finish());
        assert_eq!(c.0.load(Ordering::SeqCst), 1);
    }

    fn found(name: &str) -> DescribedTable {
        DescribedTable {
            name: name.into(),
            result: Ok(TableDetails::default()),
        }
    }

    #[test]
    fn one_unreadable_table_does_not_hide_the_others() {
        let names: Vec<String> = (0..DESCRIBE_BATCH + 3).map(|i| format!("t{i}")).collect();
        let mut calls = 0;
        let out = describe_in_batches(&names, |batch| {
            calls += 1;
            if batch.iter().any(|n| n == "t7") {
                return Err(ConnectorError::Query("denied".into()));
            }
            Ok(batch.iter().map(|n| found(n)).collect())
        })
        .expect("described");
        // The first batch, its tables one by one, and the second batch.
        assert_eq!(calls, 1 + DESCRIBE_BATCH + 1);
        assert!(out.iter().map(|t| &t.name).eq(&names), "order kept");
        let failed: Vec<&str> = out
            .iter()
            .filter(|t| t.result.is_err())
            .map(|t| t.name.as_str())
            .collect();
        assert_eq!(failed, ["t7"]);
    }

    #[test]
    fn a_lost_connection_or_a_cancel_ends_describing() {
        let names = vec!["a".to_string(), "b".into(), "c".into()];
        for stop in [
            || ConnectorError::Cancelled,
            || ConnectorError::Timeout(3),
            || ConnectorError::Disconnected("gone".into()),
        ] {
            let mut calls = 0;
            let result = describe_in_batches(&names, |_| {
                calls += 1;
                Err(stop())
            });
            assert!(result.is_err());
            assert_eq!(calls, 1);
            // Also while the tables are read one by one.
            let mut calls = 0;
            let result = describe_in_batches(&names, |batch| {
                calls += 1;
                match batch {
                    [one] if one == "b" => Err(stop()),
                    [one] => Ok(vec![found(one)]),
                    _ => Err(ConnectorError::Query("one of them".into())),
                }
            });
            assert!(result.is_err());
            assert_eq!(calls, 3);
        }
    }

    #[test]
    fn binary_cells_are_hex() {
        assert_eq!(bytes_cell(b"abc"), "abc");
        assert_eq!(bytes_cell(&[0xff, 0x00]), "\\xff00 (2 bytes)");
        assert_eq!(quote_mysql_ident("a`b"), "`a``b`");
    }
}
