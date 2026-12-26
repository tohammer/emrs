//! Runtime state shared by all instances of one module: the pool, the
//! outbound FIFO with its wake-up, and the instance table.

use super::cancel::CancelToken;
use super::instance::{AnyActor, State};
use super::pool::Pool;
use super::reply::StreamState;
use crate::error::Error;
use crate::payload::{Payload, drop_contained};
use std::collections::{HashMap, VecDeque};
use std::sync::atomic::{AtomicBool, AtomicU64, Ordering};
use std::sync::{Arc, Condvar, Mutex};
use std::time::{Duration, Instant};

/// How long an idle pool worker lives.
const IDLE_TIMEOUT: Duration = Duration::from_secs(10);

/// Severity of a line in `*emrs-log*`.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Level {
    Debug,
    Info,
    Warn,
    Error,
}

impl Level {
    pub(crate) fn as_str(self) -> &'static str {
        match self {
            Level::Debug => "debug",
            Level::Info => "info",
            Level::Warn => "warn",
            Level::Error => "error",
        }
    }
}

/// How a stream ended on the Rust side.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum StreamEnd {
    Done,
    Failed,
}

/// One record handed to the Emacs side by a drain.
pub(crate) enum Delivery {
    Event {
        instance: u64,
        payload: Box<dyn Payload>,
    },
    Reply {
        instance: u64,
        call: u64,
        payload: Box<dyn Payload>,
    },
    Error {
        instance: u64,
        call: u64,
        error: Error,
    },
    Item {
        instance: u64,
        call: u64,
        payload: Box<dyn Payload>,
        /// Backpressure accounting; `None` for an item that is not counted.
        stream: Option<Arc<StreamState>>,
        /// Set when the call is cancelled; `take` then discards the item.
        /// Stopping the instance does not set it, so the items of a stream
        /// that already finished still reach Emacs.
        discard: Arc<AtomicBool>,
        /// The call's token, cancelled if the item cannot be encoded.
        token: CancelToken,
    },
    End {
        instance: u64,
        call: u64,
        status: StreamEnd,
        error: Option<Error>,
    },
    State {
        instance: u64,
        state: State,
        error: Option<Error>,
    },
    Log {
        level: Level,
        message: String,
    },
}

pub(crate) struct Core {
    pub(crate) pool: Pool,
    out: Mutex<VecDeque<Delivery>>,
    wake_pending: AtomicBool,
    waker: Box<dyn Fn() + Send + Sync>,
    instances: Mutex<HashMap<u64, Arc<dyn AnyActor>>>,
    instances_changed: Condvar,
    next_id: AtomicU64,
}

impl Core {
    /// `waker` is called, from any thread, when the outbound queue goes from
    /// "nothing announced" to "something to drain".
    pub(crate) fn new(name: &str, waker: impl Fn() + Send + Sync + 'static) -> Arc<Core> {
        Arc::new(Core {
            pool: Pool::new(name, IDLE_TIMEOUT),
            out: Mutex::new(VecDeque::new()),
            wake_pending: AtomicBool::new(false),
            waker: Box::new(waker),
            instances: Mutex::new(HashMap::new()),
            instances_changed: Condvar::new(),
            next_id: AtomicU64::new(1),
        })
    }

    fn wake(&self) {
        if !self.wake_pending.swap(true, Ordering::SeqCst) {
            (self.waker)();
        }
    }

    pub(crate) fn push(&self, delivery: Delivery) {
        self.out.lock().unwrap().push_back(delivery);
        self.wake();
    }

    pub(crate) fn log(&self, level: Level, message: impl Into<String>) {
        self.push(Delivery::Log { level, message: message.into() });
    }

    /// Remove up to `max` deliveries in order. Items of cancelled calls are
    /// dropped and do not count. Re-arms the wake-up if deliveries remain.
    ///
    /// The items keep their slots in the capacity of their streams. Finish
    /// with `release` once they are used, or with `put_back` if they are not.
    pub(crate) fn fetch(&self, max: usize) -> Vec<Delivery> {
        self.wake_pending.store(false, Ordering::SeqCst);
        let mut taken = Vec::new();
        let mut discarded = Vec::new();
        let mut out = self.out.lock().unwrap();
        while taken.len() < max {
            let Some(delivery) = out.pop_front() else { break };
            if let Delivery::Item { stream, discard, .. } = &delivery {
                if discard.load(Ordering::SeqCst) {
                    if let Some(stream) = stream {
                        stream.release();
                    }
                    discarded.push(delivery);
                    continue;
                }
            }
            taken.push(delivery);
        }
        let more = !out.is_empty();
        drop(out);
        self.dispose(discarded);
        if more {
            self.wake();
        }
        taken
    }

