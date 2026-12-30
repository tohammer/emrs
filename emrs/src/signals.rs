//! Signal masks of worker threads and of the processes they start.
//!
//! Emacs expects its signals on its own thread. On macOS a `SIGCHLD` that
//! lands on a worker inside `pthread_join` gets Emacs killed: its handler
//! calls `pthread_kill`, which takes the lock that the worker already holds.
//! Workers therefore block all but the fault signals. A child process inherits
//! the mask of the thread that starts it, and `std` does not reset it.

use std::io;
use std::process::{Child, Command};

#[cfg(unix)]
pub(crate) use unix::block_signals;

/// Start `command` as a child process with no signal blocked.
///
/// Use it for every child process that is started from a thread of emrs, or
/// from a thread that such a thread started, in place of [`Command::spawn`],
/// [`Command::output`] and [`Command::status`]. These threads block all signals
/// but those of a fault such as `SIGSEGV`, because Emacs expects its signals
/// on its own thread. A child process inherits that from the thread that
/// starts it. Without this function it ignores `SIGTERM`, and some shells hang
/// in `wait`.
///
/// In place of `output` or `status`, set the pipes, then wait for the child:
///
/// ```no_run
/// use std::process::{Command, Stdio};
///
/// # fn main() -> std::io::Result<()> {
/// let mut command = Command::new("git");
/// command.arg("status").stdin(Stdio::null()).stdout(Stdio::piped()).stderr(Stdio::piped());
/// let output = emrs::spawn_process(&mut command)?.wait_with_output()?;
/// # Ok(())
/// # }
/// ```
///
/// It works on any thread. The signals that the calling thread blocks are the
/// same afterwards, also after an error. A `SIGPIPE` that was pending in the
/// calling thread is not delivered. On Windows this is `command.spawn()`.
///
/// On macOS a write to a closed pipe, such as the stdin of a child that has
/// exited, still ends batch Emacs, because the signal goes to the process. Set
/// `F_SETNOSIGPIPE` on the pipe before writing.
pub fn spawn_process(command: &mut Command) -> io::Result<Child> {
    #[cfg(unix)]
    return unix::spawn_process(command);
    #[cfg(not(unix))]
    command.spawn()
}

#[cfg(unix)]
mod unix {
    use std::ffi::c_int;
    use std::io;
    use std::marker::PhantomData;
    use std::process::{Child, Command};

