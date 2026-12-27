;;; omnigent-automations-test.el --- Automation units -*- lexical-binding: t; -*-
(require 'ert)
(require 'omnigent)

(ert-deftest omnigent-automations-independent-status ()
  "Render state and outcome independently even for a misleading name."
  (let ((cells
         (cadr
          (omnigent-automations--entry
           '((id . "1")
             (name . "Succeeded")
             (state . "paused")
             (last_run_at . 100)
             (last_run_status . "failed"))))))
    (should (= (length cells) 4))
    (should
     (eq
      (get-text-property 0 'face (aref cells 0))
      'omnigent-automation-inactive))
    (should
     (eq
      (get-text-property 0 'face (aref cells 3))
      'omnigent-automation-failed))
    (should (string-prefix-p "! " (aref cells 3)))))

(provide 'omnigent-automations-test)
;;; omnigent-automations-test.el ends here
