//! Places where tests end the process, make a step fail or change
//! something. Outside this crate's own tests there is nothing here.

use crate::error::Result;

#[cfg(not(all(test, unix)))]
#[inline(always)]
pub(crate) fn point(_: &str) -> Result<()> {
    Ok(())
}

#[cfg(all(test, unix))]
pub(crate) use hooks::{KILL_AT, on, point};

#[cfg(all(test, unix))]
mod hooks {
    use std::cell::{Cell, RefCell};

    use super::Result;

    /// `place`, or `place:3` for the third time it is reached.
    pub(crate) const KILL_AT: &str = "HDS_RELOCATE_KILL_AT";

    type Hook = Box<dyn FnMut(&str) -> Result<()>>;

    thread_local! {
        static HOOK: RefCell<Option<Hook>> = const { RefCell::new(None) };
        static TIMES: Cell<u32> = const { Cell::new(0) };
    }

    pub(crate) struct Hooked;

    impl Drop for Hooked {
        fn drop(&mut self) {
            HOOK.with(|h| h.borrow_mut().take());
        }
    }

    /// Call `hook` at every place on this thread, until the result is
    /// dropped.
    pub(crate) fn on(hook: impl FnMut(&str) -> Result<()> + 'static) -> Hooked {
        HOOK.with(|h| *h.borrow_mut() = Some(Box::new(hook)));
        Hooked
    }

    pub(crate) fn point(name: &str) -> Result<()> {
        if let Ok(kill) = std::env::var(KILL_AT) {
            let (place, time) = kill.split_once(':').unwrap_or((&kill, "1"));
            if place == name {
                TIMES.set(TIMES.get() + 1);
                if time.parse() == Ok(TIMES.get()) {
                    // As `kill -9`: nothing is tidied up.
                    std::process::abort();
                }
            }
        }
        HOOK.with(|h| h.borrow_mut().as_mut().map_or(Ok(()), |hook| hook(name)))
    }
}
