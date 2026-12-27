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
queue. It dispatches the answers of synchronous waits and queues the rest.

Every such fetch frees the capacity of the streams it reads, so their items
pile up in Lisp for as long as the wait lasts. The wait therefore pauses after
a fetch that brought stream items but no answer (`emrs--pause`):

- **By the pile.** The first 5,000 items since the last answer are free. After
  that the pause is 1 ns × items of this fetch × items piled up beyond 5,000.
  The pile then grows with the square root of the waiting time, for any
  capacity and also when every fetch is full.
- **By the time.** The pause is at least a tenth of the time without an
  answer. This is stricter for small capacities. It is left out after a full
  fetch, when more is queued already, and when the answer may be behind a
  stream that the handler of the same instance is still sending: each fetch
  then frees only `capacity` items, and waiting only delays the answer.

No pause is longer than 0.1 s. After a fetch without stream items there is none:
nothing piles up, and events are not subject to backpressure.

`emrs.el` cannot see whether a handler or a spawned task sends a stream. It
takes a stream for one of the handler if it belongs to the instance waited for
and to an earlier request, until that instance has answered a request later
than the stream's. A handler that was still sending could not have done that.

A pause may have kept an answer waiting that came in time. At the deadline the
wait therefore looks through all that is queued (`emrs--drain-late`). Fetches
of `emrs-drain-max` would not do: producers go on between them, so the wait
could not tell when it is past what was queued at the deadline. It fetches up
to 5,000 deliveries, and twice as many each time as long as a full fetch
brought stream items only. The capacities limit those, so a fetch soon takes
more than producers can have queued. No capacity limits events, and they may
be queued behind the items; once a fetch brings anything but items, the search
ends after 0.5 s in all.

Deadline and pauses use `emrs--time`, which never goes back. Emacs Lisp offers
no monotonic clock, and with `float-time` a system clock set back by N seconds
prolonged them by N seconds.

A quit is looked for on every turn. Where the caller allows quitting, also in a
callback through `with-local-quit` or `while-no-input`, Emacs processes it as
usual: a throw to `while-no-input` for input, otherwise one `quit`. Otherwise,
in a callback, the wait signals `quit` and leaves `quit-flag` set for the code
outside.

## Consequences

- A timeout is exceeded by at most one drain of `emrs-drain-max` deliveries
  and their callbacks. Inside a callback it is the time to convert what is
  queued at the deadline, without callbacks: about 0.05 s with 8,000 numbers in
  flight, 0.5 s with 100,000 and 3 s with 1,000,000; with events, 0.5 s and one
  fetch. An answer behind more events than that is missed. `C-g` acts after it.
- If the system clock is set forward during a wait, a timeout comes early by as
  much. This looks the same as a long timer or a suspended machine. Timers and
  the sleep inside `accept-process-output` belong to Emacs and follow the
  system clock.
- Process output of other packages is not handled during a synchronous wait.
  A callback or timer that needs it must not be run from inside one.
- Code that runs from a timer or sentinel during the wait and itself waits for
  this module with `(accept-process-output nil ...)` gets its deliveries about
  2 ms after each wake-up. This needs timers, so it does not work with an
  integer JUST-THIS-ONE.
- If the synchronous wait was made in a callback, such code gets nothing until
  that callback returns, like everything else, and so waits forever unless it
  has a timeout. It must use `emrs-call-sync` or `emrs-call-stream-sync`.
- During a wait of 3 s inside a callback, a fast stream of another instance
  queues about 5,000 items at capacity 64, 28,000 at 400, and 80,000 at 1024
  and 4096. Without pauses it is 185,000 to 1,900,000.
- An answer to a wait inside a callback can be noticed late: up to a tenth of
  the waiting time, at most 0.1 s, while fewer than `emrs-drain-max` items are
  in flight; with more, up to 0.1 s for each `emrs-drain-max` of them. Measured
  after 3 s: 0.1 s at capacity 1024 and 0.35 s at 4096. Without other streams
  it is noticed at once.
- An answer behind a stream that the handler sends takes the time to fetch that
  stream, which grows with the square of its length: 0.1 s for 10,000 items,
  1 s for 40,000 and about 5 s for 100,000. Items of other streams that arrive
  meanwhile count as well. A handler should leave a long stream to
  `ctx.spawn`.
- As the two kinds of streams look the same at first, the first wait for an
  instance beside its own spawned stream queues up to 80,000 items in 3 s at
  any capacity. The runtime knows which it is; if the module told `emrs.el`, a
  wait could skip the pauses in the one case and keep the pile small in the
  other.
- The pile is counted from the last answer. `emrs-call-stream-sync` in a
  callback, whose own items keep coming, and many short waits in one callback
  are therefore not slowed down, and items of fast streams beside them pile up
  without a limit.
- The pipe is not locked to a thread (`set-process-thread` with nil), so any
  Lisp thread can wait. Another thread may read the wake-up and dispatch the
  answer; the waiting one then notices it at its next turn, at most 0.1 s
  later.
