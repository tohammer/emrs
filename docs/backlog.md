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

## Review of 2026-12-26: runtime and `emrs.el`

Origin: full review of emrs, quarry and emrs-dirdiff, 2026-12-26, at commit
4b0ee75 (line numbers are of that commit). Not fixed yet; "run" means
reproduced, "read" means found by reading only. Work from the top.

- **High: `C-g` during a synchronous wait loses deliveries of other calls**
  (`elisp/emrs.el:239-258`, `:309`; run). `emrs--drain` runs there with
  `inhibit-quit` nil. A quit that is pending after `drain` fires after the
  `pop` and before the callback, so that delivery is gone; a quit in another
  call's callback aborts it halfway. With real `C-g` in a tty, 15 of 60
  streams ended normally with items missing. `while-no-input` sets the same
  `quit-flag`. Breaks "callback exactly once". Fix: bind `inhibit-quit`
  around fetch plus `setf` and around pop plus dispatch, and let the quit
  act in the wait loop. Tests only use `(signal 'quit)`, never a pending
  `quit-flag`.
- **Medium: a timer that waits for an emrs answer during a sync wait hangs
  Emacs** (`emrs.el:131-134`, `:308-311`; run). `emrs--waiting` stays bound
  while timers run in `accept-process-output`, so the filter only sets
  `woken` and the timer's own loop never gets its delivery. ADR 0003 says
  the delay is at most 0.1 s; correct it. Fix: only record the wake-up for
  the wait's own `accept-process-output`, or let the filter drain once per
  turn.
- **Medium: backpressure is lost while a callback waits**
  (`emrs.el:248-280`; run). While `dispatching` is set, every wake-up still
  moves deliveries into the unbounded `pending` list, which
  `emrs--dispatch-own` walks each turn (quadratic). A 3 s sync call in
  `on-batch` queued 157,421 items; a 200 ms one during 200,000 events took
  7.85 s. Fix: while dispatching, the filter only sets `woken`; a nested
  wait must keep fetching (or it deadlocks with a blocked producer) but
  should sort only the new batch.
- **Medium: a quit pending when the module function returns orphans a
  request or an instance** (`emrs.el:333-335`, `:350-357`; run).
  `emrs--request` drops its record without cancelling in Rust; `emrs-start`
  loses the id, so the instance can never be stopped. Fix: cancel in the
  "not sent" branch; bind `inhibit-quit` around start plus `puthash`.
- **Medium: a read-only `*emrs-log*` breaks unrelated calls**
  (`emrs.el:96-109`, `:224`; run). `emrs--log` signals out of the dispatch
  loop and out of `emrs--protect`. Fix: bind `inhibit-read-only` and never
  let logging signal.
- **Medium: dropping an item of a cancelled stream runs user code under the
  outbound lock** (`emrs/src/runtime/core.rs:136-146`; run). An item whose
  `Drop` logs deadlocks Emacs; one whose `Drop` panics poisons the mutex for
  the whole module. Fix: collect the discarded deliveries and drop them
  after unlocking, under `catch_unwind`.
- **Low: `emrs-call-sync` fails outside the main Lisp thread**
  (`emrs.el:125`; run), against spec 6.4: the pipe is locked to the thread
  that created it. Fix: `(set-process-thread pipe nil)`, or document the
  limit.
- **Low: `C-g` does not cancel a sync call made in a callback run by the
  filter** (run). `inhibit-quit` is t there; docstring, spec 5.2 and
  `reference.md` promise otherwise. Fix: `with-local-quit` around the wait,
  or document it.
- **Low: `Host::stop()` panics after its timeout on a terminated instance**
  (`emrs/src/testing.rs:219-231`; run), because `exit.take()` consumes the
  state. By reading, `finish_stream` after `cancel` panics too.
- **Low: a failed thread start leaves the instance stuck**
  (`emrs/src/runtime/pool.rs:48-57`, `instance.rs:281-286`; read).
  `scheduled` stays true with the job queued, and `emrs-start` signals
  although the instance exists. Fix: handle the spawn error and roll back.
- **Low: `ctx.stop()` never shows as `stopping`** in `emrs-instance-state`
  (`instance.rs:160-167`; read), unlike the diagrams in spec 7 and
  `reference.md`.
- **Low: exit can wait `emrs-shutdown-timeout` once per module**
  (`emrs.el:446-451`; read); `reference.md` reads as a total. Fix: one
  shared deadline.
- **Low: the grep example fails on one file name that is not UTF-8**
  (`examples/grep/src/lib.rs:26`; run): the stream ends with an `encode`
  error. `reference.md` lists `PathBuf` as "multibyte string" without this
  limit. Fix: document it and use a lossy or bytes path.
- **Missing tests:** a pending quit during drain and callbacks, bounded
  `pending` in a nested wait, a waiting timer, and two modules with
  different emrs versions or protocols in one Emacs (acceptance criterion 6;
  `examples-test.el` loads two of the same version).

## Review of 2026-12-26: FFI and data conversion

Origin, commit and evidence marks as in the section above.

- **High: one bad error payload destroys a whole drain**
  (`emrs/src/module.rs:142-150`, `:246`; run). `drain` first takes up to 512
  deliveries, then converts them. `error_plist` calls `to_lisp` without the
  `catch_unwind` that `encode()` has, so a panicking `Serialize` in
  `Error::with_data` loses every delivery taken: callbacks never run, a sync
  call without a timeout waits forever, and batch Emacs exits. A payload
  whose `Drop` panics, and (read) any `Fail::Exit` in the middle, do the
  same. Against spec 5.1 and 6.3. Fix: use `encode()` in `error_plist`, drop
  payloads under `catch_unwind`, and put unconverted deliveries back at the
  front on an abort. Test it with calls queued beside the bad one.
