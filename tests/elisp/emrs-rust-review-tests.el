;;; emrs-rust-review-tests.el --- Tests of the crate against the real Emacs  -*- lexical-binding: t; -*-

;;; Commentary:

;; Regression tests for defects of the Rust crate that need the module
;; API of a real Emacs, which the fake environment of the unit tests
;; only imitates.  Loaded after emrs-tests.el, whose helpers they use.
;; Needs the modules emrs-test and grep-rs on `load-path'.

;;; Code:

;; They can also be loaded alone.

(require 'ert)
(require 'emrs)
(require 'emrs-tests
         (expand-file-name "emrs-tests.el" (file-name-directory (or load-file-name buffer-file-name))))

(defun emrs-review--queue (seconds)
  "Block for SECONDS without reading process output, so that answers queue up."
  (let ((end (+ (float-time) seconds)))
    (while (< (float-time) end))))

;;;; Drain

(ert-deftest emrs-review-panicking-error-payload-keeps-other-deliveries ()
  (emrs-test--with-instance (inst "probe" :ok)
    (let* ((got nil)
           (note (lambda (reply err)
                   (push (or reply (list (plist-get err :kind) (plist-get err :message)
                                         (plist-get err :data)))
                         got))))
      (emrs-call inst '(:echo "a") note)
      (emrs-call inst '(:panic-error) note)
      (emrs-call inst '(:echo "b") note)
      (emrs-review--queue 0.2)
      (emrs-test--wait (lambda () (= (length got) 3)))
      (should (equal (nreverse got) '("a" (service "nope" nil) "b"))))))

(ert-deftest emrs-review-quit-during-a-drain-loses-nothing ()
  (emrs-test--with-instance (inst "probe" :ok)
    (let* ((got nil)
           (quits 0)
           (quit-once (lambda (&rest _)
                        (when (= (cl-incf quits) 3)
                          (signal 'quit nil)))))
      (emrs-call inst '(:echo "a") (lambda (reply _err) (push reply got)))
      (emrs-call inst '(:echo "b") (lambda (reply _err) (push reply got)))
      (emrs-review--queue 0.2)
      (advice-add 'vector :before quit-once)
      (unwind-protect
          (should (eq (condition-case nil
                          (emrs-call-sync inst '(:echo "sync") 5)
                        (quit 'quit))
                      'quit))
        (advice-remove 'vector quit-once))
      (emrs-test--wait (lambda () (= (length got) 2)))
      (should (equal (nreverse got) '("a" "b"))))))

;;;; Data conversion

(ert-deftest emrs-review-strings-that-are-not-utf-8-are-decode-errors ()
  (emrs-test--with-instance (inst "probe" :ok)
    (dolist (text (list "/tmp/\351" (string-to-multibyte "/tmp/\351")))
      (should (equal (emrs-test--error (lambda () (emrs-call-sync inst (list :echo text) 5)))
                     '(decode "at (:echo): string is not valid UTF-8" nil))))
    (should (equal (emrs-call-sync inst (list :echo (encode-coding-string "é" 'utf-8)) 5) "é"))))

(ert-deftest emrs-review-raw-bytes-in-a-multibyte-string-are-a-decode-error ()
  (emrs-test--with-instance (inst "types" nil)
    (should (equal (emrs-call-sync inst '(:bytes "\351") 5) "\351"))
    (let ((err (emrs-test--error
                (lambda () (emrs-call-sync inst (list :bytes (string-to-multibyte "\351")) 5)))))
      (should (eq (car err) 'decode))
      (should (string-match-p "raw bytes" (cadr err))))))

;; `intern' of the module API takes ASCII only.
(ert-deftest emrs-review-non-ascii-names-are-ordinary-keywords ()
  (emrs-test--with-instance (inst "types" nil)
    (let ((reply (emrs-call-sync inst '(:size (:maß :größe-mm 3)) 5)))
      (should (eq (car reply) :maß))
      (should (equal (plist-get (cdr reply) :größe-mm) 3)))))

;;;; Lifecycle

(ert-deftest emrs-review-a-service-that-stops-itself-is-stopping ()
  (let* ((exits nil)
         (inst (emrs-start 'emrs-test "probe" :ok
                           :on-exit (lambda (_inst status _err) (push status exits)))))
    (emrs-send inst '(:stop-self 500))
    (should (emrs-test--wait (lambda () (eq (emrs-instance-state inst) 'stopping))))
    (should-not exits)
    (should (emrs-test--wait (lambda () exits)))
    (should (equal exits '(stopped)))
    (should (eq (emrs-instance-state inst) 'stopped))))

;;;; Example modules

;; Only file systems of GNU/Linux take a name that is not UTF-8.
(ert-deftest emrs-review-grep-streams-names-that-are-not-utf-8 ()
  (skip-unless (eq system-type 'gnu/linux))
  (let* ((root (make-temp-file "emrs-grep" t))
         (raw (concat (encode-coding-string root 'utf-8) "/caf\351.txt"))
         (grep (emrs-start 'grep-rs "grep" nil)))
    (unwind-protect
        (progn
          (let ((coding-system-for-write 'utf-8))
            (write-region "TODO raw\n" nil raw nil 'silent)
            (write-region "TODO plain\n" nil (expand-file-name "größe.txt" root) nil 'silent))
          (let* ((matches (emrs-call-stream-sync grep (list :grep :pattern "TODO" :root root) 5))
                 (paths (mapcar (lambda (match) (plist-get match :path)) matches)))
            (should (= (length paths) 2))
            (should (member (expand-file-name "größe.txt" root) paths))
            (should (member raw paths))
            ;; Lisp can use the names as they are.
            (should (cl-every #'file-exists-p paths))))
      (emrs-stop grep)
      (delete-directory root t))))

;;; emrs-rust-review-tests.el ends here
