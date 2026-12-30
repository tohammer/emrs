# Backlog

Open points only. Delete an item when it is done; git keeps the history.
Deferred review findings name their origin, the reason and when to revisit.

## Windows CI

The Windows job stays best effort (`continue-on-error`), tests only the
official Emacs 30.1 build (`msvcrt.dll`) with the MSVC target, and does not run
the examples. Not covered: MSYS2 UCRT64 Emacs (the UCRT path of ADR 0001),
the GNU target, Emacs 31. Origin: Windows crash fix, 2026-10-04; the owner
chose to keep the job best effort. Revisit when Windows users report
problems or before claiming Windows support.

## Windows: closing the descriptor bypasses Emacs's bookkeeping

`replace_fd` closes the old wake-up descriptor with the C runtime's `_close`.
Emacs on Windows tracks descriptors in its own `fd_info` table and closes
them through `sys_close`; whether a raw `_close` leaves a stale entry that
affects a later descriptor with the same number has not been checked against
the Emacs w32 sources. It only happens when the pipe process is replaced.
Origin: review of PR #2 (Windows crash fix), 2026-10-04; deferred because it
predates the fix and is untested. Revisit with the Windows CI work or on a
report of misbehaving processes after a pipe repair.

## Resource handles and synchronous functions

Opaque native objects (`user-ptr` with finalizers) and synchronous exported
functions. Deferred from the core version. The FFI layer is private, so these
can be added without breaking the public API (spec section 14).

Design notes from the original brainstorming:

- Purpose: keep large data (indexes, parse trees, huge result sets) in Rust
  and create Lisp values only for what Elisp asks for (`get`, `slice`,
  `length`). For large results the cost is building Lisp objects, not
  computing them. This is independent of streaming; the two combine, for
  example a stream of references into a Rust-side result store.
- An accessor is a synchronous module call and blocks Emacs for as long as it
  runs. Keep accessors cheap; anything expensive stays a call or a stream.
  The same applies to synchronous functions such as hashing a file.
- A finalizer runs during garbage collection and must only drop the handle.
  Shutting down what the handle owns happens asynchronously.
- Never hand Lisp a pointer into Rust memory. Accessors copy the requested
  part into a Lisp value.

## `cargo emacs`: further subcommands and configuration

`cargo emacs build` and `cargo emacs package` exist. Left out: subcommands
`test` and `release`; further keys under `[package.metadata.emacs-module]`;
publishing the tool to crates.io. Revisit when module authors ask for them.

## `cargo emacs build` does not check the module name

The tool installs under the package name or the metadata key and cannot see
the literal in `emrs::module!`; a mismatch shows up in Emacs as a failed
`require` (ADR 0002). Origin: spec of 2026-10-11, left out to avoid
object-file parsing. Revisit if users report confusion about it.

## `cargo emacs build`: deferred review findings

Origin: review of the `cargo emacs build` change (spec of 2026-10-11),
2026-10-11. Deferred as rare and harmless; revisit on a user report.

- A target directory set with `--config build.target-dir=...` is used for the
  build but not for the default install directory, because `cargo metadata`
  does not get the option. `--target-dir` and `CARGO_TARGET_DIR` work.
- A run that is killed between copy and rename leaves a
  `.<name>-module.<ext>.<pid>.tmp` file in the install directory.
- A Cargo exit status outside 0 to 255, or a death by signal, is reported as
  exit status 1.
- Cargo options that print and exit (`--list`, `--version` after `build`) end
  with the "no dynamic library" error.

## Release workflow: deferred review findings

Origin: review of the release pipeline (spec of 2026-10-17), 2026-10-18.

- `actions/checkout@v4`, `setup-python@v5`, `upload-artifact@v4` and
  `download-artifact@v4` run on Node.js 20, which GitHub forces to Node.js 24
  with a deprecation warning; `ci.yml` uses `actions/checkout@v4` too. Bump all workflows
  together when the old majors stop working or new majors are confirmed.
- The third-party actions are pinned to the commits that passed in PR #10.
  Update the pins deliberately, for example when a new Emacs version is
  added to the defaults.
- `cargo-emacs` defaults to emrs `master`, so a caller that pins the
  workflow to a commit still gets the newest tool (`docs/user/distributing.md` says to pin both).
  A default derived from the workflow's own ref was not found. Revisit if
  workflow and tool drift apart in practice.
- `gh release edit --draft=false` (publishing a release the workflow
  created) has not run on GitHub yet; the first release of a module whose
  tag has no release exercises it.

## Installer: deferred review findings

Origin: review of `emrs-install.el` (spec of 2026-10-19), 2026-10-19.
Deferred as untested territory rather than known defects; revisit when a
package adopts the installer or on a user report.

- Windows and macOS were not tried by hand; the ERT suite runs there in CI
  only (Windows best effort). The `file:///C:/...` handling is unit-tested
  on Linux only.
- How a package manager's pre-build step finds `emrs-install.el` is open
  (`docs/user/distributing.md`). emrs-dirdiff, the first adopter, chose on 2026-10-20 to drop its
  `:pre-build` step: after an update its first command offers the build
  through the installer instead. Revisit when a package wants the module
  ready right after `doom sync`; that needs a manual test with straight,
  since CI cannot run it.
- Not covered by tests: two modules building at the same time, an error
  inside the compilation finish hook, `load-file-name` under native
  compilation (`.eln`), HTTPS certificate prompts in batch mode, non-ASCII
  paths in `file:` URLs.

## Pull-style streams and overflow policies

Consumer-driven stream consumption, and drop or coalesce policies as
alternatives to blocking backpressure. Changing the delivery shapes bumps the
protocol version (spec section 14).

## Async adapters

