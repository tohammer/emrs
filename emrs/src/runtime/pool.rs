//! Uncapped elastic thread pool.
//!
//! A job never waits for a busy worker: if no worker is idle when a job is
//! submitted, a new thread starts. Idle workers exit after `idle_timeout`.

use std::collections::VecDeque;
use std::io;
use std::sync::{Arc, Condvar, Mutex};
use std::time::Duration;

pub(crate) type Job = Box<dyn FnOnce() + Send + 'static>;

struct State {
    queue: VecDeque<Job>,
    /// Workers currently blocked waiting for a job.
    idle: usize,
    /// Workers alive.
    threads: usize,
    next_id: usize,
}

struct Inner {
    name: String,
    idle_timeout: Duration,
    state: Mutex<State>,
    cv: Condvar,
    /// Behave as if every worker were busy and the system had no threads left.
    #[cfg(test)]
    refuse_threads: std::sync::atomic::AtomicBool,
}

#[derive(Clone)]
pub(crate) struct Pool {
    inner: Arc<Inner>,
}

impl Pool {
    pub(crate) fn new(name: &str, idle_timeout: Duration) -> Pool {
        Pool {
            inner: Arc::new(Inner {
                name: name.to_string(),
                idle_timeout,
                state: Mutex::new(State { queue: VecDeque::new(), idle: 0, threads: 0, next_id: 0 }),
                cv: Condvar::new(),
                #[cfg(test)]
                refuse_threads: Default::default(),
            }),
        }
    }

    /// Run `job` on an idle worker or a new one. If the system gives no new
    /// thread, return its error and drop the job: waiting for a busy worker
    /// could take forever.
    pub(crate) fn submit(&self, job: impl FnOnce() + Send + 'static) -> io::Result<()> {
        let mut state = self.inner.state.lock().unwrap();
        // Each queued job already has one of the idle workers.
        let start = state.queue.len() >= state.idle;
        #[cfg(test)]
        let start = start || self.refuses_threads();
        if start {
            // The new worker needs the lock, so it finds the job in the queue.
            self.start_worker(state.next_id + 1)?;
            state.next_id += 1;
            state.threads += 1;
        }
        state.queue.push_back(Box::new(job));
        if !start {
            self.inner.cv.notify_one();
        }
        Ok(())
    }

    fn start_worker(&self, id: usize) -> io::Result<()> {
        // The worker inherits the mask: the signals of Emacs are not for it.
        #[cfg(unix)]
        let _mask = crate::signals::block_signals()?;
        #[cfg(test)]
        if self.refuses_threads() {
            return Err(io::Error::other("no threads left"));
        }
        let inner = self.inner.clone();
        let name = format!("emrs-{}-{id}", inner.name);
        std::thread::Builder::new().name(name).spawn(move || worker(inner)).map(drop)
    }

    #[cfg(test)]
    fn refuses_threads(&self) -> bool {
        self.inner.refuse_threads.load(std::sync::atomic::Ordering::SeqCst)
    }

    #[cfg(test)]
    pub(crate) fn refuse_threads(&self, refuse: bool) {
        self.inner.refuse_threads.store(refuse, std::sync::atomic::Ordering::SeqCst);
    }

    /// Number of live worker threads.
    #[cfg(test)]
    pub(crate) fn threads(&self) -> usize {
        self.inner.state.lock().unwrap().threads
    }
}

fn worker(inner: Arc<Inner>) {
    let mut state = inner.state.lock().unwrap();
    loop {
        if let Some(job) = state.queue.pop_front() {
            drop(state);
            job();
            state = inner.state.lock().unwrap();
            continue;
        }
        state.idle += 1;
        let (guard, result) = inner.cv.wait_timeout(state, inner.idle_timeout).unwrap();
        state = guard;
        state.idle -= 1;
        if result.timed_out() && state.queue.is_empty() {
            state.threads -= 1;
            return;
        }
    }
}

#[cfg(test)]
mod tests {
    use super::Pool;
    use std::sync::mpsc;
    use std::sync::{Arc, Barrier};
    use std::time::{Duration, Instant};

    #[test]
    fn runs_submitted_jobs() {
        let pool = Pool::new("t", Duration::from_secs(1));
        let (tx, rx) = mpsc::channel();
        for i in 0..10 {
            let tx = tx.clone();
            pool.submit(move || tx.send(i).unwrap()).unwrap();
        }
        let mut got: Vec<i32> = (0..10).map(|_| rx.recv_timeout(Duration::from_secs(5)).unwrap()).collect();
        got.sort();
        assert_eq!(got, (0..10).collect::<Vec<_>>());
    }

