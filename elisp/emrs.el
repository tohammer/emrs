;;; emrs.el --- Message-passing services in Rust dynamic modules  -*- lexical-binding: t; -*-

;; Copyright (C) 2026  The emrs authors

;; Version: 0.5.0-snapshot
;; Package-Requires: ((emacs "30.1"))
;; Keywords: extensions, processes
;; SPDX-License-Identifier: GPL-3.0-or-later

;; This program is free software; you can redistribute it and/or modify
;; it under the terms of the GNU General Public License as published by
;; the Free Software Foundation, either version 3 of the License, or
;; (at your option) any later version.

;;; Commentary:

;; Companion library for Emacs modules built with the Rust crate `emrs'.
;; A module hosts services; this library starts instances of them, sends
;; requests, and dispatches replies, stream items and events to callbacks.
;;
;;   (setq inst (emrs-start 'echo-rs "echo" nil))
;;   (emrs-call-sync inst '(:echo "hi") 1.0)   ; => "hi"
;;   (emrs-stop inst)

;;; Code:

(require 'cl-lib)

(defgroup emrs nil
  "Message-passing services in Rust dynamic modules."
  :group 'extensions
  :prefix "emrs-")

(defcustom emrs-drain-max 512
  "Maximum number of deliveries converted to Lisp in one drain.
Emacs returns to its command loop between drains, so a lower value
keeps Emacs more responsive under load at some cost in throughput.
A synchronous call in a callback that times out exceeds this limit in the
end, to look for its answer."
  :type 'natnum)

(defcustom emrs-shutdown-timeout 0.5
  "Seconds to wait at Emacs exit for services to run their stop hooks.
This is the limit for the services of all modules together."
  :type 'number)

(defconst emrs-protocol-max 1
  "Highest module protocol version this library supports.")

(define-error 'emrs-error "emrs error")

(cl-defstruct (emrs--module (:constructor emrs--make-module) (:copier nil))
  name info pipe file mtime
  (instances (make-hash-table :test 'eql))
  ;; Deliveries fetched from the module and not yet dispatched, oldest first,
  ;; and the last cons of that list.
  pending pending-tail
  ;; Non-nil when PENDING may hold deliveries of an awaited call.
  unsorted
  ;; Non-nil while the dispatch loop of this module is running.
  dispatching
  ;; Non-nil when a wake-up was read without draining.  The module sends no
  ;; other one before the next drain, so somebody has to do that drain.
  woken
  ;; The timer of `emrs--drain-later'.
  timer)