- **Medium: a string that is not valid UTF-8 is silently changed when
  decoded to `String`** (`emrs/src/ffi/env.rs:178-181`; run): `"\351"`
  arrives as U+FFFD, so a path names another file. Against spec 8.3. Fix:
  `String::from_utf8` with a `decode` error in the deserializer; lossy only
  for `type_name` and `symbol_name`.
- **Medium: a multibyte string with a raw byte signals the wrong condition**
  (`env.rs:166-176`; run): `wrong-type-argument unicode-string-p` instead of
  `emrs-error` of kind `decode`, against spec 5.3 and 9. This is how Emacs
  holds a Latin-1 file name. Fix: clear that exit in the string and bytes
  deserializers and return a `DeError`, only for `wrong-type-argument`, so
  that a quit still propagates.
- **Medium: non-ASCII field and variant names give keywords Lisp cannot
  match** (`env.rs:54-57`, `convert/ser.rs:45`; run). The module API's
  `intern` takes ASCII only. The fake in `fake.rs` hides it. Fix: call the
  Lisp function `intern` with `make_string` for such names, or reject and
  document them.
- **Medium: duplicate alist keys resolve the opposite way from Lisp**
  (`convert/de.rs`, `MapAccess for Alist`; run). The last entry wins;
  `alist-get` takes the first, and pushing an override onto the front is a
  common idiom. A duplicate plist key is an error instead (read). Decide:
  first wins, or a `decode` error; document it in spec 8.3 and
  `reference.md`.
- **Low: serialization has no depth limit** (`convert/ser.rs:41`; run). A
  value nested 20,000 deep overflows the stack and kills Emacs; decoding
  stops at 128. Fix: a depth in `Ser` and an `encode` error.
- **Low: every subprocess of Emacs inherits the wake-up descriptor**
  (`module.rs:193-207`; run), one per loaded module. Fix: `FD_CLOEXEC` in
  `attach`.
- **Low: a wake-up write to a closed pipe kills batch Emacs with SIGPIPE**
  (`module.rs:50-63`; run). Interactive Emacs ignores the signal. Can make
  `emrs-test-pipe-loss-is-repaired` flaky. Fix: block SIGPIPE around the
  write.

## Review of 2026-12-26: installer, `cargo emacs`, workflows

Origin, commit and evidence marks as above.

- **Medium: a local build can install an old library and report success**
  (`elisp/emrs-install.el:472-490`, `:526-534`; run). With
  `CARGO_BUILD_TARGET` or `[build] target`, cargo writes to
  `target/<triple>/release/`, but the installer takes `target/release/`, and
  stamps the old file as current. With a clean target it blames the crate
  type. ADR 0009 is wrong for this setting. Fix: take the path from cargo's
  `compiler-artifact` messages, as `cargo emacs` does; test with the
  variable set.
- **Medium: rerunning a failed publish job leaves the release a draft, with
  a green job** (`.github/workflows/module-release.yml:297-309`; run with a
  stub `gh`). On the rerun the draft exists, so `created` stays false and
  `--draft=false` is never called. Fix: mark a draft the workflow made and
  publish any draft with the mark; an author's draft stays one.
- **Medium: a download can still prompt and hang a daemon or batch Emacs**
  (`emrs-install.el:208-269`; run). With `emrs-install-download` at
  `always`, `url.el` asks for a user name on HTTP 401, and
  `emrs-install-timeout` does not apply meanwhile. By reading, a bad
  certificate prompts in a daemon too; batch mode is safe there. Fix: bind
  `url-request-noninteractive` to `(and (emrs-install--no-prompt-reason) t)`
  around `url-retrieve`; add a 401 test.
- **Low: rebuilding with `g` in the build buffer installs nothing** and says
  nothing (`emrs-install.el:556-598`; run). Fix: keep the build plist
  buffer-local and refresh `:start`.
- **Low: `cargo emacs package` can name the wrong platform**
  (`cargo-emacs/src/main.rs:96-107`, `lib.rs:134-137`; run). A library under
  a triple without a platform name (`x86_64-apple-darwin`) gets the host's
  name. Fix: fail in that case.
- **Low: a redirect from https to http is followed** (`emrs-install.el:208`;
  read), although registration refuses http. Fix: fail when a `:redirect` of
  an https URL is not https.
- **Low: a needless rebuild offer when the build writes `Cargo.lock`**
  (`emrs-install.el:588`, `:626-661`; run). Fix: compare the lock with the
  end of the build, or record its hash.
- **Low: release builds do not pass `--locked`**
  (`module-release.yml:166-176`; read), so each platform may resolve other
  dependencies. Fix: pass it when a `Cargo.lock` exists.
- **Low: `ci.yml` uses moving third-party actions and no `permissions:`**
  (read); quarry's and emrs-dirdiff's do too. Fix: `contents: read` and
  pinned commits.
- **Low: the test scripts ignore `CARGO_TARGET_DIR`** (`tests/run-ert.sh`,
  `examples/run-examples.sh`; read) and then load an old module or none; the
  scripts of quarry and emrs-dirdiff too. Fix: pass `--dir
  "$root/target/emacs"`.
- **Ideas:** two modules in one repository collide on artifact names and
  `SHA256SUMS` when the workflow is called twice in one run (support or
  document it). When a module does not load (glibc too old), suggest the
  build (`C-u M-x emrs-install-module`), not the same download again.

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
  the decoding rule in Elisp and how raw bytes arrive. Goes with the UTF-8
  findings above.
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