Adapters for async runtimes. `try_send`, `CancelToken` and all handles already
work from async code (spec section 14).

## Shared state between instances

Instances of a service have private state only. An opt-in way to share a
cache or connection pool between the instances of one module (the
brainstorming sketched `ctx.shared::<T>()`) is not provided; a service can
use its own `static` today. Revisit when a real module needs it.

## Event dispatch helpers in `emrs.el`

`on-event` receives every event and the package dispatches with `pcase`.
Helpers that register a handler per event keyword or pattern were sketched
in the brainstorming and left out. Revisit if packages repeat that dispatch
code.

## Automatic restart of failed services

Not provided; a package can restart a service from `on-exit` today. Revisit
if several packages end up writing the same restart logic.

## Review of 2026-12-26: open points

Origin: full review of emrs, quarry and emrs-dirdiff, 2026-12-26. Its other
findings are fixed on the branch `fix/review-2026-12-26`; these wait for a
decision or were found while fixing.

- **A timer that polls with `accept-process-output` while a callback is in
  a synchronous wait** gets nothing until that callback returns. It must
  use the synchronous functions (documented, ADR 0003).
- **A synchronous wait inside a callback guesses whose stream it is.**
  `emrs.el` cannot see whether a handler or a spawned task sends a stream,
  so a wait is either paced too much or too little (ADR 0003): 100,000
  items sent by a handler delay the answer by about 5 s, by 20 s beside
  another fast stream of capacity 64, and beside one of capacity 1024 a
  call ran into its timeout of 60 s. `emrs-call-stream-sync` and many short
  waits in one callback still queue items of fast streams without a limit.
  Recommended: the runtime reports with each drain whether an instance's
  handler is still sending, and Lisp can fetch for one instance only, so
  that other producers stay blocked. This changes the module interface
  and needs a spec. No known user calls synchronously from a callback.
- **Not run:** the changed workflows on GitHub, the redirect of cargo's
  messages through `cmdproxy` on Windows, the SIGPIPE handling on macOS.
- **`actions/checkout`, `setup-python` and the artifact actions** are not
  pinned to commits.

## Extensions found by comparing the two users

Origin: review of 2026-12-26, from code that quarry and emrs-dirdiff both
write themselves or work around. Ranked by value. None needs a new protocol
version as sketched.

- **Latest request wins (Elisp).** For example `(emrs-call-latest SLOT ...)`
  and `emrs-abandon SLOT`, which cancels without running callbacks. Both
  users keep serials or `eq` checks because `emrs-cancel` runs `on-end` at
  once (quarry-consult, quarry-consult-grep, quarry-grep, emrs-dirdiff).
  Open: who owns the slot; does a killed buffer count.
- **A test kit.** `emrs-test-wait` (identical in both), public fake calls
  and instances (quarry's tests use private constructors), and `cargo emacs`
  printing the matching elisp directory instead of `cargo metadata` plus
  `sed` in both `run-ert.sh`. Extends "`cargo emacs`: further subcommands".
  Open: a separate `emrs-test.el`.
- **A lossless path type,** such as `emrs::LispPath`: multibyte if UTF-8,
  else unibyte. quarry drops such names, emrs-dirdiff changes them. Open:
  the decoding rule in Elisp and how raw bytes arrive. Since the review
  such names are `decode` and `encode` errors instead of being changed.
- **Supersede or cancel a task inside a service.** A public child token or
  task handle, and a `send` that also wakes on it. emrs-dirdiff polls
  `try_send` every 1 ms to watch two flags; quarry pairs its own flag with
  the token.
- **An instance holder:** start when not running, remember why it ended.
  About 40 lines in quarry, 15 in emrs-dirdiff. A minimal form is a public
  `emrs-instance-error`. Not the same as "Automatic restart of failed
  services".
- **A redraw helper:** minimum interval, skip hidden buffers, redraw on
  show. Only emrs-dirdiff has it today (about 45 lines). Open: does it
  belong in emrs.
- **Publish emrs:** `emrs.el` in a package archive, the crate on crates.io.
  Both users pin a git commit and require `(emrs "0.2.0")`, which no archive
  provides. The backlog had only the tool. Open: one package or two for
  `emrs.el` and `emrs-install.el`.
- **A version check** that `Cargo.toml`, the `;; Version:` header, the Lisp
  constant and the module agree, in `cargo emacs package`; both users have
  the same test for it.
- **`Address<S>` shareable across threads** (`Sync`, or a documented clone
  per thread); quarry wraps it in a `Mutex`.

## macOS: a write to a closed pipe ends batch Emacs

On macOS `SIGPIPE` goes to the process, not to the writing thread, so the mask
of the workers does not help: a worker that writes to the stdin of a child
that has exited ends batch Emacs (spec section 4.8). The workaround is in
`docs/user/reference.md`. Idea: `spawn_process` sets `F_SETNOSIGPIPE` on a
piped stdin itself; a trial outside Emacs turned the signal into `EPIPE`.
Origin: review of the worker signal mask, 2026-12-30; deferred because it
predates that fix and adds behaviour. Revisit when a module writes to the
stdin of a child, or on a report.

## Unreliable `SIGPIPE` test on macOS

`module::wake_tests::a_wake_up_on_a_closed_pipe_raises_no_sigpipe` fails in
most runs on macOS and sometimes ends the test binary with `SIGBUS`. Likely
cause, not proven: its control write raises a `SIGPIPE` that another thread
handles, after the test has read the counter or while it restores the
disposition. CI runs `cargo test` only on Linux and does not show it. Origin:
baseline checks for the worker signal mask, 2026-12-30; deferred because it
predates that fix. Revisit before `cargo test` runs on macOS in CI.