    /// The kernel raises these in the thread that caused them. A blocked one
    /// would end the process without the handler of Emacs.
    const FAULTS: &[c_int] = &[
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

    /// The signal mask of the calling thread is replaced while this lives.
    pub(crate) struct Mask {
        previous: libc::sigset_t,
        /// Dropped on the thread whose mask it restores.
        _not_send: PhantomData<*const ()>,
    }

    impl Mask {
        fn set(mask: &libc::sigset_t) -> io::Result<Mask> {
            unsafe {
                let mut previous: libc::sigset_t = std::mem::zeroed();
                match libc::pthread_sigmask(libc::SIG_SETMASK, mask, &mut previous) {
                    0 => Ok(Mask { previous, _not_send: PhantomData }),
                    error => Err(io::Error::from_raw_os_error(error)),
                }
            }
        }
    }

    impl Drop for Mask {
        fn drop(&mut self) {
            unsafe { libc::pthread_sigmask(libc::SIG_SETMASK, &self.previous, std::ptr::null_mut()) };
        }
    }

    /// Block all but the fault signals. A thread started meanwhile inherits
    /// that, so it has no moment with an open mask.
    pub(crate) fn block_signals() -> io::Result<Mask> {
        unsafe {
            let mut mask: libc::sigset_t = std::mem::zeroed();
            libc::sigfillset(&mut mask);
            for signal in FAULTS {
                libc::sigdelset(&mut mask, *signal);
            }
            Mask::set(&mask)
        }
    }

    /// A `SIGPIPE` that an earlier write left pending must not be delivered
    /// when the mask opens: it would end batch Emacs, which does not ignore it.
    #[cfg(not(target_vendor = "apple"))]
    pub(super) fn spawn_process(command: &mut Command) -> io::Result<Child> {
        unsafe {
            let mut sigpipe: libc::sigset_t = std::mem::zeroed();
            libc::sigemptyset(&mut sigpipe);
            libc::sigaddset(&mut sigpipe, libc::SIGPIPE);
            let mut blocked: libc::sigset_t = std::mem::zeroed();
            libc::pthread_sigmask(libc::SIG_BLOCK, std::ptr::null(), &mut blocked);
            if libc::sigismember(&blocked, libc::SIGPIPE) == 1 {
                // One can be pending for the thread and one for the process.
                // `sigwait` would hang if another thread took the latter.
                let now = libc::timespec { tv_sec: 0, tv_nsec: 0 };
                while libc::sigtimedwait(&sigpipe, std::ptr::null_mut(), &now) == libc::SIGPIPE {}
            }
        }
        spawn_open(command)
    }

    /// A `SIGPIPE` that is pending in this thread must not be delivered when
    /// the mask opens: it would end batch Emacs, which does not ignore it.
    /// A write does not leave one here while any thread has `SIGPIPE` open,
    /// because macOS directs that signal at the process.
    ///
    /// Only `sigwait` could remove it, and that is not safe here: macOS has no
    /// `sigtimedwait`, and `sigwait` takes a signal that is pending in any
    /// thread. Two threads doing this, perhaps in two modules, take each
    /// other's signal, and one waits forever. But macOS keeps every pending
    /// signal with one thread, so a new thread can open its mask safely.
    #[cfg(target_vendor = "apple")]
    pub(super) fn spawn_process(command: &mut Command) -> io::Result<Child> {
        let sigpipe_is_pending = unsafe {
            let mut pending: libc::sigset_t = std::mem::zeroed();
            libc::sigpending(&mut pending);
            libc::sigismember(&pending, libc::SIGPIPE) == 1
        };
        if !sigpipe_is_pending {
            return spawn_open(command);
        }
        // Covers the start and the join of the thread, where the handler of
        // Emacs must not run.
        let _mask = block_signals()?;
        std::thread::scope(|scope| {
            let thread = std::thread::Builder::new()
                .name("emrs-spawn-process".to_string())
                .spawn_scoped(scope, || spawn_open(command))?;
            thread.join().unwrap_or_else(|panic| std::panic::resume_unwind(panic))
        })
    }

    /// `std` leaves the mask alone, so the mask is opened here, not in the
    /// child: a `pre_exec` closure would rule out `posix_spawn`.
    fn spawn_open(command: &mut Command) -> io::Result<Child> {
        let _open = unsafe {
            let mut none: libc::sigset_t = std::mem::zeroed();
            libc::sigemptyset(&mut none);
            Mask::set(&none)?
        };
        command.spawn()
    }
}

/// Whether the calling thread blocks `signal`.
#[cfg(all(test, unix))]
pub(crate) fn is_blocked(signal: std::ffi::c_int) -> bool {
    unsafe {
        let mut blocked: libc::sigset_t = std::mem::zeroed();
        assert_eq!(libc::pthread_sigmask(libc::SIG_BLOCK, std::ptr::null(), &mut blocked), 0);
        libc::sigismember(&blocked, signal) == 1
    }
}

/// Run `test` on a thread of its own that blocks `signals` and no others.
/// Other tests reuse the thread of the caller, whose mask stays as it is.
#[cfg(all(test, unix))]
pub(crate) fn with_blocked<T: Send>(signals: &[std::ffi::c_int], test: impl FnOnce() -> T + Send) -> T {
    let run = || {
        unsafe {
            let mut blocked: libc::sigset_t = std::mem::zeroed();
            libc::sigemptyset(&mut blocked);
            for signal in signals {
                assert_eq!(libc::sigaddset(&mut blocked, *signal), 0);
            }
            assert_eq!(libc::pthread_sigmask(libc::SIG_SETMASK, &blocked, std::ptr::null_mut()), 0);
        }
        test()
    };
    std::thread::scope(|scope| scope.spawn(run).join()).unwrap_or_else(|panic| std::panic::resume_unwind(panic))
}

#[cfg(all(test, unix))]
mod tests {
    use super::*;
    use std::ffi::c_int;
    use std::os::unix::process::{CommandExt, ExitStatusExt};
    use std::process::{Output, Stdio};

    const BLOCKED: [c_int; 4] = [libc::SIGCHLD, libc::SIGINT, libc::SIGTERM, libc::SIGPIPE];

    /// The two ways in which `std` starts a process: `posix_spawn`, and `fork`
    /// with `exec`, which any `pre_exec` closure makes it use.
    fn on_both_paths(program: &str) -> [Command; 2] {
        let spawned = Command::new(program);
        let mut forked = Command::new(program);
        unsafe { forked.pre_exec(|| Ok(())) };
        [spawned, forked]
    }

