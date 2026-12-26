# 0003 — The synchronous wait reads only the module's pipe and drains itself

Date: 2026-10-13, revised 2026-12-26
Status: accepted

## Context

`emrs--wait`, the loop behind `emrs-call-sync` and `emrs-call-stream-sync`,
slept in `(accept-process-output PIPE SECONDS)`. Two defects came from that
call:

1. Without JUST-THIS-ONE, Emacs reads every process and runs their filters
   during the wait. `emrs-call-stream-sync` exists so that a package can wait
   without that (spec section 5.2), and its docstring promised it.
2. With a process argument, `accept-process-output` keeps reading that
   process for as long as output keeps arriving, whatever its timeout. The
   pipe filter drained the module, the drain released stream capacity or
   re-armed the wake-up, and the next byte arrived before the call returned.
   One call asked for 0.1 s lasted up to 1.6 s on the CI runners. Neither the
   deadline nor the completion of the call was checked meanwhile, so a
   timeout of 0.2 s on an endless stream took 1 to 6 s, and a reply during an
   event flood was returned only when the flood was over.

Options for JUST-THIS-ONE:

1. `t`: only the pipe is read; timers still run.
2. An integer: timers are held back as well.

Options for the overshoot:

1. The pipe filter does not drain while the wait reads the pipe; the wait
   loop drains on every turn.
2. Leave the wait with a `throw` from the filter. This unwinds whatever else
   runs inside that `accept-process-output`, for example a timer.
3. Enforce the deadline with a timer. It does not help a call that completed
   during a flood, and it needs timers to run.

## Decision

JUST-THIS-ONE is `t`. A wait can last as long as the service takes, and
stopping all timers for that time would freeze `with-timeout`, idle work and
the timer by which `emrs--drain` resumes after a quit in a callback.

The filter does not drain while `emrs--waiting` is bound to its module; it
sets the module's `woken` flag. The runtime writes one byte per transition of
its wake-pending flag and clears that flag only in `drain`, so no further
byte arrives and `accept-process-output` returns at once. The loop drains
before every test of the completion predicate.

With `woken` set, the filter also starts a timer of 2 ms that drains, because
the byte is read and the runtime will not write another one. The loop gets
control back at once and cancels the timer with its own drain. The timer
fires in two cases: the wait was left by a non-local exit, or
`accept-process-output` runs a timer or a sentinel that itself waits for this
module. The first version of this decision had no answer to the second case
and claimed that such code waits at most 0.1 s. In fact it held up the very
loop it depended on, and Emacs hung.

While a callback runs (`dispatching`), the filter only sets `woken`, and the
dispatch loop starts a drain when it has finished. Fetching at that point
would release the producers of the streams and move their items into the
unbounded Lisp queue. A synchronous wait inside a callback has to fetch,
because its answer is behind the other deliveries in the module's single
queue. It dispatches the answers of synchronous waits and queues the rest. As
long as the fetches bring nothing for a wait, it puts the next one off by a
tenth of the time without progress, at most 0.1 s, unless the last one was
full.

A quit is looked for on every turn. Where the caller allows quitting, also in a
callback through `with-local-quit` or `while-no-input`, Emacs processes it as
usual: a throw to `while-no-input` for input, otherwise one `quit`. Otherwise,
in a callback, the wait signals `quit` and leaves `quit-flag` set for the code
outside.

## Consequences

- A timeout is exceeded by at most one drain of `emrs-drain-max` deliveries
  and their callbacks.
- Process output of other packages is not handled during a synchronous wait.
  A callback or timer that needs it must not be run from inside one.
- Code that runs from a timer or sentinel during the wait and itself waits for
  this module with `(accept-process-output nil ...)` gets its deliveries about
  2 ms after each wake-up. This needs timers, so it does not work with an
  integer JUST-THIS-ONE.
- If the synchronous wait was made in a callback, such code gets nothing until
  that callback returns, like everything else, and so waits forever unless it
  has a timeout. It must use `emrs-call-sync` or `emrs-call-stream-sync`.
- An answer to a wait inside a callback can be noticed up to a tenth of the
  waiting time late, at most 0.1 s. In return, a stream of capacity 64 queues
  about 4,500 items during a wait of 3 s instead of 218,000.
- The pipe is not locked to a thread (`set-process-thread` with nil), so any
  Lisp thread can wait. Another thread may read the wake-up and dispatch the
  answer; the waiting one then notices it at its next turn, at most 0.1 s
  later.
