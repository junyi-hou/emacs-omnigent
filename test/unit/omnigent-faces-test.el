;;; omnigent-faces-test.el --- Shared face tests -*- lexical-binding: t; -*-

(require 'ert)
(require 'omnigent-faces)

(ert-deftest omnigent-spinner-lifecycle ()
  "Reuse one timer per buffer and stop it on mode changes and buffer death."
  (let ((buffer (generate-new-buffer " *omnigent-spinner*"))
        timer
        frame)
    (unwind-protect
        (with-current-buffer buffer
          (let ((render (lambda (glyph) (setq frame glyph))))
            (omnigent-spinner-start render)
            (setq timer omnigent--busy-timer)
            (should (equal frame "|"))
            (omnigent--spinner-tick (current-buffer) render)
            (omnigent-spinner-start render)
            (should (eq timer omnigent--busy-timer))
            (should (equal frame "/"))
            (fundamental-mode)
            (should-not (memq timer timer-list))
            (omnigent-spinner-start render)
            (setq timer omnigent--busy-timer)
            (should (equal frame "|"))))
      (kill-buffer buffer))
    (should-not (memq timer timer-list))))

(ert-deftest omnigent-status-inheritance ()
  "Keep existing face names and share their default meanings."
  (pcase-dolist (`(,face ,parent)
                 '((omnigent-session-failed omnigent-status-failed)
                   (omnigent-conversation-error
                    omnigent-status-failed)
                   (omnigent-session-attention
                    omnigent-status-attention)
                   (omnigent-session-archived
                    omnigent-status-inactive)
                   (omnigent-automation-failed omnigent-status-failed)
                   (omnigent-automation-running
                    omnigent-status-running)
                   (omnigent-automation-succeeded
                    omnigent-status-succeeded)
                   (omnigent-automation-inactive
                    omnigent-status-inactive)))
    (should (eq (face-attribute face :inherit) parent))))

(provide 'omnigent-faces-test)
;;; omnigent-faces-test.el ends here
