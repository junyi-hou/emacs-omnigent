;;; omnigent-faces-test.el --- Shared face tests -*- lexical-binding: t; -*-

(require 'ert)
(require 'omnigent-faces)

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
