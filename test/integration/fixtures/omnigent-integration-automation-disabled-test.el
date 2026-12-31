;;; omnigent-integration-automation-disabled-test.el --- Disabled scheduler -*- lexical-binding: t; -*-
(require 'ert)
(require 'omnigent)
(require 'omnigent-integration-fixture)
(require 'omnigent-integration-steps)

(ert-deftest omnigent-integration-automations-disabled ()
  "Explain unavailable automation commands on a disabled server."
  (let ((omnigent-integration--server-environment
         '("OMNIGENT_FEATURES=-automations,-automations_v2")))
    (omnigent-integration-with-run
     run
     (let ((omnigent-server-url
            (omnigent-integration-run-server-url run))
           (omnigent-auth-token-function nil))
       (save-window-excursion
         (ert-info
          ("Server disables automation support")
          (should-not
           (eq
            t
            (alist-get
             'automations_enabled
             (omnigent-integration--get-json "/v1/info")))))
         (omnigent-integration-run-command #'omnigent-automations)
         (unwind-protect
             (ert-info
              ("The list reports disabled automations")
              (omnigent-integration--wait
               (lambda ()
                 (equal
                  header-line-format
                  "Automations unavailable on this server")))
              (should-error
               (omnigent-integration-answering
                '((omnigent-automation-menu "c"))
                (omnigent-integration-press "?"))
               :type 'user-error))
           (kill-buffer (current-buffer))))))))

(provide 'omnigent-integration-automation-disabled-test)
;;; omnigent-integration-automation-disabled-test.el ends here
