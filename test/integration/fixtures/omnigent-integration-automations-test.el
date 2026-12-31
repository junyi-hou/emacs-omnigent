;;; omnigent-integration-automations-test.el --- Automation journeys -*- lexical-binding: t; -*-
(require 'ert)
(require 'omnigent)
(require 'omnigent-integration-fixture)
(require 'omnigent-integration-steps)

(defun omnigent-integration-auto-request
    (method suffix &optional data)
  "Send METHOD with DATA to a task SUFFIX or a full API path."
  (let (result)
    (omnigent-transport-request
     method
     (if (string-prefix-p "/v1/" suffix)
         suffix
       (concat "/v1/scheduled-tasks" suffix))
     (lambda (status body) (setq result (cons status body))) data)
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

(defmacro omnigent-integration-auto-session (args &rest body)
  "Run BODY with session ARGS on the event-enabled scheduler."
  (declare (indent 1))
  `(let
       ((omnigent-integration--server-environment
         '("OMNIGENT_FEATURES=automations,automations_v2,session_triggers,one_time_automations")))
     (omnigent-integration-with-session ,args ,@body)))

(defmacro omnigent-integration-auto-task (&rest body)
  "Run BODY with a fresh scheduled task and mock host."
  (declare (indent 0))
  `(omnigent-integration-auto-session (run
                                       source "Automation fixture")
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

(ert-deftest omnigent-integration-automations-pending-reminder ()
  "Reconnect to inspect a pending reminder and see it disappear after deletion."
  (omnigent-integration-auto-session (run source "Pending reminder")
    (let*
        ((agent
          (alist-get
           'agent_id
           (omnigent-integration--get-json
            (concat "/v1/sessions/" source))))
         (when-utc (time-add (current-time) 86400))
         (rule
          (format-time-string
           "FREQ=YEARLY;BYMONTH=%m;BYMONTHDAY=%d;BYHOUR=%H;BYMINUTE=%M;BYSECOND=0;COUNT=1"
           when-utc t))
         (task
          (omnigent-integration-auto-request
           "POST" ""
           `((name . "Reminder: Check CI")
             (prompt . "Read build log")
             (agent_id . ,agent)
             (model_override . "mock-model")
             (kind . "reminder")
             (session_mode . "continue")
             (session_id . ,source)
             (timezone . "UTC")
             (rrule . ,rule))))
         (path (concat "/" (alist-get 'id task))))
      (unwind-protect
          (progn
            (omnigent-integration-run-command
             #'omnigent-conversation-reconnect)
            (omnigent-integration--wait
             (lambda ()
               (goto-char (point-min))
               (search-forward "▶ 1 Reminder" nil t)))
            (beginning-of-line)
            (push-button)
            (goto-char (point-min))
            (should
             (search-forward (format-time-string
                              "%Y-%m-%d %H:%M  Check CI"
                              when-utc)
                             nil t))
            (beginning-of-line)
            (push-button)
            (goto-char (point-min))
            (should (search-forward "Read build log" nil t))
            (should-not (invisible-p (1- (point)))))
        (omnigent-integration-auto-request "DELETE" path))
      (omnigent-integration-run-command
       #'omnigent-conversation-reconnect)
      (omnigent-integration--wait
       (lambda ()
         (goto-char (point-min))
         (and (omnigent-conversation-ready-p)
              (not (search-forward "1 Reminder" nil t))))))))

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
              'omnigent-shadow
              (get-text-property
               2 'face
               (aref (tabulated-list-get-entry) 0)))))))))

(defun omnigent-integration-auto-state (id state)
  "Wait until ID has STATE in the list."
  (ert-info
   ((format "List shows %s as %s" id state))
   (omnigent-integration--wait
    (lambda ()
      (equal
       state
       (alist-get
        'state
        (seq-find
         (lambda (item) (equal id (alist-get 'id item)))
         omnigent-automations--tasks)))))))

(ert-deftest omnigent-integration-automations-run-now ()
  "Pause from the menu, run manually while paused, and resume."
  (omnigent-integration-auto-task
    (omnigent-integration-answering
     '((omnigent-automation-menu "t"))
     (omnigent-integration-press "?"))
    (omnigent-integration-auto-state id "paused")
    (omnigent-integration-mock-reply
     run "Automation check" '(((text . "Ready") (stream . t))) [])
    (omnigent-integration-answering
     '((omnigent-automation-menu "r"))
     (omnigent-integration-press "?"))
    (ert-info
     ("A paused task still accepts a manual run")
     (omnigent-integration--wait
      (lambda ()
        (alist-get
         'last_run_status
         (omnigent-integration-auto-request "GET" path))))
     (omnigent-integration-press "g")
     (omnigent-integration--wait
      (lambda ()
        (not (equal "Never" (aref (tabulated-list-get-entry) 3)))))
     (should
      (equal
       "paused"
       (alist-get
        'state (omnigent-integration-auto-request "GET" path)))))
    (omnigent-integration-answering
     '((omnigent-automation-menu "t"))
     (omnigent-integration-press "?"))
    (omnigent-integration-auto-state id "active")
    (ert-info
     ("Server confirms resume")
     (should
      (equal
       "active"
       (alist-get
        'state (omnigent-integration-auto-request "GET" path)))))))

(ert-deftest omnigent-integration-automations-delete ()
  "Decline deletion from the menu, then confirm and verify removal."
  (omnigent-integration-auto-task
    (omnigent-integration-answering
     '((omnigent-automation-menu "k")
       ("Delete automation" . nil))
     (omnigent-integration-press "?"))
    (ert-info
     ("Declining keeps the task")
     (should
      (equal
       id
       (alist-get
        'id (omnigent-integration-auto-request "GET" path)))))
    (omnigent-integration-answering
     '((omnigent-automation-menu "k")
       ("Delete automation" . t))
     (omnigent-integration-press "?"))
    (omnigent-integration-auto-state id nil)
    (ert-info
     ("Server no longer lists the deleted task")
     (should-not
      (seq-find
       (lambda (item) (equal id (alist-get 'id item)))
       (alist-get
        'scheduled_tasks
        (omnigent-integration-auto-request "GET" "")))))
    (setq id nil)))

(defun omnigent-integration-auto-fire (run path count)
  "Fire the selected automation COUNT times on RUN and return records for PATH."
  (dotimes (n count)
    (omnigent-integration-mock-reply
     run "Automation check" '(((text . "Ready") (stream . t))) [])
    (omnigent-integration-answering
     '((omnigent-automation-menu "r"))
     (omnigent-integration-press "?"))
    (ert-info
     ((format "Run %d is recorded" (1+ n)))
     (omnigent-integration--wait
      (lambda ()
        (>= (length
             (alist-get
              'runs
              (omnigent-integration-auto-request
               "GET" (concat path "/runs"))))
            (1+ n)))
      90)))
  (alist-get
   'runs
   (omnigent-integration-auto-request "GET" (concat path "/runs"))))

(defun omnigent-integration-auto-expand (id count)
  "Expand task ID and wait for COUNT children."
  (omnigent-integration-answering
   '((omnigent-automation-menu "TAB"))
   (omnigent-integration-press "?"))
  (ert-info
   ("Recent runs appear below their parent")
   (omnigent-integration--wait
    (lambda ()
      (= count
         (length
          (plist-get (omnigent-automations--history id) :runs)))))))

(ert-deftest omnigent-integration-automations-history ()
  "Expand five runs, page, sort, refresh, and collapse from a child."
  (omnigent-integration-auto-task
    (omnigent-integration-auto-fire run path 6)
    (omnigent-integration-auto-expand id 5)
    (forward-line 6)
    (omnigent-integration-answering
     '((omnigent-automation-menu "RET")) (omnigent-integration-press "?"))
    (ert-info
     ("Older runs append in the same buffer")
     (omnigent-integration--wait
      (lambda ()
        (= 6
           (length
            (plist-get (omnigent-automations--history id) :runs))))))
    (goto-char (point-min))
    (omnigent-integration-run-command #'tabulated-list-sort 1)
    (goto-char (point-min))
    (forward-line 1)
    (let ((selected (tabulated-list-get-id)))
      (omnigent-integration-press "g")
      (ert-info
       ("Refresh retains the selected run")
       (omnigent-integration--wait
        (lambda ()
          (and (not (stringp header-line-format))
               (not
                (plist-get
                 (omnigent-automations--history id)
                 :message)))))
       (should (equal selected (tabulated-list-get-id)))))
    (omnigent-integration-answering
     '((omnigent-automation-menu "TAB")) (omnigent-integration-press "?"))
    (ert-info
     ("Folding returns to the parent")
     (should (equal id (tabulated-list-get-id)))
     (should-not (omnigent-automations--history id)))))

(ert-deftest omnigent-integration-automations-new-sessions ()
  "Visit two separate conversations from inline run history."
  (omnigent-integration-auto-task
    (omnigent-integration-auto-fire run path 2)
    (ert-info
     ("Each firing produces a separate conversation")
     (let* ((ids
             (omnigent-integration--wait
              (lambda ()
                (let ((values
                       (mapcar
                        (lambda (row)
                          (alist-get 'conversation_id row))
                        (alist-get
                         'runs
                         (omnigent-integration-auto-request
                          "GET" (concat path "/runs"))))))
                  (and (not (memq nil values)) values)))
              120))
            (list-buffer (current-buffer)))
       (should (= 2 (length (delete-dups (copy-sequence ids)))))
       (omnigent-integration-auto-expand id 2)
       (dolist (session ids)
         (pop-to-buffer list-buffer)
         (forward-line 1)
         (omnigent-integration-answering
          '((omnigent-automation-menu "RET"))
          (omnigent-integration-press "?"))
         (should
          (equal session omnigent-conversation-session-id)))))))

(ert-deftest omnigent-integration-automations-launch-failure ()
  "Inspect the error when a run cannot find an online host."
  (omnigent-integration-auto-task
    (omnigent-integration--stop-process
     (omnigent-integration-run-mock-host-process run))
    (ert-info
     ("No host remains")
     (omnigent-integration--wait
      (lambda () (not (omnigent-integration--online-host)))))
    (omnigent-integration-answering
     '((omnigent-automation-menu "r"))
     (omnigent-integration-press "?"))
    (ert-info
     ("A failed launch leaves a diagnostic without a session")
     (let ((failed
            (omnigent-integration--wait
             (lambda ()
               (let ((row
                      (seq-find
                       (lambda (run)
                         (equal "failed" (alist-get 'status run)))
                       (alist-get
                        'runs
                        (omnigent-integration-auto-request
                         "GET" (concat path "/runs"))))))
                 (and (equal "failed" (alist-get 'status row)) row)))
             120)))
       (should-not (alist-get 'conversation_id failed))
       (omnigent-integration-auto-expand id 1)
       (forward-line 1)
       (omnigent-integration-answering
        '((omnigent-automation-menu "RET"))
        (omnigent-integration-press "?"))
       (with-current-buffer "*Omnigent Run*"
         (should
          (string-search
           (alist-get 'error_code failed) (buffer-string))))))))

(defun omnigent-integration-auto-draft (rule)
  "Compose a multiline prompt and configure RULE through the menu."
  (omnigent-integration-answering
   '((omnigent-automation-menu "c")) (omnigent-integration-press "?"))
  (ert-info
   ("The header shows save, cancel and settings")
   (should
    (equal (format-mode-line header-line-format)
           "  C-c C-c Save  C-c C-k Cancel  C-c C-o Settings")))
  (insert "# Instructions\n\n- Review changes")
  (omnigent-integration-answering
   `((omnigent-automation-settings "n" "s" "z" "a" "RET")
     ("Time zone" . "America/Los_Angeles")
     ("Automation name" . "Review draft")
     ("Repeat" . "RRULE")
     ("RRULE" . ,rule)
     ("Agent" . "codex-native-ui"))
   (omnigent-integration-press "C-c C-o")
   (ert-info
    ("Choosing an agent leaves the instructions intact")
    (omnigent-integration--wait
     (lambda () (alist-get 'agent_id omnigent-automations--draft)))
    (should
     (equal "# Instructions\n\n- Review changes" (buffer-string)))
    (should
     (string-search
      "Review draft"
      (omnigent-editor-summary))))))

(defun omnigent-integration-auto-save (name)
  "Save the new draft and return the server record with NAME."
  (let ((editor (current-buffer)))
    (omnigent-integration-press "C-c C-c")
    (ert-info
     ("The saved editor closes and the task exists on the server")
     (omnigent-integration--wait
      (lambda () (not (buffer-live-p editor))))
     (should
      (seq-find
       (lambda (row) (equal name (alist-get 'name row)))
       (alist-get
        'scheduled_tasks
        (omnigent-integration-auto-request "GET" "")))))))

(ert-deftest omnigent-integration-automations-create ()
  "Check the header, compose a prompt, set recurrence and save."
  (omnigent-integration-auto-task
    (omnigent-integration-auto-draft
     "FREQ=DAILY;BYHOUR=13;BYMINUTE=15")
    (ert-info
     ("Returning from the settings menu has not submitted the draft")
     (should-not
      (seq-some
       (lambda (row) (equal (alist-get 'name row) "Review draft"))
       (alist-get
        'scheduled_tasks
        (omnigent-integration-auto-request "GET" "")))))
    (let ((saved (omnigent-integration-auto-save "Review draft")))
      (unwind-protect
          (ert-info
           ("The prompt and timezone match the editor")
           (should
            (equal
             "# Instructions\n\n- Review changes"
             (alist-get 'prompt saved)))
           (should
            (equal
             "America/Los_Angeles" (alist-get 'timezone saved))))
        (omnigent-integration-auto-request
         "DELETE" (concat "/" (alist-get 'id saved)))))))

(ert-deftest omnigent-integration-automations-discard ()
  "Cancel a picker, leave the draft, then decline and confirm discard."
  (omnigent-integration-auto-task
    (omnigent-integration-answering
     '((omnigent-automation-menu "c"))
     (omnigent-integration-press "?"))
    (let ((draft (current-buffer)))
      (insert "Keep me")
      (omnigent-integration-answering
       '((omnigent-automation-settings "n" "RET")
         ("Automation name" . (lambda (&rest _) (signal 'quit nil))))
       (omnigent-integration-press "C-c C-o"))
      (switch-to-buffer (other-buffer))
      (switch-to-buffer draft)
      (omnigent-integration-answering
       '(("Discard automation" . nil))
       (omnigent-integration-press "C-c C-k"))
      (ert-info
       ("Declining preserves the text")
       (should (equal "Keep me" (buffer-string))))
      (omnigent-integration-answering
       '(("Discard automation" . t))
       (omnigent-integration-press "C-c C-k"))
      (ert-info
       ("Confirmed discard closes the editor")
       (should-not (buffer-live-p draft))))))

(ert-deftest omnigent-integration-automations-save-retry ()
  "Correct a server-rejected schedule and retry the same draft."
  (omnigent-integration-auto-task
    (omnigent-integration-auto-draft "FREQ=INVALID")
    (omnigent-integration-press "C-c C-c")
    (ert-info
     ("A rejected draft remains writable and modified")
     (omnigent-integration--wait (lambda () (not buffer-read-only)))
     (should (buffer-modified-p)))
    (omnigent-integration-answering
     '((omnigent-automation-settings "s" "RET") ("Repeat" . "Hourly"))
     (omnigent-integration-press "C-c C-o"))
    (let ((saved (omnigent-integration-auto-save "Review draft")))
      (unwind-protect
          (ert-info
           ("Retry preserves instructions")
           (should
            (equal
             "# Instructions\n\n- Review changes"
             (alist-get 'prompt saved))))
        (omnigent-integration-auto-request
         "DELETE" (concat "/" (alist-get 'id saved)))))))

(ert-deftest omnigent-integration-automations-execution ()
  "Save a remote workspace and model from the automation menu."
  (omnigent-integration-auto-task
    (omnigent-integration-auto-draft "FREQ=HOURLY")
    (let ((root
           (directory-file-name
            (file-truename (omnigent-integration-run-root run)))))
      (omnigent-integration-answering
       `((omnigent-automation-settings "m" "h" "w" "RET")
         ("Model ID" . "mock-model")
         ("Workspace on" . ,root))
       (omnigent-integration-press "C-c C-o")
       (ert-info
        ("Remote workspace selection completes")
        (omnigent-integration--wait
         (lambda
           ()
           (alist-get 'workspace omnigent-automations--draft)))))
      (let ((saved (omnigent-integration-auto-save "Review draft")))
        (unwind-protect
            (ert-info
             ("The host and workspace match the chosen model environment")
             (should
              (equal
               (alist-get 'host_id saved)
               (omnigent-integration-run-mock-host-id run)))
             (should
              (equal
               root
               (directory-file-name (alist-get 'workspace saved))))
             (should
              (equal "mock-model" (alist-get 'model_override saved))))
          (omnigent-integration-auto-request
           "DELETE" (concat "/" (alist-get 'id saved))))))))

(ert-deftest omnigent-integration-automations-managed ()
  "Configure a managed repository without sending a connected host."
  (omnigent-integration-auto-task
    (omnigent-integration-auto-draft "FREQ=HOURLY")
    (omnigent-integration-answering
     '((omnigent-automation-settings "t" "r" "RET")
       ("Repository URL" . "https://github.com/example/repo"))
     (omnigent-integration-press "C-c C-o"))
    (ert-info
     ("The draft uses a managed repository without a host")
     (should
      (equal
       "managed_sandbox"
       (alist-get 'execution_target omnigent-automations--draft)))
     (should
      (equal
       "https://github.com/example/repo"
       (alist-get 'workspace omnigent-automations--draft)))
     (should-not (alist-get 'host_id omnigent-automations--draft)))
    (omnigent-integration-answering
     '(("Discard automation" . t))
     (omnigent-integration-press "C-c C-k"))))

(defun omnigent-integration-auto-snapshot (run id row)
  "Create a snapshot automation from ID in RUN, using a session ROW if set."
  (omnigent-integration-mock-reply
   run "Prepare review"
   '(((text . "Review convention 123"))))
  (omnigent-integration-send id "Prepare review")
  (ert-info
   ("The snapshot source has a completed turn")
   (omnigent-integration--wait
    (lambda ()
      (and (equal omnigent-conversation--status "idle")
           (omnigent-integration--message-position
            "Review convention 123")))))
  (if row
      (omnigent-integration-row-action id "Create automation")
    (omnigent-integration-press "C-c C-o"))
  (let ((editor
         (ert-info
          ("Creation opens a draft with the source session")
          (omnigent-integration--wait
           (lambda ()
             (seq-find
              (lambda (buffer)
                (equal
                 id
                 (alist-get
                  'source_session_id
                  (buffer-local-value
                   'omnigent-automations--draft buffer))))
              (buffer-list)))))))
    (pop-to-buffer editor)
    (unless row
      (insert "Automation check"))
    (omnigent-integration-answering
     '((omnigent-automation-settings "n" "s" "m" "RET")
       ("Automation name" . "Snapshot")
       ("Repeat" . "Hourly")
       ("Model ID" . "mock-model"))
     (omnigent-integration-press "C-c C-o"))
    (omnigent-integration-auto-save "Snapshot")))

(ert-deftest omnigent-integration-automations-from-row ()
  "Create from a session row and request default replay instructions."
  (omnigent-integration-auto-session (run id "Copy from row")
    (let ((task (omnigent-integration-auto-snapshot run id t)))
      (unwind-protect
          (ert-info
           ("The server stores a copy and an empty replay prompt")
           (should (alist-get 'source_session_id task))
           (should-not (equal id (alist-get 'source_session_id task)))
           (should (string-empty-p (alist-get 'prompt task))))
        (omnigent-integration-auto-request
         "DELETE" (concat "/" (alist-get 'id task)))))))

(ert-deftest omnigent-integration-automations-from-conversation ()
  "Check two runs start from a copy made before later messages."
  (omnigent-integration-auto-session (run id "Copy from conversation")
    (let* ((source-buffer (current-buffer))
           (task (omnigent-integration-auto-snapshot run id nil))
           (task-id (alist-get 'id task))
           (path (concat "/" task-id)))
      (unwind-protect
          (progn
            (pop-to-buffer source-buffer)
            (omnigent-integration-mock-reply
             run "Later revision" '(((text . "Ignored revision"))))
            (omnigent-integration-send id "Later revision")
            (ert-info
             ("The original has changed after saving")
             (omnigent-integration--wait
              (lambda ()
                (omnigent-integration--message-position
                 "Ignored revision"))))
            (omnigent-integration-auto-open task-id)
            (omnigent-integration-auto-fire run path 2)
            (ert-info
             ("Both runs inherit only the original history")
             (let ((runs
                    (omnigent-integration--wait
                     (lambda ()
                       (let ((records
                              (alist-get
                               'runs
                               (omnigent-integration-auto-request
                                "GET" (concat path "/runs")))))
                         (and (= 2 (length records))
                              (seq-every-p
                               (lambda (r)
                                 (alist-get 'conversation_id r))
                               records)
                              records)))
                     120)))
               (dolist (record (append runs nil))
                 (let ((history
                        (prin1-to-string
                         (omnigent-integration--get-json
                          (format
                           "/v1/sessions/%s/items"
                           (alist-get 'conversation_id record))))))
                   (should
                    (string-search "Review convention 123" history))
                   (should-not
                    (string-search "Ignored revision" history)))))))
        (omnigent-integration-auto-request "DELETE" path)))))

(ert-deftest omnigent-integration-automations-continue ()
  "Deliver two manual runs into the same existing session."
  (omnigent-integration-auto-task
    (omnigent-integration-auto-draft "FREQ=HOURLY")
    (erase-buffer)
    (insert "Automation check")
    (omnigent-integration-answering
     `((omnigent-automation-settings "S" "RET")
       ("Session mode" . "Continue existing")
       ("Continue session" .
        ,(format "Automation fixture [%s]" source)))
     (omnigent-integration-press "C-c C-o")
     (ert-info
      ("Bind the draft to the fixture session")
      (omnigent-integration--wait
       (lambda ()
         (equal
          source
          (alist-get 'session_id omnigent-automations--draft))))))
    (let* ((saved (omnigent-integration-auto-save "Review draft"))
           (task-id (alist-get 'id saved))
           (target (concat "/" task-id)))
      (unwind-protect
          (progn
            (omnigent-integration-auto-open task-id)
            (omnigent-integration-auto-fire run target 2)
            (ert-info
             ("Both deliveries have the initial conversation ID")
             (omnigent-integration--wait
              (lambda ()
                (let ((records
                       (alist-get
                        'runs
                        (omnigent-integration-auto-request
                         "GET" (concat target "/runs")))))
                  (and (= 2 (length records))
                       (seq-every-p
                        (lambda (item)
                          (and (equal
                                "succeeded"
                                (alist-get 'status item))
                               (equal
                                source
                                (alist-get 'conversation_id item))))
                        records))))
              120)))
        (omnigent-integration-auto-request "DELETE" target)))))

(ert-deftest omnigent-integration-automations-edit ()
  "Reopen a draft, save only its prompt, and preserve the original schedule."
  (omnigent-integration-auto-task
    (let ((list-buffer (current-buffer)))
      (omnigent-integration-answering
       '((omnigent-automation-menu "e"))
       (omnigent-integration-press "?"))
      (let ((draft
             (ert-info
              ("The editor loads the complete automation")
              (omnigent-integration--wait
               (lambda () (omnigent-automations--existing id))))))
        (pop-to-buffer draft)
        (ert-info
         ("The original prompt is editable")
         (should (equal "Automation check" (buffer-string))))
        (erase-buffer)
        (insert "Edited check")
        (pop-to-buffer list-buffer)
        (omnigent-integration-answering
         '((omnigent-automation-menu "e"))
         (omnigent-integration-press "?"))
        (ert-info
         ("A second edit resumes the draft")
         (should (eq draft (current-buffer))))
        (omnigent-integration-press "C-c C-c")
        (ert-info
         ("PATCH changes the prompt and retains its recurrence")
         (omnigent-integration--wait
          (lambda () (not (buffer-live-p draft))))
         (let ((saved (omnigent-integration-auto-request "GET" path)))
           (should (equal "Edited check" (alist-get 'prompt saved)))
           (should
            (equal
             (alist-get 'rrule task) (alist-get 'rrule saved)))))))))

(ert-deftest omnigent-integration-automations-trigger-cycle ()
  "Keep each trigger's values when cycling the columns."
  (omnigent-integration-auto-task
    (omnigent-integration-auto-draft "FREQ=HOURLY")
    (omnigent-integration-answering
     '((omnigent-automation-settings "T" "E" "T" "RET")
       ("Events (separate with commas)" . "Turn completed"))
     (omnigent-integration-press "C-c C-o"))
    (ert-info
     ("Schedule restored without an active event")
     (should-not
      (alist-get 'trigger_config omnigent-automations--draft))
     (should
      (equal
       "FREQ=HOURLY" (alist-get 'rrule omnigent-automations--draft))))
    (omnigent-integration-answering
     '((omnigent-automation-settings "T" "RET"))
     (omnigent-integration-press "C-c C-o"))
    (ert-info
     ("The event selection survived the round trip")
     (should
      (equal
       ["turn.completed"]
       (alist-get
        'events
        (alist-get 'trigger_config omnigent-automations--draft)))))
    (omnigent-integration-answering
     '(("Discard automation" . t))
     (omnigent-integration-press "C-c C-k"))))

(ert-deftest omnigent-integration-automations-trigger-keys ()
  "Use s for whichever trigger column is active."
  (omnigent-integration-auto-task
    (omnigent-integration-auto-draft "FREQ=DAILY")
    (omnigent-integration-answering
     `((omnigent-automation-settings "T" "s" "T" "s" "RET")
       ("From sessions" .
        ,(format "Automation fixture [%s]" source))
       ("Repeat" . "Hourly"))
     (omnigent-integration-press "C-c C-o")
     (ert-info
      ("The session picker returns to the schedule picker")
      (omnigent-integration--wait
       (lambda ()
         (equal
          "FREQ=HOURLY"
          (alist-get 'rrule omnigent-automations--draft))))
      (should
       (equal
        (vector source)
        (alist-get
         'session_ids omnigent-automations--inactive-trigger)))))
    (omnigent-integration-answering
     '(("Discard automation" . t))
     (omnigent-integration-press "C-c C-k"))))

(ert-deftest omnigent-integration-automations-trigger-preference ()
  "Start with only events enabled and still open a saved schedule."
  (let ((omnigent-automation-trigger-types '(event)))
    (omnigent-integration-auto-task
      (omnigent-integration-answering
       '((omnigent-automation-menu "c"))
       (omnigent-integration-press "?"))
      (ert-info
       ("A new prompt starts with an event trigger")
       (should
        (alist-get 'trigger_config omnigent-automations--draft)))
      (omnigent-integration-press "C-c C-k")
      (omnigent-integration-auto-open id)
      (omnigent-integration-answering
       '((omnigent-automation-menu "e"))
       (omnigent-integration-press "?"))
      (ert-info
       ("A saved schedule remains editable")
       (pop-to-buffer
        (omnigent-integration--wait
         (lambda () (omnigent-automations--existing id))))
       (should (alist-get 'rrule omnigent-automations--draft)))
      (omnigent-integration-press "C-c C-k"))))

(ert-deftest omnigent-integration-automations-host-cycle ()
  "Restore the managed location without changing the trigger."
  (omnigent-integration-auto-task
    (omnigent-integration-auto-draft "FREQ=HOURLY")
    (omnigent-integration-answering
     '((omnigent-automation-settings "T" "t" "r" "b" "t" "t" "RET")
       ("Repository URL" . "https://github.com/example/repo")
       ("Base branch" . "main"))
     (omnigent-integration-press "C-c C-o"))
    (ert-info
     ("Host selection preserves the event draft and repository")
     (should (alist-get 'trigger_config omnigent-automations--draft))
     (should
      (equal
       "main" (alist-get 'base_branch omnigent-automations--draft)))
     (should
      (equal
       "https://github.com/example/repo"
       (alist-get 'workspace omnigent-automations--draft))))
    (omnigent-integration-answering
     '(("Discard automation" . t))
     (omnigent-integration-press "C-c C-k"))))

(ert-deftest omnigent-integration-automations-event-validation ()
  "Keep instructions across event and sandbox validation errors."
  (omnigent-integration-auto-task
    (omnigent-integration-auto-draft "FREQ=HOURLY")
    (omnigent-integration-answering
     '((omnigent-automation-settings "T" "RET"))
     (omnigent-integration-press "C-c C-o"))
    (ert-info
     ("Empty event selection and malformed labels raise user errors")
     (should-error
      (omnigent-integration-press "C-c C-c")
      :type 'user-error)
     (omnigent-integration-answering
      '((omnigent-automation-settings "L") ("Labels" . "broken"))
      (should-error
       (omnigent-integration-press "C-c C-o")
       :type 'user-error)))
    (omnigent-integration-answering
     '((omnigent-automation-settings "E" "t" "RET")
       ("Events" . "Turn completed"))
     (omnigent-integration-press "C-c C-o"))
    (ert-info
     ("New sandboxes cannot run on events and the draft remains open")
     (should-error
      (omnigent-integration-press "C-c C-c")
      :type 'user-error)
     (should (string-search "Review changes" (buffer-string))))
    (omnigent-integration-answering
     '(("Discard automation" . t))
     (omnigent-integration-press "C-c C-k"))))

(ert-deftest omnigent-integration-automations-event-create ()
  "Save multiple events and convert the reopened task to a schedule."
  (omnigent-integration-auto-task
    (omnigent-integration-auto-draft "FREQ=DAILY")
    (omnigent-integration-answering
     '((omnigent-automation-settings "T" "E" "RET")
       ("Events (separate with commas)"
        .
        ("Turn completed" "Turn failed")))
     (omnigent-integration-press "C-c C-o"))
    (let* ((saved (omnigent-integration-auto-save "Review draft"))
           (saved-id (alist-get 'id saved))
           (target (concat "/" saved-id)))
      (unwind-protect
          (progn
            (ert-info
             ("Server stores both events")
             (should
              (equal
               ["turn.completed" "turn.failed"]
               (alist-get
                'events (alist-get 'trigger_config saved)))))
            (omnigent-integration-auto-open saved-id)
            (omnigent-integration-answering
             '((omnigent-automation-menu "e"))
             (omnigent-integration-press "?"))
            (ert-info
             ("The saved event editor opens")
             (pop-to-buffer
              (omnigent-integration--wait
               (lambda () (omnigent-automations--existing saved-id))))
             (should
              (alist-get
               'trigger_config omnigent-automations--draft)))
            (omnigent-integration-answering
             '((omnigent-automation-settings "T" "s" "RET")
               ("Repeat" . "Hourly"))
             (omnigent-integration-press "C-c C-o"))
            (let ((updated
                   (omnigent-integration-auto-save "Review draft")))
              (ert-info
               ("The replacement rule clears the event configuration")
               (should-not (alist-get 'trigger_config updated))
               (should
                (equal "FREQ=HOURLY" (alist-get 'rrule updated))))))
        (omnigent-integration-auto-request "DELETE" target)))))

(ert-deftest omnigent-integration-automations-event-filters ()
  "Set source labels without including the automation's own sessions."
  (omnigent-integration-auto-task
    (omnigent-integration-auto-draft "FREQ=DAILY")
    (omnigent-integration-answering
     '((omnigent-automation-settings "T" "E" "L" "f" "RET")
       ("Events" . "Turn failed")
       ("Labels" . "team=infra,priority=high")
       ("Title contains" . "Review"))
     (omnigent-integration-press "C-c C-o"))
    (let* ((saved (omnigent-integration-auto-save "Review draft"))
           (config (alist-get 'trigger_config saved)))
      (unwind-protect
          (ert-info
           ("The server stores both labels, title and default exclusion")
           (should
            (equal
             "infra" (alist-get 'team (alist-get 'labels config))))
           (should
            (equal
             "high" (alist-get 'priority (alist-get 'labels config))))
           (should
            (equal "Review" (alist-get 'title_contains config)))
           (should
            (eq
             :json-false (alist-get 'include_own_sessions config))))
        (omnigent-integration-auto-request
         "DELETE" (concat "/" (alist-get 'id saved)))))))

(ert-deftest omnigent-integration-automations-event-sources ()
  "Select multiple source projects, agent, creator, mutes and own sessions."
  (omnigent-integration-auto-task
    (let ((session (format "Automation fixture [%s]" source))
          (agent-id (alist-get 'id agent))
          projects
          saved)
      (unwind-protect
          (progn
            (dolist (name '("Backend" "Frontend"))
              (push (omnigent-integration-auto-request
                     "POST" "/v1/projects"
                     `((name . ,name)))
                    projects))
            (omnigent-integration-auto-draft "FREQ=DAILY")
            (omnigent-integration-answering
             `((omnigent-automation-settings
                "T" "E" "P" "A" "C" "M" "O" "RET")
               ("Events" . "Session renamed")
               ("From projects (separate with commas" .
                ,(mapcar
                  (lambda (project)
                    (format "%s [%s]"
                            (alist-get 'name project)
                            (alist-get 'id project)))
                  projects))
               ("From agents"
                .
                ,(format "codex-native-ui [%s]" agent-id))
               ("Created by" . ,session) ("Mute sessions" . ,session))
             (omnigent-integration-press "C-c C-o")
             (ert-info
              ("The last toggle warns about triggering this automation again")
              (omnigent-integration--wait
               (lambda ()
                 (string-search
                  "trigger itself"
                  (omnigent-editor-summary))))))
            (setq saved
                  (omnigent-integration-auto-save "Review draft"))
            (let ((config (alist-get 'trigger_config saved)))
              (ert-info
               ("The server stores source IDs and includes own sessions")
               (should (= 2 (length (alist-get 'project_ids config))))
               (dolist (project projects)
                 (should
                  (seq-contains-p
                   (alist-get
                    'project_ids config)
                   (alist-get 'id project))))
               (should
                (equal
                 (vector agent-id) (alist-get 'agent_ids config)))
               (should
                (equal
                 source (alist-get 'created_by_session_id config)))
               (should
                (equal
                 (vector source)
                 (alist-get 'muted_session_ids config)))
               (should
                (eq t (alist-get 'include_own_sessions config))))))
        (when saved
          (omnigent-integration-auto-request
           "DELETE" (concat "/" (alist-get 'id saved))))
        (dolist (project projects)
          (omnigent-integration-auto-request
           "DELETE"
           (concat "/v1/projects/" (alist-get 'id project))))))))

(ert-deftest omnigent-integration-automations-event-history ()
  "Deliver a source turn to another session and inspect its run."
  (omnigent-integration-auto-task
    (let ((watch
           (omnigent-integration--mock-session
            run "Watched session")))
      (omnigent-integration-auto-open id)
      (omnigent-integration-auto-draft "FREQ=DAILY")
      (omnigent-integration-answering
       `((omnigent-automation-settings "T" "E" "s" "S" "RET")
         ("Events" . "Turn completed")
         ("From sessions" . ,(format "Watched session [%s]" watch))
         ("Session mode" . "Continue existing")
         ("Continue session" .
          ,(format "Automation fixture [%s]" source)))
       (omnigent-integration-press "C-c C-o")
       (ert-info
        ("The target session is bound")
        (omnigent-integration--wait
         (lambda ()
           (equal
            source
            (alist-get 'session_id omnigent-automations--draft))))))
      (let* ((saved (omnigent-integration-auto-save "Review draft"))
             (saved-id (alist-get 'id saved))
             (target (concat "/" saved-id)))
        (unwind-protect
            (progn
              (ert-info
               ("Only the watched session can trigger this automation")
               (should
                (equal
                 (vector watch)
                 (alist-get
                  'session_ids (alist-get 'trigger_config saved)))))
              (omnigent-integration-mock-reply
               run "Review changes" '(((text . "Reviewed"))) [])
              (omnigent-integration-mock-reply
               run "Complete this turn" '(((text . "Done"))))
              (omnigent-integration-send watch "Complete this turn")
              (ert-info
               ("The server delivers the event to the continued session")
               (omnigent-integration--wait
                (lambda ()
                  (seq-some
                   (lambda (record)
                     (and
                      (equal "succeeded" (alist-get 'status record))
                      (equal
                       source (alist-get 'conversation_id record))))
                   (alist-get
                    'runs
                    (omnigent-integration-auto-request
                     "GET" (concat target "/runs")))))
                120))
              (omnigent-integration-auto-open saved-id)
              (omnigent-integration-auto-expand saved-id 1)
              (forward-line 1)
              (omnigent-integration-answering
               '((omnigent-automation-menu "i"))
               (omnigent-integration-press "?"))
              (ert-info
               ("The run inspector explains delivery")
               (with-current-buffer "*Omnigent Run*"
                 (should
                  (string-search "prompt delivery" (buffer-string)))))
              (omnigent-integration-answering
               '((omnigent-automation-menu "RET"))
               (omnigent-integration-press "?"))
              (ert-info
               ("The run opens the continued conversation")
               (should
                (equal source omnigent-conversation-session-id))))
          (omnigent-integration-auto-request "DELETE" target))))))

(provide 'omnigent-integration-automations-test)
;;; omnigent-integration-automations-test.el ends here
