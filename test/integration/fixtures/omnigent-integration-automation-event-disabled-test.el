;;; omnigent-integration-automation-event-disabled-test.el --- Disabled events -*- lexical-binding: t; -*-
(require 'ert)
(require 'omnigent)
(require 'omnigent-integration-fixture)
(require 'omnigent-integration-steps)

(ert-deftest omnigent-integration-automations-event-disabled ()
  "Explain disabled event triggers while retaining scheduled prompts."
  (let
      ((omnigent-integration--server-environment
        '("OMNIGENT_FEATURES=automations,automations_v2,-session_triggers")))
    (omnigent-integration-with-session
     (run source "Disabled events")
     (ignore source)
     (omnigent-integration-run-command #'omnigent-automations)
     (ert-info
      ("Schedules remain available")
      (omnigent-integration--wait
       (lambda ()
         (eq
          t
          (alist-get
           'automations_enabled omnigent-automations--info)))))
     (omnigent-integration-answering
      '((omnigent-automation-menu "c"))
      (omnigent-integration-press "?"))
     (insert "Review changes")
     (omnigent-integration-answering
      '((omnigent-automation-settings "T" "E" "RET")
        ("Events" . "Turn failed"))
      (omnigent-integration-press "C-c C-o"))
     (ert-info
      ("The event choice remains visible and save explains the server restriction")
      (should
       (string-search
        "disabled"
        (error-message-string
         (should-error
          (omnigent-integration-press "C-c C-c")
          :type 'user-error)))))
     (omnigent-integration-answering
      '((omnigent-automation-settings "T" "s" "RET")
        ("Repeat" . "Hourly"))
      (omnigent-integration-press "C-c C-o"))
     (ert-info
      ("Switching to a schedule preserves the instructions")
      (should
       (equal
        "FREQ=HOURLY" (alist-get 'rrule omnigent-automations--draft)))
      (should (equal "Review changes" (buffer-string))))
     (omnigent-integration-answering
      '(("Discard automation" . t))
      (omnigent-integration-press "C-c C-k")))))

(provide 'omnigent-integration-automation-event-disabled-test)
;;; omnigent-integration-automation-event-disabled-test.el ends here
