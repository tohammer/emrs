;;; emrs-tests.el --- End-to-end tests for emrs  -*- lexical-binding: t; -*-

;;; Commentary:

;; Run with tests/run-ert.sh, which builds tests/emrs-test-module and
;; puts it on `load-path' as emrs-test-module.

;;; Code:

(require 'ert)
(require 'cl-lib)
(require 'emrs)

(defun emrs-test--wait (predicate &optional timeout)
  "Process output until PREDICATE returns non-nil or TIMEOUT seconds pass.
Return the last value of PREDICATE."
  (let ((deadline (+ (float-time) (or timeout 5.0))) value)
    (while (and (not (setq value (funcall predicate)))
                (< (float-time) deadline))
      (accept-process-output nil 0.01))
    value))

(defmacro emrs-test--with-instance (spec &rest body)
  "Run BODY with an instance bound per SPEC, then stop it.
SPEC is (VAR SERVICE ARGS &rest KEYS) as for `emrs-start'."
  (declare (indent 1))
  (let ((var (car spec)))
    `(let ((,var (emrs-start 'emrs-test ,@(cdr spec))))
       (unwind-protect (progn ,@body)
         (emrs-stop ,var)))))

(defun emrs-test--error (form-fn)
  "Call FORM-FN and return the (KIND MESSAGE DATA) of its `emrs-error'."
  (condition-case err
      (progn (funcall form-fn) nil)
    (emrs-error (cdr err))))

;;;; Loading