(cl-defstruct (emrs-instance (:constructor emrs--make-instance) (:copier nil))
  "A running service instance.  Create with `emrs-start'."
  module id (state 'starting) on-event on-exit
  (calls (make-hash-table :test 'eql))
  (next-call 0)
  ;; The highest id of a call that the instance is known to have handled.
  (handled 0))

(cl-defstruct (emrs-call (:constructor emrs--make-call) (:copier nil))
  "An open call or stream.  Pass it to `emrs-cancel'."
  instance id mode callback on-batch on-end done
  ;; Non-nil for the call of a synchronous wait.  Its callbacks only record
  ;; the answer, so they may run ahead of their turn.
  awaited)

(defvar emrs--waiting nil
  "The module whose pipe a synchronous wait is reading right now, or nil.")

(defvar emrs--in-callback nil
  "Non-nil while a callback runs, except in what runs during its waits.")

(defvar emrs--modules (make-hash-table :test 'eq)
  "Loaded modules by name symbol.")

;;;; Helpers

(defun emrs--fn (module op)
  "Return the protocol function OP of MODULE (a symbol)."
  (intern (format "%s--emrs-%s" module op)))

(defun emrs--hash-to-alist (table)
  "Return the entries of hash TABLE as an alist.  Called by modules."
  (let (alist)
    (maphash (lambda (k v) (push (cons k v) alist)) table)
    (nreverse alist)))

(defun emrs--err (kind message)
  "Return an error plist of KIND with MESSAGE."
  (list :kind kind :message message :data nil))

(defun emrs--signal (err)
  "Signal the error plist ERR as `emrs-error'."
  (signal 'emrs-error
          (list (plist-get err :kind) (plist-get err :message) (plist-get err :data))))

(defun emrs--log (format-string &rest args)
  "Append a line built from FORMAT-STRING and ARGS to *emrs-log*.
Never signal an error: a log line must not break what it reports on."
  (ignore-errors
    (with-current-buffer (get-buffer-create "*emrs-log*")
      (let ((inhibit-read-only t))
        (goto-char (point-max))
        (insert (format-time-string "%T ") (apply #'format format-string args) "\n")))))

(defun emrs--quit-if-pending ()
  "Let a pending quit act now, unless quitting is inhibited.
Without this it acts at the next function call, wherever that is."
  (when (and quit-flag (not inhibit-quit))
    (eval '(ignore nil) t)))

(defun emrs--protect (what function &rest args)
  "Call the callback FUNCTION with ARGS; log and warn instead of signalling.
WHAT names the callback for the message.  Quitting is inhibited, so that
a quit does not abort a callback that has nothing to do with it.  If the
callback quits nevertheless, leave the quit pending for its caller."
  (condition-case err
      (let ((inhibit-quit t)
            (emrs--in-callback t))
        (apply function args))
    (quit (unless quit-flag (setq quit-flag t)))
    (error
     (emrs--log "error in %s: %S" what err)
     (ignore-errors
       (display-warning 'emrs (format "Error in %s: %S" what err) :error)))))

(defvar emrs--clock (cons 0 0)
  "The last value of `emrs--time' and what it is ahead of the system clock.")

(defun emrs--time ()
  "Return a time in seconds that, unlike `float-time', never goes back.
Only differences between two values mean something.  When the system clock
is set back, the time since the last call counts as nothing.  When it is
set forward, this time jumps as well; that looks like a long pause."
  (let ((time (+ (float-time) (cdr emrs--clock))))
    (when (< time (car emrs--clock))
      (cl-incf (cdr emrs--clock) (- (car emrs--clock) time))
      (setq time (car emrs--clock)))
    (setcar emrs--clock time)))

(defun emrs--mtime (file)
  "Return the modification time of FILE, or nil."
  (and file (file-attribute-modification-time (file-attributes file))))

;;;; Loading

(defun emrs--attach (m)
  "Create the wake-up pipe of module M and hand it to the module."
  (let* ((name (emrs--module-name m))
         ;; Each wake-up is a single byte.  With adaptive read buffering
         ;; (the default before Emacs 31) Emacs delays reading after such
         ;; short reads by up to 50 ms, which would throttle every stream.
         ;; The setting is captured when the process is created.
         (process-adaptive-read-buffering nil)
         (pipe (make-pipe-process
                :name (format " emrs-%s" name)
                :buffer nil
                :noquery t
                :coding 'binary
                :filter (lambda (_process _string)
                          (if (and (eq emrs--waiting m)
                                   (not (emrs--module-dispatching m)))
                              ;; `emrs--wait' drains as soon as it gets control
                              ;; back.  The timer is for a timer or sentinel
                              ;; that runs during the wait and waits itself.
                              (progn (setf (emrs--module-woken m) t)
                                     (emrs--drain-later m 0.002))
                            (emrs--drain m)))
                :sentinel (lambda (process _event)
                            (when (and (not (process-live-p process))
                                       (eq process (emrs--module-pipe m)))
                              (emrs--attach m)
                              (emrs--drain m))))))
    ;; By default only the thread that created a process may wait for it.
    (set-process-thread pipe nil)
    (setf (emrs--module-pipe m) pipe)
    (funcall (emrs--fn name 'attach) pipe)))

(defun emrs--warn-if-stale (m)
  "Warn once if the file of module M changed after it was loaded."
  (let ((file (emrs--module-file m)))
    (when (and file (emrs--module-mtime m)
               (time-less-p (emrs--module-mtime m) (or (emrs--mtime file) 0)))
      (setf (emrs--module-mtime m) nil)
      (display-warning
       'emrs
       (format "%s changed on disk; Emacs cannot unload modules, restart to use the new build"
               file)))))

(defun emrs-load-module (module &optional file)
  "Load the emrs module MODULE (a symbol) and return its handle.
With FILE, load that file; otherwise `require' the feature
MODULE-module, so the file MODULE-module plus `module-file-suffix'
must be on `load-path'.  Loading again is a no-op."
  (let ((loaded (gethash module emrs--modules)))
    (if loaded
        (progn (emrs--warn-if-stale loaded) loaded)
      (let* ((feature (intern (format "%s-module" module)))
             (path (if file (expand-file-name file) (locate-library (symbol-name feature)))))
        (if file (module-load path) (require feature))
        (let* ((info (funcall (emrs--fn module 'info)))
               (protocol (plist-get info :protocol)))
          (unless (and (integerp protocol) (<= 1 protocol emrs-protocol-max))
            (emrs--signal
             (emrs--err 'protocol
                        (format "Module %s uses emrs protocol %s but this emrs.el supports 1 to %d; upgrade the emrs Elisp package"
                                module protocol emrs-protocol-max))))
          (let ((m (emrs--make-module :name module :info info :file path
                                      :mtime (emrs--mtime path))))
            (emrs--attach m)
            (puthash module m emrs--modules)
            m))))))

(defun emrs-module-info (module)
  "Return the info plist of MODULE (a symbol), loading it if needed.
Keys: :protocol :emrs :module :version :services :target."
  (emrs--module-info (emrs-load-module module)))

;;;; Dispatch

(defun emrs--complete (call value err)
  "Finish CALL exactly once with VALUE and ERR."
  (let ((inhibit-quit t))
    (unless (emrs-call-done call)
      (setf (emrs-call-done call) t)
      (remhash (emrs-call-id call) (emrs-instance-calls (emrs-call-instance call)))
      (pcase (emrs-call-mode call)
        ('call (when-let* ((f (emrs-call-callback call)))
                 (emrs--protect "call callback" f value err)))
        ('stream (when-let* ((f (emrs-call-on-end call)))
                   (emrs--protect "on-end" f value err)))))))

(defun emrs--fail-call (call err)
  "Finish CALL with the error plist ERR."
  (if (eq (emrs-call-mode call) 'stream)
      (emrs--complete call 'failed err)
    (emrs--complete call nil err)))

(defun emrs--set-state (inst state err)
  "Record that INST entered STATE with error ERR."
  (unless (and (eq state 'running) (not (eq (emrs-instance-state inst) 'starting)))
    (setf (emrs-instance-state inst) state))
  (when (memq state '(stopped failed))
    (let (open)
      (maphash (lambda (_id call) (push call open)) (emrs-instance-calls inst))
      (dolist (call open)
        (emrs--fail-call call (emrs--err state "The instance terminated"))))
    (remhash (emrs-instance-id inst) (emrs--module-instances (emrs-instance-module inst)))
    (when-let* ((f (emrs-instance-on-exit inst)))
      (emrs--protect "on-exit" f inst state err))))

(defun emrs--dispatch (m delivery)
  "Hand DELIVERY, a vector [KIND INSTANCE CALL PAYLOAD] from M, to its callback."
  (let* ((kind (aref delivery 0))
         (payload (aref delivery 3))
         (inst (and (aref delivery 1)
                    (gethash (aref delivery 1) (emrs--module-instances m))))
         (call (and inst (aref delivery 2)
                    (gethash (aref delivery 2) (emrs-instance-calls inst)))))
    (when call
      (setf (emrs-instance-handled inst)
            (max (emrs-instance-handled inst) (emrs-call-id call))))
    (cond
     ((eq kind 'log)
      (emrs--log "%s [%s] %s" (emrs--module-name m) (car payload) (cdr payload)))
     ((null inst) nil)
     ((eq kind 'event)
      (when-let* ((f (emrs-instance-on-event inst)))
        (emrs--protect "on-event" f inst payload)))
     ((eq kind 'state) (emrs--set-state inst (car payload) (cdr payload)))
     ((null call) nil)
     ((eq kind 'reply) (emrs--complete call payload nil))
     ((eq kind 'error) (emrs--fail-call call payload))
     ((eq kind 'items)
      (when-let* ((f (emrs-call-on-batch call)))
        (emrs--protect "on-batch" f payload)))
     ((eq kind 'end) (emrs--complete call (car payload) (cdr payload))))))

(defun emrs--take (m &optional max)
  "Remove the next deliveries from the queue of module M and return them.
These are at most MAX, by default `emrs-drain-max'.
The caller must inhibit quitting until it has stored them: the module
has forgotten them, so a quit would lose them."
  (when-let* ((timer (emrs--module-timer m)))
    (cancel-timer timer)
    (setf (emrs--module-timer m) nil))
  (setf (emrs--module-woken m) nil)
  (funcall (emrs--fn (emrs--module-name m) 'drain) (or max emrs-drain-max)))

(defun emrs--enqueue (m deliveries)
  "Append the list DELIVERIES to the Lisp queue of module M."
  (when deliveries
    (if (emrs--module-pending m)
        (setcdr (emrs--module-pending-tail m) deliveries)
      (setf (emrs--module-pending m) deliveries))
    (setf (emrs--module-pending-tail m) (last deliveries))))

(defun emrs--drain-later (m seconds)
  "Drain module M from a timer in SECONDS, unless that is already planned."
  (unless (memq (emrs--module-timer m) timer-list)
    (setf (emrs--module-timer m) (run-at-time seconds nil #'emrs--drain m))))

(defun emrs--drain (m)
  "Fetch the deliveries of module M and dispatch them in order.
Each delivery is taken from the queue and dispatched with quitting
inhibited, so that a quit cannot come between.  The loop ends early for a
quit; a timer continues with the rest, and the quit acts on return.

When called from inside a callback, only note the wake-up.  The dispatch
loop that is already running sees to it, which keeps deliveries in order,
bounds the nesting depth, and leaves the producers blocked meanwhile."
  (if (emrs--module-dispatching m)
      (setf (emrs--module-woken m) t)
    ;; Where the caller inhibits quitting, a quit that is already pending
    ;; cannot act however early the loop ends.
    (let ((stop-on-quit (not (and inhibit-quit quit-flag)))
          (inhibit-quit t))
      (when-let* ((new (emrs--take m)))
        (setf (emrs--module-unsorted m) t)
        (emrs--enqueue m new))
      (setf (emrs--module-dispatching m) t)
      (unwind-protect
          (while (and (emrs--module-pending m)
                      (not (and stop-on-quit quit-flag)))
            (emrs--dispatch m (pop (emrs--module-pending m))))
        (setf (emrs--module-dispatching m) nil)
        ;; A quit or a throw leaves deliveries queued, a callback that let
        ;; the filter run leaves a wake-up.  After a quit, the delay lets
        ;; the command loop act on it first.
        (when (or (emrs--module-pending m) (emrs--module-woken m))
          (emrs--drain-later m (if quit-flag 0.01 0)))))
    (emrs--quit-if-pending)))

(defun emrs--delivery-call (m delivery)
  "Return the open call that DELIVERY of module M belongs to, or nil."
  (when-let* ((inst (gethash (aref delivery 1) (emrs--module-instances m))))
    (gethash (aref delivery 2) (emrs-instance-calls inst))))

(defun emrs--ahead-p (stream call)
  "Return non-nil if CALL may have to wait until STREAM, another call, ends.
An instance handles its requests one by one.  If the handler itself sends
a stream, the later requests wait for its end.  If a spawned task sends
it, they do not.  The module does not tell which it is, but once the
instance has handled a later request than STREAM, it must be a task."
  (let ((inst (emrs-call-instance stream)))
    (and (eq inst (emrs-call-instance call))
         (< (emrs-call-id stream) (emrs-call-id call))
         (<= (emrs-instance-handled inst) (emrs-call-id stream)))))

(defun emrs--drain-awaited (m call ahead &optional max)
  "Fetch deliveries of module M, but dispatch only those of awaited calls.
Fetch at most MAX, by default `emrs-drain-max'.
Used by the synchronous wait for CALL inside a callback, where the dispatch
loop is suspended.  The rest is queued for that loop.  That includes the
answers of other synchronous waits, which this one may have interrupted.

Return a list (AWAITED ITEMS FULL AHEAD).  AWAITED is non-nil if such an
answer came.  ITEMS is the number of stream items queued.  FULL is non-nil
if the module probably has more to fetch at once.  AHEAD is a stream that
is still being sent and that CALL may have to wait for, or nil; pass the
last value as the argument AHEAD."
  (let* ((inhibit-quit t)
         (new (emrs--take m max))
         (count 0) (items 0) (awaited nil) (rest nil))
    ;; Of a cancelled stream comes nothing any more, not even its end.
    (when (and ahead (emrs-call-done ahead))
      (setq ahead nil))
    (dolist (delivery new)
      (if (eq (aref delivery 0) 'items)
          (cl-incf items (length (aref delivery 3)))
        (cl-incf count)))
    (cl-incf count items)
    ;; Only what the dispatch loop fetched can hold such answers, so the
    ;; queue is searched once for each of its fetches.
    (when (emrs--module-unsorted m)
      (setq new (nconc (emrs--module-pending m) new))
      (setf (emrs--module-pending m) nil
            (emrs--module-unsorted m) nil))
    (dolist (delivery new)
      (let ((other (emrs--delivery-call m delivery)))
        (cond ((and other (emrs-call-awaited other)) (push delivery awaited))
              (t (push delivery rest)
                 (cond ((null other))
                       ((not (eq (aref delivery 0) 'items))
                        (when (eq other ahead) (setq ahead nil)))
                       ((emrs--ahead-p other call) (setq ahead other)))))))
    (emrs--enqueue m (nreverse rest))
    (dolist (delivery (nreverse awaited))
      (emrs--dispatch m delivery))
    (list (and awaited t) items (>= count (max 1 (or max emrs-drain-max))) ahead)))

(defun emrs--pause (items piled idle)
  "Return the seconds until the next fetch of a wait inside a callback.
The last fetch brought ITEMS stream items, but nothing for the wait.
Each fetch lets the producers of the streams go on, so the items pile up
in the Lisp queue, where no capacity limits them: PILED so far.

Up to 5,000 items cost nothing, which gets a wait past the items that are
queued before its answer.  Beyond that, the pause grows with ITEMS and
PILED, so that PILED grows only with the square root of the time: 80,000
items in 3 s.  IDLE is the time without an answer, or 0 if a pause would
hold up the answer itself; the pause is at least a tenth of it."
  (min 0.1 (max (* 0.1 idle)
                (* 1e-9 items (max 0 (- piled 5000))))))

(defun emrs--drain-late (m call finished-p)
  "Look for the answer of CALL among all that module M has queued now.
Used at the deadline of a synchronous wait inside a callback.  A pause may
have kept an answer waiting that came in time.  Stop when FINISHED-P
returns non-nil.

Small fetches do not tell when they are past what was queued at the
deadline, because the producers go on between them.  So as long as a fetch
brings stream items only, which their capacities limit, the next one takes
twice as many.  Nothing limits events; with other deliveries among the
items, the search ends after 0.5 s."
  (let ((end (+ (emrs--time) 0.5)) (max 5000) (more t))
    (while more
      (pcase-let* ((`(,_ ,items ,full ,_) (emrs--drain-awaited m call nil max))
                   (items-only (= items max)))
        (setq more (and full
                        (not (funcall finished-p))
                        (or items-only (< (emrs--time) end))))
        (when items-only
          (setq max (* 2 max)))))))

(defun emrs--wait (start timeout finished-p message)
  "Call START, which sends a request, and wait for the call it returns.
The wait ends when FINISHED-P returns non-nil, which the callbacks of the
call cause.  With TIMEOUT (seconds), signal `emrs-error' of kind `timeout'
with MESSAGE after that long.  On that and on any other non-local exit,
such as a quit, remove the callbacks of the call and cancel it.

Only the pipe of the module is read, so the filters of other processes
do not run; timers do.  The pipe filter does not drain meanwhile.  If
it did, `accept-process-output' would keep reading for as long as the
module refills its queue, and neither FINISHED-P nor the deadline would
be checked until the module pauses.

Where the caller allows quitting, a quit acts while the pipe is read, in
the dispatch of other deliveries as `emrs--drain' describes, and on every
turn.  That may be a throw to `while-no-input' as well.  A callback runs
with quitting inhibited; unless it allows quitting itself, a pending quit
makes the wait signal `quit' and stays pending for the code outside."
  (let* ((may-quit (not inhibit-quit))
         (inhibit-quit t)
         (call (let ((inhibit-quit (not may-quit))) (funcall start)))
         (m (emrs-instance-module (emrs-call-instance call)))
         (now (emrs--time))
         (deadline (and timeout (+ now timeout)))
         ;; Used inside a callback only: when the last answer came, the
         ;; number of stream items queued since, a stream that the answer
         ;; may have to wait for, and when to fetch again.
         (progress now) (piled 0) (ahead nil) (resume now)
         (returned nil)
         (fetch (lambda ()
                  (pcase-let ((`(,awaited ,items ,full ,stream)
                               (emrs--drain-awaited m call ahead)))
                    (setq now (emrs--time) ahead stream)
                    (cond (awaited (setq progress now piled 0))
                          ((> items 0)
                           (cl-incf piled items)
                           (setq resume
                                 (+ now (emrs--pause
                                         items piled
                                         (if (or full ahead) 0 (- now progress))))))))))
         (accept (lambda (seconds)
                   (let ((emrs--waiting m)
                         (emrs--in-callback nil)
                         (inhibit-quit (not may-quit)))
                     (accept-process-output (emrs--module-pipe m) seconds nil t)))))
    (unwind-protect
        (progn
          ;; Every turn drains before it tests FINISHED-P: the pipe filter
          ;; may have read a wake-up byte without draining.  A turn during a
          ;; pause does not; the one at its end does.
          ;;
          ;; NOW stays the same from that decision to the sleep.  With a later
          ;; time, a pause that ends in between would not be slept as a pause,
          ;; and the wake-up may have been read already.
          (while (progn
                   (cond ((not (emrs--module-dispatching m))
                          (let ((inhibit-quit (not may-quit))) (emrs--drain m))
                          (setq now (emrs--time)))
                         ((<= resume now) (funcall fetch)))
                   (not (funcall finished-p)))
            (let ((inhibit-quit (not may-quit)))
              (emrs--quit-if-pending))
            (when (and quit-flag emrs--in-callback)
              (signal 'quit nil))
            (when (and deadline (<= deadline now))
              (when (emrs--module-dispatching m)
                (emrs--drain-late m call finished-p))
              (unless (funcall finished-p)
                (emrs--signal (emrs--err 'timeout message))))
            ;; During a pause at most one wake-up comes, so this sleeps.
            (funcall accept (min (if (< now resume) (- resume now) 0.1)
                                 (if deadline (- deadline now) 0.1)))
            (setq now (emrs--time)))
          (setq returned t))
      (unless returned
        (setf (emrs-call-callback call) nil
              (emrs-call-on-batch call) nil
              (emrs-call-on-end call) nil)
        (emrs-cancel call)))))

;;;; Public API

(cl-defun emrs-start (module service args &key on-event on-exit)
  "Start an instance of SERVICE (a string) in MODULE (a symbol).
ARGS is decoded to the service's argument type.  Return the instance
at once, in state `starting'; requests sent meanwhile are queued.

ON-EVENT is called as (ON-EVENT INSTANCE EVENT) for each event.
ON-EXIT is called once as (ON-EXIT INSTANCE STATUS ERR) where STATUS
is `stopped' or `failed'."
  (let ((m (emrs-load-module module))
        ;; A quit before the instance is recorded would leave it running
        ;; with nobody able to stop it.
        (inhibit-quit t))
    (let* ((id (funcall (emrs--fn module 'start) service args))
           (inst (emrs--make-instance :module m :id id :on-event on-event :on-exit on-exit)))
      (puthash id inst (emrs--module-instances m))
      inst)))

(defun emrs--request (inst request mode &rest slots)
  "Send REQUEST to INST in MODE; SLOTS initialise the call object.
Return the call object, or nil when MODE is nil."
  (unless (memq (emrs-instance-state inst) '(starting running))
    (emrs--signal (emrs--err 'stopped "The instance is not running")))
  (let* ((module (emrs--module-name (emrs-instance-module inst)))
         (send (emrs--fn module 'send))
         (id (emrs-instance-id inst)))
    (if (null mode)
        (progn (funcall send id request nil nil) nil)
      (let* ((call-id (cl-incf (emrs-instance-next-call inst)))
             (call (apply #'emrs--make-call :instance inst :id call-id :mode mode slots)))
        (let ((sent nil))
          (unwind-protect
              (progn (puthash call-id call (emrs-instance-calls inst))
                     (funcall send id request call-id mode)
                     (setq sent t))
            ;; Reached with SENT nil on any non-local exit, including a quit
            ;; that was pending when the module had already queued the request.
            (unless sent
              (let ((inhibit-quit t))
                (setf (emrs-call-done call) t)
                (remhash call-id (emrs-instance-calls inst))
                (funcall (emrs--fn module 'cancel) id call-id)))))
        call))))

(defun emrs-send (instance request)
  "Send REQUEST to INSTANCE without expecting an answer."
  (emrs--request instance request nil))

(defun emrs-call (instance request callback)
  "Send REQUEST to INSTANCE and return a call object.
CALLBACK is called exactly once as (CALLBACK REPLY ERR); ERR is nil
on success and an error plist (:kind :message :data) otherwise."
  (emrs--request instance request 'call :callback callback))

(cl-defun emrs-call-stream (instance request &key on-batch on-end)
  "Send REQUEST to INSTANCE, expecting a stream; return a call object.
ON-BATCH is called as (ON-BATCH ITEMS) with a non-empty list, in order.
ON-END is called exactly once as (ON-END STATUS ERR) where STATUS is
`done', `failed' or `cancelled'; no batch follows it."
  (emrs--request instance request 'stream :on-batch on-batch :on-end on-end))

(defun emrs-cancel (call)
  "Cancel CALL, an object returned by `emrs-call' or `emrs-call-stream'.
The call completes at once: a call's callback gets an error of kind
`cancelled', a stream's ON-END gets status `cancelled'.  Does nothing
if CALL already completed."
  ;; The module drops a cancelled call, so a quit must not come between that
  ;; and the callback.
  (let ((inhibit-quit t))
    (unless (emrs-call-done call)
      (let ((inst (emrs-call-instance call)))
        (funcall (emrs--fn (emrs--module-name (emrs-instance-module inst)) 'cancel)
                 (emrs-instance-id inst) (emrs-call-id call)))
      (if (eq (emrs-call-mode call) 'stream)
          (emrs--complete call 'cancelled nil)
        (emrs--complete call nil (emrs--err 'cancelled "The call was cancelled"))))))

(defun emrs-call-sync (instance request &optional timeout)
  "Send REQUEST to INSTANCE, wait for the reply and return it.
Signal `emrs-error' with data (KIND MESSAGE DATA) on failure.  With
TIMEOUT (seconds), give up after that long with kind `timeout';
otherwise wait until the reply arrives.  \\[keyboard-quit] cancels the call.
That also works in an emrs callback, although quitting is inhibited
there.  Other code that inhibits quitting, such as a timer, can allow it
with `with-local-quit'.

The wait is on the module only, so the filters of other processes do
not run; timers do.  While waiting, other deliveries of the same module
are dispatched, so event handlers and other callbacks may run.  The
exception is a call made from inside an emrs callback: there, only this
call's reply is dispatched and everything else waits, in order, until
that callback returns."
  (let ((finished nil) (reply nil) (failure nil))
    (emrs--wait (lambda ()
                  (emrs--request instance request 'call :awaited t
                                 :callback (lambda (value err)
                                             (setq reply value failure err finished t))))
                timeout (lambda () finished) "No reply within the timeout")
    (when failure (emrs--signal failure))
    reply))

(defun emrs-call-stream-sync (instance request &optional timeout)
  "Send REQUEST to INSTANCE, wait for its stream to end and return the items.
The items of all batches are returned as one list, in order.  Signal
`emrs-error' with data (KIND MESSAGE DATA) when the stream fails or is
cancelled by the service; the items received until then are dropped.
With TIMEOUT (seconds), give up after that long with kind `timeout';
otherwise wait until the stream ends.  \\[keyboard-quit] cancels the call.

The wait is on the module only, as described for `emrs-call-sync', and
deliveries of the same module are dispatched in the same way, including
the exception inside an emrs callback."
  (let ((batches nil) (status nil) (failure nil))
    (emrs--wait (lambda ()
                  (emrs--request instance request 'stream :awaited t
                                 :on-batch (lambda (items) (push items batches))
                                 :on-end (lambda (end err)
                                           (setq status end failure err))))
                timeout (lambda () status) "The stream did not end within the timeout")
    (pcase status
      ('done (let ((items nil))
               ;; BATCHES is newest first.
               (dolist (batch batches)
                 (setq items (nconc batch items)))
               items))
      ('cancelled (emrs--signal (emrs--err 'cancelled "The stream was cancelled")))
      (_ (emrs--signal (or failure (emrs--err 'failed "The stream failed")))))))

(defun emrs-stop (instance)
  "Stop INSTANCE.  Return at once; ON-EXIT runs when it has stopped."
  (when (memq (emrs-instance-state instance) '(starting running))
    (let ((inhibit-quit t))
      (setf (emrs-instance-state instance) 'stopping)
      (funcall (emrs--fn (emrs--module-name (emrs-instance-module instance)) 'stop)
               (emrs-instance-id instance))))
  nil)

;;;; Emacs exit

(defun emrs--shutdown ()
  "Stop all instances of all modules.
Wait at most `emrs-shutdown-timeout' for all of them together."
  (let ((shutdown (lambda (seconds)
                    (maphash (lambda (name _m)
                               (ignore-errors
                                 (funcall (emrs--fn name 'shutdown) (funcall seconds))))
                             emrs--modules)))
        (deadline (+ (float-time) emrs-shutdown-timeout)))
    ;; Ask every module first, so that they all stop at the same time.
    (funcall shutdown (lambda () 0))
    (funcall shutdown (lambda () (max 0 (- deadline (float-time)))))))

(add-hook 'kill-emacs-hook #'emrs--shutdown)

(provide 'emrs)
;;; emrs.el ends here
