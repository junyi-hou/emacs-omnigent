;;; omnigent-automations.el --- Scheduled prompts and runs -*- lexical-binding: t; -*-

;;; Code:

(require 'omnigent-transport)
(require 'omnigent-sessions)
(require 'tabulated-list)
(require 'seq)
(require 'subr-x)

(defface omnigent-automation-running
  '((t :inherit font-lock-keyword-face))
  "Active automation runs."
  :group 'omnigent)
(defface omnigent-automation-succeeded '((t :inherit success))
  "Successful automation runs."
  :group 'omnigent)
(defface omnigent-automation-failed '((t :inherit error))
  "Failed automation runs."
  :group 'omnigent)
(defface omnigent-automation-inactive '((t :inherit shadow))
  "Inactive automations and skipped runs."
  :group 'omnigent)

(defconst omnigent-automations--path "/v1/scheduled-tasks")
(defvar-local omnigent-automations--server nil)
(defvar-local omnigent-automations--histories nil)
(defvar-local omnigent-automations--info nil)
(defvar-local omnigent-automations--selection nil)
(defvar-local omnigent-automations--tasks nil)
(defvar-local omnigent-automations--refresh-id 0)

(defun omnigent-automations--face (status)
  "Return the face for run STATUS."
  (pcase status
    ((or "starting" "running") 'omnigent-automation-running)
    ("failed" 'omnigent-automation-failed)
    ("succeeded" 'omnigent-automation-succeeded)
    ("skipped" 'omnigent-automation-inactive)
    ('nil 'shadow)
    (_ 'default)))

(defun omnigent-automations--time (seconds)
  "Format epoch SECONDS for the list."
  (if (numberp seconds)
      (format-time-string "%Y-%m-%d %H:%M" seconds)
    (propertize "-" 'face 'shadow)))

(defun omnigent-automations--entry (task)
  "Build the list entry for TASK."
  (let* ((state (alist-get 'state task))
         (inactive (member state '("paused" "completed")))
         (status (alist-get 'last_run_status task))
         (label (format "%s, last run: %s" state (or status "never")))
         (time (alist-get 'last_run_at task))
         (last
          (cond
           ((member
             status '("running" "starting" "scheduled" "queued"))
            (capitalize status))
           (time
            (concat
             (if (equal status "failed")
                 "! "
               "")
             (omnigent-automations--time time)))
           (status
            (capitalize status))
           (t
            "Never"))))
    (list
     (alist-get 'id task)
     (vector
      (propertize (concat
                   (alist-get 'name task)
                   (if inactive
                       (format " (%s)" state)
                     ""))
                  'face
                  (if inactive
                      'omnigent-automation-inactive
                    'default)
                  'help-echo label)
      (cond
       ((alist-get 'trigger_config task)
        (let ((config (alist-get 'trigger_config task)))
          (if (length> (alist-get 'events config) 0)
              (omnigent-automations--event-text config 'events)
            "Event")))
       ((string-match-p
         "omnigent-trigger" (or (alist-get 'prompt task) ""))
        "Provider")
       (t
        (or (alist-get 'rrule task) "Trigger")))
      (if (alist-get 'trigger_config task)
          "On event"
        (omnigent-automations--time (alist-get 'next_run_at task)))
      (propertize last
                  'face
                  (omnigent-automations--face status)
                  'help-echo
                  label)))))

(defun omnigent-automations--announce ()
  "Report state and result when selection changes."
  (let ((id (tabulated-list-get-id)))
    (unless (equal id omnigent-automations--selection)
      (setq omnigent-automations--selection id)
      (when-let* ((entry (tabulated-list-get-entry))
                  ((stringp id))
                  (help
                   (get-text-property 0 'help-echo (aref entry 3))))
        (message "%s" help)))))

(defun omnigent-automations--print ()
  "Redraw tasks and preserve the selected ID."
  (setq tabulated-list-entries
        (mapcar
         #'omnigent-automations--entry omnigent-automations--tasks))
  ;; Tabulated List only tracks the IDs in tabulated-list-entries.
  ;; The printer adds child rows, so restore those separately.
  (let ((selected (tabulated-list-get-id)))
    (tabulated-list-print t)
    (when (consp selected)
      (let ((pos (point-min)))
        (while (and pos
                    (not
                     (equal
                      selected
                      (get-text-property pos 'tabulated-list-id))))
          (setq pos
                (next-single-property-change pos 'tabulated-list-id)))
        (when pos
          (goto-char pos))))))

(defun omnigent-automations--check-server ()
  "Prevent operations on a different server."
  (unless (equal omnigent-automations--server omnigent-server-url)
    (user-error "Server changed. Reopen automations")))

(defun omnigent-automations--request
    (method path callback &optional data)
  "Request METHOD PATH with DATA and deliver STATUS and BODY to CALLBACK here."
  (omnigent-automations--check-server)
  (let ((buffer (current-buffer))
        (server omnigent-server-url))
    (omnigent-transport-request
     method path
     (lambda (status body)
       (when (and (buffer-live-p buffer)
                  (equal server omnigent-server-url))
         (with-current-buffer buffer
           (when (equal server omnigent-automations--server)
             (funcall callback status body)))))
     data)))

(defun omnigent-automations--refresh ()
  "Load capabilities and refresh the automation list."
  (let ((serial (cl-incf omnigent-automations--refresh-id)))
    (setq header-line-format "Loading automations…")
    (omnigent-automations--request
     "GET" "/v1/info"
     (lambda (status info)
       (when (= serial omnigent-automations--refresh-id)
         (cond
          ((not (omnigent-transport-success-p status))
           (setq header-line-format
                 (omnigent-transport-error-message
                  "Read server info" status info)))
          ((not
            (and (listp info)
                 (eq t (alist-get 'automations_enabled info))))
           (clrhash omnigent-automations--histories)
           (setq
            omnigent-automations--info nil
            omnigent-automations--tasks nil
            header-line-format "Automations unavailable on this server")
           (omnigent-automations--print))
          (t
           (setq omnigent-automations--info info)
           (omnigent-automations--request
            "GET" omnigent-automations--path
            (lambda (code body)
              (when (= serial omnigent-automations--refresh-id)
                (if (and (omnigent-transport-success-p code)
                         (listp body)
                         (omnigent-sessions--rows-p
                          body 'scheduled_tasks 'id 'state 'name))
                    (progn
                      (setq omnigent-automations--tasks
                            (append
                             (alist-get 'scheduled_tasks body) nil))
                      (dolist (id
                               (hash-table-keys
                                omnigent-automations--histories))
                        (if (seq-some
                             (lambda (item)
                               (equal id (alist-get 'id item)))
                             omnigent-automations--tasks)
                            (omnigent-automations--runs id)
                          (remhash
                           id omnigent-automations--histories)))
                      (omnigent-automations--print)
                      (if omnigent-automations--tasks
                          (tabulated-list-init-header)
                        (setq header-line-format "No automations")))
                  (setq header-line-format
                        (omnigent-transport-error-message
                         "List automations" code body)))))))))))))

(defun omnigent-automations--at-point ()
  "Return the selected automation, refusing actions on child rows."
  (or (seq-find
       (lambda (task)
         (equal (tabulated-list-get-id) (alist-get 'id task)))
       omnigent-automations--tasks)
      (user-error "Select an automation row")))

(defun omnigent-automations--history (id)
  "Return expanded history for task ID."
  (gethash id omnigent-automations--histories))

(defun omnigent-automations--run-cells (run)
  "Build four inline columns for RUN."
  (let ((start
         (or (alist-get 'fired_at run) (alist-get 'scheduled_at run)))
        (end (alist-get 'finished_at run))
        (status (alist-get 'status run))
        (cost (alist-get 'session_cost_usd run))
        (pending
         (or (alist-get 'conversation_pending_approvals run) 0)))
    (vector
     (concat "    " (omnigent-automations--time start))
     (concat
      (propertize (capitalize (or status "unknown"))
                  'face
                  (omnigent-automations--face status))
      (when (> pending 0)
        (propertize (format " ! %d" pending) 'face 'warning)))
     (propertize (if (and start end)
                     (format "%16ds" (- end start))
                   "-")
                 'face 'shadow)
     (if (numberp cost)
         (format "%18s" (format "$%.2f" cost))
       (propertize "-" 'face 'shadow)))))

(defun omnigent-automations--printer (id cells)
  "Print parent ID with CELLS and its children as one sortable group."
  (let* ((history (omnigent-automations--history id))
         (row (copy-sequence cells)))
    (aset
     row 0
     (concat
      (if history
          "▾ "
        "▸ ")
      (aref cells 0)))
    (tabulated-list-print-entry id row)
    (when history
      (dolist (run (plist-get history :runs))
        (tabulated-list-print-entry
         (cons id (alist-get 'id run))
         (omnigent-automations--run-cells run)))
      (when-let* ((label
                   (or (plist-get history :message)
                       (and (plist-get history :cursor)
                            "Show older runs")
                       (unless (plist-get history :runs)
                         "No runs"))))
        (tabulated-list-print-entry
         (cons id nil) (vector (concat "    " label) "" "" ""))))))

(defun omnigent-automations--runs (id &optional more)
  "Fetch history for ID, appending the next page if MORE."
  (let* ((old (omnigent-automations--history id))
         (cursor (and more (plist-get old :cursor)))
         (limit
          (if more
              5
            (max 5 (length (plist-get old :runs)))))
         (pending
          (plist-put (copy-sequence old) :message "Loading…")))
    (puthash id pending omnigent-automations--histories)
    (omnigent-automations--print)
    (omnigent-automations--request
     "GET"
     (format "%s/%s/runs?limit=%d%s"
             omnigent-automations--path
             (url-hexify-string id)
             (min 1000 limit)
             (if cursor
                 (concat "&after=" (url-hexify-string cursor))
               ""))
     (lambda (status body)
       (when (eq pending (omnigent-automations--history id))
         (puthash
          id
          (if (and (omnigent-transport-success-p status)
                   (listp body)
                   (omnigent-sessions--rows-p body 'runs 'id 'status))
              (list
               :runs
               (append
                (and more (plist-get old :runs))
                (alist-get 'runs body)
                nil)
               :cursor (alist-get 'next_cursor body))
            (plist-put
             pending
             :message
             (omnigent-transport-error-message
              "Load runs" status body)))
          omnigent-automations--histories)
         (omnigent-automations--print))))))

(defun omnigent-automations--run ()
  "Return the run at point."
  (let ((key (tabulated-list-get-id)))
    (or (and (consp key)
             (seq-find
              (lambda (run) (equal (cdr key) (alist-get 'id run)))
              (plist-get
               (omnigent-automations--history (car key))
               :runs)))
        (user-error "Select a run"))))

(defconst omnigent-automations--draft-fields
  '(name
    agent_id
    trigger_config
    rrule
    timezone
    session_id
    session_mode
    source_session_id
    host_id
    workspace
    execution_target
    base_branch
    model_override
    reasoning_effort
    permission_mode)
  "Structured fields copied from a saved record into the editor.")

(defvar-local omnigent-automations--draft nil)
(defvar-local omnigent-automations--original nil)
(defvar-local omnigent-automations--summary nil)
(defvar-local omnigent-automations--saving nil)
(defvar-local omnigent-automations--list-buffer nil)
(defvar-local omnigent-automations--agent-name nil)

(defconst omnigent-automations--events
  '(("Turn completed" . "turn.completed")
    ("Turn failed" . "turn.failed")
    ("Session created" . "session.created")
    ("Session renamed" . "session.renamed")
    ("Session archived" . "session.archived")
    ("Session unarchived" . "session.unarchived")
    ("Input requested" . "input.requested")
    ("Input resolved" . "input.resolved")
    ("Comment created" . "comment.created")
    ("Ticket created" . "ticket.created")
    ("Ticket updated" . "ticket.updated")
    ("Ticket ask" . "ticket.ask")
    ("Ticket comment" . "ticket.comment"))
  "Display names and IDs of native automation events.")

(defvar-local omnigent-automations--inactive-trigger nil)
(defvar-local omnigent-automations--inactive-location nil)
(defvar-local omnigent-automations--source-names nil)

(defun omnigent-automations--config ()
  "Return the active event configuration."
  (alist-get 'trigger_config omnigent-automations--draft))

(defun omnigent-automations--types ()
  "Return selected trigger types, including the saved type during edits."
  (let ((types
         (if (eq omnigent-automation-trigger-types 'all)
             '(schedule event)
           omnigent-automation-trigger-types)))
    (unless types
      (user-error "Select at least one automation trigger type"))
    (if omnigent-automations--original
        (cons
         (if (alist-get
              'trigger_config omnigent-automations--original)
             'event
           'schedule)
         (remove
          (if (alist-get
               'trigger_config omnigent-automations--original)
              'event
            'schedule)
          types))
      types)))

(defun omnigent-automations--managed-p ()
  "Return non-nil when this draft uses a sandbox."
  (equal
   "managed_sandbox"
   (alist-get 'execution_target omnigent-automations--draft)))

(defun omnigent-automations--event-text (config key)
  "Describe KEY in CONFIG, retaining unknown event and source IDs."
  (let ((value (alist-get key config)))
    (pcase key
      ('include_own_sessions
       (if (eq value t)
           "Yes"
         "No"))
      ('labels
       (mapconcat (lambda (pair)
                    (format "%s=%s" (car pair) (cdr pair)))
                  value
                  ","))
      (_
       (mapconcat (lambda (id)
                    (or (if (eq key 'events)
                            (car
                             (rassoc id omnigent-automations--events))
                          (cdr
                           (assoc
                            id omnigent-automations--source-names)))
                        id))
                  (if (stringp value)
                      (list value)
                    value)
                  ", ")))))

(defun omnigent-automations--event-summary (config)
  "Describe events and their sources in CONFIG."
  (let (filters)
    (dolist (pair
             '((project_ids . "Projects")
               (project_id . "Project")
               (agent_ids . "Agents")
               (agent_id . "Agent")
               (session_ids . "Sessions")
               (created_by_session_id . "Created by")
               (labels . "Labels")
               (title_contains . "Title contains")
               (muted_session_ids . "Muted sessions")))
      (when (alist-get (car pair) config)
        (push (concat
               (cdr pair) ": "
               (omnigent-automations--event-text config (car pair)))
              filters)))
    (concat
     "Trigger    Event · "
     (if (length> (alist-get 'events config) 0)
         (omnigent-automations--event-text config 'events)
       "Choose events with E")
     "\nEvents from: "
     (if filters
         (string-join (nreverse filters) "\n             ")
       "All accessible sources")
     "\nOnly events that match all these filters start a run.\n"
     (when (eq t (alist-get 'include_own_sessions config))
       "Includes own sessions. This automation can trigger itself.\n"))))

(defun omnigent-automations--validate-event (config)
  "Check CONFIG before sending an automation request."
  (when (eq
         :json-false
         (alist-get
          'scheduled_task_session_triggers
          omnigent-automations--info))
    (user-error
     "This server has event triggers disabled. Use T to select Schedule"))
  (unless (length> (alist-get 'events config) 0)
    (user-error "Select at least one event with E"))
  (when (and (omnigent-automations--managed-p)
             (not
              (equal
               "continue"
               (alist-get
                'session_mode omnigent-automations--draft))))
    (user-error
     "Managed event triggers require Continue. Use S or select an external host with t")))

(defun omnigent-automations--describe ()
  "Display settings above the prompt without inserting them into its text."
  (let ((draft omnigent-automations--draft))
    (overlay-put
     omnigent-automations--summary 'before-string
     (propertize
      (concat
       (format "Name       %s\n%sAgent      %s\n"
               (or (alist-get 'name draft) "Untitled")
               (if (omnigent-automations--config)
                   (omnigent-automations--event-summary
                    (omnigent-automations--config))
                 (format "Schedule   %s (%s)\n"
                         (or (alist-get 'rrule draft)
                             "Choose a schedule")
                         (alist-get 'timezone draft)))
               (or omnigent-automations--agent-name
                   (alist-get 'agent_id draft)
                   "Choose an agent"))
       (cond
        ((alist-get 'session_id draft)
         (format
          "Continue   %s (agent, location and permissions inherited)\n"
          (alist-get 'session_id draft)))
        ((equal "continue" (alist-get 'session_mode draft))
         "Session    Continue from first run\n")
        ((not (alist-get 'source_session_id draft))
         "Session    New each run\n"))
       (unless (alist-get 'session_id draft)
         (format
          "Execution  %s  %s\nWorkspace  %s\nModel      %s  Effort: %s  Permissions: %s\n"
          (or (alist-get 'execution_target draft) "connected_host")
          (or (alist-get 'host_id draft) "")
          (or (alist-get 'workspace draft) "Default workspace")
          (or (alist-get 'model_override draft) "Default")
          (or (alist-get 'reasoning_effort draft) "Default")
          (or (alist-get 'permission_mode draft) "Default")))
       (when-let* ((source
                    (alist-get (quote source_session_id) draft)))
         (format
          (if omnigent-automations--original
              "Saved snapshot: %s\n"
            "Copy %s through its last finished reply at save time.\n")
          source))
       "Runs may wait for approval.\n"
       "\nC-c C-o Settings    C-c C-c Save    C-c C-k Cancel\n──────────────────────────────────────────────────\n")
      'face 'shadow))))

(defun omnigent-automations--set (key value)
  "Update draft KEY to VALUE and keep prompt edits intact."
  (unless (equal (alist-get key omnigent-automations--draft) value)
    (setf (alist-get key omnigent-automations--draft) value)
    (set-buffer-modified-p t)
    (omnigent-automations--describe)))

(defun omnigent-automations--discard-p ()
  "Confirm discarding an unsaved draft."
  (cond
   (omnigent-automations--saving
    (message "Saving automation")
    nil)
   ((buffer-modified-p)
    (yes-or-no-p "Discard automation draft? "))
   (t
    t)))

(defun omnigent-automations--rule (frequency time)
  "Build a daily or weekday rule from FREQUENCY and local TIME."
  (unless (string-match
           "\\`\\([01][0-9]\\|2[0-3]\\):\\([0-5][0-9]\\)\\'" time)
    (user-error "Enter a time in HH:MM format"))
  (format "%s;BYHOUR=%d;BYMINUTE=%d"
          (if (equal frequency "Weekdays")
              "FREQ=WEEKLY;BYDAY=MO,TU,WE,TH,FR"
            "FREQ=DAILY")
          (string-to-number (match-string 1 time))
          (string-to-number (match-string 2 time))))

(defun omnigent-automations--payload ()
  "Validate and collect the editable prompt and local settings."
  (let ((prompt
         (buffer-substring-no-properties (point-min) (point-max))))
    (when (omnigent-automations--config)
      (omnigent-automations--validate-event
       (omnigent-automations--config)))
    (dolist (key
             (if (omnigent-automations--config)
                 '(name agent_id)
               '(name agent_id rrule timezone)))
      (when (string-blank-p
             (or (alist-get key omnigent-automations--draft) ""))
        (user-error "Set %s in C-c C-o" key)))
    (when (and (not (omnigent-automations--config))
               (string-match-p
                "\\bCOUNT=1\\b"
                (alist-get 'rrule omnigent-automations--draft))
               (not
                (eq
                 t
                 (alist-get
                  'scheduled_task_one_time
                  omnigent-automations--info))))
      (user-error "One-time schedules unavailable on this server"))
    (when (and (string-blank-p prompt)
               (not
                (alist-get
                 (quote source_session_id)
                 omnigent-automations--draft)))
      (user-error "Enter automation instructions"))
    (let ((fields
           (cons
            (cons 'prompt prompt)
            (if (omnigent-automations--config)
                (seq-remove
                 (lambda (pair)
                   (memq (car pair) '(rrule timezone)))
                 omnigent-automations--draft)
              omnigent-automations--draft))))
      (if omnigent-automations--original
          (omnigent-automations--changes
           fields omnigent-automations--original)
        (seq-filter #'cdr fields)))))

(defun omnigent-automations--saved (status body)
  "Finish saving on HTTP STATUS and BODY, retaining rejected drafts."
  (setq
   omnigent-automations--saving nil
   buffer-read-only nil)
  (if (and (omnigent-transport-success-p status)
           (listp body)
           (stringp (alist-get 'id body)))
      (let ((list-buffer omnigent-automations--list-buffer))
        (set-buffer-modified-p nil)
        (kill-buffer (current-buffer))
        (when (buffer-live-p list-buffer)
          (with-current-buffer list-buffer
            (omnigent-automations--refresh)))
        (message "Saved automation %s" (alist-get 'name body)))
    (message "%s"
             (omnigent-transport-error-message
              "Save automation" status body))))

(defun omnigent-automations--session-choice-p ()
  "Return whether this draft may change how runs use sessions."
  (and (eq
        t
        (alist-get
         'scheduled_task_session_modes omnigent-automations--info))
       (not
        (alist-get 'source_session_id omnigent-automations--draft))))

(defun omnigent-automations--bound-p ()
  "Return non-nil for an existing continued session."
  (alist-get 'session_id omnigent-automations--draft))

(defun omnigent-automations--session-options (rows)
  "Offer only active top-level external sessions from ROWS."
  (let (choices)
    (mapc
     (lambda (session)
       (unless (or (alist-get 'parent_session_id session)
                   (eq t (alist-get 'archived session))
                   (eq
                    t
                    (alist-get
                     'omnigent.side_chat (alist-get 'labels session)))
                   (alist-get 'sandbox_provider session)
                   (not (alist-get 'agent_id session)))
         (push (cons
                (format "%s [%s]"
                        (or (alist-get 'title session)
                            "Untitled")
                        (alist-get 'id session))
                session)
               choices)))
     rows)
    (nreverse choices)))

(defun omnigent-automations--editable-p (task)
  "Return non-nil for a scheduled TASK whose prompt is safe to edit."
  (and
   (if-let* ((config (alist-get 'trigger_config task)))
       (equal "omnigent" (alist-get 'provider config))
     (stringp (alist-get 'rrule task)))
   (stringp (alist-get 'prompt task))
   (not
    (or
     (alist-get 'workflow_id task)
     (string-match-p
      "\\`[[:space:]]*\\(?:<!-- omnigent-\\(?:event-\\)?trigger\\|This automation watches .* and starts one Omnigent session\\|[/$]workflow Run the saved workflow\\)"
      (alist-get 'prompt task))))))

(defun omnigent-automations--changes (fields original)
  "Return changed FIELDS compared with ORIGINAL, preserving explicit clears."
  (seq-filter
   (lambda (entry)
     (and (not (eq (car entry) 'source_session_id))
          (or (and (eq (car entry) 'rrule)
                   (alist-get 'trigger_config original))
              (not
               (equal
                (cdr entry) (alist-get (car entry) original))))))
   fields))

(defun omnigent-automations--existing (id)
  "Find an editor for task ID on this server."
  (let ((server omnigent-server-url))
    (seq-find
     (lambda (buffer)
       (and (equal
             server
             (buffer-local-value
              'omnigent-automations--server buffer))
            (equal
             id
             (alist-get
              'id
              (buffer-local-value
               'omnigent-automations--original buffer)))))
     (buffer-list))))

(provide 'omnigent-automations)
;;; omnigent-automations.el ends here