    #[test]
    fn blocked_jobs_do_not_starve_new_jobs() {
        let pool = Pool::new("t", Duration::from_secs(1));
        let barrier = Arc::new(Barrier::new(9));
        // Eight jobs that block until the ninth party arrives.
        for _ in 0..8 {
            let b = barrier.clone();
            pool.submit(move || {
                b.wait();
            })
            .unwrap();
        }
        let (tx, rx) = mpsc::channel();
        pool.submit(move || tx.send(()).unwrap()).unwrap();
        rx.recv_timeout(Duration::from_secs(5)).expect("ninth job must run while eight are blocked");
        barrier.wait();
    }

    #[test]
    fn idle_workers_are_reused_and_then_exit() {
        let pool = Pool::new("t", Duration::from_millis(100));
        let (tx, rx) = mpsc::channel();
        for _ in 0..3 {
            let tx = tx.clone();
            pool.submit(move || tx.send(()).unwrap()).unwrap();
            rx.recv_timeout(Duration::from_secs(5)).unwrap();
            std::thread::sleep(Duration::from_millis(10));
        }
        assert_eq!(pool.threads(), 1, "sequential jobs reuse one idle worker");
        let deadline = Instant::now() + Duration::from_secs(5);
        while pool.threads() > 0 && Instant::now() < deadline {
            std::thread::sleep(Duration::from_millis(20));
        }
        assert_eq!(pool.threads(), 0, "idle worker exits after the timeout");
    }

    #[test]
    fn a_job_without_a_thread_is_refused_and_leaves_no_trace() {
        let pool = Pool::new("t", Duration::from_secs(1));
        let (tx, rx) = mpsc::channel();
        pool.refuse_threads(true);
        let refused = tx.clone();
        assert!(pool.submit(move || refused.send("refused").unwrap()).is_err());
        assert_eq!(pool.threads(), 0);
        pool.refuse_threads(false);
        pool.submit(move || tx.send("accepted").unwrap()).unwrap();
        // The channel closes after the last job: nothing else was queued.
        assert_eq!(rx.iter().collect::<Vec<_>>(), ["accepted"]);
    }

    #[test]
    fn worker_names_carry_the_pool_name() {
        let pool = Pool::new("git-rs", Duration::from_secs(1));
        let (tx, rx) = mpsc::channel();
        pool.submit(move || tx.send(std::thread::current().name().map(String::from)).unwrap()).unwrap();
        let name = rx.recv_timeout(Duration::from_secs(5)).unwrap().unwrap();
        assert!(name.starts_with("emrs-git-rs-"), "{name}");
    }

    #[cfg(unix)]
    #[test]
    fn workers_block_all_but_the_fault_signals() {
        use crate::signals::{is_blocked, with_blocked};
        use std::ffi::c_int;

        fn blocked() -> Vec<c_int> {
            (1..32).filter(|signal| is_blocked(*signal)).collect()
        }
        // The mask of the submitting thread neither shows in the worker nor
        // changes.
        with_blocked(&[libc::SIGUSR1, libc::SIGFPE], || {
            let before = blocked();
            let pool = Pool::new("t", Duration::from_secs(1));
            let (tx, rx) = mpsc::channel();
            pool.submit(move || {
                tx.send(blocked()).unwrap();
                std::thread::spawn(move || tx.send(blocked()).unwrap()).join().unwrap();
            })
            .unwrap();
            assert_eq!(blocked(), before);
            for thread in ["worker", "thread started by the worker"] {
                let signals = rx.recv_timeout(Duration::from_secs(5)).unwrap();
                for signal in [libc::SIGCHLD, libc::SIGINT, libc::SIGTERM, libc::SIGIO, libc::SIGPIPE, libc::SIGUSR1] {
                    assert!(signals.contains(&signal), "{thread}: signal {signal} is open");
                }
                let faults = [
                    libc::SIGSEGV,
                    libc::SIGBUS,
                    libc::SIGILL,
                    libc::SIGFPE,
                    libc::SIGABRT,
                    libc::SIGTRAP,
                    libc::SIGSYS,
                    #[cfg(target_vendor = "apple")]
                    libc::SIGEMT,
                ];
                for signal in faults {
                    assert!(!signals.contains(&signal), "{thread}: signal {signal} is blocked");
                }
            }

            pool.refuse_threads(true);
            assert!(pool.submit(|| ()).is_err());
            assert_eq!(blocked(), before, "after a refused start");

            // `std` panics on a thread name with a null byte.
            let pool = Pool::new("t\0", Duration::from_secs(1));
            assert!(std::panic::catch_unwind(|| pool.submit(|| ())).is_err());
            assert_eq!(blocked(), before, "after a start that panics");
        });
    }
}