    fn output(command: &mut Command, spawn: fn(&mut Command) -> io::Result<Child>) -> Output {
        spawn(command.stdout(Stdio::piped())).unwrap().wait_with_output().unwrap()
    }

    #[test]
    fn a_child_starts_with_no_signal_blocked() {
        with_blocked(&BLOCKED, || {
            for mut command in on_both_paths("/bin/sh") {
                command.args(["-c", "kill -TERM $$; echo alive"]);
                // With `Command` alone the child ignores the signal.
                let inherits = output(&mut command, Command::spawn);
                assert_eq!((inherits.status.code(), &inherits.stdout[..]), (Some(0), &b"alive\n"[..]));
                let opened = output(&mut command, spawn_process);
                assert_eq!((opened.status.signal(), &opened.stdout[..]), (Some(libc::SIGTERM), &b""[..]));
            }
        });
    }

    #[test]
    fn the_mask_of_the_caller_is_restored() {
        with_blocked(&BLOCKED, || {
            let mask = || (1..32).filter(|signal| is_blocked(*signal)).collect::<Vec<_>>();
            let before = mask();
            assert_eq!(before.len(), BLOCKED.len());
            for mut command in on_both_paths("/bin/sh") {
                let mut child = spawn_process(command.args(["-c", "exit 0"])).unwrap();
                assert_eq!(mask(), before);
                assert!(child.wait().unwrap().success());
            }
            for mut command in on_both_paths("/does/not/exist") {
                assert_eq!(spawn_process(&mut command).unwrap_err().kind(), io::ErrorKind::NotFound);
                assert_eq!(mask(), before);
            }
        });
    }

    /// Runs in a process of its own, because it needs the default disposition
    /// of `SIGPIPE`, as in batch Emacs, and the signal blocked in every thread.
    /// The process inherits that from the thread that starts it.
    #[test]
    fn a_pending_sigpipe_is_not_delivered() {
        const CASE: &str = "EMRS_TEST_PENDING_SIGPIPE";
        if let Ok(case) = std::env::var(CASE) {
            pending_sigpipe(&case);
            return;
        }
        let run = |case: &str| {
            let mut command = Command::new(std::env::current_exe().unwrap());
            command.args(["--exact", "signals::tests::a_pending_sigpipe_is_not_delivered"]).env(CASE, case);
            with_blocked(&[libc::SIGPIPE], || command.output().unwrap())
        };
        // The signal does end the process when the mask just opens.
        assert_eq!(run("open the mask").status.signal(), Some(libc::SIGPIPE));
        for case in ["thread", "process", "several threads"] {
            let output = run(case);
            assert!(output.status.success(), "{case}: {output:?}");
        }
    }

    fn pending_sigpipe(case: &str) {
        fn is_pending() -> bool {
            unsafe {
                let mut pending: libc::sigset_t = std::mem::zeroed();
                libc::sigpending(&mut pending);
                libc::sigismember(&pending, libc::SIGPIPE) == 1
            }
        }
        fn raise_and_spawn() {
            unsafe { libc::pthread_kill(libc::pthread_self(), libc::SIGPIPE) };
            assert!(is_pending());
            spawn();
        }
        fn spawn() {
            for mut command in on_both_paths("/bin/sh") {
                command.args(["-c", "kill -PIPE $$; echo alive"]);
                let output = output(&mut command, spawn_process);
                assert_eq!((output.status.signal(), &output.stdout[..]), (Some(libc::SIGPIPE), &b""[..]));
                assert!(is_blocked(libc::SIGPIPE));
            }
        }
        assert!(is_blocked(libc::SIGPIPE));
        unsafe { libc::signal(libc::SIGPIPE, libc::SIG_DFL) };
        match case {
            "open the mask" => unsafe {
                libc::pthread_kill(libc::pthread_self(), libc::SIGPIPE);
                let mut none: libc::sigset_t = std::mem::zeroed();
                libc::sigemptyset(&mut none);
                libc::pthread_sigmask(libc::SIG_SETMASK, &none, std::ptr::null_mut());
            },
            "thread" => raise_and_spawn(),
            "process" => {
                unsafe { libc::kill(libc::getpid(), libc::SIGPIPE) };
                spawn();
            }
            "several threads" => std::thread::scope(|scope| {
                for _ in 0..4 {
                    scope.spawn(|| (0..5).for_each(|_| raise_and_spawn()));
                }
            }),
            _ => panic!("{case}"),
        }
        // On macOS it stays pending where it was: see `unix::spawn_process`.
        #[cfg(not(target_vendor = "apple"))]
        assert!(!is_pending());
    }
}