(ert-deftest emrs-test-module-info ()
  (let ((info (emrs-module-info 'emrs-test)))
    (should (equal (plist-get info :protocol) 1))
    (should (equal (plist-get info :module) "emrs-test"))
    (should (equal (plist-get info :services) '("types" "probe")))
    (should (stringp (plist-get info :emrs)))
    (should (string-match-p "-" (plist-get info :target)))))

(ert-deftest emrs-test-newer-protocol-is-rejected ()
  (defalias 'emrs-future--emrs-info (lambda () '(:protocol 99)))
  (provide 'emrs-future-module)
  (let ((err (emrs-test--error (lambda () (emrs-load-module 'emrs-future)))))
    (should (eq (car err) 'protocol))
    (should (string-match-p "upgrade the emrs Elisp package" (cadr err)))))

(ert-deftest emrs-test-unknown-service ()
  (let ((err (emrs-test--error (lambda () (emrs-start 'emrs-test "nope" nil)))))
    (should (eq (car err) 'protocol))
    (should (string-match-p "no service named \"nope\"" (cadr err)))))

(ert-deftest emrs-test-bad-start-args ()
  (let ((err (emrs-test--error (lambda () (emrs-start 'emrs-test "probe" 42)))))
    (should (eq (car err) 'decode))))

;;;; Data mapping

(ert-deftest emrs-test-scalars-round-trip ()
  (emrs-test--with-instance (inst "types" nil)
    (let ((value (list :flag t :small -5 :big 18446744073709551615
                       :huge -170141183460469231731687303715884105728
                       :ratio 1.5 :letter ?é :text "hé \"q\"" :nothing nil :maybe nil)))
      (should (equal (emrs-call-sync inst (list :scalars value) 5) value)))))

(ert-deftest emrs-test-shapes-round-trip ()
  (emrs-test--with-instance (inst "types" nil)
    (let ((table (make-hash-table :test 'equal)))
      (puthash "b" 2 table)
      (puthash "a" 1 table)
      (should (equal (emrs-call-sync
                      inst
                      `(:shapes (:list [1 2 3] :pair (7 "x") :map ,table
                                 :shapes (:dot (:circle 2) (:rect 1.0 2.5)
                                          (:label :text "t" :font-size 9))))
                      5)
                     '(:list (1 2 3) :pair (7 "x") :map (("a" . 1) ("b" . 2))
                       :shapes ((:dot) (:circle 2.0) (:rect 1.0 2.5)
                                (:label :text "t" :font-size 9))))))))

(ert-deftest emrs-test-bytes-round-trip ()
  (emrs-test--with-instance (inst "types" nil)
    (let* ((bytes (unibyte-string 0 127 128 200 255))
           (back (emrs-call-sync inst (list :bytes bytes) 5)))
      (should (equal back bytes))
      (should-not (multibyte-string-p back)))))

(ert-deftest emrs-test-decode-error-is-synchronous ()
  (emrs-test--with-instance (inst "types" nil)
    (let ((err (emrs-test--error (lambda () (emrs-send inst '(:nope))))))
      (should (eq (car err) 'decode))
      (should (string-match-p "unknown variant" (cadr err))))
    (let ((err (emrs-test--error
                (lambda () (emrs-call inst '(:shape (:label :text 5 :font-size 1)) #'ignore)))))
      (should (eq (car err) 'decode))
      (should (string-match-p ":text: expected string, got integer" (cadr err))))
    (should (= 0 (hash-table-count (emrs-instance-calls inst))))))

(ert-deftest emrs-test-circular-and-dotted-lists-are-rejected ()
  (emrs-test--with-instance (inst "types" nil)
    (let ((circular (list 1 2 3)))
      (nconc circular circular)
      (dolist (bad (list circular '(1 2 . 3)))
        (let ((err (emrs-test--error
                    (lambda ()
                      (emrs-send inst `(:shapes (:list ,bad :pair (1 "x") :map nil :shapes nil)))))))
          (should (eq (car err) 'decode))
          (should (string-match-p "dotted or circular" (cadr err))))))))

(ert-deftest emrs-test-unusual-strings-round-trip ()
  (emrs-test--with-instance (inst "probe" :ok)
    (dolist (text (list "" "a\0b" "naïve 日本語 🦀" (make-string 100000 ?x)))
      (should (equal (emrs-call-sync inst (list :echo text) 5) text)))))

;;;; Calls

(ert-deftest emrs-test-call-runs-callback-once ()
  (emrs-test--with-instance (inst "probe" :ok)
    (let ((results nil))
      (emrs-call inst '(:echo "hi") (lambda (reply err) (push (list reply err) results)))
      (should (emrs-test--wait (lambda () results)))
      (accept-process-output nil 0.05)
      (should (equal results '(("hi" nil)))))))

(ert-deftest emrs-test-service-error ()
  (emrs-test--with-instance (inst "probe" :ok)
    (should (equal (emrs-test--error (lambda () (emrs-call-sync inst '(:fail) 5)))
                   '(service "nope" 7)))))

(ert-deftest emrs-test-no-reply ()
  (emrs-test--with-instance (inst "probe" :ok)
    (should (eq (car (emrs-test--error (lambda () (emrs-call-sync inst '(:forget) 5))))
                'no-reply))))

(ert-deftest emrs-test-call-sync-timeout ()
  (emrs-test--with-instance (inst "probe" :ok)
    (let ((start (float-time)))
      (should (eq (car (emrs-test--error (lambda () (emrs-call-sync inst '(:slow 2000) 0.2))))
                  'timeout))
      (should (< (- (float-time) start) 1.0))
      (should (= 0 (hash-table-count (emrs-instance-calls inst)))))))

(ert-deftest emrs-test-call-sync-does-not-run-other-filters ()
  (emrs-test--with-instance (inst "probe" :ok)
    (let* ((output nil) (ticks 0)
           (other (make-process :name "emrs-test-other" :noquery t
                                :command '("sh" "-c" "echo hi; sleep 5")
                                :connection-type 'pipe
                                :filter (lambda (_p string) (push string output))))
           (timer (run-at-time 0.05 0.05 (lambda () (cl-incf ticks)))))
      (unwind-protect
          (progn
            (should (= (emrs-call-sync inst '(:slow 500) 5) 500))
            (should-not output)
            (should (> ticks 0))
            (should (emrs-test--wait (lambda () output))))
        (cancel-timer timer)
        (delete-process other)))))

;; The module has one queue for all instances, so the reply of one instance
;; is queued between the events of another.
(ert-deftest emrs-test-call-sync-returns-during-an-event-flood ()
  (let ((count 0) (emrs-drain-max 10))
    (emrs-test--with-instance (flood "probe" :ok :on-event (lambda (_i _e) (cl-incf count)))
      (emrs-test--with-instance (inst "probe" :ok)
        (emrs-send flood '(:emit 200000))
        (should (equal (emrs-call-sync inst '(:echo "x") 30) "x"))
        (should (< count 200000))
        (should (emrs-test--wait (lambda () (= count 200000)) 60))))))

(ert-deftest emrs-test-cancel-call ()
  (emrs-test--with-instance (inst "probe" :ok)
    (let* ((results nil)
           (call (emrs-call inst '(:slow 300) (lambda (reply err) (push (list reply err) results)))))
      (emrs-cancel call)
      (should (equal (plist-get (cadr (car results)) :kind) 'cancelled))
      (emrs-cancel call)
      (accept-process-output nil 0.5)
      (should (= 1 (length results))))))

(ert-deftest emrs-test-slow-instance-does-not-delay-another ()
  (emrs-test--with-instance (slow "probe" :ok)
    (emrs-test--with-instance (fast "probe" :ok)
      (emrs-send slow '(:slow 1500))
      (let ((start (float-time)))
        (should (equal (emrs-call-sync fast '(:echo "quick") 5) "quick"))
        (should (< (- (float-time) start) 0.5))))))

(ert-deftest emrs-test-encode-failure-of-reply ()
  (emrs-test--with-instance (inst "probe" :ok)
    (should (equal (seq-take (emrs-test--error (lambda () (emrs-call-sync inst '(:bad-reply) 5))) 2)
                   '(encode "cannot encode")))
    (should (equal (emrs-call-sync inst '(:echo "alive") 5) "alive"))))

(ert-deftest emrs-test-quit-during-call-sync-cancels-the-call ()
  (emrs-test--with-instance (inst "probe" :ok)
    (let ((timer (run-at-time 0.1 nil (lambda () (signal 'quit nil))))
          (start (float-time)))
      (unwind-protect
          (should (eq (condition-case nil
                          (emrs-call-sync inst '(:slow 3000))
                        (quit 'quit))
                      'quit))
        (cancel-timer timer))
      (should (< (- (float-time) start) 1.0))
      (should (= 0 (hash-table-count (emrs-instance-calls inst)))))))

(ert-deftest emrs-test-quit-while-sending-leaves-no-call-record ()
  (emrs-test--with-instance (inst "types" nil)
    (let ((results nil)
          (quit-once (lambda (&rest _) (signal 'quit nil))))
      (advice-add 'proper-list-p :before quit-once)
      (unwind-protect
          (should (eq (condition-case nil
                          (emrs-call inst '(:shape (:circle 1.0))
                                     (lambda (reply err) (push (list reply err) results)))
                        (quit 'quit))
                      'quit))
        (advice-remove 'proper-list-p quit-once))
      (should (= 0 (hash-table-count (emrs-instance-calls inst))))
      (should-not results))))

(ert-deftest emrs-test-module-drain-runs-with-quit-inhibited ()
  (emrs-test--with-instance (inst "probe" :ok)
    (let* ((seen nil)
           (record (lambda (&rest _) (push inhibit-quit seen))))
      (advice-add 'vector :before record)
      (unwind-protect
          (should (equal (emrs-call-sync inst '(:echo "x") 5) "x"))
        (advice-remove 'vector record))
      (should seen)
      (should (cl-every #'identity seen)))))

(ert-deftest emrs-test-panicking-serializer-is-an-encode-error ()
  (emrs-test--with-instance (inst "probe" :ok)
    (let ((other nil))
      (emrs-call inst '(:echo "other") (lambda (reply _err) (setq other reply)))
      (should (eq (car (emrs-test--error (lambda () (emrs-call-sync inst '(:panic-reply) 5))))
                  'encode))
      (should (emrs-test--wait (lambda () other)))
      (should (equal other "other"))
      (should (equal (emrs-call-sync inst '(:echo "alive") 5) "alive")))))

;;;; Events

(ert-deftest emrs-test-quit-in-a-callback-keeps-later-deliveries ()
  (let ((events nil))
    (emrs-test--with-instance (inst "probe" :ok
                                    :on-event (lambda (_i event)
                                                (when (equal event '(:tick 0)) (signal 'quit nil))
                                                (push event events)))
      (let* ((m (emrs-instance-module inst))
             (pipe (emrs--module-pipe m))
             (filter (process-filter pipe)))
        ;; Keep the filter from draining, so the quit happens in a drain
        ;; made from ordinary code, as it does inside `emrs-call-sync'.
        (set-process-filter pipe #'ignore)
        (unwind-protect
            (progn
              (emrs-send inst '(:emit 3))
              (sleep-for 0.2)
              (should (eq (condition-case nil (progn (emrs--drain m) nil) (quit 'quit)) 'quit)))
          (set-process-filter pipe filter))
        (should-not (emrs--module-dispatching m))
        (should (emrs-test--wait (lambda () (= 2 (length events)))))
        (should (equal (reverse events) '((:tick 1) (:tick 2))))))))

(ert-deftest emrs-test-events-in-order ()
  (let ((events nil) (seen-instance nil))
    (emrs-test--with-instance (inst "probe" :ok
                                    :on-event (lambda (i event)
                                                (setq seen-instance i)
                                                (push event events)))
      (should (= (emrs-call-sync inst '(:emit 3) 5) 3))
      (should (equal (reverse events) '((:tick 0) (:tick 1) (:tick 2))))
      (should (eq seen-instance inst)))))

(ert-deftest emrs-test-callback-error-does-not-lose-deliveries ()
  (let ((events nil) (warning-minimum-log-level :emergency))
    (emrs-test--with-instance (inst "probe" :ok
                                    :on-event (lambda (_i event)
                                                (when (equal event '(:tick 0)) (error "Boom"))
                                                (push event events)))
      (should (= (emrs-call-sync inst '(:emit 3) 5) 3))
      (should (equal (reverse events) '((:tick 1) (:tick 2))))
      (should (with-current-buffer "*emrs-log*"
                (save-excursion (goto-char (point-min))
                                (search-forward "error in on-event" nil t)))))))

(ert-deftest emrs-test-unencodable-event-is-logged ()
  (emrs-test--with-instance (inst "probe" :ok)
    (emrs-call-sync inst '(:bad-event) 5)
    (should (with-current-buffer "*emrs-log*"
              (save-excursion (goto-char (point-min))
                              (search-forward "an event could not be encoded: cannot encode" nil t))))))

(ert-deftest emrs-test-nested-call-sync-inside-a-callback ()
  (let ((inner nil))
    (emrs-test--with-instance (inst "probe" :ok
                                    :on-event (lambda (i event)
                                                (when (equal event '(:tick 0))
                                                  (setq inner (emrs-call-sync i '(:echo "inner") 5)))))
      (emrs-call-sync inst '(:emit 1) 5)
      (should (emrs-test--wait (lambda () inner)))
      (should (equal inner "inner")))))

(ert-deftest emrs-test-event-flood-arrives-completely ()
  (let ((count 0) (emrs-drain-max 100))
    (emrs-test--with-instance (inst "probe" :ok :on-event (lambda (_i _e) (cl-incf count)))
      (should (= (emrs-call-sync inst '(:emit 50000) 30) 50000))
      (should (emrs-test--wait (lambda () (= count 50000)) 30)))))

;;;; Streams

(ert-deftest emrs-test-stream-delivers-everything-in-order ()
  (emrs-test--with-instance (inst "probe" :ok)
    (let ((batches nil) (ends nil))
      (emrs-call-stream inst '(:count :n 5000 :capacity 8)
                        :on-batch (lambda (items) (push items batches))
                        :on-end (lambda (status err) (push (list status err) ends)))
      (should (emrs-test--wait (lambda () ends) 20))
      (should (equal ends '((done nil))))
      (should (cl-every #'consp batches))
      (should (equal (apply #'append (reverse batches)) (number-sequence 0 4999))))))

(ert-deftest emrs-test-wake-up-is-not-delayed-by-read-buffering ()
  ;; 800 items at capacity 8 need at least 100 wake-ups.  Emacs 30 delays
  ;; reading after short reads (`process-adaptive-read-buffering'), which
  ;; would cost 10 ms or more per wake-up here.
  (emrs-test--with-instance (inst "probe" :ok)
    (emrs-call-sync inst '(:echo "warm up") 5)
    (let ((count 0) (ends nil) (start (float-time)))
      (emrs-call-stream inst '(:count :n 800 :capacity 8)
                        :on-batch (lambda (items) (cl-incf count (length items)))
                        :on-end (lambda (status _err) (push status ends)))
      (should (emrs-test--wait (lambda () ends) 20))
      (should (= count 800))
      (should (< (- (float-time) start) 0.5)))))

(ert-deftest emrs-test-large-stream-keeps-emacs-responsive ()
  (emrs-test--with-instance (inst "probe" :ok)
    (let* ((count 0) (ends nil) (ticks 0)
           (timer (run-at-time 0 0.01 (lambda () (cl-incf ticks)))))
      (unwind-protect
          (progn
            (emrs-call-stream inst '(:count :n 200000 :capacity 1024)
                              :on-batch (lambda (items) (cl-incf count (length items)))
                              :on-end (lambda (status _err) (push status ends)))
            (should (emrs-test--wait (lambda () ends) 120))
            (should (equal ends '(done)))
            (should (= count 200000))
            (should (> ticks 5)))
        (cancel-timer timer)))))

(ert-deftest emrs-test-cancel-stream ()
  (let ((events nil))
    (emrs-test--with-instance (inst "probe" :ok :on-event (lambda (_i e) (push e events)))
      (let* ((received 0) (ends nil)
             (call (emrs-call-stream inst '(:endless)
                                     :on-batch (lambda (items) (cl-incf received (length items)))
                                     :on-end (lambda (status err) (push (list status err) ends)))))
        (should (emrs-test--wait (lambda () (> received 100))))
        (emrs-cancel call)
        (should (equal ends '((cancelled nil))))
        (let ((at-cancel received))
          (should (emrs-test--wait (lambda () (member '(:producer-stopped) events))))
          (should (= received at-cancel)))
        (emrs-cancel call)
        (should (= 1 (length ends)))))))

(ert-deftest emrs-test-cancel-stream-from-inside-on-batch ()
  (emrs-test--with-instance (inst "probe" :ok)
    (let* ((batches 0) (ends nil) call)
      (setq call (emrs-call-stream inst '(:endless)
                                   :on-batch (lambda (_items)
                                               (cl-incf batches)
                                               (emrs-cancel call))
                                   :on-end (lambda (status _err) (push status ends))))
      (should (emrs-test--wait (lambda () ends)))
      (accept-process-output nil 0.1)
      (should (= batches 1))
      (should (equal ends '(cancelled))))))

(ert-deftest emrs-test-sync-call-inside-on-batch-keeps-stream-order ()
  (emrs-test--with-instance (inst "probe" :ok)
    (let ((a nil) (b nil) (ends nil))
      (emrs-call-stream inst '(:count :n 3000 :capacity 8)
                        :on-batch (lambda (items)
                                    (setq a (append a items))
                                    (emrs-call-sync inst '(:echo "nested") 5))
                        :on-end (lambda (status _err) (push status ends)))
      (emrs-call-stream inst '(:count :n 3000 :capacity 8)
                        :on-batch (lambda (items) (setq b (append b items)))
                        :on-end (lambda (status _err) (push status ends)))
      (should (emrs-test--wait (lambda () (= 2 (length ends))) 60))
      (should (equal ends '(done done)))
      (should (equal a (number-sequence 0 2999)))
      (should (equal b (number-sequence 0 2999))))))

(ert-deftest emrs-test-sync-call-in-every-batch-does-not-recurse-without-bound ()
  (emrs-test--with-instance (inst "probe" :ok)
    (let ((count 0) (ends nil) (depth 0) (max-depth 0))
      (emrs-call-stream inst '(:count :n 4000 :capacity 4)
                        :on-batch (lambda (items)
                                    (cl-incf count (length items))
                                    (cl-incf depth)
                                    (setq max-depth (max max-depth depth))
                                    (unwind-protect (emrs-call-sync inst '(:echo "nested") 5)
                                      (cl-decf depth)))
                        :on-end (lambda (status _err) (push status ends)))
      (should (emrs-test--wait (lambda () ends) 120))
      (should (equal ends '(done)))
      (should (= count 4000))
      (should (= max-depth 1)))))

(ert-deftest emrs-test-finished-stream-survives-stop ()
  (let ((items nil) (ends nil)
        (inst (emrs-start 'emrs-test "probe" :ok)))
    (emrs-call-stream inst '(:count :n 10 :capacity 64)
                      :on-batch (lambda (batch) (setq items (append items batch)))
                      :on-end (lambda (status err) (push (list status err) ends)))
    (sleep-for 0.3)
    (emrs-stop inst)
    (should (emrs-test--wait (lambda () ends)))
    (should (equal ends '((done nil))))
    (should (equal items (number-sequence 0 9)))))

(ert-deftest emrs-test-plain-reply-to-stream-call ()
  (emrs-test--with-instance (inst "probe" :ok)
    (let ((batches nil) (ends nil))
      (emrs-call-stream inst '(:echo "one")
                        :on-batch (lambda (items) (push items batches))
                        :on-end (lambda (status err) (push (list status err) ends)))
      (should (emrs-test--wait (lambda () ends)))
      (should (equal batches '(("one"))))
      (should (equal ends '((done nil)))))))

(ert-deftest emrs-test-stream-answer-to-plain-call ()
  (emrs-test--with-instance (inst "probe" :ok)
    (should (eq (car (emrs-test--error
                      (lambda () (emrs-call-sync inst '(:count :n 3 :capacity 4) 5))))
                'protocol))))

(ert-deftest emrs-test-unencodable-item-fails-the-stream ()
  (emrs-test--with-instance (inst "probe" :ok)
    (let ((batches nil) (ends nil))
      (emrs-call-stream inst '(:bad-item)
                        :on-batch (lambda (items) (push items batches))
                        :on-end (lambda (status err) (push (list status (plist-get err :kind)) ends)))
      (should (emrs-test--wait (lambda () ends)))
      (accept-process-output nil 0.05)
      (should (equal batches '((1))))
      (should (equal ends '((failed encode)))))))

;;;; Synchronous streams

(ert-deftest emrs-test-stream-sync-returns-all-items-in-order ()
  (emrs-test--with-instance (inst "probe" :ok)
    (should (equal (emrs-call-stream-sync inst '(:count :n 5000 :capacity 8) 20)
                   (number-sequence 0 4999)))
    (should (equal (emrs-call-stream-sync inst '(:count :n 0 :capacity 8) 5) nil))
    (should (equal (emrs-call-stream-sync inst '(:echo "one") 5) '("one")))
    (should (= 0 (hash-table-count (emrs-instance-calls inst))))))

(ert-deftest emrs-test-stream-sync-signals-a-failed-stream ()
  (emrs-test--with-instance (inst "probe" :ok)
    (should (eq (car (emrs-test--error (lambda () (emrs-call-stream-sync inst '(:bad-item) 5))))
                'encode))
    (should (equal (seq-take (emrs-test--error (lambda () (emrs-call-stream-sync inst '(:fail) 5))) 2)
                   '(service "nope")))
    (should (equal (emrs-call-stream-sync inst '(:count :n 3 :capacity 8) 5) '(0 1 2)))))

(ert-deftest emrs-test-stream-sync-timeout-cancels-the-stream ()
  (let ((events nil))
    (emrs-test--with-instance (inst "probe" :ok :on-event (lambda (_i e) (push e events)))
      (let ((start (float-time)))
        (should (eq (car (emrs-test--error (lambda () (emrs-call-stream-sync inst '(:endless) 0.2))))
                    'timeout))
        (should (< (- (float-time) start) 1.0)))
      (should (= 0 (hash-table-count (emrs-instance-calls inst))))
      (should (emrs-test--wait (lambda () (member '(:producer-stopped) events)))))))

(ert-deftest emrs-test-stream-sync-quit-cancels-the-stream ()
  (let ((events nil))
    (emrs-test--with-instance (inst "probe" :ok :on-event (lambda (_i e) (push e events)))
      (let ((timer (run-at-time 0.1 nil (lambda () (signal 'quit nil)))))
        (unwind-protect
            (should (eq (condition-case nil
                            (emrs-call-stream-sync inst '(:endless))
                          (quit 'quit))
                        'quit))
          (cancel-timer timer)))
      (should (= 0 (hash-table-count (emrs-instance-calls inst))))
      (should (emrs-test--wait (lambda () (member '(:producer-stopped) events)))))))

(ert-deftest emrs-test-stream-sync-inside-a-callback ()
  (emrs-test--with-instance (inst "probe" :ok)
    (let ((result nil) (order nil))
      (emrs-call inst '(:echo "outer")
                 (lambda (_reply _err)
                   (emrs-call inst '(:echo "later") (lambda (&rest _) (push 'later order)))
                   (setq result (emrs-call-stream-sync inst '(:count :n 3000 :capacity 8) 20))
                   (push 'stream order)))
      (should (emrs-test--wait (lambda () (memq 'later order)) 20))
      (should (equal result (number-sequence 0 2999)))
      (should (equal order '(later stream))))))

(ert-deftest emrs-test-stream-sync-instance-stops-while-waiting ()
  (emrs-test--with-instance (inst "probe" :ok)
    (let ((timer (run-at-time 0.1 nil #'emrs-stop inst)))
      (unwind-protect
          (should (eq (car (emrs-test--error (lambda () (emrs-call-stream-sync inst '(:endless) 5))))
                      'stopped))
        (cancel-timer timer)))))

;;;; Pending quits

;; Real `C-g' and `while-no-input' set `quit-flag'; Emacs then quits at the
;; next point where quitting is allowed, which `(signal 'quit nil)' at a
;; chosen place does not show.

(defun emrs-test--quits (function)
  "Call FUNCTION with quitting allowed and return its value.
Return `quit' if a quit ended it.  A pending quit never leaves this function."
  (let ((inhibit-quit t))
    (prog1 (condition-case nil
               (let ((inhibit-quit nil))
                 (prog1 (funcall function)
                   (eval '(ignore nil) t)))
             (quit 'quit))
      (setq quit-flag nil))))

(defmacro emrs-test--with-quit-after (function &rest body)
  "Run BODY while a quit is pending whenever the module function FUNCTION returns.
As for a real module function, the quit acts right there if it can."
  (declare (indent 1))
  `(let ((leave-quit (lambda (original &rest args)
                       (prog1 (let ((inhibit-quit t)) (apply original args))
                         (setq quit-flag t)
                         (eval '(ignore nil) t)))))
     (advice-add ,function :around leave-quit)
     (unwind-protect (progn ,@body)
       (advice-remove ,function leave-quit))))

(ert-deftest emrs-test-pending-quit-during-drain-loses-no-delivery ()
  (emrs-test--with-instance (inst "probe" :ok)
    (dolist (flag '(t input))
      (let ((items nil) (ends nil) (quits 0))
        (emrs-call-stream inst '(:count :n 3000 :capacity 8)
                          :on-batch (lambda (batch) (setq items (append items batch)))
                          :on-end (lambda (status err) (push (list status err) ends)))
        (dotimes (_ 30)
          (let* ((drains 0)
                 (quit-later (lambda (original max)
                               (prog1 (funcall original max)
                                 (when (= 2 (cl-incf drains)) (setq quit-flag flag)))))
                 (result (emrs-test--quits
                          (lambda ()
                            (advice-add 'emrs-test--emrs-drain :around quit-later)
                            (unwind-protect
                                (catch 'input
                                  (let ((throw-on-input 'input))
                                    (emrs-call-sync inst '(:slow 5) 5)
                                    (eval '(ignore nil) t)
                                    'finished))
                              (advice-remove 'emrs-test--emrs-drain quit-later))))))
            (unless (eq result 'finished) (cl-incf quits))))
        (should (> quits 0))
        (should (emrs-test--wait (lambda () ends) 20))
        (should (equal ends '((done nil))))
        (should (equal items (number-sequence 0 2999)))))
    (should (= 0 (hash-table-count (emrs-instance-calls inst))))))

(ert-deftest emrs-test-pending-quit-does-not-abort-another-callback ()
  (let ((begun nil) (finished nil))
    (emrs-test--with-instance (inst "probe" :ok
                                    :on-event (lambda (_i event)
                                                (push event begun)
                                                (when (equal event '(:tick 1)) (setq quit-flag t))
                                                (ignore event)
                                                (push event finished)))
      (should (eq (emrs-test--quits (lambda () (emrs-call-sync inst '(:emit 4) 5))) 'quit))
      (should (= 0 (hash-table-count (emrs-instance-calls inst))))
      (should (emrs-test--wait (lambda () (= 4 (length finished)))))
      (should (equal (reverse begun) '((:tick 0) (:tick 1) (:tick 2) (:tick 3))))
      (should (equal finished begun)))))

(ert-deftest emrs-test-quit-in-a-call-made-by-a-filter-callback ()
  (let ((events nil) (quit nil) (elapsed nil))
    (emrs-test--with-instance (inst "probe" :ok
                                    :on-event (lambda (_i event) (push event events)))
      (emrs-test--with-instance (slow "probe" :ok)
        (emrs-call inst '(:echo "outer")
                   (lambda (_reply _err)
                     (let ((start (float-time)))
                       (condition-case nil
                           (emrs-call-sync slow '(:slow 3000))
                         (quit (setq quit t elapsed (- (float-time) start))
                               (signal 'quit nil))))))
        (emrs-send inst '(:emit 3))
        (let ((timer (run-at-time 0.2 nil (lambda () (setq quit-flag t)))))
          (unwind-protect
              ;; The callback ends early and the quit still reaches this code.
              (should (eq (emrs-test--quits (lambda () (emrs-test--wait #'ignore 6))) 'quit))
            (cancel-timer timer)))
        (should quit)
        (should (< elapsed 1.0))
        (should (= 0 (hash-table-count (emrs-instance-calls slow))))
        (should (emrs-test--wait (lambda () (= 3 (length events)))))
        (should (equal (reverse events) '((:tick 0) (:tick 1) (:tick 2))))))))

(ert-deftest emrs-test-quit-in-a-callback-that-allows-quitting ()
  ;; When input arrives, Emacs sets `quit-flag' to the value of
  ;; `throw-on-input', which `while-no-input' binds; for `C-g' it sets it to
  ;; t.  The advice does that during a drain of the wait, where quitting is
  ;; inhibited, so that the wait itself has to notice it.
  (emrs-test--with-instance (inst "probe" :ok)
    (dolist (case '(input quit))
      (let* ((sync (lambda () (emrs-call-sync inst '(:slow 300) 5)))
             (drains 0) (result nil) (after 'unset)
             (interrupt (lambda (original max)
                          (prog1 (funcall original max)
                            (when (= 2 (cl-incf drains))
                              (setq quit-flag (if (eq case 'input) throw-on-input t))))))
             (callback (lambda (_reply _err)
                         (advice-add 'emrs-test--emrs-drain :around interrupt)
                         (unwind-protect
                             (setq result
                                   (if (eq case 'input)
                                       (list (while-no-input (funcall sync)))
                                     (condition-case nil
                                         (let ((inhibit-quit nil)) (funcall sync))
                                       (quit 'quit))))
                           (advice-remove 'emrs-test--emrs-drain interrupt))
                         (setq after quit-flag))))
        (should (eq (emrs-test--quits
                     (lambda ()
                       (emrs-call inst '(:echo "outer") callback)
                       (emrs-test--wait (lambda () (not (eq after 'unset))))
                       'no-quit))
                    'no-quit))
        ;; `while-no-input' returns t when input arrives.
        (should (equal result (if (eq case 'input) '(t) 'quit)))
        (should (null after))
        (should (= 0 (hash-table-count (emrs-instance-calls inst))))))))

(ert-deftest emrs-test-inhibited-quit-stays-pending ()
  (emrs-test--with-instance (inst "probe" :ok)
    (let ((reply nil))
      (should (eq (emrs-test--quits
                   (lambda ()
                     (let ((inhibit-quit t))
                       (setq quit-flag t)
                       (setq reply (emrs-call-sync inst '(:slow 50) 5)))))
                  'quit))
      (should (equal reply 50)))))

(ert-deftest emrs-test-pending-quit-after-send-cancels-the-request ()
  (let ((events nil) (ends nil))
    (emrs-test--with-instance (inst "probe" :ok :on-event (lambda (_i e) (push e events)))
      (emrs-test--with-quit-after 'emrs-test--emrs-send
        (should (eq (emrs-test--quits
                     (lambda ()
                       (emrs-call-stream inst '(:endless)
                                         :on-end (lambda (&rest args) (push args ends)))))
                    'quit)))
      (should (= 0 (hash-table-count (emrs-instance-calls inst))))
      (should (emrs-test--wait (lambda () (member '(:producer-stopped) events))))
      (should-not ends))))

(ert-deftest emrs-test-pending-quit-after-start-keeps-the-instance ()
  (let ((inst nil) (exits nil))
    (emrs-test--with-quit-after 'emrs-test--emrs-start
      (should (eq (emrs-test--quits
                   (lambda ()
                     (setq inst (emrs-start 'emrs-test "probe" :ok
                                            :on-exit (lambda (_i status _e) (push status exits))))))
                  'quit)))
    (should inst)
    (emrs-stop inst)
    (should (emrs-test--wait (lambda () exits)))
    (should (equal exits '(stopped)))))

(ert-deftest emrs-test-pending-quit-during-cancel-and-stop ()
  (let* ((ends nil) (exits nil)
         (inst (emrs-start 'emrs-test "probe" :ok
                           :on-exit (lambda (_i status _e) (push status exits)))))
    (let ((call (emrs-call-stream inst '(:endless)
                                  :on-end (lambda (status _err) (push status ends)))))
      (emrs-test--with-quit-after 'emrs-test--emrs-cancel
        (should (eq (emrs-test--quits (lambda () (emrs-cancel call))) 'quit)))
      (should (equal ends '(cancelled)))
      ;; A quit just before the module is told to stop.
      (let ((quit-first (lambda (&rest _) (setq quit-flag t) (eval '(ignore nil) t))))
        (advice-add 'emrs-test--emrs-stop :before quit-first)
        (unwind-protect
            (should (eq (emrs-test--quits (lambda () (emrs-stop inst))) 'quit))
          (advice-remove 'emrs-test--emrs-stop quit-first)))
      (should (emrs-test--wait (lambda () exits)))
      (should (equal exits '(stopped))))))

;;;; Waits inside waits

(ert-deftest emrs-test-timer-that-waits-during-call-sync-gets-its-answers ()
  (emrs-test--with-instance (outer "probe" :ok)
    (emrs-test--with-instance (inner "probe" :ok)
      (let* ((replies nil) (items nil) (elapsed nil)
             (work (lambda ()
                     (let ((start (float-time)) (end nil))
                       (dotimes (i 3)
                         (emrs-call inner (list :echo (number-to-string i))
                                    (lambda (reply _err) (push reply replies)))
                         (emrs-test--wait (lambda () (= (length replies) (1+ i))) 2))
                       (emrs-call-stream inner '(:count :n 200 :capacity 8)
                                         :on-batch (lambda (batch) (setq items (append items batch)))
                                         :on-end (lambda (status _err) (setq end status)))
                       (emrs-test--wait (lambda () end) 2)
                       (setq elapsed (- (float-time) start)))))
             (timer (run-at-time 0.05 nil work)))
        (unwind-protect
            (should (= (emrs-call-sync outer '(:slow 300) 20) 300))
          (cancel-timer timer))
        (should (equal replies '("2" "1" "0")))
        (should (equal items (number-sequence 0 199)))
        (should (< elapsed 1.5))))))

(ert-deftest emrs-test-sentinel-that-waits-during-call-sync-gets-its-answer ()
  (emrs-test--with-instance (outer "probe" :ok)
    (emrs-test--with-instance (inner "probe" :ok)
      (let* ((reply nil) (in-time nil)
             (process (make-process
                       :name "emrs-test-exits" :noquery t :connection-type 'pipe
                       :command '("sh" "-c" "sleep 0.1")
                       :sentinel (lambda (&rest _)
                                   (emrs-call inner '(:echo "s") (lambda (r _e) (setq reply r)))
                                   (setq in-time (emrs-test--wait (lambda () reply) 2))))))
        (unwind-protect
            (progn
              (should (= (emrs-call-sync outer '(:slow 500) 20) 500))
              (should (emrs-test--wait (lambda () reply)))
              (should (equal in-time "s")))
          (delete-process process))))))

(ert-deftest emrs-test-timer-that-calls-sync-during-a-callback-that-waits ()
  ;; The wait of the timer fetches the answer of the wait it interrupted.
  (emrs-test--with-instance (a "probe" :ok)
    (emrs-test--with-instance (b "probe" :ok)
      (let ((first nil) (second nil) (timer nil))
        (emrs-call a '(:echo "outer")
                   (lambda (_reply _err)
                     (setq timer (run-at-time
                                  0.05 nil (lambda () (setq second (emrs-call-sync b '(:slow 400) 5)))))
                     (setq first (emrs-call-sync a '(:slow 200) 5))))
        (unwind-protect
            (should (emrs-test--wait (lambda () first)))
          (cancel-timer timer))
        (should (= first 200))
        (should (= second 400))))))

(defun emrs-test--pending-items (inst)
  "Return the number of stream items fetched for the module of INST but not dispatched."
  (cl-loop for delivery in (emrs--module-pending (emrs-instance-module inst))
           when (eq (aref delivery 0) 'items)
           sum (length (aref delivery 3))))

(defun emrs-test--pending-after (wait &rest capacities)
  "Return the most items pending after a callback called WAIT during streams.
WAIT gets the instance that sends the streams, one for each of CAPACITIES.
Their producers are fast and do not occupy the instance.  Check that all
items arrive in order in the end."
  (emrs-test--with-instance (inst "probe" :ok)
    (let ((pending nil) (waiting nil) (streams nil))
      (dolist (capacity capacities)
        (let ((stream (list nil nil)))
          (push stream streams)
          (setcar stream
                  (emrs-call-stream inst `(:count :n 100000000 :capacity ,capacity)
                                    :on-batch
                                    (lambda (batch)
                                      (unless waiting
                                        (setq waiting t)
                                        (funcall wait inst)
                                        (setq pending (emrs-test--pending-items inst)))
                                      (push batch (cdr stream)))))))
      (should (emrs-test--wait (lambda () (and pending (= 0 (emrs-test--pending-items inst)))) 20))
      (dolist (stream streams)
        (emrs-cancel (car stream))
        (let ((items (apply #'append (reverse (cdr stream)))))
          (should items)
          (should (equal items (number-sequence 0 (1- (length items)))))))
      pending)))

(ert-deftest emrs-test-backpressure-holds-while-a-callback-waits ()
  (should (< (emrs-test--pending-after (lambda (_inst) (emrs-test--wait #'ignore 0.5)) 8) 100))
  (emrs-test--with-instance (slow "probe" :ok)
    (should (< (emrs-test--pending-after (lambda (_inst) (emrs-call-sync slow '(:slow 500) 5)) 8)
               2000))))

(ert-deftest emrs-test-backpressure-holds-with-many-items-in-flight ()
  ;; Every fetch is full here: more than `emrs-drain-max' items are queued.
  (emrs-test--with-instance (slow "probe" :ok)
    (dolist (capacities '((1024) (300 300)))
      (should (< (apply #'emrs-test--pending-after
                        (lambda (_inst) (emrs-call-sync slow '(:slow 1000) 20))
                        capacities)
                 100000)))))

(ert-deftest emrs-test-short-waits-beside-a-stream-miss-no-wake-up ()
  ;; The module sends no second wake-up before a drain.  A wait that sleeps
  ;; after it has read one without draining does so for 0.1 s.
  (emrs-test--with-instance (slow "probe" :ok)
    (let ((late 0))
      (emrs-test--pending-after
       (lambda (_inst)
         (dotimes (_ 500)
           (let ((start (float-time)))
             (emrs-call-sync slow '(:slow 1) 5)
             (when (> (- (float-time) start) 0.09) (cl-incf late)))))
       64)
      (should (< late 5)))))

(ert-deftest emrs-test-backpressure-holds-in-the-instance-waited-for ()
  ;; The instance has answered a later request than the stream's, so its
  ;; handler does not send the stream and the answer is not behind it.
  (should (< (emrs-test--pending-after (lambda (inst)
                                         (emrs-call-sync inst '(:echo "x") 5)
                                         (emrs-call-sync inst '(:slow 1000) 20))
                                       64)
             10000)))

(ert-deftest emrs-test-timeout-beside-a-fast-stream-in-a-callback ()
  (emrs-test--with-instance (slow "probe" :ok)
    (let ((kind nil) (elapsed nil))
      (emrs-test--pending-after
       (lambda (_inst)
         (let ((start (float-time)))
           (setq kind (car (emrs-test--error (lambda () (emrs-call-sync slow '(:slow 2000) 0.5))))
                 elapsed (- (float-time) start))))
       1024)
      (should (eq kind 'timeout))
      (should (<= 0.5 elapsed 1.0)))))

;; The wait fetches with pauses, and 4,096 items are queued before the answer.
(ert-deftest emrs-test-answer-just-before-the-timeout-in-a-callback ()
  (emrs-test--with-instance (slow "probe" :ok)
    (let ((reply nil))
      (emrs-test--pending-after
       (lambda (_inst)
         (setq reply (condition-case err
                         (emrs-call-sync slow '(:slow 2000) 2.2)
                       (emrs-error (cdr err)))))
       4096)
      (should (equal reply 2000)))))

;; A pause delays only the next fetch, so the answer is still in the module
;; at the deadline, behind up to as many items as the stream's capacity.
(ert-deftest emrs-test-answer-behind-many-items-at-the-timeout ()
  (emrs-test--with-instance (slow "probe" :ok)
    (dolist (capacity '(8192 16384))
      (let ((reply nil))
        (emrs-test--pending-after
         (lambda (_inst)
           (setq reply (condition-case err
                           (emrs-call-sync slow '(:slow 1000) 1.2)
                         (emrs-error (cdr err)))))
         capacity)
        (should (equal reply 1000))))))

;; No capacity limits events, so there may be too many to look at them all.
;; With module assertions, fetching these at once would take minutes.
(ert-deftest emrs-test-timeout-beside-an-event-flood-in-a-callback ()
  (emrs-test--with-instance (slow "probe" :ok)
    (let ((events nil) (kind nil) (elapsed nil))
      (emrs-test--with-instance (inst "probe" :ok
                                      :on-event (lambda (_i event) (push (cadr event) events)))
        (emrs-call slow '(:echo "outer")
                   (lambda (_reply _err)
                     (emrs-send inst '(:emit 100000))
                     (let ((start (float-time)))
                       (setq kind (car (emrs-test--error
                                        (lambda () (emrs-call-sync slow '(:slow 3000) 0.5))))
                             elapsed (- (float-time) start)))))
        (should (emrs-test--wait (lambda () elapsed) 20))
        (should (eq kind 'timeout))
        (should (< elapsed 2.5))
        (should (emrs-test--wait (lambda () (= (length events) 100000)) 60))
        (should (equal (nreverse events) (number-sequence 0 99999)))))))

(ert-deftest emrs-test-timeout-with-events-behind-a-full-stream ()
  ;; The first 5,000 deliveries are items of a stream, whose capacity limits
  ;; them.  The events behind them have no limit.
  (emrs-test--with-instance (slow "probe" :ok)
    (let ((events 0) (kind nil) (elapsed nil) (stream nil)
          ;; Let the services queue deliveries without fetching any.
          (block (lambda (seconds)
                   (let ((end (+ (float-time) seconds)))
                     (while (< (float-time) end))))))
      (emrs-test--with-instance (inst "probe" :ok :on-event (lambda (&rest _) (cl-incf events)))
        (emrs-call slow '(:echo "outer")
                   (lambda (_reply _err)
                     (setq stream (emrs-call-stream inst '(:count :n 100000000 :capacity 16384)))
                     (funcall block 0.3)
                     (emrs-send inst '(:emit 20000))
                     (funcall block 0.5)
                     (let ((start (float-time)))
                       (setq kind (car (emrs-test--error
                                        (lambda () (emrs-call-sync slow '(:slow 1000) 0.05))))
                             elapsed (- (float-time) start)))
                     (emrs-cancel stream)))
        (should (emrs-test--wait (lambda () elapsed) 20))
        (should (eq kind 'timeout))
        (should (< elapsed 4))
        (should (emrs-test--wait (lambda () (= events 20000)) 60))))))

(ert-deftest emrs-test-cancelled-stream-does-not-end-backpressure ()
  ;; The answer of INST is behind a stream of its handler, so the wait may
  ;; not pause for long, until a timer cancels that stream.
  (emrs-test--with-instance (inst "probe" :ok)
    (let ((timer nil))
      (should (< (emrs-test--pending-after
                  (lambda (_other)
                    (let ((call (emrs-call-stream inst '(:count-in-handler :n 100000000 :capacity 64))))
                      (setq timer (run-at-time 0.05 nil #'emrs-cancel call))
                      (should (= (emrs-call-sync inst '(:slow 2000) 20) 2000))))
                  64)
                 35000))
      (should timer))))

(defun emrs-test--with-clock-set-back (function)
  "Call FUNCTION while the clock goes back by 5 s after 0.1 s.
Return its value and the seconds it really took.  Without an argument,
`float-time' tells the time of the clock that goes back."
  (let* ((start nil)
         (elapsed (lambda () (float-time (time-subtract nil start))))
         (set-back (lambda (original &rest args)
                     (if args
                         (apply original args)
                       (- (funcall original) (if (> (funcall elapsed) 0.1) 5 0))))))
    (advice-add 'float-time :around set-back)
    (unwind-protect
        ;; Advising a primitive may take longer than 0.1 s.
        (let ((value (progn (setq start (current-time)) (funcall function))))
          (list value (funcall elapsed)))
      (advice-remove 'float-time set-back))))

(ert-deftest emrs-test-clock-set-back-during-a-wait ()
  (dolist (in-callback '(nil t))
    ;; Each case is (MILLISECONDS TIMEOUT RESULT SECONDS).
    (dolist (case '((300 nil 300 0.3) (1500 0.5 timeout 0.5)))
      ;; An instance that timed out is still busy, so take a new one.
      (emrs-test--with-instance (inst "probe" :ok)
        (pcase-let* ((`(,milliseconds ,timeout ,expected ,seconds) case)
                     (result nil)
                     (wait (lambda (&rest _)
                             (setq result
                                   (emrs-test--with-clock-set-back
                                    (lambda ()
                                      (condition-case err
                                          (emrs-call-sync inst (list :slow milliseconds) timeout)
                                        (emrs-error (cadr err)))))))))
          (if in-callback
              ;; Beside a stream that makes the wait pause.
              (emrs-test--pending-after wait 1024)
            (funcall wait))
          (should (equal (car result) expected))
          (should (<= seconds (cadr result) (+ seconds 0.5))))))))

(ert-deftest emrs-test-call-sync-behind-a-stream-of-the-handler ()
  ;; The answer comes only when the handler has sent the whole stream.
  (emrs-test--with-instance (inst "probe" :ok)
    (let ((reply nil) (batches nil) (ends nil))
      (emrs-call-stream inst '(:count-in-handler :n 20000 :capacity 64)
                        :on-batch (lambda (batch)
                                    (unless reply
                                      (setq reply (or (emrs-test--error
                                                       (lambda ()
                                                         (setq reply (emrs-call-sync inst '(:echo "hi") 5))
                                                         nil))
                                                      reply)))
                                    (push batch batches))
                        :on-end (lambda (status err) (push (list status err) ends)))
      (should (emrs-test--wait (lambda () ends) 30))
      (should (equal reply "hi"))
      (should (equal ends '((done nil))))
      (should (equal (apply #'append (reverse batches)) (number-sequence 0 19999))))))

(ert-deftest emrs-test-call-sync-in-a-callback-notices-the-answer-at-once ()
  (emrs-test--with-instance (inst "probe" :ok)
    (cl-flet ((seconds ()
                (let ((start (float-time)))
                  (emrs-call-sync inst '(:slow 1000) 10)
                  (- (float-time) start))))
      ;; Compared with a wait outside a callback, because the handler's sleep
      ;; itself can take longer.  A wait that notices the answer late takes
      ;; 0.1 s more in every round; a busy machine does so in some.
      (should
       (cl-loop repeat 5
                thereis (let ((outside (seconds)) (inside nil))
                          (emrs-call inst '(:echo "outer")
                                     (lambda (_reply _err) (setq inside (seconds))))
                          (should (emrs-test--wait (lambda () inside) 10))
                          (< (- inside outside) 0.05)))))))

(ert-deftest emrs-test-call-sync-in-another-thread ()
  (skip-unless (featurep 'threads))
  (emrs-test--with-instance (inst "probe" :ok)
    (let* ((result nil)
           (thread (make-thread
                    (lambda ()
                      (setq result (condition-case err
                                       (list (emrs-call-sync inst '(:slow 100) 5)
                                             (emrs-call-stream-sync inst '(:count :n 100 :capacity 8) 5))
                                     (error err)))))))
      (should (emrs-test--wait (lambda () result) 10))
      (thread-join thread)
      (should (equal result (list 100 (number-sequence 0 99)))))))

(ert-deftest emrs-test-call-sync-in-a-thread-that-a-callback-waits-for ()
  (skip-unless (featurep 'threads))
  (let ((result nil) (seen 'none))
    (emrs-test--with-instance (inst "probe" :ok
                                    :on-event (lambda (_i _event)
                                                (setq seen (emrs-test--wait (lambda () result) 2))))
      (let ((thread (make-thread (lambda ()
                                   (emrs-send inst '(:slow 50))
                                   (setq result (emrs-call-sync inst '(:emit 1) 5)))))
            (start nil))
        ;; The thread keeps the global lock from here until it waits.
        (while (= 0 (hash-table-count (emrs-instance-calls inst)))
          (thread-yield))
        ;; Without giving the thread a chance to run, let the event and the
        ;; reply queue up, so that this thread fetches both at once.
        (setq start (float-time))
        (while (< (- (float-time) start) 0.2))
        (emrs--drain (emrs-instance-module inst))
        (should (emrs-test--wait (lambda () (not (eq seen 'none)))))
        (thread-join thread)
        (should (equal seen 1))))))

;;;; Log buffer

(ert-deftest emrs-test-read-only-log-buffer-breaks-nothing ()
  (let ((events nil) (warning-minimum-log-level :emergency))
    (emrs-test--with-instance (inst "probe" :ok
                                    :on-event (lambda (_i event)
                                                (when (equal event '(:tick 0)) (error "Boom read-only"))
                                                (push event events)))
      (with-current-buffer (get-buffer-create "*emrs-log*") (setq buffer-read-only t))
      (unwind-protect
          (progn
            (should (equal (emrs-test--error (lambda () (emrs-call-sync inst '(:bad-event) 5))) nil))
            (should (= (emrs-call-sync inst '(:emit 2) 5) 2))
            (should (equal events '((:tick 1))))
            (should (with-current-buffer "*emrs-log*"
                      (save-excursion (goto-char (point-min))
                                      (search-forward "Boom read-only" nil t))))
            ;; A buffer that refuses the text altogether.
            (with-current-buffer "*emrs-log*"
              (add-hook 'before-change-functions (lambda (&rest _) (error "No")) nil t))
            (should (= (emrs-call-sync inst '(:emit 2) 5) 2))
            (should (equal events '((:tick 1) (:tick 1)))))
        (kill-buffer "*emrs-log*")))))

;;;; Several modules

(defun emrs-test--define-lisp-module (name protocol version)
  "Define the module NAME (a symbol) in Lisp, as built with emrs VERSION.
It speaks PROTOCOL and hosts a service that answers with its request."
  (let* ((pipe nil) (queue nil) (ids 0)
         (wake (lambda ()
                 (run-at-time 0 nil (lambda () (funcall (process-filter pipe) pipe "x")))))
         (define (lambda (op function)
                   (defalias (intern (format "%s--emrs-%s" name op)) function))))
    (funcall define 'info (lambda () (list :protocol protocol :emrs version
                                           :module (symbol-name name) :services '("echo"))))
    (funcall define 'attach (lambda (process) (setq pipe process) nil))
    (funcall define 'start (lambda (_service _args) (cl-incf ids)))
    (funcall define 'send (lambda (id request call _mode)
                            (setq queue (append queue (list (vector 'reply id call request))))
                            (funcall wake)))
    (funcall define 'cancel #'ignore)
    (funcall define 'stop (lambda (id)
                            (setq queue (append queue (list (vector 'state id nil '(stopped)))))
                            (funcall wake)))
    (funcall define 'drain (lambda (max) (prog1 (take max queue) (setq queue (nthcdr max queue)))))
    (funcall define 'shutdown (lambda (_timeout) t))
    (provide (intern (format "%s-module" name)))))

(ert-deftest emrs-test-modules-of-different-versions-coexist ()
  (let ((emrs--modules (copy-hash-table emrs--modules)))
    (emrs-test--define-lisp-module 'emrs-older 1 "0.0.1")
    (emrs-test--define-lisp-module 'emrs-newer 99 "9.0.0")
    (let* ((exits nil) (events nil) (replies nil)
           (other (emrs-start 'emrs-older "echo" nil
                              :on-exit (lambda (_i status _e) (push status exits)))))
      (emrs-test--with-instance (inst "probe" :ok :on-event (lambda (_i e) (push e events)))
        (should-not (equal (plist-get (emrs-module-info 'emrs-older) :emrs)
                           (plist-get (emrs-module-info 'emrs-test) :emrs)))
        ;; The module with an unknown protocol is refused; the others go on.
        (should (eq (car (emrs-test--error (lambda () (emrs-start 'emrs-newer "echo" nil))))
                    'protocol))
        ;; Instance and call ids of the two modules overlap.
        (dotimes (i 5)
          (emrs-call other (list 'older i) (lambda (reply _e) (push reply replies)))
          (emrs-call inst (list :echo (format "real %d" i)) (lambda (reply _e) (push reply replies))))
        (should (equal (emrs-call-sync inst '(:emit 2) 5) 2))
        (should (equal (emrs-call-sync other 'direct 5) 'direct))
        (should (emrs-test--wait (lambda () (= 10 (length replies)))))
        (should (equal (cl-remove-if-not #'consp (reverse replies))
                       (mapcar (lambda (i) (list 'older i)) (number-sequence 0 4))))
        (should (equal (cl-remove-if-not #'stringp (reverse replies))
                       (mapcar (lambda (i) (format "real %d" i)) (number-sequence 0 4))))
        (should (equal events '((:tick 1) (:tick 0))))
        (emrs-stop other)
        (should (emrs-test--wait (lambda () exits)))
        (should (equal exits '(stopped)))
        (should (equal (emrs-call-sync inst '(:echo "alive") 5) "alive"))))))

(ert-deftest emrs-test-shutdown-timeout-covers-all-modules ()
  (let ((emrs--modules (make-hash-table :test 'eq))
        (emrs-shutdown-timeout 0.4)
        (asked nil))
    (dolist (name '(emrs-slow-a emrs-slow-b emrs-slow-c))
      (puthash name (emrs--make-module :name name) emrs--modules)
      (defalias (intern (format "%s--emrs-shutdown" name))
        (lambda (timeout)
          (cl-pushnew name asked)
          ;; Like a module whose service never stops.
          (sleep-for timeout)
          nil)))
    (let ((start (float-time)))
      (emrs--shutdown)
      (should (< 0.35 (- (float-time) start) 0.7)))
    (should (= 3 (length asked)))))

;;;; Lifecycle

(ert-deftest emrs-test-stop ()
  (let* ((events nil) (exits nil)
         (inst (emrs-start 'emrs-test "probe" :ok
                           :on-event (lambda (_i e) (push e events))
                           :on-exit (lambda (i status err) (push (list i status err) exits)))))
    (should (eq (emrs-instance-state inst) 'starting))
    (should (emrs-test--wait (lambda () (eq (emrs-instance-state inst) 'running))))
    (emrs-stop inst)
    (should (eq (emrs-instance-state inst) 'stopping))
    (should (emrs-test--wait (lambda () exits)))
    (should (equal exits (list (list inst 'stopped nil))))
    (should (equal events '((:stop-hook-ran))))
    (should (eq (emrs-instance-state inst) 'stopped))
    (should (eq (car (emrs-test--error (lambda () (emrs-send inst '(:echo "x"))))) 'stopped))
    (emrs-stop inst)
    (accept-process-output nil 0.05)
    (should (= 1 (length exits)))))

(ert-deftest emrs-test-stop-fails-queued-calls ()
  (emrs-test--with-instance (inst "probe" :ok)
    (let ((results nil))
      (emrs-send inst '(:slow 300))
      (emrs-call inst '(:echo "queued") (lambda (reply err) (push (list reply (plist-get err :kind)) results)))
      (emrs-stop inst)
      (should (emrs-test--wait (lambda () results)))
      (should (equal results '((nil stopped)))))))

(ert-deftest emrs-test-handler-panic-fails-only-that-instance ()
  (emrs-test--with-instance (other "probe" :ok)
    (let* ((exits nil) (results nil)
           (inst (emrs-start 'emrs-test "probe" :ok
                             :on-exit (lambda (_i status err)
                                        (push (list status (plist-get err :message)) exits)))))
      (emrs-send inst '(:slow 100))
      (emrs-call inst '(:panic) (lambda (_r err) (push (plist-get err :kind) results)))
      (emrs-call inst '(:echo "after") (lambda (_r err) (push (plist-get err :kind) results)))
      (should (emrs-test--wait (lambda () exits)))
      (should (equal exits '((failed "panic in handle: handler exploded"))))
      (should (equal (reverse results) '(no-reply failed)))
      (should (eq (emrs-instance-state inst) 'failed))
      (should (equal (emrs-call-sync other '(:echo "alive") 5) "alive")))))

(ert-deftest emrs-test-start-failure ()
  (dolist (case '((:fail . "cannot start") (:panic . "panic in start: start exploded")))
    (let* ((exits nil)
           (inst (emrs-start 'emrs-test "probe" (car case)
                             :on-exit (lambda (_i status err)
                                        (push (list status (plist-get err :message)) exits)))))
      (should (emrs-test--wait (lambda () exits)))
      (should (equal exits (list (list 'failed (cdr case)))))
      (should (eq (emrs-instance-state inst) 'failed)))))

(ert-deftest emrs-test-pipe-loss-is-repaired ()
  (emrs-test--with-instance (inst "probe" :ok)
    (let ((old (emrs--module-pipe (emrs-instance-module inst))))
      (delete-process old)
      (should (emrs-test--wait
               (lambda () (not (eq old (emrs--module-pipe (emrs-instance-module inst)))))))
      (should (equal (emrs-call-sync inst '(:echo "back") 5) "back")))))

(ert-deftest emrs-test-zy-shutdown-does-not-wait-for-a-blocked-handler ()
  (let ((inst (emrs-start 'emrs-test "probe" :ok))
        (start (float-time)))
    (emrs-send inst '(:slow 3000))
    (accept-process-output nil 0.1)
    (should-not (funcall 'emrs-test--emrs-shutdown 0.2))
    (should (< (- (float-time) start) 1.0))
    (should (emrs-test--wait (lambda () (eq (emrs-instance-state inst) 'stopped)) 10))))

(ert-deftest emrs-test-zz-shutdown-stops-everything ()
  (let* ((exits nil)
         (inst (emrs-start 'emrs-test "probe" :ok
                           :on-exit (lambda (_i status _err) (push status exits)))))
    (should (emrs-test--wait (lambda () (eq (emrs-instance-state inst) 'running))))
    (should (eq (funcall 'emrs-test--emrs-shutdown 5.0) t))
    (should (emrs-test--wait (lambda () exits)))
    (should (equal exits '(stopped)))))

(provide 'emrs-tests)
;;; emrs-tests.el ends here
