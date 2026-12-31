;;; omnigent-automations-test.el --- Automation units -*- lexical-binding: t; -*-
(require 'ert)
(require 'omnigent)

(ert-deftest omnigent-automations-menu ()
  "Bind the menu and row navigation directly in the list."
  (with-temp-buffer
    (omnigent-automation-list-mode)
    (should (eq (key-binding "?") #'omnigent-automation-menu))
    (should (eq (key-binding (kbd "RET")) #'omnigent-automation-open))
    (should (eq (key-binding (kbd "TAB")) #'omnigent-automation-fold))
    (dolist (key '("RET" "TAB"))
      (should-not
       (ignore-errors
         (transient-get-suffix 'omnigent-automation-menu key))))
    (should (eq (key-binding "g") #'undefined))
    (dolist (key '("c" "e" "k" "r" "t" "i"))
      (should
       (eq
        (keymap-lookup
         omnigent-automation-list-mode-map key)
        (keymap-lookup tabulated-list-mode-map key))))))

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
     (eq (get-text-property 0 'face (aref cells 0)) 'omnigent-shadow))
    (should
     (eq
      (get-text-property 0 'face (aref cells 3))
      'omnigent-status-failed))
    (should (string-prefix-p "! " (aref cells 3)))))

(ert-deftest omnigent-automations-run-rendering ()
  "Keep failed runs, duration, cost, and pending approvals distinct."
  (let ((row
         (omnigent-automations--run-cells
          '((status . "failed")
            (fired_at . 123)
            (finished_at . 127)
            (session_cost_usd . 0.25)
            (conversation_pending_approvals . 1)))))
    (should (equal "Failed ! 1" (aref row 1)))
    (should
     (eq
      (get-text-property 0 'face (aref row 1))
      'omnigent-status-failed))
    (should
     (eq
      (get-text-property 7 'face (aref row 1))
      'omnigent-status-attention))
    (should (equal "4s" (string-trim (aref row 2))))
    (should (equal "$0.25" (string-trim (aref row 3))))))

(ert-deftest omnigent-automations-schedule-rule ()
  "Check local time boundaries for daily and weekday schedules."
  (should
   (equal
    (omnigent-automations--rule "Weekdays" "00:05")
    "FREQ=WEEKLY;BYDAY=MO,TU,WE,TH,FR;BYHOUR=0;BYMINUTE=5"))
  (should-error
   (omnigent-automations--rule "Daily" "24:00")
   :type 'user-error))

(ert-deftest omnigent-automations-prompt-isolation ()
  "Keep Markdown separate from the draft summary."
  (with-temp-buffer
    (omnigent-automation-edit-mode)
    (setq omnigent-automations--draft
          (list
           '(timezone . "UTC")
           '(rrule . "FREQ=HOURLY")
           '(agent_id . "x")))
    (insert "# Review\n\n- Check headers\n")
    (should-error (omnigent-automations--payload) :type 'user-error)
    (omnigent-automations--set 'name "Review")
    (should
     (equal
      "# Review\n\n- Check headers\n"
      (alist-get 'prompt (omnigent-automations--payload))))
    (set-buffer-modified-p nil)))

(ert-deftest omnigent-automations-session-options ()
  "Exclude archived sessions and children from the continuation picker."
  (let ((options
         (omnigent-automations--session-options
          '(((id . "1") (agent_id . "a") (archived . t))
            ((id . "2") (agent_id . "a") (parent_session_id . "1"))
            ((id . "3") (agent_id . "a") (title . "Review"))))))
    (should (equal (mapcar #'car options) '("Review [3]")))))

(ert-deftest omnigent-automations-preserve-fields ()
  "Send changed fields, including explicit clears, and protect generated prompts."
  (let ((task
         '((id . "1")
           (name . "Title")
           (prompt . "Review")
           (model_override . "large")
           (rrule . "FREQ=HOURLY"))))
    (should (omnigent-automations--editable-p task))
    (should
     (equal
      '((model_override . nil))
      (omnigent-automations--changes
       '((name . "Title") (model_override . nil)) task)))
    (dolist (field
             '((workflow_id . "w")
               (trigger_config . ((provider . "event")))
               (prompt
                . "<!-- omnigent-trigger v1 {} -->\nGenerated")))
      (should-not
       (omnigent-automations--editable-p (cons field task))))))

(ert-deftest omnigent-automations-event-payload ()
  "Omit schedule fields and retain unknown event filters on edit."
  (with-temp-buffer
    (omnigent-automation-edit-mode)
    (insert "Review")
    (let* ((config
            '((provider . "omnigent")
              (events . ["turn.completed" "new.event"])
              (future . "value")))
           (omnigent-automations--draft
            `((name . "Review")
              (agent_id . "a")
              (rrule . "FREQ=DAILY;COUNT=1")
              (timezone . "UTC")
              (trigger_config . ,config)))
           (payload (omnigent-automations--payload)))
      (should (equal config (alist-get 'trigger_config payload)))
      (should-not (assq 'rrule payload))
      (should-not (assq 'timezone payload))
      (should (omnigent-automations--editable-p payload))
      (let ((omnigent-automations--original (copy-tree payload)))
        (should-not (omnigent-automations--payload))
        (omnigent-automation--filter 'title_contains "Bug")
        (should
         (equal
          "value"
          (alist-get
           'future
           (alist-get
            'trigger_config (omnigent-automations--payload)))))
        (should-not (alist-get 'title_contains config))))))

(ert-deftest omnigent-automations-event-replacement ()
  "Include the replacement schedule even if it matches the fallback rule."
  (let ((original
         '((rrule . "FREQ=WEEKLY")
           (trigger_config . ((provider . "omnigent")))))
        (fields '((rrule . "FREQ=WEEKLY") (trigger_config . nil))))
    (should
     (equal fields (omnigent-automations--changes fields original)))))

(provide 'omnigent-automations-test)
;;; omnigent-automations-test.el ends here
