;;; omnigent-integration-automations-test.el --- Automation journeys -*- lexical-binding: t; -*-
(require 'ert)
(require 'omnigent)
(require 'omnigent-integration-fixture)
(require 'omnigent-integration-steps)

(defun omnigent-integration-auto-request
    (method suffix &optional data)
  "Send METHOD to the task collection plus SUFFIX with DATA and return its body."
  (let (result)
    (omnigent-transport-request
     method
     (concat "/v1/scheduled-tasks" suffix)
     (lambda (status body) (setq result (cons status body)))
     data)
    (ert-info
     ((format "%s task %s succeeds" method suffix))
     (omnigent-integration--wait (lambda () result))
     (should (omnigent-transport-success-p (car result))))
    (cdr result)))

(defun omnigent-integration-auto-open (id)
  "Open automations and find task ID."
  (omnigent-integration-run-command #'omnigent-automations)
  (let ((buffer (current-buffer)))
    (ert-info
     ("The server task appears in the list")
     (omnigent-integration--wait
      (lambda ()
        (with-current-buffer buffer
          (goto-char (point-min))
          (while (and (not (eobp))
                      (not (equal (tabulated-list-get-id) id)))
            (forward-line))
          (equal (tabulated-list-get-id) id)))))))

(defmacro omnigent-integration-auto-task (&rest body)
  "Run BODY with a fresh scheduled task and mock host."
  (declare (indent 0))
  `(omnigent-integration-with-session
    (run source "Automation fixture")
    (let*
        ((agent
          (seq-find
           (lambda (a) (equal "codex-native-ui" (alist-get 'name a)))
           (alist-get
            'data (omnigent-integration--get-json "/v1/agents"))))
         (task
          (omnigent-integration-auto-request
           "POST" ""
           `((name . "Daily check")
             (prompt . "Automation check")
             (agent_id . ,(alist-get 'id agent))
             (model_override . "mock-model")
             (rrule
              .
              "FREQ=YEARLY;BYMONTH=4;BYMONTHDAY=1;BYHOUR=8;BYMINUTE=0"))))
         (id (alist-get 'id task))
         (path (concat "/" id)))
      (ignore source)
      (unwind-protect
          (progn
            (omnigent-integration-auto-open id)
            ,@body)
        (when id
          (omnigent-integration-auto-request "DELETE" path))))))

(ert-deftest omnigent-integration-automations-list ()
  "Refresh a four-column automation list and keep the selected task."
  (omnigent-integration-auto-task
    (ert-info
     ("A new task has no runs")
     (should (= 4 (length (tabulated-list-get-entry))))
     (should (equal "Never" (aref (tabulated-list-get-entry) 3))))
    (omnigent-integration-auto-request "PATCH" path
                                       '((state . "paused")))
    (omnigent-integration-press "g")
    (ert-info
     ("Refresh preserves selection and dims the paused name")
     (omnigent-integration--wait
      (lambda ()
        (and (equal id (tabulated-list-get-id))
             (eq
              'omnigent-automation-inactive
              (get-text-property
               0 'face
               (aref (tabulated-list-get-entry) 0)))))))))

(provide 'omnigent-integration-automations-test)
;;; omnigent-integration-automations-test.el ends here
