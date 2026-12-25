//! What the engine is doing while it starts, for the splash and the local
//! log. Only recording: [`crate::state::init`] says which step begins.

use parking_lot::Mutex;
use std::time::{Duration, Instant};

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Stage {
    /// `init_engine` was not called yet.
    Idle,
    Folders,
    Logging,
    Metadata,
    Settings,
    Ready,
    Failed,
}

impl Stage {
    pub const fn name(self) -> &'static str {
        match self {
            Stage::Idle => "idle",
            Stage::Folders => "folders",
            Stage::Logging => "logging",
            Stage::Metadata => "metadata",
            Stage::Settings => "settings",
            Stage::Ready => "ready",
            Stage::Failed => "failed",
        }
    }

    /// Nothing is timed in these.
    const fn is_rest(self) -> bool {
        matches!(self, Stage::Idle | Stage::Ready | Stage::Failed)
    }
}

pub struct Progress {
    pub stage: Stage,
    /// Since start-up began; stands still once it ended.
    pub elapsed: Duration,
}

struct Recorder {
    stage: Stage,
    began: Option<Instant>,
    /// When the present stage began.
    since: Option<Instant>,
    /// Between `began` and the end.
    total: Option<Duration>,
    finished: Vec<(Stage, Duration)>,
}

impl Recorder {
    const fn new() -> Self {
        Self {
            stage: Stage::Idle,
            began: None,
            since: None,
            total: None,
            finished: Vec::new(),
        }
    }

    fn enter(&mut self, stage: Stage, now: Instant) {
        // Another attempt after one that ended.
        if self.stage.is_rest() && !stage.is_rest() {
            *self = Self {
                began: Some(now),
                ..Self::new()
            };
        }
        if let Some(since) = self.since.take() {
            self.finished.push((self.stage, now - since));
        }
        self.stage = stage;
        if stage.is_rest() {
            self.total = self.began.map(|b| now - b);
        } else {
            self.since = Some(now);
        }
    }

    fn progress(&self, now: Instant) -> Progress {
        Progress {
            stage: self.stage,
            elapsed: self
                .total
                .or_else(|| self.began.map(|b| now - b))
                .unwrap_or_default(),
        }
    }
}

/// Locked only to copy small values: the app polls [`progress`] from its
/// drawing thread.
static RECORDER: Mutex<Recorder> = Mutex::new(Recorder::new());

/// `stage` begins, and the one before it is over. The first stage of another
/// attempt starts the record again.
pub fn enter(stage: Stage) {
    RECORDER.lock().enter(stage, Instant::now());
}

pub fn progress() -> Progress {
    RECORDER.lock().progress(Instant::now())
}

/// How long each stage took, in order. After a failure the last one is the
/// stage that failed.
pub fn finished() -> Vec<(Stage, Duration)> {
    RECORDER.lock().finished.clone()
}

#[cfg(test)]
mod tests {
    use super::*;

    const MS: Duration = Duration::from_millis(1);

    #[test]
    fn stages_are_timed_in_order_and_time_stops_at_the_end() {
        let t = Instant::now();
        let mut r = Recorder::new();
        assert_eq!(r.progress(t).stage, Stage::Idle);
        assert_eq!(r.progress(t + MS).elapsed, Duration::ZERO);

        r.enter(Stage::Folders, t);
        r.enter(Stage::Logging, t + 2 * MS);
        // Readable while a stage runs.
        let p = r.progress(t + 5 * MS);
        assert_eq!((p.stage, p.elapsed), (Stage::Logging, 5 * MS));
        r.enter(Stage::Metadata, t + 6 * MS);
        r.enter(Stage::Ready, t + 10 * MS);
        assert_eq!(
            r.finished,
            [
                (Stage::Folders, 2 * MS),
                (Stage::Logging, 4 * MS),
                (Stage::Metadata, 4 * MS)
            ]
        );
        let p = r.progress(t + 99 * MS);
        assert_eq!((p.stage, p.elapsed), (Stage::Ready, 10 * MS));
    }

    #[test]
    fn a_failure_keeps_the_stage_it_came_from_until_the_next_attempt() {
        let t = Instant::now();
        let mut r = Recorder::new();
        r.enter(Stage::Folders, t);
        r.enter(Stage::Metadata, t + MS);
        r.enter(Stage::Failed, t + 3 * MS);
        assert_eq!(r.progress(t + 9 * MS).stage, Stage::Failed);
        assert_eq!(r.finished.last(), Some(&(Stage::Metadata, 2 * MS)));

        r.enter(Stage::Folders, t + 20 * MS);
        assert!(r.finished.is_empty(), "a retry starts the record again");
        let p = r.progress(t + 21 * MS);
        assert_eq!((p.stage, p.elapsed), (Stage::Folders, MS));
    }
}
