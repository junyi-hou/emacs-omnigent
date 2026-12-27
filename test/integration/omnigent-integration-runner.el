;;; omnigent-integration-runner.el --- Run integration tests in a graphical frame -*- lexical-binding: t; -*-

;;; Commentary:

;; The client supports graphical Emacs only, so the integration tests run
;; in a graphical frame instead of in batch mode.  ERT reports its batch
;; results with `message', which a graphical Emacs shows in the echo area.
;; This runner copies those messages to standard error and exits with the
;; ERT status, so the results reach the CI log.

;;; Code:

(require 'omnigent-integration-fixture)

(defvar omnigent-integration-runner-timeout (* 50 60)
  "Seconds before the runner stops a suite that does not finish.")

(defun omnigent-integration-runner--print (format-string &rest args)
  "Write FORMAT-STRING formatted with ARGS to standard error."
  (when format-string
    (princ (concat (apply #'format-message format-string args) "\n")
           #'external-debugging-output)))

(defun omnigent-integration-runner--reject-minibuffer ()
  "Fail the running test instead of waiting for minibuffer input.
Batch mode rejects a prompt at once, but a graphical frame waits for the
user.  Report the prompt so the log names what the test did not answer."
  (let ((prompt (minibuffer-prompt)))
    (omnigent-integration-runner--print
     "Unexpected minibuffer prompt: %S"
     prompt)
    (error "Unexpected minibuffer prompt: %s" prompt)))

(defun omnigent-integration-runner--timeout ()
  "Report the suite timeout and exit with status 2."
  (omnigent-integration-runner--print
   "Integration tests timed out after %s seconds"
   omnigent-integration-runner-timeout)
  (kill-emacs 2))

(defvar omnigent-integration-runner--started nil
  "Non-nil once `omnigent-integration-run-graphical' has started.")

(defun omnigent-integration-runner--check-started ()
  "Exit with status 2 if the suite did not start.
An error while loading a test file stops a graphical Emacs from reading
its later arguments without exiting, so print the *Messages* buffer
that holds the error."
  (unless omnigent-integration-runner--started
    (omnigent-integration-runner--print
     "Integration tests did not start. Messages:\n%s"
     (with-current-buffer (messages-buffer)
       (buffer-string)))
    (kill-emacs 2)))

;; Loading the runner comes before loading the test files.
(run-with-timer 120 nil #'omnigent-integration-runner--check-started)

(defun omnigent-integration-runner--kill-without-query ()
  "Allow killing a conversation buffer without asking, as in batch mode."
  t)

(defun omnigent-integration-run-graphical (&optional selector)
  "Run integration tests matching SELECTOR in a graphical frame and exit.
Exit with status 0 if all tests pass, 1 if a test fails, and 2 on an error."
  (condition-case err
      (progn
        (setq omnigent-integration-runner--started t)
        ;; Tests stub primitives with `cl-letf'.  Homebrew's Emacs.app
        ;; cannot native-compile the trampolines that this needs.
        (when (boundp (quote native-comp-enable-subr-trampolines))
          (set (quote native-comp-enable-subr-trampolines) nil))
        ;; Print whole failure details, which batch ERT shortens.
        (setq
         ert-batch-print-length nil
         ert-batch-print-level nil)
        (unless (display-graphic-p)
          (error "Integration tests need a graphical frame"))
        ;; Give session list and conversation windows room for full rows.
        (set-frame-size (selected-frame) 200 60)
        (advice-add
         'message
         :before #'omnigent-integration-runner--print)
        ;; Match batch mode: ignore unsafe directory-local variables and
        ;; kill conversation buffers without asking during cleanup.
        (setq enable-local-variables :safe)
        (advice-add
         'omnigent--conversation-kill-query
         :override #'omnigent-integration-runner--kill-without-query)
        (add-hook
         'minibuffer-setup-hook
         #'omnigent-integration-runner--reject-minibuffer)
        (run-with-timer
         omnigent-integration-runner-timeout
         nil
         #'omnigent-integration-runner--timeout)
        (kill-emacs
         (if (zerop (omnigent-integration-run-fixtures selector))
             0
           1)))
    (error
     (omnigent-integration-runner--print
      "Integration test runner failed: %s"
      (error-message-string err))
     (kill-emacs 2))))

(provide 'omnigent-integration-runner)

;;; omnigent-integration-runner.el ends here
