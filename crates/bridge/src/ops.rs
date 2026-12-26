//! Long operations that the app can cancel. The app chooses a number for
//! each, and uses no number twice: it can then cancel one whose first event
//! it has not seen yet.

use std::collections::{BTreeMap, VecDeque};
use std::time::{Duration, Instant};

use anyhow::{ensure, Result};
use hds_kernel::CancelToken;
use parking_lot::Mutex;

/// Cancels that arrive before their operation are kept for it. More than
/// this many are of operations that ended.
const TOO_EARLY: usize = 32;

pub(crate) struct Ops(Mutex<Known>);

struct Known {
    running: BTreeMap<i64, CancelToken>,
    too_early: VecDeque<i64>,
}

/// Forgets the operation when it ends, however that is.
pub(crate) struct RunningOp {
    ops: &'static Ops,
    op: i64,
}

impl Drop for RunningOp {
    fn drop(&mut self) {
        self.ops.0.lock().running.remove(&self.op);
    }
}

impl Ops {
    pub(crate) const fn new() -> Self {
        Self(Mutex::new(Known {
            running: BTreeMap::new(),
            too_early: VecDeque::new(),
        }))
    }

    /// The token is cancelled already if the cancel was faster.
    pub(crate) fn begin(&'static self, op: i64) -> Result<(CancelToken, RunningOp)> {
        let token = CancelToken::new();
        let mut known = self.0.lock();
        ensure!(
            !known.running.contains_key(&op),
            "operation {op} runs already"
        );
        if let Some(i) = known.too_early.iter().position(|o| *o == op) {
            known.too_early.remove(i);
            token.cancel();
        }
        known.running.insert(op, token.clone());
        drop(known);
        Ok((token, RunningOp { ops: self, op }))
    }

    pub(crate) fn cancel(&self, op: i64) {
        let mut known = self.0.lock();
        if let Some(token) = known.running.get(&op) {
            token.cancel();
            return;
        }
        known.too_early.push_back(op);
        if known.too_early.len() > TOO_EARLY {
            known.too_early.pop_front();
        }
    }

    /// Cancel all and wait for them to end. False when one still runs.
    pub(crate) fn stop(&self, limit: Duration) -> bool {
        let began = Instant::now();
        self.0.lock().running.values().for_each(CancelToken::cancel);
        loop {
            if self.0.lock().running.is_empty() {
                return true;
            }
            if began.elapsed() >= limit {
                return false;
            }
            std::thread::sleep(Duration::from_millis(50));
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn a_cancel_reaches_its_operation_before_and_while_it_runs() {
        static OPS: Ops = Ops::new();
        OPS.cancel(1);
        let (early, one) = OPS.begin(1).expect("begin");
        assert!(early.is_cancelled());
        assert!(OPS.begin(1).is_err(), "the number is taken");
        let (token, two) = OPS.begin(2).expect("begin");
        assert!(!token.is_cancelled());
        OPS.cancel(2);
        assert!(token.is_cancelled());
        drop(one);
        assert!(!OPS.begin(1).expect("again").0.is_cancelled());

        assert!(!OPS.stop(Duration::ZERO), "one still runs");
        drop(two);
        assert!(OPS.stop(Duration::ZERO));
        // Those of operations that ended do not pile up.
        for op in 10..100 {
            OPS.cancel(op);
        }
        assert_eq!(OPS.0.lock().too_early.len(), TOO_EARLY);
    }
}