    /// Free the slots that fetched items hold in their streams, so that the
    /// producers can go on.
    pub(crate) fn release(&self, deliveries: &[Delivery]) {
        for delivery in deliveries {
            if let Delivery::Item { stream: Some(stream), .. } = delivery {
                stream.release();
            }
        }
    }

    /// Fetch and release in one step.
    pub(crate) fn take(&self, max: usize) -> Vec<Delivery> {
        let taken = self.fetch(max);
        self.release(&taken);
        taken
    }

    /// Return fetched deliveries to the front of the queue, in their order,
    /// and announce them again.
    pub(crate) fn put_back(&self, deliveries: Vec<Delivery>) {
        if deliveries.is_empty() {
            return;
        }
        let mut out = self.out.lock().unwrap();
        for delivery in deliveries.into_iter().rev() {
            out.push_front(delivery);
        }
        drop(out);
        self.wake();
    }

    /// Drop deliveries. Their payloads are values of the module author: each
    /// is dropped on its own, so that a panic in one `Drop` neither escapes
    /// nor meets a second one, and never while a lock of the runtime is held,
    /// because a `Drop` may use the runtime.
    pub(crate) fn dispose(&self, deliveries: Vec<Delivery>) {
        let panics = deliveries.into_iter().map(drop_contained).filter(|ok| !ok).count();
        if panics > 0 {
            self.log(Level::Error, format!("panic while dropping {panics} delivered value(s)"));
        }
    }

    pub(crate) fn next_id(&self) -> u64 {
        self.next_id.fetch_add(1, Ordering::SeqCst)
    }

    pub(crate) fn register(&self, id: u64, actor: Arc<dyn AnyActor>) {
        self.instances.lock().unwrap().insert(id, actor);
    }

    pub(crate) fn unregister(&self, id: u64) {
        let removed = self.instances.lock().unwrap().remove(&id);
        self.instances_changed.notify_all();
        drop(removed);
    }

    pub(crate) fn get(&self, id: u64) -> Option<Arc<dyn AnyActor>> {
        self.instances.lock().unwrap().get(&id).cloned()
    }

    /// Ask every instance to stop and wait up to `timeout` until all have
    /// terminated. Returns true if none is left.
    pub(crate) fn shutdown(&self, timeout: Duration) -> bool {
        let actors: Vec<Arc<dyn AnyActor>> = self.instances.lock().unwrap().values().cloned().collect();
        for actor in actors {
            actor.request_stop();
        }
        let deadline = Instant::now() + timeout;
        let mut instances = self.instances.lock().unwrap();
        while !instances.is_empty() {
            let now = Instant::now();
            if now >= deadline {
                return false;
            }
            instances = self.instances_changed.wait_timeout(instances, deadline - now).unwrap().0;
        }
        true
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::sync::mpsc;

    /// Queue one item whose `Drop` runs `on_drop`, for a cancelled call.
    fn push_cancelled(core: &Core, on_drop: impl FnMut() + Send + 'static) {
        struct OnDrop<F: FnMut()>(F);
        impl<F: FnMut()> serde::Serialize for OnDrop<F> {
            fn serialize<S: serde::Serializer>(&self, serializer: S) -> Result<S::Ok, S::Error> {
                serializer.serialize_unit()
            }
        }
        impl<F: FnMut()> Drop for OnDrop<F> {
            fn drop(&mut self) {
                (self.0)()
            }
        }
        core.push(Delivery::Item {
            instance: 1,
            call: 1,
            payload: Box::new(OnDrop(on_drop)),
            stream: None,
            discard: Arc::new(AtomicBool::new(true)),
            token: CancelToken::new(),
        });
    }

    fn logs(deliveries: &[Delivery]) -> Vec<&str> {
        let mut messages = Vec::new();
        for delivery in deliveries {
            if let Delivery::Log { message, .. } = delivery {
                messages.push(message.as_str());
            }
        }
        messages
    }

    #[test]
    fn a_discarded_item_may_log_while_it_is_dropped() {
        let core = Core::new("test", || {});
        let logger = core.clone();
        push_cancelled(&core, move || logger.log(Level::Info, "dropped"));
        let (done, finished) = mpsc::channel();
        let taker = core.clone();
        std::thread::spawn(move || done.send(taker.take(10).len()));
        assert_eq!(finished.recv_timeout(Duration::from_secs(5)), Ok(0), "take must not deadlock");
        assert_eq!(logs(&core.take(10)), ["dropped"]);
    }

    #[test]
    fn a_discarded_item_that_panics_when_dropped_leaves_the_queue_usable() {
        let core = Core::new("test", || {});
        push_cancelled(&core, || panic!("drop exploded"));
        push_cancelled(&core, || panic!("drop exploded"));
        core.log(Level::Info, "next");
        assert_eq!(logs(&core.take(10)), ["next"]);
        assert_eq!(logs(&core.take(10)), ["panic while dropping 2 delivered value(s)"]);
    }
}
