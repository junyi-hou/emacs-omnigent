;;; omnigent-conversation.el --- Session conversation buffers -*- lexical-binding: t; -*-

;;; Commentary:
;; Maintain and display conversations.  Send messages to session agents.

;;; Code:

(require 'cl-lib)
(require 'color)
(require 'comint)
(require 'diff-mode)
(require 'image)
(require 'json)
(require 'seq)
(require 'wid-edit)
(require 'markdown-mode)
(require 'subr-x)
(require 'svg)
(require 'tab-line)
(require 'omnigent-options)
(require 'omnigent-faces)
(require 'omnigent-sessions)
(require 'omnigent-workspace)

(defvar omnigent-conversation--session-id nil
  "Major mode initialization clears buffer-local variables.
Bind this temporarily so the mode can set `omnigent-conversation-session-id'.")
(defvar-local omnigent-conversation-session-id nil
  "Session ID associated with the current conversation buffer.")
(defvar-local omnigent-conversation-host-id nil
  "Host ID from the latest successful session snapshot.")
(defvar-local omnigent-conversation--workspace-context nil
  "Session metadata from the latest successful snapshot.")
(defvar-local omnigent-conversation-agent-name nil
  "Agent display name from the latest successful session snapshot.")
(defvar-local omnigent-conversation-header-data nil
  "Session settings and context usage from snapshots and stream events.")
(defvar-local omnigent-conversation--header-host-key nil
  "Connection generation and host ID for the header lookup.")
(defvar omnigent-conversation--initial-sandbox-status nil
  "Sandbox launch status supplied while opening a newly created session.")
(defvar-local omnigent-conversation--sandbox-status nil
  "Current sandbox launch status, or nil after launch succeeds.")
(defvar-local omnigent-conversation--managed nil
  "Non-nil once this buffer identifies a managed sandbox session.")
(defvar-local omnigent-conversation--has-user-input nil
  "Non-nil once this conversation has accepted user input.")
(defvar-local omnigent-conversation--permission-read-only nil)
(defvar-local omnigent-conversation--elicitations nil)
(defvar-local omnigent-conversation--elicitation-drafts nil)
(defvar-local omnigent-conversation--elicitation-submitting nil)
(defvar-local omnigent-conversation--stream nil)
(defvar-local omnigent-conversation--watchers nil
  "Watchers last reported in the session transcript, keyed by watch ID.")

(defvar-local omnigent-conversation--items nil)
(defvar-local omnigent--conversation-skip-history nil
  "Non-nil when a fresh side chat uses only live transcript events.")

(defvar-local omnigent--conversation-side-chat-p nil
  "Non-nil when this conversation buffer is a side chat.")

(defvar-local omnigent-conversation--order nil)
(defvar-local omnigent-conversation--order-tail nil)
(defvar-local omnigent-conversation--pending-events nil)
(defvar-local omnigent-conversation--loading nil)
(defvar-local omnigent-conversation--invalid nil)
(defvar-local omnigent-conversation--skill-timer nil)
(defvar-local omnigent-conversation--retry-timer nil
  "Timer for retrying a failed session snapshot.")
(defvar-local omnigent-conversation--retry-count 0
  "Number of consecutive snapshot failures awaiting recovery.")
(defvar-local omnigent-conversation--retry-wanted nil
  "Non-nil after a snapshot failure that automatic recovery may retry.")
(defvar-local omnigent-conversation--connected t)
(defvar-local omnigent-conversation--stream-disconnected nil
  "Non-nil while recovering from a stream or snapshot failure.")
(defvar-local omnigent-conversation--reconnecting-send nil
  "Submission callback waiting for live traffic and a fresh snapshot.")
(defvar-local omnigent-conversation--pending-event-count 0)
(defvar-local omnigent-conversation--pending-event-bytes 0)
(defvar-local omnigent-conversation--prompt-start nil)
(defvar-local omnigent-conversation--prompt-end nil)
(defvar-local omnigent-conversation--sending nil)
(defvar-local omnigent-conversation--pending-inputs nil
  "Submitted inputs in queue order, separate from committed transcript items.")
(defvar-local omnigent-conversation--queue nil
  "Queued messages held by this buffer, in send order.
Each entry is an alist with `text', `paths', `prompt', `steer', and `state'.  The
state is `queued' or `editing'.  A non-nil `steer' asks to send the entry
without waiting for the turn to end.")
(defvar-local omnigent-conversation--queue-paused nil
  "Non-nil when an interrupt or failure paused the queue.")
(defvar-local omnigent-conversation--queue-awaiting-turn nil
  "Timer set after posting a queued message until its turn starts.")
(defvar-local omnigent-conversation--response-id nil)
(defvar-local omnigent-conversation--status nil
  "Status from the session snapshot or event stream.")
(defvar-local omnigent-conversation--section-id nil)
(defvar-local omnigent-conversation--compacting nil
  "Non-nil while the server compacts the conversation.")
(defvar-local omnigent-conversation-change-hook nil
  "Hook run after conversation state changes in this buffer.")
(defvar-local omnigent-conversation-event-hook nil
  "Hook called with stream event name and data after processing.")
(defvar-local omnigent-conversation--elicitation-order nil)
(defun omnigent-conversation--setting-choices (setting session)
  "Return completion choices for SETTING from SESSION's model catalog."
  (let ((models (alist-get 'model_options session)))
    (unless (and (vectorp models)
                 (cl-every
                  (lambda (model)
                    (and (stringp (alist-get 'id model))
                         (or (null (alist-get 'model model))
                             (stringp (alist-get 'model model)))))
                  models))
      (error "Invalid session model catalog"))
    (if (eq setting 'model)
        (mapcar
         (lambda (model)
           (or (alist-get 'model model) (alist-get 'id model)))
         models)
      (let* ((current
              (or (alist-get 'model_override session)
                  (alist-get 'llm_model session)))
             (model
              (cl-find-if
               (lambda (row)
                 (and (stringp current)
                      (member
                       current
                       (list
                        (alist-get 'id row) (alist-get 'model row)))))
               models))
             (efforts (alist-get 'supportedReasoningEfforts model)))
        (unless (and model
                     (vectorp efforts)
                     (cl-every
                      (lambda (effort)
                        (stringp (alist-get 'reasoningEffort effort)))
                      efforts))
          (error
           "Effort choices are unavailable for the current model"))
        (mapcar
         (lambda (effort) (alist-get 'reasoningEffort effort))
         efforts)))))

(defun omnigent-conversation--text (item)
  "Return the text in ITEM, combining content parts when necessary."
  (let ((content (alist-get 'content item)))
    (cond
     ((stringp content)
      content)
     ((vectorp content)
      (mapconcat (lambda (part) (or (alist-get 'text part) ""))
                 (append content nil)
                 ""))
     (t
      (or (alist-get 'text item) "")))))

(defun omnigent-conversation--put-item (item)
  "Store ITEM by ID and keep insertion order within the history limit."
  ;; Snapshot items wrap their message fields in `data'.  Stream items may
  ;; already have those fields at the top level.
  (let ((id (alist-get 'id item))
        (data (alist-get 'data item)))
    (when (listp data)
      (setq item (append item data)))
    (when (and (equal (alist-get 'type item) "slash_command")
               (equal (alist-get 'kind item) "skill"))
      (setf
       (alist-get 'role item) "user"
       (alist-get 'content item)
       (concat
        "/" (or (alist-get 'name item) "")
        (if (string-empty-p (or (alist-get 'arguments item) ""))
            ""
          (concat " " (alist-get 'arguments item))))))
    (when (equal (alist-get 'role item) "user")
      (setq omnigent-conversation--has-user-input t))
    (when id
      (unless (gethash id omnigent-conversation--items)
        (when (>= (hash-table-count omnigent-conversation--items)
                  (max 1 omnigent-transport-history-limit))
          (remhash
           (pop omnigent-conversation--order)
           omnigent-conversation--items)
          (unless omnigent-conversation--order
            (setq omnigent-conversation--order-tail nil)))
        (let ((cell (list id)))
          (if omnigent-conversation--order-tail
              (setcdr omnigent-conversation--order-tail cell)
            (setq omnigent-conversation--order cell))
          (setq omnigent-conversation--order-tail cell)))
      (puthash id item omnigent-conversation--items))))

;; Compaction events carry no item.  The status section shows running
;; compaction.  A completed compaction adds a local item until a snapshot
;; replaces it with the server's compaction item.
(defun omnigent-conversation--compaction-event (status)
  "Track compaction with STATUS, and add a transcript block on completion.
STATUS is \"in_progress\", \"completed\", or \"failed\".  The
compaction status block shows while STATUS is \"in_progress\"."
  (setq omnigent-conversation--compacting
        (equal status "in_progress"))
  (when (equal status "completed")
    (setq omnigent-conversation--section-id nil)
    (omnigent-conversation--put-item
     `((id . ,(format "compaction-%s" (float-time)))
       (type . "compaction")
       (status . "completed")))))

(defun omnigent-conversation--delta (kind data)
  "Append DATA to an identified item or the active response's KIND section."
  (let* ((item-id (alist-get 'item_id data))
         (message-id (alist-get 'message_id data))
         (explicit-id (or item-id message-id))
         (id (or explicit-id omnigent-conversation--section-id))
         (item (and id (gethash id omnigent-conversation--items))))
    (when (and omnigent-conversation--response-id
               (or (not explicit-id)
                   (and message-id
                        (not item)
                        (not
                         (cl-some
                          (lambda (stored-id)
                            (let ((stored
                                   (gethash
                                    stored-id
                                    omnigent-conversation--items)))
                              (and (alist-get
                                    'omnigent-committed stored)
                                   (equal
                                    message-id
                                    (alist-get
                                     'stream_message_id stored)))))
                          omnigent-conversation--order)))))
      (unless (and item (equal (alist-get 'type item) kind))
        (setq
         id (or message-id (make-symbol "live-section"))
         item
         `((id . ,id)
           (type . ,kind)
           (content . ,(string))
           (response_id . ,omnigent-conversation--response-id)
           (omnigent-provisional . t)))
        (when (and message-id
                   (numberp (alist-get 'index data))
                   (> (alist-get 'index data) 0))
          (push '(omnigent-missing-prefix . t) item))
        (when (equal kind "message")
          (push '(role . "assistant") item))
        (omnigent-conversation--put-item item)
        (setq omnigent-conversation--section-id id)))
    (when (and item (not (alist-get 'omnigent-committed item)))
      (setf (alist-get 'content item)
            (concat
             (omnigent-conversation--text item)
             (or (alist-get 'delta data) ""))))))

(defun omnigent-conversation--stream-item
    (item &optional added message-id)
  "Reconcile stream ITEM in place; ADDED starts an identified section.
MESSAGE-ID identifies the native preview that ITEM finalizes."
  (let*
      ((item (omnigent-transport--output-item item))
       (message-id
        (or message-id (alist-get 'stream_message_id item)))
       (id (alist-get 'id item))
       (kind (alist-get 'type item))
       (response-id
        (or (alist-get 'response_id item)
            omnigent-conversation--response-id))
       (active
        (gethash
         omnigent-conversation--section-id
         omnigent-conversation--items))
       (provisional
        (and
         id
         (not (gethash id omnigent-conversation--items))
         (not (equal (alist-get 'role item) "user"))
         (if message-id
             (when (alist-get
                    'omnigent-provisional
                    (gethash message-id omnigent-conversation--items))
               message-id)
           (or
            (cl-find-if
             (lambda (old-id)
               (let ((old
                      (gethash old-id omnigent-conversation--items)))
                 (and (alist-get 'omnigent-provisional old)
                      (equal (alist-get 'response_id old) response-id)
                      (equal (alist-get 'type old) kind)
                      (equal
                       (omnigent-conversation--text old)
                       (omnigent-conversation--text item)))))
             omnigent-conversation--order)
            (and
             (alist-get 'omnigent-provisional active)
             (equal (alist-get 'type active) kind)
             (or
              (equal (alist-get 'response_id active) response-id)
              ;; A native snapshot can report a different response ID
              ;; and leave the resumed stream with only a suffix.
              (and (not added)
                   (alist-get 'omnigent-missing-prefix active)
                   (let ((suffix
                          (omnigent-conversation--text active)))
                     (and
                      (not (string-empty-p suffix))
                      (string-suffix-p
                       suffix (omnigent-conversation--text item)))))
              ;; A native final item can use a different response ID
              ;; than the status that started its full preview.
              (and (not added)
                   (not (alist-get 'omnigent-missing-prefix active))
                   (let ((prefix
                          (omnigent-conversation--text active)))
                     (and
                      (not (string-empty-p prefix))
                      (string-prefix-p
                       prefix (omnigent-conversation--text item))))))
             omnigent-conversation--section-id))))))
    (unless (and added
                 (alist-get
                  'omnigent-committed
                  (gethash id omnigent-conversation--items)))
      (when (and response-id
                 (member kind '("reasoning" "function_call")))
        (setf (alist-get 'response_id item) response-id))
      (unless added
        (setf (alist-get 'omnigent-committed item) t)
        (when message-id
          (setf (alist-get 'stream_message_id item) message-id)))
      (when provisional
        (setf (alist-get 'omnigent-previous-id item) provisional)
        (setcar (member provisional omnigent-conversation--order) id)
        (remhash provisional omnigent-conversation--items)
        (puthash id item omnigent-conversation--items))
      (when (or (equal id omnigent-conversation--section-id)
                (equal provisional omnigent-conversation--section-id)
                (not (member kind '("message" "reasoning"))))
        (setq omnigent-conversation--section-id nil))
      (omnigent-conversation--put-item item)
      (when (and added
                 (member kind '("message" "reasoning"))
                 (not (equal (alist-get 'role item) "user")))
        (setq omnigent-conversation--section-id id)))))

(defun omnigent-conversation--consume-input (data)
  "Commit the input in event DATA and settle only its matching pending entry."
  (let*
      ((payload (alist-get 'data data))
       (id (alist-get 'item_id payload))
       (kind (alist-get 'type payload))
       (content (alist-get 'data payload))
       (pending-id (alist-get 'cleared_pending_id payload))
       (known (and id (gethash id omnigent-conversation--items)))
       (text (string-trim (omnigent-conversation--text content)))
       (eligible
        (and
         (equal kind "message")
         (equal (alist-get 'role content) "user")
         (not (eq (alist-get 'is_meta content) t))
         (not
          (string-match-p
           "\\`\\(?:\\[System: \\|\\[Request interrupted by user\\|<task-notification>\\|<teammate-message\\|<agent-message\\)"
           text))))
       (entry
        (and
         eligible
         (if pending-id
             (cl-find
              pending-id
              omnigent-conversation--pending-inputs
              :key
              (lambda (input) (alist-get 'pending_id input))
              :test #'equal)
           ;; ponytail: FIFO assumes ordered user inputs; require pending IDs
           ;; if multiple producers interleave inputs without identifiers.
           (and (not known)
                (cl-find-if
                 (lambda (input)
                   (memq
                    (alist-get 'state input)
                    '(submitting queued accepted)))
                 omnigent-conversation--pending-inputs))))))
    (when (and (stringp id) (stringp kind))
      (when (and eligible pending-id omnigent-conversation--sending)
        (push pending-id
              (alist-get
               'consumed-pending-ids omnigent-conversation--sending)))
      (when entry
        (setf (alist-get 'state entry) 'consumed)
        (setq omnigent-conversation--pending-inputs
              (delq entry omnigent-conversation--pending-inputs)))
      (omnigent-conversation--stream-item
       `((id . ,id) (type . ,kind) (data . ,content))))))

(defconst omnigent-conversation--event-handlers
  `((("response.elicitation_request")
     .
     ,(lambda (data)
        (setq omnigent-conversation--section-id nil)
        (omnigent-conversation--elicitation-put data)
        (run-hooks 'omnigent-conversation-elicitation-change-hook)))
    (("response.elicitation_resolved")
     .
     ,(lambda (data)
        (when-let* ((id (alist-get 'elicitation_id data)))
          (omnigent-conversation--elicitation-remove id))
        (run-hooks 'omnigent-conversation-elicitation-change-hook)))
    (("session.input.consumed")
     .
     ,#'omnigent-conversation--consume-input)
    (("response.output_item.added")
     .
     ,(lambda (data)
        (omnigent-conversation--stream-item (alist-get 'item data)
                                            t)))
    (("response.output_item.done")
     .
     ,(lambda (data)
        (omnigent-conversation--stream-item (alist-get 'item data)
                                            nil
                                            (alist-get
                                             'message_id data))))
    (("response.compaction.in_progress")
     .
     ,(lambda (_data)
        (omnigent-conversation--compaction-event "in_progress")))
    (("response.compaction.completed")
     .
     ,(lambda (_data)
        (omnigent-conversation--compaction-event "completed")))
    (("response.compaction.failed")
     .
     ,(lambda (_data)
        (omnigent-conversation--compaction-event "failed")))
    (("response.reasoning.started")
     .
     ,(lambda (_data) (setq omnigent-conversation--section-id nil)))
    (("response.created" "response.in_progress" "session.status")
     .
     ,(lambda (data)
        (when-let* ((id
                     (omnigent-transport--starting-response-id data)))
          (when (or (not omnigent-conversation--response-id)
                    (equal id omnigent-conversation--response-id)
                    (equal (alist-get 'status data) "running"))
            (unless (equal id omnigent-conversation--response-id)
              (setq omnigent-conversation--section-id nil))
            (setq omnigent-conversation--response-id id)))))
    (("response.output_text.delta")
     .
     ,(lambda (data) (omnigent-conversation--delta "message" data)))
    (("response.reasoning_text.delta"
      "response.reasoning_summary_text.delta")
     .
     ,(lambda (data) (omnigent-conversation--delta "reasoning" data)))
    (("response.completed"
      "response.incomplete"
      "response.cancelled"
      "session.interrupted")
     .
     ,(lambda (data)
        ;; Input delivery can complete independently of the native model turn.
        (let ((id (alist-get 'id (alist-get 'response data))))
          (when (and id (equal id omnigent-conversation--response-id))
            (setq
             omnigent-conversation--response-id nil
             omnigent-conversation--section-id nil)))))
    (("response.error" "response.failed")
     .
     ,(lambda (data)
        (setq
         omnigent-conversation--response-id nil
         omnigent-conversation--section-id nil)
        (omnigent-conversation--put-item
         `((id
            .
            ,(format "error-%s" (float-time)))
           (type . "error")
           (text
            . ,(format "%s" (or (alist-get 'error data) data))))))))
  "Event names and their conversation state handlers.")

(defun omnigent-conversation--event (name data)
  "Apply stream event NAME with DATA, or queue it while loading."
  (unless omnigent-conversation--invalid
    (if omnigent-conversation--loading
        (progn
          (cl-incf omnigent-conversation--pending-event-count)
          (cl-incf omnigent-conversation--pending-event-bytes
                   (+ (string-bytes name)
                      (string-bytes (prin1-to-string data))))
          (if (or (> omnigent-conversation--pending-event-count
                     omnigent-conversation-recovery-event-limit)
                  (> omnigent-conversation--pending-event-bytes
                     omnigent-conversation-recovery-byte-limit))
              (omnigent-conversation--invalidate
               nil "Snapshot event buffer overflow")
            (push
             (cons name data) omnigent-conversation--pending-events)))
      (pcase (cl-find-if
              (lambda (entry) (member name (car entry)))
              omnigent-conversation--event-handlers)
        (`(,_ . ,handler) (funcall handler data)))
      (pcase name
        ("session.status"
         (setq omnigent-conversation--status (alist-get 'status data))
         ;; A status without a count leaves the count unchanged.  A failed
         ;; session may never report again, so it clears the count.
         (cond
          ((natnump (alist-get 'background_task_count data))
           (omnigent-conversation--background-set data))
          ((equal omnigent-conversation--status "failed")
           (omnigent-conversation--background-set nil)))
         (when (member
                omnigent-conversation--status '("idle" "failed"))
           (setq
            omnigent-conversation--response-id nil
            omnigent-conversation--section-id nil)))
        ("session.sandbox_status"
         (when (stringp (alist-get 'stage data))
           (setq
            omnigent-conversation--managed t
            omnigent-conversation--sandbox-status
            (unless (equal (alist-get 'stage data) "ready")
              data))
           (omnigent-conversation--notify-submission-change)
           (when (and (equal (alist-get 'stage data) "ready")
                      omnigent-conversation--stream)
             (omnigent-transport-refresh-session-stream
              omnigent-conversation--stream))))
        ("session.model"
         (setf (alist-get
                'llm_model omnigent-conversation-header-data)
               (alist-get 'model data)))
        ("session.reasoning_effort"
         (setf (alist-get
                'reasoning_effort omnigent-conversation-header-data)
               (alist-get 'reasoning_effort data)))
        ((or "session.permission_mode" "session.codex_approval_mode")
         (setf (alist-get
                'access_mode omnigent-conversation-header-data)
               (alist-get
                (if (equal name "session.permission_mode")
                    'permission_mode
                  'approval_mode)
                data)))
        ("session.background_tasks"
         (when (natnump (alist-get 'background_task_count data))
           (omnigent-conversation--background-set data)))
        ("session.todos"
         (omnigent-conversation--todos-set (alist-get 'todos data)))
        ("response.output_item.done"
         (omnigent-conversation--journal-item (alist-get 'item data)))
        ("session.usage"
         (dolist (field
                  '((context_tokens . last_total_tokens)
                    (context_window . context_window)))
           (when (numberp (alist-get (car field) data))
             (setf (alist-get
                    (cdr field) omnigent-conversation-header-data)
                   (alist-get (car field) data)))))
        ("response.completed"
         (let* ((usage (alist-get 'usage (alist-get 'response data)))
                (tokens
                 (or (alist-get 'context_tokens usage)
                     (alist-get 'total_tokens usage)))
                (model (alist-get 'model usage)))
           (when (numberp tokens)
             (setf (alist-get
                    'last_total_tokens
                    omnigent-conversation-header-data)
                   tokens))
           (when (and (stringp model) (not (string-empty-p model)))
             (setf (alist-get
                    'llm_model omnigent-conversation-header-data)
                   model)))))
      (when (and (equal name "session.status")
                 (equal (alist-get 'status data) "failed")
                 (alist-get 'error data))
        (omnigent-conversation--put-item
         `((id . ,(format "error-%s" (float-time)))
           (type . "error")
           (text . ,(format "%s" (alist-get 'error data))))))
      (when (equal name "session.interrupted")
        (omnigent-conversation--put-item
         `((id . ,(format "interrupt-%s" (float-time)))
           (type . "error")
           (text . "Interrupted")))
        (when omnigent-conversation--stream
          (omnigent-transport-refresh-session-stream
           omnigent-conversation--stream)))
      (when (and omnigent-conversation--queue
                 (or (member
                      name
                      '("session.interrupted"
                        "response.failed"
                        "response.error"))
                     (and (equal name "session.status")
                          (equal (alist-get 'status data) "failed"))))
        (setq omnigent-conversation--queue-paused t))
      (run-hook-with-args 'omnigent-conversation-event-hook name data)
      (run-hooks 'omnigent-conversation-change-hook))))

(defun omnigent-conversation--session-restricted-p ()
  "Return non-nil when session permissions or provisioning block server writes."
  (or omnigent-conversation--permission-read-only
      (member
       (alist-get 'stage omnigent-conversation--sandbox-status)
       '("failed" "action_required"))))

(defun omnigent-conversation--write-blocked-p ()
  "Return non-nil when session state prevents writes."
  (or (omnigent-conversation--session-restricted-p)
      omnigent-conversation--invalid
      (not omnigent-conversation--connected)
      omnigent-conversation--loading))

(defun omnigent-conversation--turn-running-p ()
  "Return non-nil while the session has a running turn or pending steer."
  (or (member omnigent-conversation--status '("running" "waiting"))
      omnigent-conversation--response-id
      omnigent-conversation--pending-inputs
      omnigent-conversation--sending))

(defun omnigent-conversation--queue-held (entry)
  "Return non-nil when queued ENTRY is being edited or follows one that is."
  (let ((held nil)
        (found nil))
    (dolist (queued omnigent-conversation--queue)
      (when (eq (alist-get 'state queued) 'editing)
        (setq held t))
      (when (and (not found) (eq queued entry))
        (setq found held)))
    found))

(defun omnigent-conversation--queue-label (entry)
  "Return the display label for queued ENTRY."
  (cond
   ((eq (alist-get 'state entry) 'editing)
    "editing")
   ((omnigent-conversation--queue-held entry)
    "held")
   (omnigent-conversation--queue-paused
    "paused")
   (t
    "queued")))

(defun omnigent-conversation-ready-p ()
  "Return non-nil when the current conversation can submit composer text."
  (and (derived-mode-p 'omnigent-conversation-mode)
       (not (omnigent-conversation--write-blocked-p))
       (not omnigent-conversation--sending)))

(defun omnigent-conversation--connection-state (state)
  "Apply stream connection STATE to this conversation."
  (unless omnigent-conversation--invalid
    (setq omnigent-conversation--connected (eq state 'connected))
    (when (and omnigent-conversation--connected
               (not omnigent-conversation--loading))
      (setq omnigent-conversation--stream-disconnected nil))
    (when (eq state 'disconnected)
      (when omnigent-conversation--reconnecting-send
        (message
         "Omnigent could not reconnect. Send again to retry."))
      (setq
       omnigent-conversation--reconnecting-send nil
       omnigent-conversation--stream-disconnected t
       omnigent-conversation--loading nil
       omnigent-conversation--pending-events nil
       omnigent-conversation--pending-event-count 0
       omnigent-conversation--pending-event-bytes 0))
    (omnigent-conversation--notify-submission-change)
    (omnigent-conversation--busy-update)
    (omnigent-conversation--notify-input-change)))

(defun omnigent-conversation--begin-snapshot ()
  "Buffer events during this conversation’s next snapshot."
  (unless omnigent-conversation--invalid
    (setq
     omnigent-conversation--loading t
     omnigent-conversation--pending-events nil
     omnigent-conversation--pending-event-count 0
     omnigent-conversation--pending-event-bytes 0)
    (omnigent-conversation--notify-submission-change)))

(defun omnigent-conversation--freeze (&optional recoverable)
  "Stop recovery.  RECOVERABLE allows retrying on the next send."
  (setq
   omnigent-conversation--retry-wanted nil
   omnigent-conversation--invalid t
   omnigent-conversation--stream-disconnected recoverable
   omnigent-conversation--loading nil
   omnigent-conversation--connected nil
   omnigent-conversation--pending-events nil
   omnigent-conversation--pending-event-count 0
   omnigent-conversation--pending-event-bytes 0)
  (omnigent-conversation--close)
  (omnigent-conversation--notify-submission-change))

(defun omnigent-conversation--retry-p ()
  "Return non-nil when this conversation may reconnect automatically.
The server must be reachable: the session-updates WebSocket is connected,
or no WebSocket exists.  The conversation must have an active turn or be
shown in a window of a visible frame."
  (and (or (not omnigent-sessions-updates)
           (omnigent-session-updates-connected
            omnigent-sessions-updates))
       ;; Not `omnigent-conversation--busy-p': it is nil while frozen.
       (or omnigent-conversation--response-id
           (member
            omnigent-conversation--status '("running" "waiting"))
           (seq-some
            (lambda (window)
              (eq (frame-visible-p (window-frame window)) t))
            (get-buffer-window-list nil 'no-minibuf t)))))

(defun omnigent-conversation--invalidate (status body)
  "Freeze this buffer after snapshot failure STATUS and BODY and report recovery."
  (unless omnigent-conversation--invalid
    (let ((sending omnigent-conversation--reconnecting-send))
      (omnigent-conversation--freeze (not (equal status 404)))
      (when (equal status 404)
        (omnigent-sessions--frame
         `((type . "removed")
           (ids . ,(vector omnigent-conversation-session-id)))))
      (setq omnigent-conversation--retry-wanted
            (and (not sending)
                 omnigent-conversation-auto-recovery
                 (not
                  (member
                   body
                   '("Invalid session snapshot"
                     "Snapshot event buffer overflow")))
                 (or (null status)
                     (consp status)
                     (memq status '(408 429 500 502 503 504)))))
      (if omnigent-conversation--retry-wanted
          (when (omnigent-conversation--retry-p)
            (let ((buffer (current-buffer)))
              (cl-incf omnigent-conversation--retry-count)
              (setq omnigent-conversation--retry-timer
                    (run-at-time
                     (omnigent-transport--reconnect-delay
                      omnigent-conversation--retry-count)
                     nil
                     (lambda ()
                       (when (buffer-live-p buffer)
                         (with-current-buffer buffer
                           (setq omnigent-conversation--retry-timer
                                 nil)
                           (when (omnigent-conversation--retry-p)
                             (omnigent-conversation-reconnect)))))))))
        (message
         "%s. %s"
         (omnigent-transport-error-message
          "Omnigent snapshot failed" status body)
         (substitute-command-keys
          (cond
           ((equal status 404)
            "Use \\[omnigent-conversation-reconnect] to reconnect")
           (sending
            "Send again to retry")
           (t
            "Send or use \\[omnigent-conversation-reconnect] to reconnect"))))))))

(defun omnigent-conversation--snapshot-valid-p (body)
  "Check required snapshot arrays and fields before replacing state with BODY."
  (condition-case nil
      (and (listp body)
           (cl-every
            (lambda (key) (vectorp (alist-get key body)))
            '(items pending_inputs pending_elicitations))
           (cl-every
            (lambda (item)
              (and (listp item)
                   (stringp (alist-get 'id item))
                   (not (string-empty-p (alist-get 'id item)))
                   (listp (alist-get 'data item))))
            (alist-get 'items body))
           (cl-every
            (lambda (input)
              (and (listp input)
                   (stringp (alist-get 'pending_id input))
                   (not
                    (string-empty-p (alist-get 'pending_id input)))
                   (or (stringp (alist-get 'content input))
                       (vectorp (alist-get 'content input)))))
            (alist-get 'pending_inputs body))
           (cl-every
            (lambda (request)
              (and (listp request)
                   (stringp (alist-get 'elicitation_id request))
                   (not
                    (string-empty-p
                     (alist-get 'elicitation_id request)))
                   (listp (alist-get 'params request))
                   (listp
                    (alist-get
                     'requestedSchema (alist-get 'params request)))
                   (cl-every
                    (lambda (property)
                      (and (consp property)
                           (symbolp (car property))
                           (listp (cdr property))))
                    (alist-get
                     'properties
                     (alist-get
                      'requestedSchema
                      (alist-get 'params request))))))
            (alist-get 'pending_elicitations body)))
    (error
     nil)))

(defun omnigent-conversation--snapshot (status body)
  "Validate and apply snapshot BODY once, or invalidate on failed STATUS."
  (unless omnigent-conversation--invalid
    (when (and (omnigent-transport-success-p status)
               (not (omnigent-conversation--snapshot-valid-p body)))
      (setq
       status nil
       body "Invalid session snapshot"))
    (if (not (omnigent-transport-success-p status))
        (omnigent-conversation--invalidate status body)
      (setq omnigent-conversation--retry-count 0)
      (let ((events (nreverse omnigent-conversation--pending-events)))
        (setq
         omnigent-conversation--pending-events nil
         omnigent-conversation--pending-event-count 0
         omnigent-conversation--pending-event-bytes 0)
        (setq omnigent-conversation--permission-read-only
              (equal (alist-get 'permission_level body) 1))
        (let* ((status (alist-get 'sandbox_status body))
               (stage (alist-get 'stage status)))
          (when (or stage
                    (alist-get 'sandbox_profile body)
                    (assq
                     'omnigent.sandbox.repo (alist-get 'labels body))
                    (assq
                     'omnigent.sandbox.repo.0
                     (alist-get 'labels body))
                    (assq
                     'omnigent.sandbox.requested_host_id
                     (alist-get 'labels body)))
            (setq omnigent-conversation--managed t))
          (setq omnigent-conversation--sandbox-status
                (cond
                 ((equal stage "ready")
                  nil)
                 (stage
                  status)
                 ((and omnigent-conversation--sandbox-status
                       (equal (alist-get 'status body) "failed"))
                  (if (equal
                       (alist-get
                        'stage omnigent-conversation--sandbox-status)
                       "failed")
                      omnigent-conversation--sandbox-status
                    '((stage . "failed"))))
                 ((alist-get 'host_id body)
                  nil)
                 (t
                  omnigent-conversation--sandbox-status))))
        (setq
         omnigent-conversation--workspace-context (assq-delete-all 'items (copy-sequence body))
         omnigent-conversation-host-id (alist-get 'host_id body)
         omnigent-conversation-agent-name (alist-get 'agent_name body)
         omnigent-conversation-header-data
         `((workspace . ,(alist-get 'workspace body))
           (project_id . ,(alist-get 'project_id body))
           (harness . ,(alist-get 'harness body))
           (llm_model . ,(alist-get 'llm_model body))
           (reasoning_effort . ,(alist-get 'reasoning_effort body))
           (permission_level . ,(alist-get 'permission_level body))
           (access_mode
            .
            ,(or (alist-get
                  'omnigent.claude_native.permission_mode
                  (alist-get 'labels body))
                 (alist-get
                  'omnigent.codex_native.approval_mode
                  (alist-get 'labels body))))
           (last_total_tokens . ,(alist-get 'last_total_tokens body))
           (context_window . ,(alist-get 'context_window body))))
        (omnigent-conversation--background-set body)
        (omnigent-conversation--todos-set (alist-get 'todos body))
        (omnigent-conversation--header-host)
        (unless omnigent--conversation-skip-history
          (clrhash omnigent-conversation--items)
          (setq
           omnigent-conversation--compacting nil
           omnigent-conversation--order nil
           omnigent-conversation--order-tail nil))
        (clrhash omnigent-conversation--elicitations)
        (setq omnigent-conversation--elicitation-order nil)
        (dolist (request
                 (append (alist-get 'pending_elicitations body) nil))
          (omnigent-conversation--elicitation-put request))
        (maphash
         (lambda (id _draft)
           (unless (gethash id omnigent-conversation--elicitations)
             (remhash id omnigent-conversation--elicitation-drafts)))
         omnigent-conversation--elicitation-drafts)
        (setq omnigent-conversation--pending-inputs
              (mapcar
               (lambda (input)
                 (copy-tree (cons '(state . queued) input) t))
               (append (alist-get 'pending_inputs body) nil)))
        (when omnigent-conversation--pending-inputs
          (setq omnigent-conversation--has-user-input t))
        (setq
         omnigent-conversation--response-id (alist-get 'active_response_id body)
         omnigent-conversation--status (alist-get 'status body)
         omnigent-conversation--section-id nil
         omnigent-conversation--loading nil)
        (dolist (item (append (alist-get 'items body) nil))
          (setq item (copy-tree item t))
          (setf (alist-get 'omnigent-committed item) t)
          (omnigent-conversation--put-item item))
        (dolist (event events)
          ;; Without shared sequence numbers, partial deltas can overlap committed text.
          ;; Final full items recover authoritative content; keep other event types.
          (unless (member
                   (car event)
                   '("response.output_text.delta"
                     "response.reasoning_text.delta"
                     "response.reasoning_summary_text.delta"))
            (omnigent-conversation--event (car event) (cdr event))))
        (when omnigent-conversation--connected
          (setq omnigent-conversation--stream-disconnected nil))
        (omnigent-conversation--notify-submission-change)
        (run-hooks 'omnigent-conversation-change-hook)))))

(defun omnigent-conversation--stop-skills ()
  "Stop periodic skill discovery in this conversation."
  (when omnigent-conversation--skill-timer
    (cancel-timer omnigent-conversation--skill-timer)
    (setq omnigent-conversation--skill-timer nil)))

(defun omnigent-conversation--close ()
  "Stop the current buffer's session stream."
  (omnigent-conversation--stop-skills)
  (setq omnigent-conversation--reconnecting-send nil)
  (omnigent-conversation--busy-update)
  (when (timerp omnigent-conversation--retry-timer)
    (cancel-timer omnigent-conversation--retry-timer))
  (setq omnigent-conversation--retry-timer nil)
  (when omnigent-conversation--stream
    (omnigent-transport-stop-session-stream
     omnigent-conversation--stream)))

(defun omnigent-conversation--notify-input-change ()
  "Notify conversation observers without interrupting input submission."
  (save-current-buffer
    (condition-case err
        (run-hooks 'omnigent-conversation-change-hook)
      (error
       (display-warning
        'omnigent
        (format "Conversation change hook failed: %s"
                (error-message-string err)))))))

(defun omnigent-conversation--sent (buffer entry status body)
  "Apply send STATUS and BODY to ENTRY in BUFFER without recreating old input."
  (when (and (buffer-live-p buffer)
             (not
              (buffer-local-value
               'omnigent-conversation--invalid buffer)))
    (with-current-buffer buffer
      (setq omnigent-conversation--sending nil)
      (let* ((data (and (listp body) body))
             (accepted
              (and (omnigent-transport-success-p status)
                   (not (eq (alist-get 'denied data) t))))
             (text
              (or (alist-get 'draft entry)
                  (omnigent-conversation--text entry))))
        (if accepted
            (progn
              (when (alist-get 'initial_message entry)
                (setq omnigent-conversation--has-user-input t))
              (let ((draft
                     (buffer-substring-no-properties
                      omnigent-conversation--prompt-start
                      (point-max)))
                    (inhibit-read-only t))
                (when (and (not (alist-get 'queue-entry entry))
                           (string-prefix-p text draft))
                  (delete-region
                   omnigent-conversation--prompt-start
                   (+ omnigent-conversation--prompt-start
                      (length text)))))
              (when (memq entry omnigent-conversation--pending-inputs)
                (let ((id (alist-get 'item_id data))
                      (pending-id (alist-get 'pending_id data)))
                  (cond
                   ((stringp id)
                    (setq omnigent-conversation--pending-inputs
                          (delq
                           entry
                           omnigent-conversation--pending-inputs))
                    (unless (gethash id omnigent-conversation--items)
                      (omnigent-conversation--put-item
                       `((id . ,id)
                         (type . "message")
                         (role . "user")
                         (content . ,(alist-get 'content entry))))))
                   ((and pending-id
                         (member
                          pending-id
                          (alist-get 'consumed-pending-ids entry)))
                    (setf (alist-get 'state entry) 'consumed)
                    (setq omnigent-conversation--pending-inputs
                          (delq
                           entry
                           omnigent-conversation--pending-inputs)))
                   (t
                    (setf
                     (alist-get 'pending_id entry) pending-id
                     (alist-get 'state entry)
                     (if (or (stringp pending-id)
                             (eq (alist-get 'queued data) t))
                         'queued
                       'accepted)))))))
          (when-let* ((queued (alist-get 'queue-entry entry)))
            ;; The composer does not hold queued text, so keep it in the queue.
            (when (or (eq (alist-get 'denied data) t)
                      (and (integerp status) (<= 400 status 499)))
              (push queued omnigent-conversation--queue)
              (setq omnigent-conversation--queue-paused t)))
          (if (or (eq (alist-get 'denied data) t)
                  (and (integerp status) (<= 400 status 499)))
              (setq omnigent-conversation--pending-inputs
                    (delq
                     entry omnigent-conversation--pending-inputs))
            (when (memq entry omnigent-conversation--pending-inputs)
              (setf (alist-get 'state entry) 'unconfirmed)))
          (message "%s"
                   (omnigent-transport-error-message
                    "Omnigent send failed" status body)))
        (omnigent-conversation--notify-input-change)))))


(defun omnigent-conversation--interrupted (status body)
  "Report a failed interrupt STATUS; successful acceptance needs no UI change."
  (unless (omnigent-transport-success-p status)
    (message "%s"
             (omnigent-transport-error-message
              "Omnigent interrupt failed" status body))))


;;; Elicitations

(defvar-local omnigent-conversation-elicitation-change-hook nil
  "Functions called without arguments when elicitation state changes.")

(defun omnigent-conversation-elicitations ()
  "Return pending request events for the current conversation.
Each event contains `elicitation_id' and `params'.  Frontends must not
modify the returned objects."
  (delq
   nil
   (mapcar
    (lambda (id)
      (gethash id omnigent-conversation--elicitations))
    omnigent-conversation--elicitation-order)))

(defun omnigent-conversation-elicitation-draft (id)
  "Return ID's draft as a hash table with string keys.
JSON false is `:json-false'; JSON null is `:null'.  Missing keys are
unanswered.  The frontend must use the setter to change this table."
  (copy-hash-table
   (or (gethash id omnigent-conversation--elicitation-drafts)
       (make-hash-table :test 'equal))))

(defun omnigent-conversation-elicitation-set-draft (id content)
  "Set ID's draft to CONTENT, a hash table with string property names."
  (unless (gethash id omnigent-conversation--elicitations)
    (error "Unknown elicitation: %s" id))
  (unless (hash-table-p content)
    (error "Draft must be a hash table"))
  (puthash
   id
   (copy-hash-table content)
   omnigent-conversation--elicitation-drafts)
  (run-hooks 'omnigent-conversation-elicitation-change-hook))

(defun omnigent-conversation-elicitation-questions (id)
  "Return structured questions for elicitation ID."
  (let* ((params
          (alist-get
           'params (gethash id omnigent-conversation--elicitations)))
         (preview (alist-get 'content_preview params)))
    (append
     (or (alist-get 'questions (alist-get 'ask_user_question params))
         (when (and (stringp preview)
                    (string-prefix-p "AskUserQuestion(" preview)
                    (string-suffix-p ")" preview))
           (let ((payload
                  (ignore-errors
                    (json-parse-string (substring preview
                                                  (length
                                                   "AskUserQuestion(")
                                                  -1)
                                       :object-type 'alist
                                       :false-object
                                       :json-false))))
             (when (listp payload)
               (alist-get 'questions payload)))))
     nil)))

(defun omnigent-conversation--question-key (question)
  "Return the response key for QUESTION."
  (or (alist-get 'id question) (alist-get 'question question)))

(defun omnigent-conversation-elicitation-validate (id)
  "Return (FIELD . ERROR) pairs for ID's schema or structured questions."
  (let ((questions (omnigent-conversation-elicitation-questions id)))
    (if (not questions)
        (omnigent-conversation--validate-schema id)
      (let ((draft (omnigent-conversation-elicitation-draft id))
            errors)
        (dolist (question questions)
          (let* ((key (omnigent-conversation--question-key question))
                 (value (gethash key draft))
                 (options
                  (mapcar
                   (lambda (option) (alist-get 'label option))
                   (append (alist-get 'options question) nil)))
                 (values
                  (if (eq (alist-get 'multiSelect question) t)
                      (and (vectorp value) (append value nil))
                    (list value))))
            (unless (if (alist-get 'textInput question)
                        (stringp value)
                      (and values
                           (cl-every
                            (lambda (answer)
                              (and (stringp answer)
                                   (not (string-empty-p answer))
                                   (or (member answer options)
                                       (not
                                        (eq
                                         (alist-get 'isOther question)
                                         :json-false)))))
                            values)))
              (push (cons key "Choose an option or enter an answer")
                    errors))))
        (nreverse errors)))))

(defun omnigent-conversation--approval-choices (params)
  "Return the additional approval choices and verdict fields offered by PARAMS."
  (let* ((meta (alist-get '_meta params))
         (persist (alist-get 'persist meta))
         (modes
          (cond
           ((equal (alist-get 'phase params) "agy_permission")
            (when (alist-get 'always_allow_pattern params)
              '("session" "always")))
           ((equal
             (alist-get 'codex_approval_kind meta) "mcp_tool_call")
            (if (sequencep persist)
                (if (stringp persist)
                    (list persist)
                  (append persist nil))
              nil))))
         (pattern (alist-get 'always_allow_pattern params))
         (prefix (alist-get 'execpolicy_amendment params))
         (fingerprint
          (alist-get 'approval_request_fingerprint params))
         (scope (alist-get 'remember_scope params))
         (scope-label
          (or (alist-get 'host scope) (alist-get 'tool scope)))
         (plan (alist-get 'plan (alist-get 'exit_plan_mode params))))
    (delq
     nil
     (list
      (when (member "session" modes)
        (list
         (if pattern
             (format
              "Allow commands starting with %s for this session"
              pattern)
           "Approve for this session")
         '("_meta" . ((persist . "session")))))
      (when (member "always" modes)
        (list
         (if pattern
             (format "Always allow commands starting with %s" pattern)
           "Always allow")
         '("_meta" . ((persist . "always")))))
      (when (and (> (length prefix) 0)
                 (or fingerprint
                     (equal
                      (alist-get 'policy_name params)
                      "codex_native_command_approval")))
        (list
         (format "Approve and remember commands starting with %s"
                 (json-encode prefix))
         (cons
          "content"
          (if fingerprint
              `((remember . t) (request_fingerprint . ,fingerprint))
            ;; Omnigent v0.22.0 checks the returned prefix against Codex's offer.
            `((execpolicy_amendment . ,prefix))))))
      (when (> (length (alist-get 'permission_directories params)) 0)
        '("Approve and allow directories for this session"
          ("content" . ((allow_directories . t)))))
      (when (eq (alist-get 'allow_auto_mode params) t)
        '("Approve and switch to auto mode"
          ("content" . ((allow_auto_mode . t)))))
      (when (or (eq (alist-get 'allow_all_edits params) t) plan)
        (list
         (if plan
             "Approve plan and use auto mode"
           "Approve and allow all edits")
         '("content" . ((allow_all_edits . t)))))
      (when scope-label
        (list
         (format "Approve and don't ask again for %s this session"
                 scope-label)
         '("content" . ((remember . t)))))))))

(defun omnigent-conversation-elicitation-submitting-p (id)
  "Return non-nil when a response for ID is in flight."
  (gethash id omnigent-conversation--elicitation-submitting))

(defun omnigent-conversation--elicitation-put (request)
  "Store a local elicitation REQUEST and initialize its draft."
  (when-let* ((id (alist-get 'elicitation_id request)))
    (unless (gethash id omnigent-conversation--elicitations)
      (setq omnigent-conversation--elicitation-order
            (append
             omnigent-conversation--elicitation-order (list id))))
    (puthash id request omnigent-conversation--elicitations)
    (unless (gethash id omnigent-conversation--elicitation-drafts)
      (let ((draft (make-hash-table :test 'equal)))
        (dolist (property
                 (alist-get
                  'properties
                  (alist-get
                   'requestedSchema (alist-get 'params request))))
          (when (assq 'default (cdr property))
            (puthash
             (symbol-name (car property))
             (let ((value (alist-get 'default (cdr property))))
               (if (null value)
                   :null value))
             draft)))
        (dolist (question
                 (omnigent-conversation-elicitation-questions id))
          (when-let* ((input (alist-get 'textInput question)))
            (puthash
             (omnigent-conversation--question-key question)
             (or (alist-get 'default input) "")
             draft)))
        (puthash
         id draft omnigent-conversation--elicitation-drafts)))))

(defun omnigent-conversation--elicitation-remove (id)
  "Remove elicitation ID and its draft."
  (setq omnigent-conversation--elicitation-order
        (delete id omnigent-conversation--elicitation-order))
  (remhash id omnigent-conversation--elicitations)
  (remhash id omnigent-conversation--elicitation-drafts))

(defun omnigent-conversation--schema-choices (spec)
  "Return SPEC's choices as (VALUE . LABEL) pairs, or nil when it has none.
Titled `oneOf' or `anyOf' constants take precedence over `enum', whose
labels come from `enumNames' when present."
  (let ((titled (or (alist-get 'oneOf spec) (alist-get 'anyOf spec)))
        (enum (alist-get 'enum spec))
        (names (alist-get 'enumNames spec)))
    (cond
     ((vectorp titled)
      (mapcar
       (lambda (choice)
         (let ((value (alist-get 'const choice)))
           (cons
            value
            (format "%s" (or (alist-get 'title choice) value)))))
       (append titled nil)))
     ((vectorp enum)
      (let ((index -1))
        (mapcar
         (lambda (value)
           (setq index (1+ index))
           (cons
            (if (null value)
                :null value)
            (format "%s"
                    (or (and (vectorp names)
                             (< index (length names))
                             (aref names index))
                        value "null"))))
         (append enum nil)))))))

(defun omnigent-conversation--titled-choices-valid-p (choices)
  "Return non-nil when CHOICES is a vector of objects with a `const'."
  (and (vectorp choices)
       (cl-every
        (lambda (choice)
          (and (listp choice) (assq 'const choice)))
        choices)))

(defun omnigent-conversation-mcp-url-consent-p (params)
  "Return non-nil when PARAMS ask for consent to open a Claude MCP URL.
Such a request is answered with a plain accept, decline or cancel."
  (and (member
        (alist-get 'policy_name params)
        '("claude_native_mcp_elicitation"
          "claude_sdk_mcp_elicitation"))
       (stringp (alist-get 'url params))
       (string-match-p "\\`https?://" (alist-get 'url params))))

(defun omnigent-conversation--validate-schema (id)
  "Return validation errors for ID's draft as (FIELD . MESSAGE) pairs.
A nil FIELD identifies an unsupported or invalid schema.  Supported field
types are string, integer, number, boolean, null and array of choices.
Supported constraints are required, enum, titled oneOf and anyOf choices,
minimum, maximum, minLength, maxLength, minItems and maxItems."
  (let* ((request
          (or (gethash id omnigent-conversation--elicitations)
              (error "Unknown elicitation: %s" id)))
         (schema
          (alist-get 'requestedSchema (alist-get 'params request)))
         (properties (alist-get 'properties schema))
         (required (append (alist-get 'required schema) nil))
         (draft (omnigent-conversation-elicitation-draft id))
         (missing (make-symbol "missing"))
         errors)
    (cl-labels
     ((problem (field text) (push (cons field text) errors))
      (unsupported
       (object allowed field)
       (dolist (entry object)
         (unless (memq (car entry) allowed)
           (problem
            field
            (format "Unsupported schema keyword: %s" (car entry)))))))
     (unless (or (null schema) (listp schema))
       (problem nil "Invalid schema"))
     (when (listp schema)
       (unsupported
        schema '(type properties required title description) nil)
       (when (and (alist-get 'type schema)
                  (not (equal (alist-get 'type schema) "object")))
         (problem nil "Schema must describe an object"))
       (dolist (name required)
         (when (eq (gethash name draft missing) missing)
           (problem name "Required")))
       (maphash
        (lambda (name _value)
          (unless (cl-find
                   name
                   properties
                   :key (lambda (p) (symbol-name (car p)))
                   :test #'equal)
            (problem name "Unknown field")))
        draft)
       (dolist (property properties)
         (let* ((name (symbol-name (car property)))
                (spec (cdr property))
                (type (alist-get 'type spec))
                (types
                 (if (vectorp type)
                     (append type nil)
                   (list type)))
                (value (gethash name draft missing))
                (enum (alist-get 'enum spec)))
           (unsupported
            spec
            '(type
              title
              description
              default
              enum
              enumNames
              oneOf
              anyOf
              items
              minItems
              maxItems
              minimum
              maximum
              minLength
              maxLength
              format
              secret)
            name)
           (when (and (alist-get 'format spec)
                      (not
                       (equal (alist-get 'format spec) "password")))
             (problem name "Unsupported string format"))
           (dolist (key
                    '(minimum
                      maximum minLength maxLength minItems maxItems))
             (when (and (assq key spec)
                        (not
                         (if (memq
                              key
                              '(minLength
                                maxLength minItems maxItems))
                             (and (integerp (alist-get key spec))
                                  (>= (alist-get key spec) 0))
                           (numberp (alist-get key spec)))))
               (problem name (format "Invalid %s constraint" key))))
           (when (and (assq 'enum spec) (not (vectorp enum)))
             (problem name "Invalid enum constraint"))
           (dolist (key '(oneOf anyOf))
             (when (and
                    (assq key spec)
                    (not
                     (omnigent-conversation--titled-choices-valid-p
                      (alist-get key spec))))
               (problem name (format "Invalid %s constraint" key))))
           (when (member "array" types)
             (let ((items (alist-get 'items spec)))
               (if (not
                    (and (listp items)
                         (omnigent-conversation--schema-choices
                          items)))
                   (problem name "Unsupported array items")
                 (unsupported
                  items '(type enum enumNames anyOf oneOf) name)
                 (dolist (key '(oneOf anyOf))
                   (when
                       (and
                        (assq key items)
                        (not
                         (omnigent-conversation--titled-choices-valid-p
                          (alist-get key items))))
                     (problem
                      name (format "Invalid items %s" key)))))))
           (unless (and type
                        (cl-every
                         (lambda (x)
                           (member
                            x
                            '("string"
                              "integer"
                              "number"
                              "boolean"
                              "null"
                              "array")))
                         types))
             (problem name "Unsupported field type"))
           (unless (eq value missing)
             (unless (cl-some
                      (lambda (kind)
                        (pcase kind
                          ("null" (eq value :null))
                          ("string" (stringp value))
                          ("integer" (integerp value))
                          ("number" (numberp value))
                          ("boolean" (memq value '(t :json-false)))
                          ("array" (vectorp value))))
                      types)
               (problem name "Invalid type"))
             (when (vectorp value)
               (let ((allowed
                      (mapcar
                       #'car
                       (omnigent-conversation--schema-choices
                        (alist-get 'items spec)))))
                 (unless (cl-every
                          (lambda (item) (member item allowed)) value)
                   (problem name "Not an allowed value")))
               (when (and (integerp (alist-get 'minItems spec))
                          (< (length value)
                             (alist-get 'minItems spec)))
                 (problem name "Too few selections"))
               (when (and (integerp (alist-get 'maxItems spec))
                          (> (length value)
                             (alist-get 'maxItems spec)))
                 (problem name "Too many selections")))
             (when (and (not (vectorp value))
                        (or (assq 'oneOf spec) (assq 'anyOf spec))
                        (not
                         (member
                          value
                          (mapcar
                           #'car
                           (omnigent-conversation--schema-choices
                            spec)))))
               (problem name "Not an allowed value"))
             (when (and enum
                        (not
                         (cl-some
                          (lambda (choice)
                            (equal
                             value
                             (if (null choice)
                                 :null choice)))
                          (append enum nil))))
               (problem name "Not an allowed value"))
             (when (numberp value)
               (when (and (numberp (alist-get 'minimum spec))
                          (< value (alist-get 'minimum spec)))
                 (problem name "Below minimum"))
               (when (and (numberp (alist-get 'maximum spec))
                          (> value (alist-get 'maximum spec)))
                 (problem name "Above maximum")))
             (when (stringp value)
               (when (and (integerp (alist-get 'minLength spec))
                          (< (length value)
                             (alist-get 'minLength spec)))
                 (problem name "Too short"))
               (when (and (integerp (alist-get 'maxLength spec))
                          (> (length value)
                             (alist-get 'maxLength spec)))
                 (problem name "Too long"))))))))
    (nreverse errors)))

(defun omnigent-conversation-elicitation-submit
    (id action callback &optional choice)
  "Submit ID with ACTION and call CALLBACK with STATUS and BODY.
ACTION is `accept', `decline', or `cancel'.  Accept validates the draft;
validation errors signal `user-error'.  External URL requests cannot be
submitted here, except Claude MCP link consent requests, which send ACTION
without content.  CHOICE names an additional approval option offered by the server."
  (when (omnigent-conversation--write-blocked-p)
    (user-error "This session is unavailable for writes"))
  (let* ((request
          (or (gethash id omnigent-conversation--elicitations)
              (user-error "Unknown elicitation: %s" id)))
         (params (alist-get 'params request))
         (url (alist-get 'url params))
         (target
          (or (alist-get 'target_session_id params)
              omnigent-conversation-session-id))
         (buffer (current-buffer))
         (payload `(("action" . ,(symbol-name action)))))
    (unless (memq action '(accept decline cancel))
      (error "Invalid action"))
    (when (and url
               (not (string-prefix-p "/approve/" url))
               (not (omnigent-conversation-mcp-url-consent-p params)))
      (user-error
       "External URL requests must be answered in the browser"))
    (when (gethash id omnigent-conversation--elicitation-submitting)
      (user-error "A response is being submitted"))
    (when choice
      (let ((fields
             (assoc-string
              choice
              (omnigent-conversation--approval-choices params))))
        (unless (and fields (eq action 'accept))
          (user-error "Invalid approval choice"))
        (setq payload (append (cdr fields) payload))))
    (when (and (eq action 'accept)
               (not choice)
               (not (omnigent-conversation-mcp-url-consent-p params)))
      (let ((errors (omnigent-conversation-elicitation-validate id)))
        (when errors
          (user-error "Invalid elicitation draft: %S" errors)))
      (when (or (alist-get 'requestedSchema params)
                (omnigent-conversation-elicitation-questions id))
        (let ((content (omnigent-conversation-elicitation-draft id)))
          (maphash
           (lambda (key value)
             (when (eq value :null)
               (puthash key nil content)))
           content)
          (push (cons "content" content) payload))))
    (puthash id t omnigent-conversation--elicitation-submitting)
    (condition-case err
        (progn
          (omnigent-conversation--notify-submission-change)
          (omnigent-transport--request
           target "POST"
           (omnigent-transport--session-path
            target
            (concat
             "/elicitations/" (url-hexify-string id) "/resolve"))
           (apply-partially
            #'omnigent-conversation--elicitation-submitted
            buffer id callback)
           payload))
      ((error quit)
       (when (gethash
              id omnigent-conversation--elicitation-submitting)
         (remhash id omnigent-conversation--elicitation-submitting)
         (omnigent-conversation--notify-submission-change))
       (signal (car err) (cdr err))))))


(defun omnigent-conversation--notify-submission-change ()
  "Notify elicitation observers without letting hook errors interrupt submission.
Report hook errors as client warnings, not request failures."
  (save-current-buffer
    (condition-case err
        (run-hooks 'omnigent-conversation-elicitation-change-hook)
      (error
       (display-warning
        'omnigent
        (format "Elicitation change hook failed: %s"
                (error-message-string err)))))))

(defun omnigent-conversation--elicitation-submitted
    (buffer id callback status body)
  "Apply submission STATUS and BODY for ID in BUFFER, then call CALLBACK."
  (when (and (buffer-live-p buffer)
             (not
              (buffer-local-value
               'omnigent-conversation--invalid buffer)))
    (with-current-buffer buffer
      (remhash id omnigent-conversation--elicitation-submitting)
      (when (omnigent-transport-success-p status)
        (omnigent-conversation--elicitation-remove id))
      (omnigent-conversation--notify-submission-change)
      (when callback
        (funcall callback status body)))))

;;; Conversation presentation

(defvar-local omnigent-conversation--widgets nil)

(define-button-type 'omnigent-conversation-fold
  'face
  'omnigent-conversation-fold-marker
  'mouse-face
  'omnigent-conversation-fold-marker)

;; ponytail: display limits only; fetch omitted content on demand in a later version.
(defconst omnigent-conversation--tool-line-limit 32768)
(defconst omnigent-conversation--tool-lines-limit 1000)
(defvar-local omnigent-conversation--request-start nil)
(defvar-local omnigent-conversation--composer-label nil)
(defvar-local omnigent-conversation--pending-start nil
  "Marker separating request forms from submitted input blocks.")
(defvar-local omnigent-conversation--folds nil)
(defvar-local omnigent-conversation--field-errors nil)
(defvar-local omnigent-conversation--rendering nil)

(defun omnigent-conversation--bounded-output (text)
  "Bound long lines and line counts in tool output TEXT deterministically."
  (let ((lines
         (mapcar
          (lambda (line)
            (if (> (length line)
                   omnigent-conversation--tool-line-limit)
                (concat
                 (substring line 0 200)
                 (format " ... [%d characters omitted] ... "
                         (- (length line) 400))
                 (substring line -200))
              line))
          (split-string text "\n"))))
    (when (> (length lines) omnigent-conversation--tool-lines-limit)
      (setq lines
            (append
             (cl-subseq lines 0 400)
             (list
              (format "[%d lines omitted]" (- (length lines) 800)))
             (last lines 400))))
    (mapconcat #'identity lines "\n")))

(defun omnigent-conversation--string (value)
  "Return readable plain text for server VALUE."
  (if (stringp value)
      value
    (if value
        (format "%s" value)
      "")))

(defun omnigent-conversation--location (position)
  "Record POSITION by transcript item ID or by a marker outside transcript."
  (if (>= position omnigent-conversation--request-start)
      (copy-marker position t)
    (let* ((id
            (get-text-property
             position 'omnigent-conversation-item-id))
           (start
            (or (previous-single-property-change
                 (min (point-max)
                      (1+ position))
                 'omnigent-conversation-item-id)
                (point-min))))
      (list id (- position start)))))

(defun omnigent-conversation--restore-location (location)
  "Return the position represented by LOCATION after a render."
  (if (markerp location)
      (prog1 (marker-position location)
        (set-marker location nil))
    (let ((position (point-min))
          (id (car location)))
      (while (and (< position omnigent-conversation--request-start)
                  (not
                   (equal
                    id
                    (get-text-property
                     position 'omnigent-conversation-item-id))))
        (setq position
              (or (next-single-property-change
                   position 'omnigent-conversation-item-id)
                  omnigent-conversation--request-start)))
      (if (>= position omnigent-conversation--request-start)
          omnigent-conversation--request-start
        (min (+ position (or (cadr location) 0))
             (1- (or (next-single-property-change
                      position 'omnigent-conversation-item-id)
                     omnigent-conversation--request-start)))))))

(defun omnigent-conversation--fold-button (button)
  "Toggle the fold identified by BUTTON without changing any other fold."
  (let ((id (button-get button 'omnigent-conversation-fold-id)))
    (puthash
     id
     (not (gethash id omnigent-conversation--folds))
     omnigent-conversation--folds)
    (if (omnigent-conversation--pending-fold-p id)
        (omnigent-conversation--render-pending-inputs)
      (omnigent-conversation--transcript))))

(defun omnigent-conversation-fold-at-point (open)
  "Set the fold for the current transcript block to OPEN.
Signal an error if point is not in a foldable block."
  (let ((fold-id
         (get-text-property (point) 'omnigent-conversation-fold-id)))
    (unless fold-id
      (user-error "Point is not in a foldable transcript block"))
    (unless (eq
             (and (gethash fold-id omnigent-conversation--folds) t)
             open)
      (puthash fold-id open omnigent-conversation--folds)
      (if (omnigent-conversation--pending-fold-p fold-id)
          (omnigent-conversation--render-pending-inputs)
        (omnigent-conversation--transcript)))))

(defun omnigent-conversation--fold
    (id heading body &optional face body-mode indicator)
  "Insert a fold for ID with HEADING, BODY, and optional FACE.
Show INDICATOR before HEADING in its face. BODY-MODE selects fontification.
A nil BODY indicates a group header whose children render separately."
  (let ((marker-face
         (if (member
              id
              '("goal:" "background:" "watch:" "plan:" "tasks:" "reminders:"))
             'omnigent-shadow
           'omnigent-conversation-fold-marker))
        (open (gethash id omnigent-conversation--folds))
        (start (point)))
    (insert-text-button (if open
                            "▼"
                          "▶")
                        'type
                        'omnigent-conversation-fold
                        'face
                        marker-face
                        'font-lock-face
                        marker-face
                        'mouse-face
                        marker-face
                        'omnigent-conversation-fold-id
                        id
                        'action
                        #'omnigent-conversation--fold-button
                        'follow-link
                        t)
    (insert " ")
    (when indicator
      (omnigent-indicator-insert
       indicator (get-text-property 0 'face heading))
      (insert " "))
    (insert heading)
    (when body
      (let ((start (point)))
        (insert "\n" body)
        (cond
         ((not open)
          (put-text-property
           start (point) 'invisible 'omnigent-conversation-fold))
         ((eq body-mode 'diff)
          (with-silent-modifications
            (omnigent-conversation--diff-apply (1+ start) (point))))
         (body-mode
          (with-silent-modifications
            (omnigent-conversation--markdown-apply
             (1+ start) (point) nil))))
        (when face
          (put-text-property start (point) 'face face))))
    (insert "\n\n")
    (put-text-property
     start (point) 'omnigent-conversation-fold-id id)))

(defun omnigent-conversation--tool-output (output)
  "Return bounded display text for the tool result item OUTPUT."
  (omnigent-conversation--bounded-output
   (omnigent-conversation--string
    (or (alist-get 'output output) (alist-get 'content output) ""))))

(defun omnigent-conversation--tool-result-objects (text)
  "Return the JSON objects in tool result TEXT.
Unwrap an MCP content block list and parse the text of each block."
  (let ((value
         (and (< (length text) 200000)
              (string-match-p "\\`[ \t\n]*[[{]" text)
              (ignore-errors
                (json-parse-string text
                                   :object-type 'alist
                                   :array-type 'list
                                   :null-object nil
                                   :false-object
                                   :false)))))
    (cond
     ((and value
           (listp value)
           (consp (car value))
           (symbolp (caar value)))
      (list value))
     ((and value (listp value))
      (let (objects)
        (dolist (block value)
          (when (and (listp block)
                     (consp (car block))
                     (equal (alist-get 'type block) "text")
                     (stringp (alist-get 'text block)))
            (setq objects
                  (append
                   objects
                   (omnigent-conversation--tool-result-objects
                    (alist-get 'text block))))))
        objects)))))

(defun omnigent-conversation--tool-output-failed-p (output)
  "Return non-nil when tool result item OUTPUT reports a failure.
Check the error fields of the item and of a JSON result, a nonzero exit
code, and the failure text that Claude Code and Codex write."
  (when output
    (let ((text
           (omnigent-conversation--string
            (or (alist-get 'output output)
                (alist-get 'content output)
                "")))
          (case-fold-search nil))
      (or (eq (alist-get 'is_error output) t)
          (alist-get 'error output)
          (string-match-p
           "\\`\\(?:Exit code [1-9]\\|<tool_use_error>\\)" text)
          (string-match-p
           (concat
            "\\(?:\\`\\|\n\\)\\(?:\\[exit code: -?[1-9][0-9]*\\]"
            "\\|Process exited with code -?[1-9][0-9]*\\)[ \t\n]*\\'")
           text)
          (seq-some
           (lambda (object)
             (or (not (memq (alist-get 'error object) '(nil :false)))
                 (eq (alist-get 'isError object) t)
                 (eq (alist-get 'is_error object) t)
                 (eq (alist-get 'success object) :false)
                 (seq-some
                  (lambda (key)
                    (let ((code (alist-get key object)))
                      (and (integerp code) (/= code 0))))
                  '(exit_code exitCode returncode))))
           (omnigent-conversation--tool-result-objects text))))))

(defvar omnigent-conversation--nested-tool nil
  "Non-nil while rendering a call in a tool group.")

(defun omnigent-conversation--tool-render
    (id item outputs fallback &optional heading body body-mode)
  "Render tool ITEM and OUTPUTS for ID with optional FALLBACK heading.
HEADING and BODY override the defaults.  BODY-MODE fontifies the open body."
  (let* ((output (gethash (alist-get 'call_id item) outputs))
         (arguments (alist-get 'arguments item))
         (args (omnigent-conversation--string arguments))
         (status
          (cond
           ((or (equal (alist-get 'status item) "failed")
                (omnigent-conversation--tool-output-failed-p output))
            "failed")
           (output
            "done")
           (t
            "running")))
         (name (or (alist-get 'name item) "Tool"))
         (parsed (omnigent-conversation--tool-arguments item))
         (description
          (and (listp parsed) (alist-get 'description parsed))))
    (omnigent-conversation--fold
     id
     (propertize
      (truncate-string-to-width
       (replace-regexp-in-string
        "\n" " "
        (or heading
            (and (stringp description) description)
            (omnigent-conversation--mcp-heading name parsed)
            fallback
            (concat name " " args)))
       80
       nil nil "…")
      'face
      (cond
       ((equal status "failed")
        'omnigent-status-failed)
       (omnigent-conversation--nested-tool
        'omnigent-default)
       (t
        'omnigent-shadow)))
     (or
      body
      (concat
       "Arguments:\n"
       (if (stringp arguments)
           (condition-case nil
               (progn
                 (json-parse-string arguments)
                 (with-temp-buffer
                   (insert (string-trim arguments))
                   (let ((json-encoding-default-indentation "  "))
                     (json-pretty-print (point-min) (point-max)))
                   (buffer-string)))
             (json-error
              args))
         args)
       "\n\nOutput:\n" (omnigent-conversation--tool-output output)))
     nil
     body-mode
     (pcase status
       ("running" omnigent-indicator-running)
       ("failed" omnigent-indicator-error)
       (_ omnigent-indicator-success)))))

(defun omnigent-conversation--tool-arguments (item)
  "Parse the JSON arguments of tool ITEM."
  (condition-case nil
      (json-parse-string (omnigent-conversation--string
                          (alist-get 'arguments item))
                         :object-type 'alist)
    (error
     nil)))

(defun omnigent-conversation--tool-words (identifier)
  "Split IDENTIFIER into lowercase words."
  (let ((case-fold-search nil))
    (split-string (downcase
                   (replace-regexp-in-string
                    "\\([A-Z]+\\)\\([A-Z][a-z]\\)" "\\1 \\2"
                    (replace-regexp-in-string
                     "\\([a-z0-9]\\)\\([A-Z]\\)"
                     "\\1 \\2"
                     identifier)))
                  "[[:space:]_.-]+" t)))

(defun omnigent-conversation--mcp-argument-summary (key value)
  "Return a short summary of VALUE under argument KEY."
  (let* ((words (omnigent-conversation--tool-words (symbol-name key)))
         (last-word (car (last words))))
    (unless (or (seq-intersection
                 words
                 '("apikey"
                   "auth"
                   "authorization"
                   "bearer"
                   "cookie"
                   "credential"
                   "credentials"
                   "key"
                   "passphrase"
                   "passwd"
                   "password"
                   "pat"
                   "private"
                   "secret"
                   "signature"
                   "token"))
                (member
                 last-word
                 '("attributes"
                   "columns"
                   "expand"
                   "fields"
                   "properties"
                   "select")))
      (cond
       ((stringp value)
        (let ((trimmed (string-trim value)))
          (when (and (<= 1 (length trimmed) 200)
                     (not (string-match-p "\n" trimmed)))
            trimmed)))
       ((and (numberp value)
             (member last-word '("id" "number" "num" "pid" "port")))
        (number-to-string value))
       ((and (vectorp value) (> (length value) 0))
        (if (and (<= (length value) 3)
                 (seq-every-p
                  (lambda (entry)
                    (and (stringp entry) (<= (length entry) 40)))
                  value))
            (mapconcat #'identity value ", ")
          (format "%d items" (length value))))))))

(defun omnigent-conversation--mcp-heading (name arguments)
  "Summarize a qualified MCP tool NAME and its parsed ARGUMENTS."
  (let ((bare (string-remove-prefix "mcp__" name))
        (case-fold-search nil))
    (when
        (string-match
         "\\`\\([A-Za-z0-9]\\(?:[A-Za-z0-9_-]*?[A-Za-z0-9]\\)?\\)__\\([A-Za-z0-9].*\\)\\'"
         bare)
      (let ((server (match-string 1 bare))
            (tool (match-string 2 bare)))
        (or (and (equal server "omnigent")
                 (omnigent-conversation--mcp-heading tool arguments))
            (let* ((words (omnigent-conversation--tool-words tool))
                   (label (string-join words " "))
                   parts)
              (dolist (entry (and (listp arguments) arguments))
                (when (< (length parts) 3)
                  (when-let*
                      ((part
                        (omnigent-conversation--mcp-argument-summary
                         (car entry) (cdr entry))))
                    (push part parts))))
              (concat
               (upcase (substring label 0 1)) (substring label 1)
               (when parts
                 (concat " · " (string-join (nreverse parts) " · ")))
               (unless (equal server "omnigent")
                 (concat " [" server "]")))))))))

(defun omnigent-conversation--tool-shell-p (item)
  "Return non-nil when ITEM is a shell call."
  (member (alist-get 'name item) '("shell" "bash" "Bash")))

(defun omnigent-conversation--tool-patch-p (item)
  "Return non-nil when ITEM is a file patch or read call."
  (member
   (alist-get 'name item)
   '("apply_patch" "Edit" "Write" "edit" "write" "read")))

(defun omnigent-conversation--tool-turn-diff-p (item)
  "Return non-nil when ITEM is a turn diff."
  (equal (alist-get 'name item) "turn_diff"))

(defun omnigent-conversation--tool-any-p (_item)
  "Match any tool ITEM."
  t)

(defun omnigent-conversation--unwrap-shell-command (command)
  "Return COMMAND without its /bin/sh and -lc wrapper."
  (let
      ((quoted-segment
        "\\(?:'[^']*'\\|\"\\(?:[^\"\\\\]\\|\\\\\\(?:.\\|\n\\)\\)*\"\\)"))
    (cond
     ((string-match
       "\\`/bin/[^/]+sh -lc \\(['\"]\\)\\(\\(?:.\\|\n\\)*\\)\\1\\'"
       command)
      (match-string 2 command))
     ((string-match
       (concat
        "\\`/bin/[^/]+sh -lc \\(" quoted-segment "+\\)\\'")
       command)
      (replace-regexp-in-string quoted-segment
                                (lambda (segment)
                                  (substring segment 1 -1))
                                (match-string 1 command)
                                t t))
     (t
      command))))

(defun omnigent-conversation--tool-code-block (language text)
  "Fence TEXT as Markdown with LANGUAGE and preserve its line breaks."
  (let ((fence "```"))
    (while (string-search fence text)
      (setq fence (concat fence "`")))
    (concat
     fence language "\n" text
     (unless (string-suffix-p "\n" text)
       "\n")
     fence)))

(defun omnigent-conversation--tool-script (command)
  "Return the language and script text to display for COMMAND.
Unwrap only quoted scripts that need no shell escape or expansion handling."
  (let ((script command)
        (language "sh")
        (literal "\\(?:'\\([^']*\\)'\\|\"\\([^\"\\\\$`!]*\\)\"\\)"))
    (when (string-match
           (concat
            "\\`/bin/\\(?:ba\\|da\\|z\\|k\\)?sh -l?c " literal "\\'")
           script)
      (setq script
            (or (match-string 1 script) (match-string 2 script))))
    (when (string-match
           (concat
            "\\`\\(?:/[^[:space:]]*/\\)?python[0-9.]* -c "
            literal
            "\\'")
           script)
      (setq
       language "python"
       script (or (match-string 1 script) (match-string 2 script))))
    (cons language script)))

(defun omnigent-conversation--tool-shell (id item outputs)
  "Render shell ITEM and OUTPUTS for ID."
  (let* ((arguments (omnigent-conversation--tool-arguments item))
         (command (alist-get 'command arguments))
         (cwd (alist-get 'cwd arguments)))
    (if (not (stringp command))
        (omnigent-conversation--tool-default id item outputs)
      (pcase-let* ((`(,language . ,script)
                    (omnigent-conversation--tool-script command))
                   (output
                    (omnigent-conversation--tool-output
                     (gethash (alist-get 'call_id item) outputs))))
        (omnigent-conversation--tool-render
         id
         item
         outputs
         (omnigent-conversation--unwrap-shell-command command)
         nil
         (concat
          (when (and (stringp cwd)
                     (not (string-empty-p cwd)))
            (concat
             "cwd: "
             (replace-regexp-in-string "\n" "\\\\n" cwd)
             "\n\n"))
          (omnigent-conversation--tool-code-block language script)
          (unless (string-empty-p output)
            (concat
             "\n\nOutput:\n"
             (omnigent-conversation--tool-code-block "" output))))
         t)))))

(defun omnigent-conversation--tool-web-p (item)
  "Return non-nil when ITEM is a web search or fetch call."
  (member
   (alist-get 'name item) '("web_search" "WebSearch" "WebFetch")))

(defun omnigent-conversation--tool-web (id item outputs)
  "Render the raw web arguments of ITEM for ID with status from OUTPUTS."
  (omnigent-conversation--tool-render id item outputs nil
                                      (if (equal
                                           (alist-get
                                            'name item)
                                           "WebFetch")
                                          "Web Fetch"
                                        "Web Search")
                                      (omnigent-conversation--string
                                       (alist-get 'arguments item))))

(defun omnigent-conversation--tool-read-p (item)
  "Return non-nil when ITEM is a Claude Read call."
  (equal (alist-get 'name item) "Read"))

(defun omnigent-conversation--tool-read (id item outputs)
  "Render Claude Read ITEM and its raw arguments and OUTPUTS for ID."
  (let ((path
         (alist-get
          'file_path (omnigent-conversation--tool-arguments item)))
        (output (gethash (alist-get 'call_id item) outputs)))
    (omnigent-conversation--tool-render
     id item outputs nil
     (if (stringp path)
         (concat "Read " path)
       "Read")
     (concat
      "Arguments:\n"
      (omnigent-conversation--string (alist-get 'arguments item))
      "\n\nOutput:\n"
      (omnigent-conversation--tool-output output)))))

(defun omnigent-conversation--tool-patch (id item outputs)
  "Render patch or read ITEM and OUTPUTS for ID."
  (let* ((arguments (omnigent-conversation--tool-arguments item))
         (path
          (or (alist-get 'file_path arguments)
              (alist-get 'path arguments)))
         (paths
          (or (delq
               nil
               (mapcar
                (lambda (change) (alist-get 'path change))
                (append (alist-get 'changes arguments) nil)))
              (and (stringp path) (list path))))
         (verb
          (if (equal (alist-get 'name item) "read")
              "read"
            "edit")))
    (let ((diff
           (and (member (alist-get 'name item) '("Edit" "edit"))
                (or (omnigent-conversation--tool-find-diff arguments)
                    (omnigent-conversation--tool-find-diff
                     (gethash (alist-get 'call_id item) outputs))))))
      (if diff
          (omnigent-conversation--tool-render id item outputs nil
                                              (when paths
                                                (concat
                                                 verb " "
                                                 (mapconcat
                                                  #'identity paths
                                                  ", ")))
                                              diff 'diff)
        (omnigent-conversation--tool-render
         id item outputs
         (when paths
           (concat verb " " (mapconcat #'identity paths ", "))))))))

(defun omnigent-conversation--tool-find-diff (value)
  "Return a unified diff in VALUE or in a JSON field named diff or patch."
  (cond
   ((stringp value)
    (or (and
         (string-match-p
          "\\(?:\\`diff --git \\|\\`--- .*\n\\+\\+\\+ \\|@@ .* @@\\)"
          value)
         value)
        (condition-case nil
            (omnigent-conversation--tool-find-diff
             (json-parse-string value :object-type 'alist))
          (error
           nil))))
   ((and (listp value) (consp (car value)))
    (or (omnigent-conversation--tool-find-diff
         (or (alist-get 'diff value) (alist-get 'patch value)))
        (let (found)
          (dolist (entry value)
            (unless found
              (setq found
                    (omnigent-conversation--tool-find-diff
                     (cdr entry)))))
          found)))
   ((vectorp value)
    (let (found)
      (mapc
       (lambda (entry)
         (unless found
           (setq found
                 (omnigent-conversation--tool-find-diff entry))))
       value)
      found))))

(defun omnigent-conversation--tool-turn-diff (_id _item _outputs)
  "Hide the turn diff for _ID, _ITEM, and _OUTPUTS."
  nil)

(defun omnigent-conversation--tool-default (id item outputs)
  "Render tool ITEM and OUTPUTS for ID with the default heading."
  (omnigent-conversation--tool-render id item outputs nil))

(defun omnigent-conversation--session-link (id title)
  "Return `@TITLE' as a button that opens session ID."
  (make-text-button (concat "@" title) nil
                    'action
                    #'omnigent-conversation--open-mention
                    'follow-link
                    t
                    'omnigent-session-mention
                    (cons id title)
                    'face
                    'link))

(defun omnigent-conversation--tool-base-name (item)
  "Return the name of tool ITEM without an MCP server prefix, or nil."
  (let ((name (alist-get 'name item)))
    (and (stringp name)
         (replace-regexp-in-string "\\`.*__" "" name))))

(defun omnigent-conversation--tool-session-message-target (item)
  "Return the destination session ID of message tool ITEM, or nil."
  (let ((name (omnigent-conversation--tool-base-name item)))
    (when (member name '("sys_session_message" "sys_session_send"))
      (let ((target
             (alist-get
              'session_id
              (omnigent-conversation--tool-arguments item))))
        (and (stringp target)
             (not (string-blank-p target))
             target)))))

(defun omnigent-conversation--tool-session-message (id item outputs)
  "Render message tool ITEM for ID as `Message @session' with OUTPUTS."
  (let* ((target
          (omnigent-conversation--tool-session-message-target item))
         (title (omnigent-conversation--peer-title target)))
    (omnigent-conversation--tool-render
     id item outputs nil
     (concat
      "Message "
      (omnigent-conversation--session-link target title)))))

(defun omnigent-conversation--tool-session-create-p (item)
  "Return non-nil when ITEM is a session create tool call."
  (equal
   (omnigent-conversation--tool-base-name item) "sys_session_create"))

(defun omnigent-conversation--tool-session-create (id item outputs)
  "Render session create ITEM for ID as `Create session @session'.
Read the new session from the result in OUTPUTS.  Omit the link until
the call returns a session ID."
  (let* ((output (gethash (alist-get 'call_id item) outputs))
         (result
          (and output
               (ignore-errors
                 (json-parse-string (omnigent-conversation--string
                                     (or (alist-get 'output output)
                                         (alist-get 'content output)))
                                    :object-type 'alist))))
         (session
          (and (listp result) (alist-get 'conversation_id result)))
         (title (and (listp result) (alist-get 'title result))))
    (omnigent-conversation--tool-render
     id item outputs nil
     (if (and (stringp session) (not (string-blank-p session)))
         (concat
          "Create session "
          (omnigent-conversation--session-link
           session
           (if (and (stringp title) (not (string-blank-p title)))
               (replace-regexp-in-string "[\r\n]+" " " title)
             (omnigent-conversation--peer-title session))))
       "Create session"))))

(defconst omnigent-conversation--tool-handlers
  '((omnigent-conversation--tool-turn-diff-p
     .
     omnigent-conversation--tool-turn-diff)
    (omnigent-conversation--tool-shell-p
     .
     omnigent-conversation--tool-shell)
    (omnigent-conversation--tool-web-p
     .
     omnigent-conversation--tool-web)
    (omnigent-conversation--tool-read-p
     .
     omnigent-conversation--tool-read)
    (omnigent-conversation--tool-session-message-target
     .
     omnigent-conversation--tool-session-message)
    (omnigent-conversation--tool-session-create-p
     .
     omnigent-conversation--tool-session-create)
    (omnigent-conversation--tool-patch-p
     .
     omnigent-conversation--tool-patch)
    (omnigent-conversation--tool-any-p
     .
     omnigent-conversation--tool-default))
  "Predicates and renderers for tool calls, in dispatch order.")

(defun omnigent-conversation--tool-dispatch (id item outputs)
  "Render tool ITEM with ID and OUTPUTS using the first matching handler."
  (let ((handler
         (cl-find-if
          (lambda (entry)
            (funcall (car entry) item))
          omnigent-conversation--tool-handlers)))
    (funcall (cdr handler) id item outputs)))

(defconst omnigent-conversation--session-mention-hint
  (concat
   "[Tagged sessions: read with sys_session_get_history; "
   "if asked to message one, use sys_session_send if it is your own "
   "subagent and that tool is available, otherwise sys_session_message]")
  "Tool hint that follows a message with session mentions.")

(defconst omnigent-conversation--session-mention-regexp
  (rx
   "[Session: \""
   (group (* (not (any "\"\n]"))))
   "\" id="
   (group (+ (any "a-zA-Z0-9_:-")))
   " subagent="
   (or "yes" "no")
   "]")
  "Pattern for an inline session marker, with its title and ID captured.")

(declare-function omnigent-conversation-open "omnigent"
                  (id &optional title))

(defun omnigent-conversation--open-mention (button)
  "Open the session referenced by BUTTON."
  (pcase-let ((`(,id . ,title)
               (button-get button 'omnigent-session-mention)))
    (omnigent-conversation-open id title)))

(defun omnigent-conversation--mention-text (text)
  "Return TEXT with inline session markers displayed as buttons."
  (let ((start 0)
        parts)
    (while (string-match
            omnigent-conversation--session-mention-regexp text
            start)
      (let ((begin (match-beginning 0))
            (end (match-end 0))
            (title (match-string 1 text))
            (id (match-string 2 text)))
        (push (substring text start begin) parts)
        (push (make-text-button (substring text begin end) nil
                                'action
                                #'omnigent-conversation--open-mention
                                'follow-link
                                t
                                'omnigent-session-mention
                                (cons id title)
                                'display
                                (propertize (concat "@" title)
                                            'face
                                            'link)
                                'rear-nonsticky
                                t)
              parts)
        (setq start end)))
    (apply #'concat (nreverse (cons (substring text start) parts)))))

(defun omnigent-conversation--question-reply (text)
  "Format a complete web question reply in TEXT, or return nil."
  (let ((open "<send_user_message_question_reply>")
        (close "</send_user_message_question_reply>"))
    (when (and (string-prefix-p open text)
               (string-suffix-p close text))
      (let ((replies
             (ignore-error json-parse-error
               (json-parse-string
                (substring text (length open) (- (length close)))))))
        (when (and (vectorp replies)
                   (> (length replies) 0)
                   (seq-every-p
                    (lambda (reply)
                      (and (hash-table-p reply)
                           (stringp (gethash "question" reply))
                           (stringp (gethash "answer" reply))))
                    replies))
          (mapconcat (lambda (reply)
                       (format "Question: %s\n\nAnswer: %s"
                               (gethash "question" reply)
                               (gethash "answer" reply)))
                     replies
                     "\n\n"))))))

(defun omnigent-conversation--user-display-text (text)
  "Return the display text for user message TEXT."
  (let ((suffix
         (concat "\n\n" omnigent-conversation--session-mention-hint))
        (trimmed (string-trim-right text)))
    (or (omnigent-conversation--question-reply trimmed)
        (omnigent-conversation--mention-text
         (if (string-suffix-p suffix trimmed)
             (substring trimmed 0 (- (length suffix)))
           text)))))

(declare-function omnigent--message-image-open "omnigent" (button))

(defun omnigent-conversation--insert-message-image (part)
  "Insert an inline image or a text label for assistant content PART."
  (let* ((url (alist-get 'image_url part))
         (filename (alist-get 'filename part))
         (named
          (and (stringp filename) (not (string-blank-p filename))))
         (image
          (when (and (display-images-p)
                     (stringp url)
                     (string-match
                      (rx
                       string-start
                       "data:image/"
                       (or "png" "jpeg" "gif" "webp")
                       ";base64,")
                      url))
            (ignore-errors
              (let* ((bytes
                      (base64-decode-string
                       (substring url (match-end 0))))
                     (type (image-type-from-data bytes)))
                (when (memq type '(png jpeg gif webp))
                  (create-image bytes
                                type t
                                :max-width
                                (*
                                 (omnigent-conversation--table-width)
                                 (frame-char-width)))))))))
    (unless (bolp)
      (insert "\n"))
    (let ((label
           (if named
               (replace-regexp-in-string "[\r\n]+" " " filename)
             "Image")))
      (setq label (propertize (concat "[" label "]") 'display image))
      (if (and named
               (stringp url)
               (string-prefix-p "data:image/" url))
          (insert-text-button label
                              'action
                              #'omnigent--message-image-open
                              'follow-link
                              t
                              'help-echo
                              "Open workspace image"
                              'omnigent-workspace-path
                              filename)
        (insert label)))))

(defun omnigent-conversation--insert-message-body (id item)
  "Insert the body of message ITEM with ID in content order."
  (let ((start (point))
        (content (alist-get 'content item))
        (ready (omnigent-conversation--message-complete-p id item)))
    (if (and (equal (alist-get 'type item) "message")
             (equal (alist-get 'role item) "assistant")
             (vectorp content))
        (let (after-image)
          (seq-doseq (part content)
            (let ((text (alist-get 'text part)))
              (cond
               ((member
                 (alist-get 'type part)
                 '("input_image" "output_image"))
                (omnigent-conversation--insert-message-image part)
                (setq after-image t))
               ((and (stringp text) (not (string-empty-p text)))
                (when after-image
                  (insert "\n")
                  (setq after-image nil))
                (insert
                 (if ready
                     (propertize text
                                 'omnigent-conversation-markdown
                                 id)
                   text)))))))
      (let ((text (omnigent-conversation--text item)))
        (when (equal (alist-get 'role item) "user")
          (setq text (omnigent-conversation--user-display-text text)))
        (insert
         (if ready
             (propertize text 'omnigent-conversation-markdown id)
           text))))
    (when (and ready (equal (alist-get 'role item) "assistant"))
      (put-text-property start (point) 'omnigent-assistant-message t))
    (insert "\n\n")))

(defun omnigent-conversation--sub-agent-p (item)
  "Return non-nil if ITEM contains a hidden sub-agent notice."
  (string-prefix-p
   "[System: sub-agent"
   (string-trim (omnigent-conversation--text item))))

(defun omnigent-conversation--item
    (id item outputs &optional continuations omit-heading grouped)
  "Render transcript ITEM with ID and tool OUTPUTS indexed by call ID.
CONTINUATIONS holds later messages in the same response block.
OMIT-HEADING continues an assistant response in a new block.
GROUPED displays reasoning text directly in its parent fold."
  (let ((type (alist-get 'type item))
        (text (omnigent-conversation--text item)))
    (pcase type
      ((or "function_call_output" "resource_event") nil)
      ((guard (eq (alist-get 'is_meta item) t)) nil)
      ((guard
        (and (equal type "message")
             (equal (alist-get 'role item) "user")
             (omnigent-conversation--sub-agent-p item)))
       nil)
      ("reasoning"
       (setq text (string-trim-right text))
       (if grouped
           (insert
            (propertize text
                        'face
                        'omnigent-conversation-reasoning)
            "\n\n")
         (omnigent-conversation--fold
          id "Thinking" text
          'omnigent-conversation-reasoning)))
      ("function_call"
       (let ((omnigent-conversation--nested-tool grouped))
         (omnigent-conversation--tool-dispatch id item outputs)))
      ("compaction"
       (let ((running (equal (alist-get 'status item) "in_progress")))
         (omnigent-indicator-insert
          (if running
              omnigent-indicator-running
            omnigent-indicator-success)
          'omnigent-shadow)
         (insert
          (propertize (if running
                          " Compacting conversation"
                        " Conversation compacted")
                      'face 'omnigent-shadow)
          "\n\n")))
      ("error"
       (insert
        (propertize "Error:\n" 'face 'omnigent-status-failed)
        (or (alist-get 'message item) text)
        "\n\n"))
      (_
       (let ((user (equal (alist-get 'role item) "user")))
         (unless omit-heading
           (insert
            (propertize (if user
                            "You:\n"
                          (concat
                           (or (alist-get 'agent_name item)
                               omnigent-conversation-agent-name
                               (alist-get
                                'agent_name
                                (cl-find
                                 omnigent-conversation-session-id
                                 (omnigent-sessions-visible)
                                 :key
                                 (lambda (row) (alist-get 'id row))
                                 :test #'equal))
                               "Agent")
                           ":\n"))
                        'omnigent-conversation-heading
                        t
                        'face
                        'omnigent-conversation-prompt
                        'font-lock-face
                        'omnigent-conversation-prompt)))
         (omnigent-conversation--insert-message-body id item)
         (dolist (message continuations)
           (omnigent-conversation--insert-message-body
            (alist-get 'id message) message)))))))

(defun omnigent-conversation--message-complete-p (id item)
  "Return non-nil when message ID and ITEM are ready for Markdown display."
  (or (equal (alist-get 'role item) "user")
      (alist-get 'omnigent-committed item)
      (not omnigent-conversation--response-id)
      (not (equal id omnigent-conversation--section-id))))

(defun omnigent-conversation--markdown-table-row ()
  "Return cell bounds and pipe positions for the table row at point."
  (save-excursion
    (back-to-indentation)
    (let ((limit (line-end-position))
          cells
          pipes)
      (when (eq (char-after) ?|)
        (push (point) pipes)
        (forward-char 1)
        (let ((start (point)))
          (while (re-search-forward "\\\\.\\||" limit t)
            (let ((pipe (1- (point))))
              (when (= (match-beginning 0) pipe)
                (push (cons start pipe) cells)
                (push pipe pipes)
                (setq start (point)))))
          (when (and cells
                     (string-blank-p
                      (buffer-substring-no-properties start limit)))
            (cons (nreverse cells) (nreverse pipes))))))))

(defun omnigent-conversation--string-columns (string)
  "Return the columns that STRING fills when it is drawn in the frame.
Measure STRING with its faces, because a face can select a fallback
font with a different glyph width."
  ;; ponytail: `string-width' counts fallback-font glyphs such as ✓ as
  ;; one column even when they draw wider.  Partial columns round up.
  (if (string-match-p "\\`[[:ascii:]]*\\'" string)
      (string-width string)
    ;; Keep only faces: read-only text cannot go into the measuring
    ;; buffer, and prefixes or display specs would change the width.
    (let ((plain (substring-no-properties string))
          (pos 0))
      (while (< pos (length string))
        (let ((next
               (next-single-property-change pos 'face
                                            string
                                            (length string))))
          (put-text-property
           pos next 'face (get-text-property pos 'face string)
           plain)
          (setq pos next)))
      (ceiling (string-pixel-width plain) (frame-char-width)))))

(defun omnigent-conversation--markdown-pad-glyphs (start end)
  "Draw each non-ASCII glyph from START to END across whole columns."
  ;; ponytail: wrapped rows are display strings, which cannot hold this
  ;; spec, so their glyphs only round up to whole columns.
  (save-excursion
    (goto-char start)
    (while (re-search-forward "[^[:ascii:]]" end t)
      (unless (get-text-property (match-beginning 0) 'display)
        (put-text-property
         (match-beginning 0) (point) 'display
         `(min-width
           ((,(* (frame-char-width)
                 (omnigent-conversation--string-columns
                  (match-string 0)))))))))))

(defun omnigent-conversation--markdown-table-cell (bounds)
  "Return the trimmed bounds and visible width of the cell at BOUNDS."
  (save-excursion
    (goto-char (car bounds))
    (skip-chars-forward " \t" (cdr bounds))
    (let ((start (point))
          (width 0))
      (goto-char (cdr bounds))
      (skip-chars-backward " \t" start)
      (let ((end (point)))
        (goto-char start)
        (while (< (point) end)
          (let* ((display (get-text-property (point) 'display))
                 (next (next-property-change (point) nil end)))
            (unless (get-text-property (point) 'invisible)
              (unless (stringp display)
                (omnigent-conversation--markdown-pad-glyphs
                 (point) next))
              (cl-incf width
                       (omnigent-conversation--string-columns
                        (if (stringp display)
                            display
                          (buffer-substring (point) next)))))
            (goto-char next)))
        (list start end width)))))

(defun omnigent-conversation--markdown-wrap-cell
    (cell width row-start)
  "Split visible CELL text into lines of WIDTH, relative to ROW-START."
  (pcase-let ((`(,start ,end ,_) cell))
    (let ((pos start)
          parts)
      (while (< pos end)
        (let* ((next (next-property-change pos nil end))
               (display (get-text-property pos 'display)))
          (unless (get-text-property pos 'invisible)
            (let ((part
                   (if (stringp display)
                       (copy-sequence display)
                     (buffer-substring pos next))))
              (when (eq
                     (get-text-property pos 'keymap)
                     omnigent-conversation-markdown-link-map)
                (add-text-properties
                 0 (length part)
                 (list
                  'omnigent-conversation-link-offset
                  (- pos row-start))
                 part))
              (push part parts)))
          (setq pos next)))
      (let* ((value (apply #'concat (nreverse parts)))
             (end (length value))
             (start 0)
             lines)
        (while (< start end)
          (let ((pos start)
                (used 0)
                break)
            (while (and (< pos end)
                        (<= (+ used
                               (omnigent-conversation--string-columns
                                (substring value pos (1+ pos))))
                            width))
              (let ((char (aref value pos)))
                (when (and (> pos start) (memq char '(?\s ?\t)))
                  (setq break pos))
                (cl-incf used
                         (omnigent-conversation--string-columns
                          (substring value pos (1+ pos))))
                (cl-incf pos)))
            (let ((stop
                   (if (and (< pos end)
                            (not (memq (aref value pos) '(?\s ?\t))))
                       (or break (max (1+ start) pos))
                     pos)))
              (push (substring value start stop) lines)
              (setq start stop)
              (while (and (< start end)
                          (memq (aref value start) '(?\s ?\t)))
                (cl-incf start)))))
        (nreverse lines)))))

(defun omnigent-conversation--markdown-wrap-row
    (row widths alignments indent)
  "Display ROW across multiple lines using WIDTHS, ALIGNMENTS, and INDENT."
  (let* ((pipes (cdr row))
         (start (car pipes))
         (end (1+ (car (last pipes))))
         (cells
          (cl-mapcar
           (lambda (cell width)
             (omnigent-conversation--markdown-wrap-cell
              cell width start))
           (car row) (append widths nil)))
         lines)
    (while (or (null lines) (seq-some #'identity cells))
      (push (concat
             "|"
             (mapconcat
              #'identity
              (cl-mapcar
               (lambda (lines width alignment)
                 (let*
                     ((text (or (car lines) ""))
                      (extra
                       (max 0
                            (- width
                               (omnigent-conversation--string-columns
                                text))))
                      (left
                       (pcase alignment
                         ('r extra)
                         ('c (/ extra 2))
                         (_ 0))))
                   (concat
                    (make-string (1+ left) ?\s)
                    text
                    (make-string (1+ (- extra left)) ?\s)
                    "|")))
               cells (append widths nil) alignments)
              ""))
            lines)
      (setq cells (mapcar #'cdr cells)))
    (put-text-property
     start end 'display
     (mapconcat #'identity (nreverse lines)
                (concat "\n" (make-string indent ?\s))))))

(defun omnigent-conversation--markdown-align-tables (width prefix)
  "Align pipe tables within WIDTH less PREFIX.  Return non-nil for tables."
  (let (aligned)
    (goto-char (point-min))
    (while (re-search-forward "^[ \t]*|" nil t)
      (let ((header (omnigent-conversation--markdown-table-row)))
        (forward-line 1)
        (when
            (and
             header
             (markdown-table-at-point-p)
             (looking-at
              "[ \t]*|[ \t]*:?-+:?[ \t]*|\\(?:[ \t]*:?-+:?[ \t]*|\\)*[ \t]*$"))
          (let* ((rule-start
                  (save-excursion
                    (back-to-indentation)
                    (point)))
                 (rule-end (match-end 0))
                 (alignments
                  (markdown-table-colfmt
                   (string-trim (match-string-no-properties 0)
                                "[ \t]*|[ \t]*" "[ \t]*|[ \t]*")))
                 (columns (length alignments))
                 (widths (make-vector columns 0))
                 (rows (list header)))
            (when (= (length (car header)) columns)
              (setq aligned t)
              (forward-line 1)
              (let (row)
                (while (and
                        (looking-at-p "[ \t]*|")
                        (setq
                         row
                         (omnigent-conversation--markdown-table-row))
                        (= (length (car row)) columns))
                  (push row rows)
                  (forward-line 1)))
              (setq rows (nreverse rows))
              (let ((body (cdr rows))
                    (face
                     (list
                      :background (face-background 'default nil t))))
                (while body
                  (let ((pipes (cdar body)))
                    (add-face-text-property
                     (car pipes) (1+ (car (last pipes))) face))
                  (setq body (cddr body))))
              (dolist (row rows)
                (setcar
                 row
                 (mapcar
                  #'omnigent-conversation--markdown-table-cell
                  (car row)))
                (let ((column 0))
                  (dolist (cell (car row))
                    (aset
                     widths
                     column
                     (max (aref widths column) (nth 2 cell)))
                    (cl-incf column))))
              (let* ((indent
                      (save-excursion
                        (goto-char (cadr header))
                        (current-column)))
                     (budget
                      (- width prefix indent (1+ (* 3 columns))))
                     (wrap
                      (and (>= budget (* 2 columns))
                           (> (seq-reduce #'+ widths 0) budget))))
                (when wrap
                  ;; Share space between columns up to each natural width.
                  (let ((natural (copy-sequence widths)))
                    (fillarray widths 0)
                    (while (> budget 0)
                      (dotimes (column columns)
                        (when (and (> budget 0)
                                   (< (aref widths column)
                                      (aref natural column)))
                          (cl-incf (aref widths column))
                          (cl-decf budget))))))
                (put-text-property
                 rule-start rule-end 'display
                 (concat
                  "+"
                  (mapconcat (lambda (width)
                               (make-string (+ width 2) ?-))
                             widths
                             "+")
                  "+"))
                (if wrap
                    (dolist (row rows)
                      (omnigent-conversation--markdown-wrap-row
                       row widths alignments indent))
                  (dolist (row rows)
                    (let ((pipes (cdr row))
                          (column 0)
                          padding)
                      (dolist (cell (car row))
                        (let* ((extra
                                (- (aref widths column) (nth 2 cell)))
                               (left
                                (pcase (nth column alignments)
                                  ('r extra)
                                  ('c (/ extra 2))
                                  (_ 0))))
                          (put-text-property
                           (car pipes) (nth 0 cell) 'display
                           (concat
                            padding
                            (if padding
                                " | "
                              "| ")
                            (make-string left ?\s)))
                          (setq padding
                                (make-string (- extra left) ?\s))
                          (put-text-property
                           (nth 1 cell)
                           (cadr pipes)
                           'invisible
                           'markdown-markup)
                          (pop pipes)
                          (cl-incf column)))
                      (put-text-property
                       (car pipes)
                       (1+ (car pipes))
                       'display
                       (concat padding " |")))))))))))
    aligned))

(defun omnigent-conversation--table-width ()
  "Return the usable width of the narrowest window showing this buffer."
  ;; Display properties are shared by all windows showing the buffer.
  ;; `window-max-chars-per-line' selects each window, which moves point
  ;; to that window's point, so keep point where the caller left it.
  (save-excursion
    (let ((windows (get-buffer-window-list nil nil t)))
      (if windows
          (apply #'min (mapcar #'window-max-chars-per-line windows))
        (window-max-chars-per-line)))))

(defun omnigent-conversation--resize-tables (window)
  "Invalidate rendered tables when WINDOW changes the available width."
  (with-current-buffer (window-buffer window)
    (save-excursion
      (save-restriction
        (widen)
        (let ((width (omnigent-conversation--table-width))
              (property 'omnigent-conversation-markdown-done)
              (pos (point-min)))
          (with-silent-modifications
            (while (< pos (point-max))
              (let ((done (get-text-property pos property))
                    (end
                     (next-single-property-change pos property
                                                  nil
                                                  (point-max))))
                (when (and (integerp done) (/= done width))
                  ;; Request cards are rendered eagerly, outside font lock.
                  (if (get-text-property
                       pos 'omnigent-conversation-markdown)
                      (progn
                        (put-text-property pos end property nil)
                        (font-lock-flush pos end))
                    (omnigent-conversation--markdown-apply
                     pos end t)))
                (setq pos end)))))))))

;;; Workspace images

(declare-function omnigent--workspace-link-path "omnigent" (path))

(defvar-local omnigent-conversation--images nil
  "Hash table from image path or Mermaid key to bytes, `pending' or `failed'.")

(defconst omnigent-conversation--image-regexp
  (rx
   "!["
   (* (not (any "]\n")))
   "]("
   (group (+ (not (any " \t\n()"))))
   (?  (+ blank) "\"" (* (not (any "\"\n"))) "\"")
   ")")
  "Regexp for a Markdown image whose first group is the path.")

(defun omnigent-conversation--image-path-p (path)
  "Return non-nil if PATH names a local raster image file."
  (and (not (string-match-p "\\`[a-zA-Z][a-zA-Z0-9+.-]*:" path))
       (string-match-p
        (rx
         "."
         (or "png" "jpg" "jpeg" "gif" "webp")
         string-end)
        (downcase path))))

(defun omnigent-conversation--image-create (bytes pixels)
  "Return an image from BYTES no wider than PIXELS, or nil."
  (ignore-errors
    (let ((type (image-type-from-data bytes)))
      (when (memq type '(png jpeg gif webp))
        (create-image bytes type t :max-width pixels)))))

(defun omnigent-conversation--image-fetch (path)
  "Download the image at link PATH into the image cache of this buffer."
  (let ((buffer (current-buffer))
        (session-id omnigent-conversation-session-id)
        (generation omnigent-transport--generation)
        (target
         (ignore-errors
           (omnigent--workspace-link-path path))))
    (puthash
     path
     (if target
         'pending
       'failed)
     omnigent-conversation--images)
    (when target
      (condition-case nil
          (funcall (if (file-name-absolute-p target)
                       #'omnigent-workspace-read-family-file
                     #'omnigent-workspace-read-file)
                   session-id target
                   (lambda (status bytes)
                     (when (and (buffer-live-p buffer)
                                (= generation
                                   omnigent-transport--generation))
                       (with-current-buffer buffer
                         (puthash
                          path
                          (if (and (omnigent-transport-success-p
                                    status)
                                   (stringp bytes))
                              bytes
                            'failed)
                          omnigent-conversation--images)
                         (omnigent-conversation--image-refresh
                          path)))))
        (error
         (puthash path 'failed omnigent-conversation--images))))))

(defun omnigent-conversation--image-refresh (path)
  "Render the Markdown blocks in this buffer that show image PATH again."
  (save-excursion
    (save-restriction
      (widen)
      (let ((pos (point-min))
            (inhibit-read-only t))
        (with-silent-modifications
          (while (< pos (point-max))
            (let ((end
                   (next-single-property-change
                    pos 'omnigent-conversation-image
                    nil (point-max))))
              ;; A redraw during the download can replace the path string.
              (when (equal
                     path
                     (get-text-property
                      pos 'omnigent-conversation-image))
                ;; Fontification checks the marker at the start of its
                ;; range, which can be anywhere in the Markdown block.
                (let* ((property 'omnigent-conversation-markdown)
                       (block (get-text-property pos property))
                       (start
                        (if block
                            (previous-single-property-change
                             (1+ pos) property
                             nil (point-min))
                          pos)))
                  (when block
                    (setq end
                          (next-single-property-change pos property
                                                       nil
                                                       (point-max))))
                  (remove-text-properties
                   start
                   end
                   '(omnigent-conversation-markdown-done nil))
                  (font-lock-flush start end)))
              (setq pos end))))))))

(defun omnigent-conversation--markdown-images (begin end width)
  "Show workspace images between BEGIN and END within WIDTH columns.
Return non-nil if the region contains an image link."
  (let (found)
    (save-excursion
      (goto-char begin)
      (while (re-search-forward omnigent-conversation--image-regexp
                                end
                                t)
        (let ((start (match-beginning 0))
              (stop (match-end 0))
              (path (match-string-no-properties 1)))
          (when (omnigent-conversation--image-path-p path)
            (setq found t)
            (unless omnigent-conversation--images
              (setq omnigent-conversation--images
                    (make-hash-table :test #'equal)))
            (put-text-property
             start stop 'omnigent-conversation-image path)
            (let ((bytes
                   (gethash path omnigent-conversation--images)))
              (unless bytes
                (omnigent-conversation--image-fetch path)
                ;; A read can complete before the fetch returns.
                (setq bytes
                      (gethash path omnigent-conversation--images)))
              (when-let* (((stringp bytes))
                          (image
                           (omnigent-conversation--image-create
                            bytes
                            (* (max 1 width) (frame-char-width)))))
                (put-text-property start stop 'display image)
                (put-text-property
                 start
                 stop
                 'keymap
                 omnigent-conversation-markdown-link-map)
                (put-text-property
                 start stop 'help-echo "Open workspace image")))))))
    found))

(defvar markdown-mermaid-mmdc-path)
(declare-function markdown-mermaid--generate-theme-config
                  "markdown-mermaid"
                  (file-path))

(defun omnigent-conversation--mermaid-finish
    (buffer key directory process _event)
  "Cache the diagram from PROCESS in BUFFER under KEY and remove DIRECTORY."
  (when (memq (process-status process) '(exit signal))
    (unwind-protect
        (when (buffer-live-p buffer)
          (let ((bytes
                 (and (zerop (process-exit-status process))
                      (ignore-errors
                        (with-temp-buffer
                          (set-buffer-multibyte nil)
                          (insert-file-contents-literally
                           (expand-file-name "chart.png" directory))
                          (buffer-string))))))
            (with-current-buffer buffer
              (puthash
               key (or bytes 'failed) omnigent-conversation--images)
              (when bytes
                (omnigent-conversation--image-refresh key)))))
      (delete-directory directory t))))

(defun omnigent-conversation--mermaid-render (key)
  "Render the Mermaid source in KEY locally and refresh its images."
  (let ((buffer (current-buffer))
        (default-directory temporary-file-directory)
        directory)
    (puthash key 'pending omnigent-conversation--images)
    (condition-case nil
        (progn
          (require 'markdown-mermaid)
          (unless markdown-mermaid-mmdc-path
            (error "No mmdc"))
          (setq directory (make-temp-file "omnigent-mermaid-" t))
          (let ((default-directory
                 (file-name-as-directory directory)))
            (markdown-mermaid--generate-theme-config "theme.json")
            (with-temp-file "chart.mmd"
              (insert (cdr key)))
            (make-process
             :name "omnigent-mermaid"
             :noquery t
             :command
             (list
              markdown-mermaid-mmdc-path
              "-i"
              "chart.mmd"
              "-o"
              "chart.png"
              "-c"
              "theme.json"
              "-b"
              "transparent")
             :sentinel
             (apply-partially #'omnigent-conversation--mermaid-finish
                              buffer key directory))))
      (error
       (when directory
         (delete-directory directory t))
       (puthash key 'failed omnigent-conversation--images)))))

(defun omnigent-conversation--mermaid-images (begin text width)
  "Display complete Mermaid fences in fontified TEXT at BEGIN within WIDTH."
  (let ((offset 0))
    (while (string-match (rx
                          line-start
                          (* blank)
                          (>= 3 "`")
                          (* blank)
                          "mermaid"
                          (* blank)
                          "\n")
                         text
                         offset)
      (setq offset (match-end 0))
      (when-let* ((start (match-beginning 0))
                  ((< offset (length text)))
                  ((get-text-property
                    (- offset 2) 'markdown-gfm-block-begin
                    text))
                  (code
                   (get-text-property offset 'markdown-gfm-code text))
                  (stop (1- (cadr code)))
                  ((< stop (length text)))
                  (close
                   (get-text-property stop 'markdown-gfm-block-end
                                      text))
                  (key
                   (cons
                    'mermaid
                    (substring-no-properties text offset stop))))
        (unless omnigent-conversation--images
          (setq omnigent-conversation--images
                (make-hash-table :test #'equal)))
        (let ((from (+ begin start))
              (to (+ begin (1- (cadr close)))))
          (put-text-property from to 'omnigent-conversation-image key)
          (unless (gethash key omnigent-conversation--images)
            (omnigent-conversation--mermaid-render key))
          (when-let* ((bytes
                       (gethash key omnigent-conversation--images))
                      ((stringp bytes))
                      (image
                       (omnigent-conversation--image-create
                        bytes (* (max 1 width) (frame-char-width)))))
            (remove-text-properties from to '(invisible nil))
            (put-text-property from to 'display image)))))))

(defun omnigent-conversation--filter-copy (filter begin end &optional delete)
  "Use FILTER from BEGIN to END, omitting hidden assistant code delimiters.
Pass deletion requests through unchanged when DELETE is non-nil."
  (if delete
      (funcall filter begin end delete)
    (let* ((start (min begin end))
           (limit (max begin end))
           (pos start)
           parts)
      (while (< pos limit)
        (let ((next (next-single-property-change pos 'invisible nil limit)))
          (when (and (eq (get-text-property pos 'invisible) 'markdown-markup)
                     (get-text-property pos 'omnigent-assistant-message)
                     (save-excursion
                       ;; The selection can start inside the language label.
                       (goto-char (or (previous-single-property-change
                                       (1+ pos) 'invisible)
                                      (point-min)))
                       (looking-at-p "[ \t]*`")))
            (push (funcall filter start pos) parts)
            (setq start next))
          (setq pos next)))
      (if parts
          (apply #'concat (nreverse (cons (funcall filter start limit) parts)))
        (funcall filter begin end)))))

(defun omnigent-conversation--markdown-apply (begin end hide)
  "Apply Markdown properties between BEGIN and END; HIDE conceals markup."
  (let* ((text (buffer-substring-no-properties begin end))
         (mermaid
          (and hide
               (get-text-property begin 'omnigent-assistant-message)
               (string-match-p "mermaid" text)))
         (images
          (and hide
               (string-match-p
                omnigent-conversation--image-regexp text)))
         (width
          (and hide
               (or mermaid images (string-match-p "^[ \t]*|" text))
               (omnigent-conversation--table-width)))
         (prefix (and width (get-text-property begin 'line-prefix)))
         (prefix-width
          (if (stringp prefix)
              (string-width prefix)
            0))
         table)
    (with-temp-buffer
      (insert text)
      (let ((markdown-mode-hook nil))
        (markdown-mode))
      (setq-local markdown-hide-markup hide)
      (setq-local markdown-fontify-code-blocks-natively t)
      ;; Chat prose is not an implicit MultiMarkdown metadata header.
      (font-lock-remove-keywords
       nil
       (cl-remove-if-not
        (lambda (rule)
          (eq (car-safe rule) 'markdown-match-declarative-metadata))
        markdown-mode-font-lock-keywords))
      (let ((markdown-mode-mouse-map
             (if hide
                 omnigent-conversation-markdown-link-map
               markdown-mode-mouse-map)))
        (font-lock-ensure))
      (when width
        (setq table
              (omnigent-conversation--markdown-align-tables
               width prefix-width)))
      (unless hide
        (remove-text-properties
         (point-min) (point-max) '(invisible nil)))
      (setq text (buffer-string)))
    (let ((offset 0))
      (while (< offset (length text))
        (let* ((pos (+ begin offset))
               (next
                (min (next-property-change offset text (length text))
                     (- (next-single-property-change
                         pos 'omnigent-session-mention
                         nil end)
                        begin))))
          (unless (get-text-property pos 'omnigent-session-mention)
            (dolist (property
                     '(face
                       font-lock-face
                       invisible
                       display
                       composition
                       help-echo
                       mouse-face))
              (put-text-property
               (+ begin offset)
               (+ begin next)
               property
               (get-text-property offset property text)))
            (when (eq
                   (get-text-property offset 'keymap text)
                   omnigent-conversation-markdown-link-map)
              (put-text-property
               (+ begin offset)
               (+ begin next)
               'keymap
               omnigent-conversation-markdown-link-map)))
          (setq offset next))))
    (let ((pos begin))
      (while (< pos end)
        (let ((next
               (min (next-single-property-change
                     pos 'omnigent-attachment-path
                     nil end)
                    (next-single-property-change
                     pos 'omnigent-attachment-block
                     nil end))))
          (when (get-text-property pos 'omnigent-attachment-block)
            (let ((face
                   (if (get-text-property
                        pos 'omnigent-attachment-path)
                       'link
                     'omnigent-conversation-attachment)))
              (put-text-property pos next 'face face)
              (put-text-property pos next 'font-lock-face face)))
          (setq pos next))))
    ;; Images fit the table width, so they re-render on resize too.
    (when (and images
               (omnigent-conversation--markdown-images
                begin end (- width prefix-width)))
      (setq table t))
    (when mermaid
      (omnigent-conversation--mermaid-images
       begin text (- width prefix-width))
      (setq table t))
    (when table
      (add-hook 'window-size-change-functions
                #'omnigent-conversation--resize-tables
                nil
                t))
    ;; For table blocks the completion marker also records the layout width.
    (put-text-property
     begin end 'omnigent-conversation-markdown-done
     (if table
         width
       t))))

(defun omnigent-conversation--diff-apply (begin end)
  "Apply Diff mode faces between BEGIN and END."
  (let ((text (buffer-substring-no-properties begin end)))
    (with-temp-buffer
      (insert text)
      (diff-mode)
      (font-lock-ensure)
      (setq text (buffer-string)))
    (let ((offset 0))
      (while (< offset (length text))
        (let ((next (next-property-change offset text (length text))))
          (dolist (property '(face font-lock-face))
            (when-let* ((value
                         (get-text-property offset property text)))
              (put-text-property
               (+ begin offset) (+ begin next) property value)))
          (setq offset next))))))

(defun omnigent-conversation--markdown-fontify
    (start end &optional _loudly)
  "Apply Markdown to completed messages visible between START and END."
  (let ((inhibit-read-only t)
        (inhibit-modification-hooks t))
    (with-silent-modifications
      (save-excursion
        (goto-char start)
        (while (< (point) end)
          (let* ((id
                  (get-text-property
                   (point) 'omnigent-conversation-markdown))
                 (next
                  (next-single-property-change
                   (point) 'omnigent-conversation-markdown
                   nil (point-max))))
            (when (and id
                       (not
                        (get-text-property
                         (point)
                         'omnigent-conversation-markdown-done)))
              (let ((begin
                     (or (previous-single-property-change
                          (1+
                           (point))
                          'omnigent-conversation-markdown)
                         (point-min))))
                (omnigent-conversation--markdown-apply begin next t)))
            (goto-char next)))
        (when (and (> end omnigent-conversation--prompt-start)
                   (not
                    (get-text-property
                     omnigent-conversation--prompt-start
                     'omnigent-conversation-markdown-done)))
          (omnigent-conversation--markdown-apply
           omnigent-conversation--prompt-start (point-max) nil))))))

(defun omnigent-conversation--markdown-composer-changed
    (start _end _old-length)
  "Invalidate composer Markdown after an edit at START."
  (when (and omnigent-conversation--prompt-start
             (>= start omnigent-conversation--prompt-start)
             (not omnigent-conversation--rendering))
    (let ((inhibit-read-only t))
      (with-silent-modifications
        (remove-text-properties
         omnigent-conversation--prompt-start
         (point-max)
         '(omnigent-conversation-markdown-done nil))))
    (font-lock-flush
     omnigent-conversation--prompt-start (point-max))))

(defvar-local omnigent-conversation--blocks nil
  "Rendered item signatures and boundary markers, indexed by item ID.")

(defun omnigent-conversation--block-remove (block)
  "Delete rendered BLOCK and release its boundary markers."
  (delete-region (nth 1 block) (nth 2 block))
  (set-marker (nth 1 block) nil)
  (set-marker (nth 2 block) nil))

(defun omnigent-conversation--activity-heading (items)
  "Return a summary of the reasoning and tool calls in ITEMS."
  (let (thought
        (commands 0)
        (reads 0)
        (edits 0)
        (other 0)
        (created 0)
        sessions)
    (dolist (item items)
      (cond
       ((equal (alist-get 'type item) "reasoning")
        (setq thought t))
       ((omnigent-conversation--tool-session-message-target item)
        (cl-pushnew
         (omnigent-conversation--tool-session-message-target item)
         sessions
         :test #'equal))
       ((omnigent-conversation--tool-session-create-p item)
        (cl-incf created))
       ((omnigent-conversation--tool-shell-p item)
        (cl-incf commands))
       ((member (alist-get 'name item) '("Read" "read"))
        (cl-incf reads))
       ((omnigent-conversation--tool-patch-p item)
        (cl-incf edits))
       (t
        (cl-incf other))))
    (let ((tools
           (delq
            nil
            (mapcar
             (lambda (entry)
               (pcase-let ((`(,count ,label) entry))
                 (when (> count 0)
                   (concat
                    (format label count)
                    (unless (= count 1)
                      "s")))))
             `((,commands "Ran %d command")
               (,reads "Read %d file")
               (,edits "Made %d edit")
               (,other "Called %d tool")
               (,created "Created %d session")
               (,(length sessions) "Messaged %d session"))))))
      (when thought
        (push "Thought" tools))
      (string-join (cons (car tools) (mapcar #'downcase (cdr tools)))
                   ", "))))

(defun omnigent-conversation--block-signature
    (id item outputs continuations)
  "Return the rendering inputs for ID, ITEM, OUTPUTS and CONTINUATIONS."
  (list
   item
   (gethash (alist-get 'call_id item) outputs)
   (gethash id omnigent-conversation--folds)
   omnigent-conversation-agent-name
   (omnigent-conversation--message-complete-p id item)
   (mapcar
    (lambda (message)
      (list
       message
       (omnigent-conversation--message-complete-p
        (alist-get 'id message) message)))
    continuations)))

(defvar-local omnigent-conversation--history-positioned nil
  "Non-nil after the first nonempty transcript receives its window position.")

(defun omnigent-conversation--expanded-skill (item)
  "Return the skill name and details for an expanded user ITEM."
  (when (and (equal (alist-get 'type item) "message")
             (equal (alist-get 'role item) "user"))
    (let ((text (omnigent-conversation--text item))
          (case-fold-search nil))
      (when (string-match
             (rx
              string-start
              (* space)
              "<skill>"
              (* space)
              "<name>"
              (group (+ (not (any "<\r\n"))))
              "</name>"
              (* space)
              "<path>"
              (group (+ (not (any "<\r\n"))))
              "</path>"
              (group (*? anything))
              "</skill>"
              (* space)
              (optional
               "<user_request>"
               (group (* anything))
               "</user_request>")
              (* space)
              string-end)
             text)
        (let ((name (match-string 1 text))
              (path (match-string 2 text))
              (body (match-string 3 text))
              (prompt (match-string 4 text)))
          (cons
           name
           (concat
            "cwd: " path "\n\nskills:\n" (string-trim body)
            (when (and prompt (not (string-blank-p prompt)))
              (concat
               "\n\nadditional prompt:\n"
               (string-trim prompt))))))))))

(defun omnigent-conversation--reminder (text)
  "Return a local heading and prompt for native reminder TEXT.
The server stores the scheduled UTC time in the first line."
  (let ((case-fold-search nil))
    (when (string-match
           (rx
            string-start
            "[Reminder"
            (optional ": " (group (+ nonl)) " —")
            " set for "
            (group
             (= 4 digit)
             "-"
             (= 2 digit)
             "-"
             (= 2 digit)
             " "
             (= 2 digit)
             ":"
             (= 2 digit))
            " UTC]"
            (optional "\r")
            "\n")
           text)
      (let* ((title (match-string 1 text))
             (stamp (match-string 2 text))
             (body (substring text (match-end 0)))
             (time
              (ignore-errors
                (date-to-time (concat stamp ":00 +0000")))))
        (when (and time
                   (equal
                    stamp
                    (format-time-string "%Y-%m-%d %H:%M" time t)))
          (cons
           (concat
            "Reminder"
            (when title
              (concat ": " title))
            "  " (format-time-string "%Y-%m-%d %H:%M" time))
           body))))))

(defun omnigent-conversation--peer-message (item)
  "Return the sender ID and body of a peer message ITEM as a cons."
  (when (and (equal (alist-get 'type item) "message")
             (equal (alist-get 'role item) "user"))
    (let ((text (omnigent-conversation--text item))
          (case-fold-search nil))
      (when (string-match
             (rx
              string-start
              "[Message from session "
              (group (+ (any "A-Za-z0-9_-")))
              "]"
              (optional "\r")
              "\n")
             text)
        (cons
         (match-string 1 text) (substring text (match-end 0)))))))

(defvar-local omnigent-conversation--peer-titles nil
  "Hash table of peer session IDs to fetched titles, or `pending' or `failed'.")

(defun omnigent-conversation--peer-title-received
    (buffer sender status body)
  "Store SENDER's title from STATUS and BODY in BUFFER and render again."
  (when (buffer-live-p buffer)
    (with-current-buffer buffer
      (let ((title
             (and (omnigent-transport-success-p status)
                  (listp body)
                  (alist-get 'title body))))
        (puthash
         sender
         (if (and (stringp title) (not (string-blank-p title)))
             title
           'failed)
         omnigent-conversation--peer-titles)
        (when (stringp title)
          (omnigent-conversation--transcript-render))))))

(defun omnigent-conversation--peer-title (sender)
  "Return a display name for peer session SENDER.
Use the visible session row or a fetched title.  When neither is known,
fetch the session once and return SENDER until the title arrives."
  (unless omnigent-conversation--peer-titles
    (setq omnigent-conversation--peer-titles
          (make-hash-table :test 'equal)))
  (let* ((row
          (cl-find
           sender
           (omnigent-sessions-visible)
           :key (lambda (row) (alist-get 'id row))
           :test #'equal))
         (visible (alist-get 'title row))
         (cached (gethash sender omnigent-conversation--peer-titles))
         (title
          (cond
           ((and (stringp visible) (not (string-blank-p visible)))
            visible)
           ((stringp cached)
            cached))))
    (unless (or title row cached)
      (puthash sender 'pending omnigent-conversation--peer-titles)
      (omnigent-transport-get-session
       sender
       (apply-partially #'omnigent-conversation--peer-title-received
                        (current-buffer) sender)))
    (if title
        (replace-regexp-in-string "[\r\n]+" " " title)
      sender)))

(defun omnigent-conversation--transcript-render ()
  "Refresh only transcript text, preserving composer, forms, folds and reading."
  (when (and omnigent-conversation--request-start
             (not omnigent-conversation--rendering))
    ;; Replacing a streaming item can move the mark and request deactivation.
    (let* ((omnigent-conversation--rendering t)
           (deactivate-mark deactivate-mark)
           (selection
            (and (region-active-p)
                 (omnigent-conversation--location (mark))))
           (location (omnigent-conversation--location (point)))
           (windows
            (mapcar
             (lambda (window)
               (list
                window
                (omnigent-conversation--location
                 (window-start window))
                (omnigent-conversation--location
                 (window-point window))))
             (get-buffer-window-list (current-buffer) nil t)))
           (locations
            (append
             (list location selection)
             (mapcan
              (lambda (entry) (copy-sequence (cdr entry))) windows)))
           (inhibit-read-only t)
           (buffer-undo-list t)
           (outputs (make-hash-table :test 'equal))
           (headed-responses (make-hash-table :test 'equal))
           (continuations (make-hash-table :test 'equal))
           (displayed (make-hash-table :test 'equal))
           (skills (make-hash-table :test 'equal))
           (activity-groups (make-hash-table :test 'equal))
           (activity-parents (make-hash-table :test 'equal))
           (groups-with-calls (make-hash-table :test 'equal))
           watch-calls
           watchers
           previous-message-key
           display-order)
      (dolist (id omnigent-conversation--order)
        (let* ((item (gethash id omnigent-conversation--items))
               (type (alist-get 'type item))
               (response-id (alist-get 'response_id item))
               (message-key
                (and response-id
                     (equal type "message")
                     (equal (alist-get 'role item) "assistant")
                     (cons
                      response-id
                      (equal
                       (alist-get 'phase item) "final_answer"))))
               (previous-id (car display-order)))
          ;; Replay only matched watcher calls and the runner's hidden wake notices.
          (cond
           ((and (equal type "function_call")
                 (member
                  (alist-get 'name item)
                  '("sys_watch_set" "sys_watch_cancel"))
                 (alist-get 'call_id item))
            (push (cons (alist-get 'call_id item) item) watch-calls))
           ((and watch-calls (equal type "function_call_output"))
            (when-let* ((call
                         (cdr
                          (assoc
                           (alist-get 'call_id item) watch-calls))))
              (setq watchers
                    (omnigent-conversation--watch-result
                     watchers call item))))
           ((and watchers
                 (equal type "message")
                 (eq (alist-get 'is_meta item) t))
            (let ((text (omnigent-conversation--text item)))
              (when
                  (string-match
                   "\\`\\[System: watch \\(watch_[^ ]+\\) \\(triggered\\|failed\\|expired\\)\\]"
                   text)
                (let ((watch (assoc (match-string 1 text) watchers)))
                  (unless (and (cadr watch)
                               (equal
                                (match-string 2 text) "triggered"))
                    (setq watchers (delq watch watchers))))))))
          (when-let* ((previous
                       (alist-get 'omnigent-previous-id item)))
            ;; Saved transcript positions still refer to the preview.
            (dolist (saved locations)
              (when (and (consp saved) (equal (car saved) previous))
                (setcar saved id)))
            (when (gethash previous omnigent-conversation--folds)
              (puthash id t omnigent-conversation--folds)
              (remhash previous omnigent-conversation--folds)))
          (cond
           ((equal type "function_call_output")
            (puthash (alist-get 'call_id item) item outputs))
           ((or (equal type "resource_event")
                (eq (alist-get 'is_meta item) t)
                (and (equal type "function_call")
                     (omnigent-conversation--tool-turn-diff-p item)))
            nil)
           ((and (eq omnigent-conversation-peer-message-display 'hide)
                 (omnigent-conversation--peer-message item))
            (setq previous-message-key nil))
           ((when-let* ((skill
                         (omnigent-conversation--expanded-skill
                          item)))
              (puthash id skill skills))
            (setq previous-message-key nil)
            (puthash id t displayed)
            (push id display-order))
           ((member type '("function_call" "reasoning"))
            (setq previous-message-key nil)
            (let* ((previous-items
                    (gethash previous-id activity-groups))
                   (previous-item
                    (gethash
                     (car previous-items)
                     omnigent-conversation--items))
                   (group
                    (if (and previous-items
                             (equal
                              response-id
                              (alist-get 'response_id previous-item)))
                        previous-id
                      (let ((group
                             (list
                              (if (equal type "reasoning")
                                  'activity
                                'tools)
                              id)))
                        (push group display-order)
                        group))))
              (push id (gethash group activity-groups))
              (when (equal type "function_call")
                (puthash group t groups-with-calls))
              (puthash id t displayed)))
           (t
            (if (and message-key
                     (equal message-key previous-message-key))
                (push item (gethash previous-id continuations))
              (puthash id t displayed)
              (push id display-order))
            (setq previous-message-key message-key)))))
      (setq display-order
            (mapcan
             (lambda (id)
               (let ((items (reverse (gethash id activity-groups))))
                 (cond
                  ((gethash id skills)
                   (let ((group (list 'skills id)))
                     (puthash group t displayed)
                     (puthash group (list id) activity-groups)
                     (puthash id group activity-parents)
                     (list group id)))
                  ((gethash id groups-with-calls)
                   (puthash id t displayed)
                   (dolist (item items)
                     (puthash item id activity-parents))
                   (cons id items))
                  (items
                   items)
                  (t
                   (list id)))))
             (nreverse display-order)))
      (maphash
       (lambda (id block)
         (unless (gethash id displayed)
           (omnigent-conversation--block-remove block)
           (remhash id omnigent-conversation--blocks)))
       omnigent-conversation--blocks)
      (goto-char (point-min))
      (dolist (id display-order)
        (let* ((item (gethash id omnigent-conversation--items))
               (messages (nreverse (gethash id continuations)))
               (block (gethash id omnigent-conversation--blocks))
               (reminder
                (and (equal (alist-get 'type item) "message")
                     (equal (alist-get 'role item) "user")
                     (omnigent-conversation--reminder
                      (omnigent-conversation--text item))))
               (peer (omnigent-conversation--peer-message item))
               (peer-title
                (when peer
                  (omnigent-conversation--peer-title (car peer))))
               (peer-heading
                (when peer
                  (concat
                   "From "
                   (omnigent-conversation--session-link
                    (car peer) peer-title))))
               (group (gethash id activity-groups))
               (parent (gethash id activity-parents))
               (fold-key (or parent id))
               (fold-id
                (if (eq (car-safe fold-key) 'activity)
                    (cadr fold-key)
                  fold-key))
               (hidden
                (and parent
                     (not
                      (gethash
                       fold-id omnigent-conversation--folds))))
               (keep-separator
                (and hidden
                     (equal
                      id (car (gethash parent activity-groups)))))
               (response-id (alist-get 'response_id item))
               (omit-heading
                (when (equal (alist-get 'type item) "message")
                  (pcase (alist-get 'role item)
                    ("user"
                     (unless (or peer
                                 (omnigent-conversation--sub-agent-p
                                  item))
                       (clrhash headed-responses))
                     nil)
                    ("assistant"
                     (when response-id
                       (prog1 (gethash response-id headed-responses)
                         (puthash
                          response-id t headed-responses)))))))
               (signature
                (if group
                    (list
                     (if (eq (car-safe id) 'skills)
                         "Used 1 skill"
                       (omnigent-conversation--activity-heading
                        (mapcar
                         (lambda (call)
                           (gethash
                            call omnigent-conversation--items))
                         group)))
                     (gethash fold-id omnigent-conversation--folds))
                  (cons
                   (list
                    hidden
                    keep-separator
                    omit-heading
                    parent
                    peer-heading
                    (and peer
                         omnigent-conversation-peer-message-display))
                   (omnigent-conversation--block-signature
                    id item outputs messages)))))
          (if (and block
                   (= (point) (nth 1 block))
                   (equal signature (car block)))
              (goto-char (nth 2 block))
            (when block
              (omnigent-conversation--block-remove block))
            (let ((start (point)))
              (cond
               (group
                (omnigent-conversation--fold
                 fold-id
                 (propertize (car signature)
                             'face 'omnigent-shadow)
                 nil))
               ((gethash id skills)
                (let ((skill (gethash id skills)))
                  (omnigent-conversation--fold
                   id (car skill) (cdr skill)
                   nil 'markdown)))
               (reminder
                (omnigent-conversation--fold
                 id (car reminder) (cdr reminder)
                 nil 'markdown))
               (peer
                (let ((body
                       (omnigent-conversation--user-display-text
                        (cdr peer))))
                  (insert
                   (propertize "Peer Agent:\n"
                               'omnigent-conversation-heading
                               t
                               'face
                               'omnigent-conversation-prompt
                               'font-lock-face
                               'omnigent-conversation-prompt))
                  (if (eq
                       omnigent-conversation-peer-message-display
                       'show)
                      (insert
                       peer-heading "\n"
                       (propertize body
                                   'omnigent-conversation-markdown id)
                       "\n\n")
                    (omnigent-conversation--fold id peer-heading body
                                                 nil
                                                 'markdown))))
               (t
                (omnigent-conversation--item id item outputs
                                             messages
                                             omit-heading
                                             parent)))
              (when (and parent
                         (equal (alist-get 'type item) "reasoning"))
                (put-text-property
                 start
                 (point)
                 'omnigent-conversation-fold-id
                 fold-id))
              ;; End a closed group with its last child's visible separator.
              ;; This keeps the next line from taking a hidden child's prefix.
              (when (or hidden (and group (not (cadr signature))))
                (put-text-property
                 (if group
                     (- (point) 2)
                   start)
                 (if keep-separator
                     (- (point) 2)
                   (point))
                 'invisible 'omnigent-conversation-fold))
              (add-text-properties
               start (point)
               (list
                'omnigent-conversation-item-id
                id
                'read-only
                t
                'rear-nonsticky
                t
                'line-prefix
                (if parent
                    "     "
                  "   ")
                'wrap-prefix
                (if parent
                    "     "
                  "   ")))
              (when (and (< start (point)) (button-at start))
                (put-text-property
                 start (1+ start) 'line-prefix
                 (if parent
                     "    "
                   "  ")))
              (puthash
               id
               (list
                (copy-tree signature)
                (copy-marker start (< start (point)))
                (copy-marker (point)))
               omnigent-conversation--blocks)))))
      (move-overlay
       omnigent-conversation--busy-overlay
       omnigent-conversation--composer-label
       omnigent-conversation--composer-label)
      (goto-char (omnigent-conversation--restore-location location))
      (dolist (entry windows)
        (pcase-let ((`(,window ,start ,position) entry))
          (let ((new-start
                 (omnigent-conversation--restore-location start))
                (new-point
                 (omnigent-conversation--restore-location position)))
            (set-window-point window new-point)
            (set-window-start window new-start t))))
      (when selection
        (set-marker
         (mark-marker)
         (omnigent-conversation--restore-location selection))
        (when (fboundp 'omnigent-evil--refresh-selection)
          (omnigent-evil--refresh-selection)))
      (when (and omnigent-conversation--order
                 (not omnigent-conversation--history-positioned))
        (setq omnigent-conversation--history-positioned t)
        (dolist (window
                 (get-buffer-window-list (current-buffer) nil t))
          (with-selected-window window
            (recenter -3))))
      (setq watchers (nreverse watchers))
      (unless (equal watchers omnigent-conversation--watchers)
        (setq
         omnigent-conversation--watchers watchers
         omnigent-conversation--rendering nil)
        (omnigent-conversation--render-pending-inputs)))))

(defun omnigent-conversation--transcript-flush (buffer)
  "Render the pending transcript update in BUFFER."
  (when (buffer-live-p buffer)
    (with-current-buffer buffer
      (setq omnigent-conversation--transcript-timer nil)
      (omnigent-conversation--transcript-render))))

(defun omnigent-conversation--transcript ()
  "Batch transcript updates while a response streams, then render them."
  (if (and omnigent-conversation--response-id
           (not omnigent-conversation--invalid))
      (unless (timerp omnigent-conversation--transcript-timer)
        (setq omnigent-conversation--transcript-timer
              (run-at-time
               0.05 nil #'omnigent-conversation--transcript-flush
               (current-buffer))))
    (when (timerp omnigent-conversation--transcript-timer)
      (cancel-timer omnigent-conversation--transcript-timer)
      (setq omnigent-conversation--transcript-timer nil))
    (omnigent-conversation--transcript-render)))

(defun omnigent-conversation--render-pending-inputs ()
  "Render submitted input between request forms and the editable composer."
  (when (and omnigent-conversation--pending-start
             (not omnigent-conversation--rendering))
    (let* ((omnigent-conversation--rendering t)
           (inhibit-read-only t)
           (inhibit-modification-hooks t)
           (buffer-undo-list t)
           (queued
            (get-text-property
             (point) 'omnigent-conversation-queue-entry))
           (offset
            (when queued
              (- (point)
                 (or (previous-single-property-change
                      (1+ (point)) 'omnigent-conversation-queue-entry)
                     (point-min)))))
           (block
            (get-text-property (point) 'omnigent-conversation-block))
           (block-offset
            (when block
              (- (point)
                 (or (previous-single-property-change
                      (1+ (point)) 'omnigent-conversation-block)
                     (point-min)))))
           (position (copy-marker (point) t))
           (request-start
            (marker-position omnigent-conversation--request-start))
           (start
            (marker-position omnigent-conversation--pending-start)))
      (delete-region start omnigent-conversation--composer-label)
      (goto-char start)
      (dolist (input omnigent-conversation--pending-inputs)
        (let ((begin (point))
              (text
               (omnigent-conversation--user-display-text
                (omnigent-conversation--text input))))
          (insert
           (propertize (format "[%s] > "
                               (if (eq
                                    (alist-get 'state input)
                                    'unconfirmed)
                                   "unconfirmed"
                                 "steering"))
                       'face 'omnigent-conversation-user)
           (propertize text 'omnigent-conversation-markdown t) "\n")
          (when (eq (alist-get 'state input) 'unconfirmed)
            (insert
             (propertize
              "Warning: the server may have accepted this message. Do not resend automatically.\n"
              'face 'omnigent-status-attention)))
          (insert "\n")
          (add-text-properties
           begin (point)
           '(read-only
             t
             rear-nonsticky
             t
             line-prefix
             "   "
             wrap-prefix
             "   "))))
      (dolist (entry omnigent-conversation--queue)
        (let ((begin (point)))
          (insert
           (propertize (format "[%s] > "
                               (omnigent-conversation--queue-label
                                entry))
                       'face 'omnigent-conversation-user)
           (propertize (omnigent-conversation--user-display-text
                        (alist-get 'text entry))
                       'omnigent-conversation-markdown t)
           "\n\n")
          (when (eq entry queued)
            (set-marker position (min (+ begin offset) (1- (point)))))
          (add-text-properties
           begin (point)
           `(read-only
             t
             rear-nonsticky
             t
             line-prefix
             "   "
             wrap-prefix
             "   "
             keymap
             ,omnigent-conversation-queue-map
             omnigent-conversation-queue-entry
             ,entry
             help-echo
             "e: edit, d: delete, s: steer now, r: resume"))))
      (omnigent-conversation--status-blocks-render
       block block-offset position)
      (set-marker omnigent-conversation--pending-start start)
      (set-marker omnigent-conversation--request-start request-start)
      (goto-char position)
      (move-overlay
       omnigent-conversation--busy-overlay
       omnigent-conversation--composer-label
       omnigent-conversation--composer-label)
      (set-marker position nil))))

(defun omnigent-conversation--composer-indent (&rest _ignored)
  "Align composer continuation lines using display properties only."
  (when (and omnigent-conversation--prompt-start
             (not omnigent-conversation--rendering))
    (let ((omnigent-conversation--rendering t)
          (inhibit-modification-hooks t)
          (inhibit-read-only t)
          (buffer-undo-list t))
      (with-silent-modifications
        (add-text-properties
         omnigent-conversation--prompt-start
         (point-max)
         '(line-prefix "   " wrap-prefix "   "))
        (save-excursion
          (goto-char omnigent-conversation--prompt-start)
          (put-text-property
           (point)
           (min (line-end-position) (point-max))
           'line-prefix
           nil))))))

(defun omnigent-conversation--render-event (name data)
  "Refresh linked PRs when NAME reports terminal session status in DATA."
  (when (and (equal name "session.status")
             (member (alist-get 'status data) '("idle" "failed")))
    (omnigent-session--refresh-pull-requests
     omnigent-conversation-session-id)))

(defun omnigent-conversation--token-count (count)
  "Format token COUNT with at most one decimal, rounded up."
  (let ((scale
         (cond
          ((>= count 1000000)
           1000000)
          ((>= count 1000)
           1000))))
    (if (not scale)
        (number-to-string count)
      (let* ((tenths (ceiling (/ (* 10.0 count) scale)))
             (number
              (if (zerop (% tenths 10))
                  (number-to-string (/ tenths 10))
                (format "%.1f" (/ tenths 10.0)))))
        (concat
         number
         (if (= scale 1000000)
             "m"
           "k"))))))

(defun omnigent-conversation--header-host ()
  "Look up the host name for the current session header."
  (let* ((host omnigent-conversation-host-id)
         (key (list omnigent-transport--generation host))
         (buffer (current-buffer)))
    (unless (equal key omnigent-conversation--header-host-key)
      (setq omnigent-conversation--header-host-key key)
      (when (and (stringp host)
                 (not (string-empty-p host))
                 (not (omnigent-workspace-host-record host)))
        (omnigent-transport-request
         "GET" "/v1/hosts"
         (lambda (status body)
           (when (and (omnigent-transport-success-p status)
                      (listp body)
                      (alist-get 'hosts body)
                      (= (car key) omnigent-transport--generation)
                      (buffer-live-p buffer))
             (with-current-buffer buffer
               (when (and (eq
                           key omnigent-conversation--header-host-key)
                          (not omnigent-conversation--invalid))
                 (omnigent-workspace--remember-hosts
                  (car key) (alist-get 'hosts body))
                 (omnigent-conversation--header-line))))))))))

(defvar-local omnigent-conversation--goal nil
  "Last confirmed Codex goal for the conversation.")

(defun omnigent-conversation--goal-supported-p ()
  "Return non-nil when this conversation supports Codex Goal controls."
  (and (not omnigent-conversation--invalid)
       (equal
        (alist-get
         'omnigent.wrapper
         (alist-get 'labels omnigent-conversation--workspace-context))
        "codex-native-ui")))

(defvar-local omnigent-conversation--header-image-key nil
  "Rows, colors, and font that produced the current header image.")
(defvar-local omnigent-conversation--header-image nil
  "SVG image that draws the current header rows.")

(defun omnigent-conversation--header-rows ()
  "Return the header rows from the current session settings and context usage.
The first row shows the model, reasoning effort, permission mode, and token
usage.  The second row shows the workspace root and the host name."
  (let* ((data omnigent-conversation-header-data)
         (host
          (alist-get
           'name
           (omnigent-workspace-host-record
            omnigent-conversation-host-id)))
         (workspace (alist-get 'workspace data))
         (used (alist-get 'last_total_tokens data))
         (window (alist-get 'context_window data))
         (usage
          (cond
           ((and (numberp used) (numberp window) (> window 0))
            (format "%s / %s (%.0f%%)"
                    (omnigent-conversation--token-count used)
                    (omnigent-conversation--token-count window)
                    (* 100.0 (/ (float used) window))))
           ((numberp used)
            (format "%s / unknown"
                    (omnigent-conversation--token-count used)))
           ((and (numberp window) (> window 0))
            (format "unknown / %s"
                    (omnigent-conversation--token-count window)))
           (t
            "unknown")))
         (settings
          (format "%s [%s] | %s | %s"
                  (or (alist-get 'llm_model data) "unknown")
                  (or (alist-get 'reasoning_effort data) "unknown")
                  (or (alist-get 'access_mode data) "unknown")
                  usage)))
    (list
     settings
     (format "%s [%s]"
             (if (and (stringp workspace)
                      (not (string-empty-p workspace)))
                 (directory-file-name workspace)
               "unknown")
             (if (and (stringp host) (not (string-empty-p host)))
                 host
               "unknown")))))

(defun omnigent-conversation--header-color (color)
  "Return COLOR as a hex string that SVG accepts, or nil."
  (let ((rgb (and (stringp color) (color-name-to-rgb color))))
    (and rgb (apply #'color-rgb-to-hex (append rgb '(2))))))

(defvar-local omnigent-conversation-header-text nil
  "Header rows joined by newlines, as plain text.
The graphical header shows only an image, so searches use this text.")

(declare-function font-info "font.c" (name &optional frame))

(defun omnigent-conversation--header-font ()
  "Return the pixel size, ascent, and line height of the default font."
  (let ((info
         (ignore-errors
           (font-info (face-font 'default))))
        (height (frame-char-height)))
    ;; `font-info' returns the pixel size at index 2, the line height at
    ;; index 3, and the ascent and descent at indexes 8 and 9.
    (if info
        (list
         (aref info 2) (aref info 8)
         (max height (aref info 3) (+ (aref info 8) (aref info 9))))
      (list height (round (* height 0.8)) height))))

(defun omnigent-conversation--header-image-for (rows)
  "Return an SVG image that draws ROWS with the `diff-header' face.
Draw the text with the pixel size of the default font, so it matches
the buffer text.  Put the first row's baseline on the header baseline,
so the image starts at the top of the header line.  Reuse the previous
image when the rows, colors, and font are unchanged, so that Emacs
renders the image again only when its content changes."
  (let* ((foreground
          (or (omnigent-conversation--header-color
               (face-foreground 'diff-header nil 'default))
              "#000000"))
         (background
          (omnigent-conversation--header-color
           (face-background 'diff-header nil 'default)))
         (family (face-attribute 'default :family nil t))
         (font (omnigent-conversation--header-font))
         (char-width (frame-char-width))
         (key
          (list rows foreground background family font char-width)))
    (unless (equal key omnigent-conversation--header-image-key)
      (pcase-let* ((`(,size ,ascent ,height) font)
                   (padding 2)
                   (width
                    (* char-width
                       (apply #'max (mapcar #'string-width rows))))
                   (total (+ (* (length rows) height) (* 2 padding)))
                   (svg (svg-create width total))
                   (baseline (+ padding ascent))
                   (y baseline))
        (when background
          (svg-rectangle svg 0 0 width total :fill background))
        (dolist (row rows)
          (svg-text
           svg row
           :x 0
           :y y
           :font-family
           (if (stringp family)
               family
             "monospace")
           :font-size size
           :fill foreground)
          (setq y (+ y height)))
        (setq
         omnigent-conversation--header-image
         ;; Put the first row on the header baseline, so the image
         ;; starts at the top of the header line.
         (svg-image
          svg
          :ascent (min 100 (ceiling (* 100.0 baseline) total))
          :scale 1.0)
         omnigent-conversation--header-image-key key)))
    omnigent-conversation--header-image))

(defun omnigent-conversation--header-line ()
  "Update the header from the current session settings and context usage.
Draw the header rows as one SVG image that starts at the left edge of
the text area.  Keep the rows, joined by newlines, in
`omnigent-conversation-header-text' so that searches find the values."
  (let ((rows (omnigent-conversation--header-rows)))
    (setq omnigent-conversation-header-text (string-join rows "\n"))
    (setq
     header-line-format
     ;; Batch Emacs, which runs the unit tests, cannot create images.
     (if (display-images-p)
         ;; The image string contains no `%', so the mode line
         ;; does not split it.  Escaped `%' signs would lose the
         ;; display property and show as text beside the image.
         (list
          (propertize " " 'display '(space :align-to 0))
          (propertize " "
                      'display
                      (omnigent-conversation--header-image-for rows)
                      'help-echo
                      omnigent-conversation-header-text))
       (propertize (replace-regexp-in-string
                    "%" "%%" omnigent-conversation-header-text)
                   'face 'diff-header)))
    (force-mode-line-update)))

(declare-function omnigent-conversation-send-to-main "omnigent" ())

(defun omnigent-conversation--side-chat-parent-id ()
  "Return the main chat session ID of this side chat, or nil."
  (when omnigent--conversation-side-chat-p
    (let ((context omnigent-conversation--workspace-context))
      (seq-find
       (lambda (id) (and (stringp id) (not (string-empty-p id))))
       (list
        (alist-get 'side_chat_parent_id context)
        (alist-get
         'omnigent.side_chat.source_id (alist-get 'labels context)))))))

(defvar omnigent-conversation--send-to-main-map
  (let ((map (make-sparse-keymap)))
    (define-key
     map [tab-line mouse-1] #'omnigent-conversation-send-to-main)
    map)
  "Keymap for the send to main chat button in the side chat tab line.")

(defun omnigent-conversation--tab-line ()
  "Show the send to main chat command in the tab line of a side chat.
Show it once the snapshot names the main chat."
  (when omnigent--conversation-side-chat-p
    (let ((format
           (and (omnigent-conversation--side-chat-parent-id)
                (list
                 (propertize
                  (substitute-command-keys
                   " Send to main chat \\[omnigent-conversation-send-to-main] ")
                  'face 'tab-line-tab-current
                  'mouse-face 'tab-line-highlight
                  'help-echo
                  "Ask the side chat agent to summarize this chat and send it to the main chat"
                  'keymap omnigent-conversation--send-to-main-map)))))
      (unless (equal format tab-line-format)
        (setq tab-line-format format)
        (force-mode-line-update)))))

(defun omnigent-conversation--refresh-headers (&rest _)
  "Redraw the header of every conversation buffer after a theme change."
  (dolist (buffer (buffer-list))
    (with-current-buffer buffer
      (when (derived-mode-p 'omnigent-conversation-mode)
        (omnigent-conversation--header-line)))))

(add-hook
 'enable-theme-functions #'omnigent-conversation--refresh-headers)

(defvar-local omnigent-conversation--busy-overlay nil)
(defvar-local omnigent-conversation--was-busy nil
  "Non-nil if the conversation was busy at the last indicator update.")
(defvar-local omnigent-conversation--transcript-timer nil)

(defun omnigent-conversation--sandbox-animating-p ()
  "Return non-nil when the sandbox status needs an animated spinner."
  (and omnigent-conversation--sandbox-status
       (not omnigent-conversation--invalid)
       (not
        (member
         (alist-get
          'stage omnigent-conversation--sandbox-status)
         '("failed" "action_required")))))

(defun omnigent-conversation--sandbox-block ()
  "Return the sandbox status block text and face, or nil when ready.
The value is a cons of the text and its face, or nil for the heading
face."
  (let* ((status omnigent-conversation--sandbox-status)
         (stage (alist-get 'stage status)))
    (pcase stage
      ("failed"
       (cons
        (format "Sandbox provisioning failed%s"
                (if-let* ((err (alist-get 'error status)))
                    (format " (%s)" err)
                  ""))
        'omnigent-status-failed))
      ("ready" nil)
      ("action_required"
       (cons
        (or (alist-get 'details status)
            "Sandbox provisioning needs your attention")
        'omnigent-status-attention))
      ("cloning" (list "Cloning repositories"))
      ("starting" (list "Connecting host"))
      ("connecting" (list "Starting agent"))
      ((pred stringp) (list "Provisioning sandbox")))))

(defvar-local omnigent-conversation--reminders nil
  "Active reminders for this session, earliest first.")

(defvar-local omnigent-conversation--reminders-enabled nil
  "Non-nil when the server supports one-time schedules.")

(defvar-local omnigent-conversation--reminders-request 0
  "Serial number of the latest reminder request.")

(defun omnigent-conversation--pending-reminders (tasks)
  "Select pending reminders from TASKS for this session in UTC order."
  (sort (seq-filter
         (lambda (task)
           (and (equal (alist-get 'kind task) "reminder")
                (equal
                 (alist-get 'session_id task)
                 omnigent-conversation-session-id)
                (equal (alist-get 'state task) "active")
                (alist-get 'next_run_at task)))
         (append tasks nil))
        (lambda (a b)
          (string<
           (alist-get 'next_run_at a) (alist-get 'next_run_at b)))))

(defun omnigent-conversation--reminders-load ()
  "Refresh pending reminders for this session when supported."
  (when omnigent-conversation--reminders-enabled
    (let ((buffer (current-buffer))
          (request
           (cl-incf omnigent-conversation--reminders-request)))
      (omnigent-transport-request
       "GET" "/v1/scheduled-tasks?kind=all"
       (lambda (status body)
         (when (and (buffer-live-p buffer)
                    (omnigent-transport-success-p status))
           (with-current-buffer buffer
             (when (= request
                      omnigent-conversation--reminders-request)
               (let ((tasks
                      (omnigent-conversation--pending-reminders
                       (alist-get 'scheduled_tasks body))))
                 (unless (equal
                          tasks omnigent-conversation--reminders)
                   (setq omnigent-conversation--reminders tasks)
                   (omnigent-conversation--render-pending-inputs)))))))))))

(defvar-local omnigent-conversation--background-count 0
  "Number of background processes that the server reports as running.")
(defvar-local omnigent-conversation--background-tasks nil
  "Background process details that the server reports, as alists.")

(defun omnigent-conversation--background-set (data)
  "Set the background processes from DATA, as the web UI does.
DATA is a snapshot or an event with `background_task_count' and
optional `background_tasks'.  A missing count clears the processes.
The detail list goes with the count, so a count without detail clears
the detail."
  (let ((count (alist-get 'background_task_count data))
        (tasks (alist-get 'background_tasks data)))
    (setq omnigent-conversation--background-count
          (if (natnump count)
              count
            0)
          omnigent-conversation--background-tasks
          (and (natnump count)
               (> count 0)
               (seq-filter #'consp (append tasks nil))))))

(defun omnigent-conversation--background-running-p ()
  "Return non-nil while the server reports running background processes."
  (and (not omnigent-conversation--invalid)
       (> omnigent-conversation--background-count 0)))

(defvar-local omnigent-conversation--plan-steps nil
  "Steps of the newest journal plan, as alists with `id', `name' and `goal'.")
(defvar-local omnigent-conversation--plan-statuses nil
  "Hash table from a plan step ID to its newest status.
Each value is an alist with `status' and `text'.")
(defvar-local omnigent-conversation--journal-loading nil
  "Non-nil while a journal load is in flight.")
(defvar-local omnigent-conversation--journal-again nil
  "Non-nil when a journal event arrived during the load in flight.")
(defvar-local omnigent-conversation--todos nil
  "The harness's own to-do list, as alists with `content', `status' and
`activeForm'.")
(defvar-local omnigent-conversation--status-overlays nil
  "Alist from a status block ID to the overlay that shows its spinner.")

(defconst omnigent-conversation--journal-page-limit 1000
  "Most status entries to request in one journal page.
The server accepts up to 1000.")

(defun omnigent-conversation--todos-set (todos)
  "Set the harness's own to-do list to TODOS from the server.
TODOS is a vector or list of alists.  A missing list clears it."
  (setq omnigent-conversation--todos
        (seq-filter #'consp (append todos nil))))

(defun omnigent-conversation--journal-path (query)
  "Return the journal path of this session with QUERY."
  (omnigent-transport--session-path
   omnigent-conversation-session-id (concat "/journal?" query)))

(defun omnigent-conversation--journal-handler (buffer callback)
  "Return a response handler that calls CALLBACK with the body in BUFFER.
On a failed response, report the error, keep the last plan and end the
load."
  (lambda (status body)
    (when (buffer-live-p buffer)
      (with-current-buffer buffer
        (condition-case err
            (if (and (omnigent-transport-success-p status)
                     (listp body))
                (funcall callback body)
              (message "%s"
                       (omnigent-transport-error-message
                        "Load the session plan" status body))
              (omnigent-conversation--journal-done))
          (error
           (message "Load the session plan: %s"
                    (error-message-string err))
           (omnigent-conversation--journal-done)))))))

(defun omnigent-conversation--journal-load ()
  "Load the plan and step statuses from the session journal.
Load only when the server reports the journal in `/v1/info'.  Keep at
most one load in flight, and load once more when a journal event arrives
during it."
  (if omnigent-conversation--journal-loading
      (setq omnigent-conversation--journal-again t)
    (setq
     omnigent-conversation--journal-loading t
     omnigent-conversation--journal-again nil)
    (let ((buffer (current-buffer)))
      (condition-case err
          (omnigent-transport-request
           "GET" "/v1/info"
           (omnigent-conversation--journal-handler
            buffer
            (lambda (info)
              (setq omnigent-conversation--reminders-enabled
                    (eq (alist-get 'scheduled_task_one_time info) t))
              (omnigent-conversation--reminders-load)
              (if (eq (alist-get 'session_journal info) t)
                  (omnigent-conversation--journal-plan buffer)
                (omnigent-conversation--journal-install nil nil)))))
        (error
         (setq omnigent-conversation--journal-loading nil)
         (message "Load the session plan: %s"
                  (error-message-string err)))))))

(defun omnigent-conversation--journal-plan (buffer)
  "Request the newest plan of BUFFER's session, then its statuses."
  (omnigent-transport--request
   omnigent-conversation-session-id "GET"
   (omnigent-conversation--journal-path
    "kind=plan&order=desc&limit=1")
   (omnigent-conversation--journal-handler
    buffer
    (lambda (page)
      (let* ((entry (car (append (alist-get 'data page) nil)))
             (steps
              (seq-filter
               (lambda (step)
                 (and (consp step) (stringp (alist-get 'id step))))
               (append
                (alist-get 'steps (alist-get 'content entry)) nil))))
        (if steps
            (omnigent-conversation--journal-statuses
             buffer steps (make-hash-table :test 'equal) nil)
          (omnigent-conversation--journal-install nil nil)))))))

(defun omnigent-conversation--journal-statuses
    (buffer steps statuses after)
  "Read the status pages of BUFFER's session after entry AFTER.
Add each status to the STATUSES table by step ID, so the newest one
wins.  Install STEPS and STATUSES after the last page."
  (omnigent-transport--request
   omnigent-conversation-session-id "GET"
   (omnigent-conversation--journal-path
    (concat
     (format "kind=status&order=asc&limit=%d"
             omnigent-conversation--journal-page-limit)
     (if after
         (concat "&after=" (url-hexify-string after))
       "")))
   (omnigent-conversation--journal-handler
    buffer
    (lambda (page)
      (dolist (entry (append (alist-get 'data page) nil))
        (let ((step (alist-get 'step entry))
              (content (alist-get 'content entry)))
          (when (and (stringp step)
                     (stringp (alist-get 'status content)))
            (puthash
             step
             `((status . ,(alist-get 'status content))
               (text . ,(alist-get 'text content)))
             statuses))))
      (let ((last (alist-get 'last_id page)))
        (if (and (eq (alist-get 'has_more page) t)
                 (stringp last)
                 (not (equal last after)))
            (omnigent-conversation--journal-statuses
             buffer steps statuses last)
          (omnigent-conversation--journal-install
           steps statuses)))))))

(defun omnigent-conversation--journal-install (steps statuses)
  "Show plan STEPS with STATUSES, then end the journal load."
  (setq
   omnigent-conversation--plan-steps steps
   omnigent-conversation--plan-statuses statuses)
  (omnigent-conversation--render-pending-inputs)
  (omnigent-conversation--journal-done))

(defun omnigent-conversation--journal-done ()
  "End the journal load, and start another if an event arrived during it."
  (setq omnigent-conversation--journal-loading nil)
  (when omnigent-conversation--journal-again
    (omnigent-conversation--journal-load)))

(defun omnigent-conversation--journal-item (item)
  "Apply the journal marker ITEM from the session stream.
Apply a plan task status to its step.  Load the journal again after a
plan change.  Ignore other items and the harness's own task markers."
  (let* ((item (omnigent-transport--output-item item))
         (data (alist-get 'data item))
         (item
          (if (listp data)
              (append item data)
            item))
         (event (alist-get 'event_type item))
         (resource (alist-get 'resource item)))
    (when (and (equal (alist-get 'type item) "resource_event")
               (equal (alist-get 'resource_type item) "journal"))
      (pcase event
        ("session.journal.plan" (omnigent-conversation--journal-load))
        ("session.journal.task"
         (let ((step (alist-get 'resource_id item)))
           (when (and (not (eq (alist-get 'native resource) t))
                      (stringp step)
                      (stringp (alist-get 'status resource)))
             (unless omnigent-conversation--plan-statuses
               (setq omnigent-conversation--plan-statuses
                     (make-hash-table :test 'equal)))
             (puthash
              step
              `((status . ,(alist-get 'status resource))
                (text . ,(alist-get 'text resource)))
              omnigent-conversation--plan-statuses)
             ;; The load in flight may predate this status.
             (when omnigent-conversation--journal-loading
               (setq omnigent-conversation--journal-again t)))))))))

(defun omnigent-conversation--plan-progress ()
  "Return the plan steps with their states, in plan order.
Each element is an alist with `id', `name', `state' and `body'.  A step
without a status is pending."
  (mapcar
   (lambda (step)
     (let* ((status
             (and omnigent-conversation--plan-statuses
                  (gethash
                   (alist-get 'id step)
                   omnigent-conversation--plan-statuses)))
            (text (alist-get 'text status))
            (goal (alist-get 'goal step)))
       `((id . ,(alist-get 'id step))
         (name . ,(or (alist-get 'name step) (alist-get 'id step)))
         (state . ,(or (alist-get 'status status) "pending"))
         (body
          .
          ,(string-join (seq-filter
                         (lambda (part)
                           (and (stringp part)
                                (not (string-empty-p part))))
                         (list text goal))
                        "\n\n")))))
   omnigent-conversation--plan-steps))

(defun omnigent-conversation--todo-progress ()
  "Return the harness's own to-do items with their states, in order.
Each element is an alist with `name' and `state'.  An item in progress
shows its `activeForm' as its name."
  (mapcar
   (lambda (todo)
     (let ((status (alist-get 'status todo))
           (active (alist-get 'activeForm todo)))
       `((name
          .
          ,(if (and (equal status "in_progress")
                    (stringp active)
                    (not (string-empty-p active)))
               active
             (or (alist-get 'content todo) "")))
         (state
          .
          ,(pcase status
             ("completed" "done")
             ("in_progress" "started")
             (_ "pending"))))))
   omnigent-conversation--todos))

(defun omnigent-conversation--steps-shown-p (steps)
  "Return non-nil when STEPS include one that is not done."
  (seq-some
   (lambda (step)
     (not (equal (alist-get 'state step) "done")))
   steps))

(defun omnigent-conversation--steps-busy-p (steps)
  "Return non-nil when one of STEPS is started during a running turn."
  (and (omnigent-conversation--busy-p)
       (seq-some
        (lambda (step)
          (equal (alist-get 'state step) "started"))
        steps)))

(defun omnigent-conversation--steps-render (id label steps folds)
  "Insert the status block ID for STEPS with heading LABEL at point.
Show nothing when no step remains to be done.  FOLDS non-nil shows each
step as a fold that opens to show its body.  Return non-nil when the
block shows."
  (when (omnigent-conversation--steps-shown-p steps)
    (let* ((count
            (lambda (state)
              (seq-count
               (lambda (step)
                 (equal (alist-get 'state step) state))
               steps)))
           (done (funcall count "done"))
           (waiting (funcall count "needs_input"))
           (failed (funcall count "failed"))
           (open (gethash id omnigent-conversation--folds))
           (start (point)))
      (omnigent-conversation--status-fold
       id
       (concat
        (format "%s: %d/%d done" label done (length steps))
        (if (> waiting 0)
            (format ", %d needs input" waiting)
          "")
        (if (> failed 0)
            (format ", %d failed" failed)
          ""))
       nil
       (cond
        ((> failed 0)
         'omnigent-status-failed)
        ((> waiting 0)
         'omnigent-status-attention)))
      ;; As in the background block, insert the steps only while the
      ;; block is open, so no invisible text precedes the composer.
      (dolist (step (and open steps))
        (let* ((begin (point))
               (state (alist-get 'state step))
               (face
                (pcase state
                  ("failed" 'omnigent-status-failed)
                  ("needs_input" 'omnigent-status-attention)
                  (_ 'omnigent-default)))
               (indicator
                (pcase state
                  ("started" omnigent-indicator-running)
                  ("done" omnigent-indicator-success)
                  ("failed" omnigent-indicator-error)
                  ("needs_input" omnigent-indicator-warning)
                  (_ omnigent-indicator-pending)))
               (name
                (truncate-string-to-width
                 (replace-regexp-in-string
                  "\n" " " (alist-get 'name step))
                 80
                 nil nil "…"))
               (heading (propertize name 'face face)))
          (if folds
              (progn
                (omnigent-conversation--fold
                 (format "%s%s" id (alist-get 'id step))
                 heading
                 (alist-get 'body step)
                 nil
                 t
                 indicator)
                (add-text-properties
                 begin (point)
                 '(line-prefix "     " wrap-prefix "     "))
                (put-text-property
                 begin (1+ begin) 'line-prefix "    "))
            (omnigent-indicator-insert indicator face)
            (insert " " heading "\n\n")
            (add-text-properties
             begin (point)
             '(line-prefix "    " wrap-prefix "    ")))))
      (add-text-properties
       start (point)
       `(read-only
         t rear-nonsticky t omnigent-conversation-block ,id))
      t)))

(defun omnigent-conversation--status-overlay (id start)
  "Move the spinner overlay of status block ID to START."
  (let ((overlay
         (alist-get id omnigent-conversation--status-overlays
                    nil
                    nil
                    #'equal)))
    (if (overlayp overlay)
        (move-overlay overlay start (1+ start))
      (setf (alist-get id omnigent-conversation--status-overlays
                       nil
                       nil
                       #'equal)
            (make-overlay start (1+ start))))))

(defun omnigent-conversation--status-busy-p (id)
  "Return non-nil when status block ID should show its spinner."
  (pcase id
    ("goal:"
     (and (omnigent-conversation--busy-p)
          (equal
           (alist-get 'status omnigent-conversation--goal) "active")))
    ("plan:"
     (omnigent-conversation--steps-busy-p
      (omnigent-conversation--plan-progress)))
    ("tasks:"
     (omnigent-conversation--steps-busy-p
      (omnigent-conversation--todo-progress)))
    ("watch:" omnigent-conversation--watchers)
    ("background:" (omnigent-conversation--background-running-p))
    ("compaction:" omnigent-conversation--compacting)
    ("sandbox:" (omnigent-conversation--sandbox-animating-p))
    ("reconnect:" (and omnigent-conversation--reconnecting-send t))))

(defun omnigent-conversation--status-line (id text &optional face)
  "Insert the status block ID with TEXT and no fold at point.
Start TEXT where a fold heading starts.  Show it in FACE, or in the
shadow face when FACE is nil."
  (let ((start (point)))
    (insert
     "  " (propertize text 'face (or face 'omnigent-shadow)) "\n\n")
    ;; Line up continuation lines, such as multi-line instructions from
    ;; the server, with the text of the first line.
    (add-text-properties
     start (point)
     `(line-prefix
       "    "
       wrap-prefix
       "    "
       read-only
       t
       rear-nonsticky
       t
       omnigent-conversation-block
       ,id))
    (put-text-property start (1+ start) 'line-prefix "  ")))

(defun omnigent-conversation--status-spinners ()
  "Match each active status indicator to its heading text after the fold marker."
  (dolist (entry omnigent-conversation--status-overlays)
    (let ((overlay (cdr entry)))
      (omnigent-indicator-put
       overlay 'line-prefix
       (and (not omnigent-conversation--invalid)
            (omnigent-conversation--status-busy-p (car entry))
            omnigent-indicator-running)
       (get-text-property (+ 2 (overlay-start overlay)) 'face) " ")))
  (omnigent-indicators-refresh))

(defun omnigent-conversation--status-blocks-render
    (block block-offset position)
  "Insert the status section at point, one block for each active state.
When point was BLOCK-OFFSET characters into BLOCK before the render, move
the POSITION marker to the same place in the new block.  Move each
block's spinner overlay to its heading and delete the overlays of
hidden blocks."
  (let (shown)
    (when (and omnigent-conversation--goal
               (omnigent-conversation--goal-supported-p))
      (let ((begin (point)))
        (omnigent-conversation--status-fold
         "goal:"
         (concat
          "Goal: " (alist-get 'status omnigent-conversation--goal))
         (alist-get 'objective omnigent-conversation--goal))
        (omnigent-conversation--status-overlay "goal:" begin)
        (push "goal:" shown)
        (when (equal block "goal:")
          (set-marker
           position (min (+ begin block-offset) (1- (point)))))))
    (pcase-dolist (`(,id ,label ,steps ,folds)
                   (list
                    (list
                     "plan:"
                     "Plan"
                     (omnigent-conversation--plan-progress)
                     t)
                    (list
                     "tasks:"
                     "Tasks"
                     (omnigent-conversation--todo-progress)
                     nil)))
      (let ((begin (point)))
        (when (omnigent-conversation--steps-render
               id label steps folds)
          (omnigent-conversation--status-overlay id begin)
          (push id shown)
          ;; Keep point on the block when a fold in it opens or closes.
          (when (equal block id)
            (set-marker
             position (min (+ begin block-offset) (1- (point))))))))
    (let ((begin (point)))
      (when (omnigent-conversation--background-render)
        (omnigent-conversation--status-overlay "background:" begin)
        (push "background:" shown)
        (when (equal block "background:")
          (set-marker
           position (min (+ begin block-offset) (1- (point)))))))
    (let ((begin (point)))
      (when (omnigent-conversation--watch-render)
        (omnigent-conversation--status-overlay "watch:" begin)
        (push "watch:" shown)
        (when (equal block "watch:")
          (set-marker
           position (min (+ begin block-offset) (1- (point)))))))
    (when omnigent-conversation--reminders
      (let ((begin (point)))
        (omnigent-conversation--reminders-render)
        (omnigent-conversation--status-overlay "reminders:" begin)
        (push "reminders:" shown)
        (when (equal block "reminders:")
          (set-marker
           position (min (+ begin block-offset) (1- (point)))))))
    (pcase-dolist (`(,id . ,line)
                   (list
                    (cons
                     "compaction:"
                     (and omnigent-conversation--compacting
                          (list "Compacting conversation")))
                    (cons
                     "sandbox:"
                     (omnigent-conversation--sandbox-block))
                    (cons
                     "reconnect:"
                     (and omnigent-conversation--reconnecting-send
                          (list "Reconnecting session")))))
      (when line
        (let ((begin (point)))
          (omnigent-conversation--status-line id (car line)
                                              (cdr line))
          (omnigent-conversation--status-overlay id begin)
          (push id shown)
          (when (equal block id)
            (set-marker
             position (min (+ begin block-offset) (1- (point))))))))
    (dolist (entry omnigent-conversation--status-overlays)
      (unless (member (car entry) shown)
        (delete-overlay (cdr entry))))
    (setq omnigent-conversation--status-overlays
          (seq-filter
           (lambda (entry) (member (car entry) shown))
           omnigent-conversation--status-overlays))
    (omnigent-conversation--status-spinners)))

(defun omnigent-conversation--pending-fold-p (id)
  "Return non-nil when fold ID belongs to a status block above the composer."
  (or (member id '("goal:" "watch:" "tasks:"))
      (and (stringp id)
           (or (string-prefix-p "background:" id)
               (string-prefix-p "reminders:" id)
               (string-prefix-p "plan:" id)))))

(defun omnigent-conversation--status-fold
    (id heading body &optional face)
  "Insert a read-only fold with ID, HEADING and BODY above the composer.
Show HEADING in FACE, or in the shadow face when FACE is nil."
  (let ((start (point)))
    (omnigent-conversation--fold
     id
     (propertize heading 'face (or face 'omnigent-shadow)) body)
    (add-text-properties
     start (point)
     `(line-prefix
       "   "
       wrap-prefix
       "   "
       read-only
       t
       rear-nonsticky
       t
       omnigent-conversation-block
       ,id))
    (put-text-property start (1+ start) 'line-prefix "  ")))

(defun omnigent-conversation--reminders-render ()
  "Insert one status fold with a nested prompt for each reminder."
  (let ((count (length omnigent-conversation--reminders)))
    (omnigent-conversation--status-fold
     "reminders:"
     (format "%d Reminder%s"
             count
             (if (= count 1)
                 ""
               "s"))
     nil))
  (when (gethash "reminders:" omnigent-conversation--folds)
    (dolist (task omnigent-conversation--reminders)
      (let ((begin (point)))
        (omnigent-conversation--fold
         (concat "reminders:" (alist-get 'id task))
         (concat
          (format-time-string
           "%Y-%m-%d %H:%M  "
           (date-to-time (alist-get 'next_run_at task)))
          (string-remove-prefix "Reminder: " (alist-get 'name task)))
         (alist-get 'prompt task))
        (add-text-properties
         begin (point)
         '(line-prefix
           "     "
           wrap-prefix
           "     "
           read-only
           t
           rear-nonsticky
           t
           omnigent-conversation-block
           "reminders:"))
        (put-text-property begin (1+ begin) 'line-prefix "    ")))))

(defun omnigent-conversation--watch-result (watchers call output)
  "Apply the result OUTPUT of watcher CALL to WATCHERS."
  (let* ((result
          (car
           (omnigent-conversation--tool-result-objects
            (omnigent-conversation--tool-output output))))
         (id (alist-get 'watch_id result))
         (status (alist-get 'status result)))
    (when (and (stringp id)
               (string-match-p "\\`watch_[a-zA-Z0-9_-]+\\'" id)
               (not
                (omnigent-conversation--tool-output-failed-p output)))
      (cond
       ((and (equal (alist-get 'name call) "sys_watch_set")
             (equal status "watching"))
        (setf (alist-get id watchers nil nil #'equal)
              (cons
               (eq (alist-get 'repeat result) t)
               (or (alist-get 'note result)
                   (alist-get
                    'command
                    (omnigent-conversation--tool-arguments call))))))
       ((and (equal (alist-get 'name call) "sys_watch_cancel")
             (member status '("cancelled" "not_found")))
        (setq watchers (assoc-delete-all id watchers)))))
    watchers))

(defun omnigent-conversation--watch-render ()
  "Insert the watcher heading and its open rows at point."
  (when-let* ((watchers
               (and (not omnigent-conversation--invalid)
                    omnigent-conversation--watchers)))
    (let ((count (length watchers)))
      (omnigent-conversation--status-fold
       "watch:"
       (format "Watch %d background process%s"
               count
               (if (= count 1)
                   ""
                 "es"))
       nil))
    (when (gethash "watch:" omnigent-conversation--folds)
      (pcase-dolist (`(,id ,_repeat . ,label) watchers)
        (let ((start (point)))
          (insert "    " id)
          (when (and (stringp label) (not (string-empty-p label)))
            (insert "  " (string-clean-whitespace label)))
          (add-text-properties
           start (point)
           (list
            'keymap
            omnigent-conversation-watch-map
            'omnigent-watch-id
            id
            'help-echo
            "C-c C-k: ask the agent to cancel this watcher"))
          (insert "\n\n")
          (add-text-properties
           start (point)
           '(read-only
             t
             rear-nonsticky
             t
             omnigent-conversation-block
             "watch:")))))
    t))

(defun omnigent-conversation--background-render ()
  "Insert the background process block at point.
Show nothing when no background process runs.  Format the block like a
tool group: a fold for the process count, and a nested fold for each
process with its status and description.  A process fold opens to show
its command.  Return non-nil when the block shows."
  (when (omnigent-conversation--background-running-p)
    (let* ((count omnigent-conversation--background-count)
           (open (gethash "background:" omnigent-conversation--folds))
           (start (point))
           (index 0))
      (omnigent-conversation--status-fold
       "background:"
       (format "%d background process%s"
               count
               (if (= count 1)
                   ""
                 "es"))
       nil)
      ;; Insert the processes only while the block is open.  Hidden
      ;; processes would end the block with invisible text, and the
      ;; composer line would take the line prefix of that text.
      (dolist (task
               (and open omnigent-conversation--background-tasks))
        (let* ((begin (point))
               (status (alist-get 'status task))
               (command
                (and (stringp (alist-get 'command task))
                     (string-trim (alist-get 'command task))))
               (description
                (and (stringp (alist-get 'description task))
                     (string-trim (alist-get 'description task))))
               (label
                (cond
                 ((and description (not (string-empty-p description)))
                  description)
                 ((and command (not (string-empty-p command)))
                  command)
                 (t
                  "Background process"))))
          (omnigent-conversation--fold (format "background:%s"
                                               (or (alist-get
                                                    'id task)
                                                   index))
                                       (propertize
                                        (truncate-string-to-width
                                         (replace-regexp-in-string
                                          "\n" " " label)
                                         80
                                         nil nil "…")
                                        'face
                                        (if (member
                                             status
                                             '("failed"
                                               "error"
                                               "killed"))
                                            'omnigent-status-failed
                                          'omnigent-default))
                                       (or command "")
                                       nil nil
                                       (pcase status
                                         ((or "running" 'nil)
                                          omnigent-indicator-running)
                                         ((or "failed"
                                              "error"
                                              "killed")
                                          omnigent-indicator-error)
                                         ((or "completed"
                                              "done"
                                              "exited")
                                          omnigent-indicator-success)
                                         (_ (format "[%s]" status))))
          (add-text-properties
           begin (point)
           '(line-prefix "     " wrap-prefix "     "))
          (put-text-property begin (1+ begin) 'line-prefix "    ")
          (setq index (1+ index))))
      (add-text-properties
       start (point)
       '(read-only
         t
         rear-nonsticky
         t
         omnigent-conversation-block
         "background:"))
      t)))

(defun omnigent-conversation--busy-p ()
  "Return non-nil while the conversation has a response or is running."
  (and (not omnigent-conversation--invalid)
       (or omnigent-conversation--response-id
           (member
            omnigent-conversation--status '("running" "waiting")))))

(defvar-local omnigent-conversation--status-state nil
  "Session state that the status section last showed.
It holds the reconnecting send, the sandbox status and compaction.")

(defun omnigent-conversation--busy-update ()
  "Update busy indicators and refresh this session tree at turn end.
Render the status section again when the session state it shows changed."
  (let ((busy (omnigent-conversation--busy-p))
        (was-busy omnigent-conversation--was-busy)
        (state
         (list
          (and omnigent-conversation--reconnecting-send t)
          omnigent-conversation--sandbox-status
          omnigent-conversation--compacting)))
    (setq omnigent-conversation--was-busy busy)
    (unless (equal state omnigent-conversation--status-state)
      (setq omnigent-conversation--status-state state)
      (omnigent-conversation--render-pending-inputs))
    (when (overlayp omnigent-conversation--busy-overlay)
      (omnigent-indicator-put
       omnigent-conversation--busy-overlay 'before-string
       (if busy
           omnigent-indicator-running
         " ")
       'omnigent-conversation-prompt))
    (omnigent-conversation--status-spinners)
    (when (and was-busy
               (not busy)
               (not omnigent-conversation--invalid)
               (get-buffer "*omnigent-sessions*"))
      (omnigent-sessions-refresh-after-turn
       omnigent-conversation-session-id))))

(defun omnigent-conversation--busy-stop ()
  "Cancel pending transcript updates when the conversation closes."
  (when (timerp omnigent-conversation--transcript-timer)
    (cancel-timer omnigent-conversation--transcript-timer)
    (setq omnigent-conversation--transcript-timer nil)))

(defun omnigent-conversation-setup ()
  "Initialize transcript, request and composer boundaries for this session."
  (setq
   omnigent-conversation--blocks (make-hash-table :test 'equal)
   omnigent-conversation--folds (make-hash-table :test 'equal)
   omnigent-conversation--field-errors (make-hash-table :test 'equal))
  (add-to-invisibility-spec 'omnigent-conversation-fold)
  (add-to-invisibility-spec 'markdown-markup)
  (add-function :around (local 'filter-buffer-substring-function)
                #'omnigent-conversation--filter-copy)
  (setq-local font-lock-defaults '(nil t))
  (font-lock-mode 1)
  (setq-local font-lock-fontify-region-function
              #'omnigent-conversation--markdown-fontify)
  (add-hook 'after-change-functions
            #'omnigent-conversation--markdown-composer-changed
            nil
            t)
  (let ((inhibit-read-only t))
    (goto-char (point-min))
    (setq
     omnigent-conversation--request-start (copy-marker (point) t)
     omnigent-conversation--pending-start (copy-marker (point) t)
     omnigent-conversation--composer-label (copy-marker (point) t))
    (insert
     (propertize "> "
                 'face
                 'omnigent-conversation-prompt
                 'font-lock-face
                 'omnigent-conversation-prompt
                 'read-only
                 t
                 'field
                 'prompt
                 'rear-nonsticky
                 t))
    (set-marker omnigent-conversation--request-start (point-min))
    (set-marker omnigent-conversation--pending-start (point-min))
    (set-marker omnigent-conversation--composer-label (point-min))
    (set-marker omnigent-conversation--prompt-start (point))
    (set-marker-insertion-type
     omnigent-conversation--prompt-start nil))
  (setq omnigent-conversation--busy-overlay
        (make-overlay
         omnigent-conversation--composer-label
         omnigent-conversation--composer-label))
  (omnigent-conversation--busy-update)
  (add-hook 'kill-buffer-hook #'omnigent-conversation--busy-stop
            nil
            t)
  (add-hook 'omnigent-conversation-change-hook
            #'omnigent-conversation--busy-update
            t
            t)
  (omnigent-conversation--header-line)
  (add-hook 'omnigent-conversation-change-hook
            #'omnigent-conversation--header-line
            nil
            t)
  (add-hook 'omnigent-conversation-change-hook
            #'omnigent-conversation--tab-line
            nil
            t)
  (add-hook 'omnigent-conversation-change-hook
            #'omnigent-conversation--transcript
            nil
            t)
  (add-hook 'omnigent-conversation-change-hook
            #'omnigent-conversation--render-pending-inputs
            nil
            t)
  (add-hook 'omnigent-conversation-elicitation-change-hook
            #'omnigent-conversation--requests
            nil
            t)
  (add-hook 'omnigent-conversation-event-hook
            #'omnigent-conversation--render-event
            nil
            t)
  (add-hook
   'after-change-functions #'omnigent-conversation--composer-indent
   nil t)
  (omnigent-conversation--transcript)
  (omnigent-conversation--requests)
  (omnigent-conversation--render-pending-inputs)
  (goto-char (point-max)))

;;; Inline request widgets

(defun omnigent-conversation--style-request (id start end)
  "Apply request ID and indentation from START to END."
  (with-silent-modifications
    (add-text-properties
     start end
     (list
      'omnigent-conversation-request-id
      id
      'line-prefix
      "   "
      'wrap-prefix
      "   "
      'rear-nonsticky
      t))))

(defun omnigent-conversation--field-notify (widget &rest _ignored)
  "Store WIDGET's edited value in request state, not in transcript state."
  (let* ((id (widget-get widget :request-id))
         (key (widget-get widget :field-name))
         (type (widget-get widget :field-type))
         (value (widget-value widget))
         (draft (omnigent-conversation-elicitation-draft id)))
    (when (and
           (member type '("integer" "number"))
           (stringp value)
           (string-match-p
            (if (equal type "integer")
                "\\`[-+]?[0-9]+\\'"
              "\\`[-+]?[0-9]*\\.?[0-9]+\\(?:[eE][-+]?[0-9]+\\)?\\'")
            value))
      (setq value (string-to-number value)))
    (when (equal type "multi")
      (setq value (vconcat value)))
    (if (or (eq value :unanswered)
            (and (equal value "")
                 (eq (widget-type widget) 'editable-field)
                 (not (widget-get widget :required))))
        (remhash key draft)
      (puthash key value draft))
    ;; Emacs replaces the button text when a selection changes.
    (when (member type '("single" "multi"))
      (omnigent-conversation--style-request
       id (widget-get widget :from) (widget-get widget :to)))
    ;; Editing must not rebuild the form that owns the current widget.
    (let ((omnigent-conversation-elicitation-change-hook nil))
      (omnigent-conversation-elicitation-set-draft id draft))))

(defun omnigent-conversation--secret (widget &rest _ignored)
  "Read WIDGET's secret into request state without inserting it in this buffer."
  (let* ((id (widget-get widget :request-id))
         (key (widget-get widget :field-name))
         (draft (omnigent-conversation-elicitation-draft id))
         (value (read-passwd (format "%s: " key))))
    (puthash key value draft)
    (omnigent-conversation-elicitation-set-draft id draft)))

(defun omnigent-conversation--field
    (id key label type value choices required secret)
  "Insert ID's KEY field with LABEL, TYPE and VALUE.
CHOICES is a widget choice list; REQUIRED and SECRET control input handling."
  (insert
   label
   (if (equal type "single")
       "\n"
     ": "))
  (let* ((widget
          (if secret
              (widget-create 'push-button
                             :request-id id
                             :field-name key
                             :notify #'omnigent-conversation--secret
                             (if (eq value :unanswered)
                                 "Set secret"
                               "Change secret (set)"))
            (apply #'widget-create
                   (if choices
                       (pcase type
                         ("multi" 'checklist)
                         ("single" 'radio-button-choice)
                         (_ 'menu-choice))
                     'editable-field)
                   :request-id id
                   :field-name key
                   :field-type type
                   :required required
                   :notify #'omnigent-conversation--field-notify
                   :value
                   (cond
                    ((equal type "multi")
                     (append value nil))
                    (choices
                     value)
                    ((eq value :unanswered)
                     "")
                    (t
                     (format "%s" value)))
                   (if choices
                       choices
                     '(:size 32)))))
         (errors
          (mapconcat #'cdr
                     (cl-remove-if-not
                      (lambda (entry) (equal key (car entry)))
                      (gethash
                       id omnigent-conversation--field-errors))
                     "; ")))
    (push widget omnigent-conversation--widgets)
    (unless (string-empty-p errors)
      (insert
       (propertize (concat "  " errors)
                   'face
                   'omnigent-status-failed)))
    (insert "\n")))

(defun omnigent-conversation--schema-fields (id params)
  "Insert widgets for ID's requested schema in PARAMS."
  (let* ((schema (alist-get 'requestedSchema params))
         (required (append (alist-get 'required schema) nil))
         (draft (omnigent-conversation-elicitation-draft id)))
    (dolist (property (alist-get 'properties schema))
      (let* ((key (symbol-name (car property)))
             (spec (cdr property))
             (type (alist-get 'type spec))
             (types
              (if (vectorp type)
                  (append type nil)
                (list type)))
             (kind (car (remove "null" types)))
             (multi (equal kind "array"))
             (options
              (omnigent-conversation--schema-choices
               (if multi
                   (alist-get 'items spec)
                 spec)))
             (enum options)
             (choices
              (cond
               (options
                (mapcar
                 (lambda (option)
                   `(const :tag ,(cdr option) ,(car option)))
                 options))
               ((equal kind "boolean")
                '((const :tag "Yes" t)
                  (const :tag "No" :json-false))))))
        (when (and (member "null" types) (not enum))
          (setq choices
                (append
                 choices '((const :tag "null" :null))
                 (unless choices
                   `((editable-field :tag "Value" ""))))))
        (when (and choices (not multi))
          (push '(const :tag "Unanswered" :unanswered) choices))
        (omnigent-conversation--field
         id key (or (alist-get 'title spec) key)
         (if multi
             "multi"
           kind)
         (gethash key draft
                  (if multi
                      []
                    :unanswered))
         choices (member key required)
         (or (eq (alist-get 'secret spec) t)
             (equal (alist-get 'format spec) "password")))
        (when (alist-get 'description spec)
          (insert (alist-get 'description spec) "\n"))))))

(defun omnigent-conversation--question-fields (id)
  "Insert structured question widgets for elicitation ID."
  (let ((draft (omnigent-conversation-elicitation-draft id)))
    (dolist (question
             (omnigent-conversation-elicitation-questions id))
      (let* ((key (omnigent-conversation--question-key question))
             (input (alist-get 'textInput question))
             (multi (eq (alist-get 'multiSelect question) t))
             (options
              (mapcar
               (lambda (option)
                 `(const
                   :tag
                   ,(alist-get 'label option)
                   ,(alist-get 'label option)))
               (append (alist-get 'options question) nil))))
        (unless (or input
                    (eq (alist-get 'isOther question) :json-false))
          (setq options
                (append
                 options
                 '((editable-field
                    :tag "Other"
                    :format
                    "%t: %v"
                    "")))))
        (omnigent-conversation--field
         id key (or (alist-get 'question question) key)
         (cond
          (input
           "string")
          (multi
           "multi")
          (t
           "single"))
         (gethash key draft
                  (if multi
                      []
                    :unanswered))
         (unless input
           options)
         t (eq (alist-get 'isSecret question) t))))))

(defun omnigent-conversation--submit-widget (widget &rest _ignored)
  "Validate and submit the response selected by WIDGET."
  (let* ((id (widget-get widget :request-id))
         (action (widget-get widget :response-action))
         (choice (widget-get widget :approval-choice))
         (errors
          (and (eq action 'accept)
               (not choice)
               (omnigent-conversation-elicitation-validate id))))
    (puthash id errors omnigent-conversation--field-errors)
    (if errors
        (progn
          (omnigent-conversation--requests)
          (when-let* ((field
                       (cl-find-if
                        (lambda (candidate)
                          (and (equal
                                id
                                (widget-get candidate :request-id))
                               (assoc
                                (widget-get
                                 candidate
                                 :field-name)
                                errors)))
                        (reverse omnigent-conversation--widgets))))
            (goto-char (widget-get field :from))))
      (omnigent-conversation-elicitation-submit
       id
       action
       (apply-partially #'omnigent--action-result "Answer" id)
       choice))))

(defconst omnigent-conversation--approval-grant-keys
  '(networkApprovalContext additionalPermissions environmentId)
  "Keys of a native `tool_input' that describe what approving grants.")

(defun omnigent-conversation--approval-json (value)
  "Return VALUE as indented JSON text."
  (with-temp-buffer
    (insert (json-encode value))
    (let ((json-encoding-default-indentation "  "))
      (json-pretty-print (point-min) (point-max)))
    (buffer-string)))

(defun omnigent-conversation--approval-code (value)
  "Return VALUE as inline Markdown code, or as JSON when it is not a string."
  (let* ((text
          (if (stringp value)
              value
            (json-encode value)))
         (fence "`"))
    (while (string-search fence text)
      (setq fence (concat fence "`")))
    (concat fence text fence)))

(defun omnigent-conversation--approval-grants (tool-input)
  "Return Markdown list lines for the grants that TOOL-INPUT requests."
  (let ((network (alist-get 'networkApprovalContext tool-input))
        (permissions (alist-get 'additionalPermissions tool-input))
        (environment (alist-get 'environmentId tool-input))
        lines)
    (when network
      (let ((host (and (listp network) (alist-get 'host network)))
            (protocol
             (and (listp network) (alist-get 'protocol network))))
        (push (concat
               "- Network host: "
               (omnigent-conversation--approval-code
                (if (stringp host)
                    (concat
                     (if (stringp protocol)
                         (concat protocol "://")
                       "")
                     host)
                  network)))
              lines)))
    (dolist (entry (and (listp permissions) permissions))
      (let ((value (cdr entry)))
        (pcase (car entry)
          ('fileSystem
           (dolist (access (and (listp value) value))
             (let ((paths (cdr access)))
               (dolist (path
                        (if (vectorp paths)
                            (append paths nil)
                          (list paths)))
                 (push (concat
                        "- File system "
                        (symbol-name (car access))
                        ": "
                        (omnigent-conversation--approval-code path))
                       lines)))))
          ('network
           (let ((enabled (and (listp value) (assq 'enabled value))))
             (push (if enabled
                       (concat
                        "- Network: "
                        (if (eq (cdr enabled) t)
                            "enabled"
                          "disabled"))
                     (concat
                      "- Network: "
                      (omnigent-conversation--approval-code value)))
                   lines)))
          (key
           (push (concat
                  "- " (symbol-name key) ": "
                  (omnigent-conversation--approval-code value))
                 lines)))))
    (when environment
      (push (concat
             "- Environment: "
             (omnigent-conversation--approval-code environment))
            lines))
    (nreverse lines)))

(defun omnigent-conversation--approval-input (tool-input shown)
  "Return TOOL-INPUT without its SHOWN keys and grant context."
  (let (rest)
    (dolist (entry (and (listp tool-input) tool-input))
      (unless (or (memq (car entry) shown)
                  (memq
                   (car entry)
                   omnigent-conversation--approval-grant-keys)
                  (and (eq (car entry) 'kind)
                       (equal (cdr entry) "command")))
        (push entry rest)))
    (nreverse rest)))

(defun omnigent-conversation--approval-diff-lines (prefix text)
  "Return the lines of TEXT, each starting with PREFIX."
  (mapcar
   (lambda (line) (concat prefix line))
   (split-string (string-remove-suffix "\n" text) "\n")))

(defun omnigent-conversation--approval-file-edit (file-edit)
  "Return (PATH . DIFF) for the Claude FILE-EDIT, or nil when unknown."
  (let* ((input (alist-get 'tool_input file-edit))
         (path
          (or (alist-get 'file_path input)
              (alist-get 'notebook_path input)))
         (pair
          (lambda (edit)
            (let ((old (alist-get 'old_string edit))
                  (new (alist-get 'new_string edit)))
              (when (and (stringp old) (stringp new))
                (append
                 (omnigent-conversation--approval-diff-lines "-" old)
                 (omnigent-conversation--approval-diff-lines
                  "+" new))))))
         (lines
          (cond
           ((vectorp (alist-get 'edits input))
            (let (hunks)
              (mapc
               (lambda (edit)
                 (when-let* ((hunk (funcall pair edit)))
                   (push hunk hunks)))
               (alist-get 'edits input))
              (when hunks
                (apply #'append
                       (car (last hunks))
                       (mapcar
                        (lambda (hunk) (cons "@@ @@" hunk))
                        (cdr (reverse hunks)))))))
           ((alist-get 'old_string input)
            (funcall pair input))
           ((stringp (alist-get 'content input))
            (omnigent-conversation--approval-diff-lines
             "+" (alist-get 'content input)))
           ((stringp (alist-get 'new_source input))
            (omnigent-conversation--approval-diff-lines
             "+" (alist-get 'new_source input))))))
    (when lines
      (cons path (mapconcat #'identity lines "\n")))))

(defun omnigent-conversation--request (request)
  "Insert one temporary REQUEST and its response widgets."
  (let* ((id (alist-get 'elicitation_id request))
         (params (alist-get 'params request))
         (url (alist-get 'url params))
         (external (and url (not (string-prefix-p "/approve/" url))))
         (consent
          (and external
               (omnigent-conversation-mcp-url-consent-p params)))
         (questions (omnigent-conversation-elicitation-questions id))
         (approval
          (and (not external)
               (not questions)
               (not (alist-get 'requestedSchema params))
               (or url (alist-get 'policy_name params))))
         (choices
          (and approval
               (omnigent-conversation--approval-choices params)))
         (target (alist-get 'target_session_id params))
         (plan (alist-get 'plan (alist-get 'exit_plan_mode params)))
         (tool-input (and approval (alist-get 'tool_input params)))
         (tool-input (and (listp tool-input) tool-input))
         (input-command (alist-get 'command tool-input))
         (input-command (and (stringp input-command) input-command))
         (file-edit
          (and approval
               (omnigent-conversation--approval-file-edit
                (alist-get 'file_edit params))))
         (command
          (and approval
               (or (alist-get 'command params) input-command)))
         (cwd (and approval (alist-get 'cwd params)))
         (reason
          (or (and approval (alist-get 'reason params))
              (unless (alist-get 'command params)
                (alist-get 'message params))))
         (description
          (let ((text (alist-get 'description tool-input)))
            (and (stringp text)
                 (not (string-empty-p text))
                 (not (equal text reason))
                 text)))
         (grants (omnigent-conversation--approval-grants tool-input))
         (input
          (omnigent-conversation--approval-input
           tool-input
           (append
            (and input-command '(command))
            (and (stringp (alist-get 'description tool-input))
                 '(description)))))
         (pending (omnigent-conversation-elicitation-submitting-p id))
         (start (point)))
    (insert
     (cond
      (approval
       "# Approval required\n\n")
      (consent
       "# Link request\n\n")
      (t
       "# Question\n\n")))
    (when (and target
               (not (equal target omnigent-conversation-session-id)))
      (insert "Subagent: " target "\n\n"))
    (when (and (stringp reason) (not (string-empty-p reason)))
      (insert
       "> " (replace-regexp-in-string "\n" "\n> " reason) "\n\n"))
    (when description
      (insert
       "> "
       (replace-regexp-in-string "\n" "\n> " description)
       "\n\n"))
    (when file-edit
      (when (stringp (car file-edit))
        (insert
         "> File: "
         (omnigent-conversation--approval-code (car file-edit))
         "\n\n"))
      (insert
       (omnigent-conversation--tool-code-block
        "diff" (cdr file-edit))
       "\n\n"))
    (when (and (stringp command) (not (string-empty-p command)))
      (let ((fence
             (make-string
              (1+ (apply #'max
                         2
                         (mapcar
                          #'length (split-string command "[^`]+" t))))
              ?`)))
        (insert fence "\n" command "\n" fence "\n\n")))
    (when (and (stringp cwd) (not (string-empty-p cwd)))
      (insert "> cwd: `" cwd "`\n\n"))
    (when input
      (insert
       "Input:\n\n"
       (omnigent-conversation--tool-code-block
        "json" (omnigent-conversation--approval-json input))
       "\n\n"))
    (when grants
      (insert
       "Grants requested:\n\n"
       (mapconcat #'identity grants "\n")
       "\n\n"))
    (when (stringp plan)
      (insert plan "\n\n"))
    (omnigent-conversation--markdown-apply start (point) t)
    (when consent
      (insert
       "Allowing the link gives consent to open it.  "
       "Complete authorization on the external page.\n\n"))
    (if (and external (not consent))
        (push (widget-create 'url-link :value url url)
              omnigent-conversation--widgets)
      (when consent
        (push (widget-create 'url-link :value url url)
              omnigent-conversation--widgets)
        (insert "\n\n"))
      (let ((fields-start (point)))
        (if questions
            (omnigent-conversation--question-fields id)
          (omnigent-conversation--schema-fields id params))
        (dolist (error
                 (gethash id omnigent-conversation--field-errors))
          (unless (car error)
            (insert
             (propertize (concat (cdr error) "\n")
                         'face
                         'omnigent-status-failed))))
        (when (> (point) fields-start)
          (insert "\n")))
      (dolist (entry
               (append
                (list
                 (list
                  'accept
                  (cond
                   (approval
                    "Approve")
                   (consent
                    "Allow link")
                   (t
                    "Submit"))))
                (mapcar
                 (lambda (choice)
                   (list 'accept (car choice) t))
                 choices)
                '((decline "Decline"))
                (when consent
                  '((cancel "Cancel")))))
        (let* ((label (nth 1 entry))
               (widget
                (widget-create
                 'push-button
                 :request-id id
                 :response-action (car entry)
                 :approval-choice (and (nth 2 entry) label)
                 :notify
                 #'omnigent-conversation--submit-widget
                 label)))
          (push widget omnigent-conversation--widgets)
          (when pending
            (widget-apply widget :deactivate)))
        (insert " "))
      (when pending
        (insert "Submitting...")))
    (insert "\n\n")
    (omnigent-conversation--style-request id start (point))))

(defun omnigent-conversation--widget-before-change (start end)
  "Apply widget edit protection to request fields between START and END only."
  (when (< start omnigent-conversation--prompt-start)
    (condition-case err
        (widget-before-change start end)
      (text-read-only
       (remove-hook 'post-command-hook #'widget-add-change t)
       (add-hook
        'post-command-hook #'omnigent-conversation--restore-edit-hooks
        nil t)
       (signal (car err) (cdr err))))))

(defun omnigent-conversation--restore-edit-hooks ()
  "Restore request-only widget hooks after a rejected edit or form setup."
  (remove-hook
   'post-command-hook #'omnigent-conversation--restore-edit-hooks
   t)
  (remove-hook 'before-change-functions #'widget-before-change t)
  (remove-hook 'after-change-functions #'widget-after-change t)
  (add-hook 'before-change-functions
            #'omnigent-conversation--widget-before-change
            nil
            t)
  (add-hook 'after-change-functions
            #'omnigent-conversation--widget-after-change
            nil
            t))

(defun omnigent-conversation--widget-after-change
    (start end old-length)
  "Notify request widgets of changes from START to END with OLD-LENGTH."
  (when (< start omnigent-conversation--pending-start)
    (widget-after-change start end old-length)))

(defun omnigent-conversation--requests ()
  "Refresh only temporary request blocks, keeping composer and transcript intact."
  (when (and omnigent-conversation--request-start
             (not omnigent-conversation--rendering))
    (let* ((omnigent-conversation--rendering t)
           (inhibit-read-only t)
           (buffer-undo-list t)
           (position (copy-marker (point) t))
           (field
            (cl-find-if
             (lambda (widget)
               (and (widget-get widget :field-name)
                    (<= (widget-get widget :from) (point))
                    (>= (widget-get widget :to) (point))))
             omnigent-conversation--widgets))
           (field-location
            (and field
                 (list
                  (widget-get field :request-id)
                  (widget-get field :field-name)
                  (- (point) (widget-get field :from)))))
           (start
            (marker-position omnigent-conversation--request-start)))
      (dolist (widget omnigent-conversation--widgets)
        ;; A previous refresh may have already deleted this widget.
        (when (marker-buffer (widget-get widget :from))
          (widget-delete widget)))
      (setq omnigent-conversation--widgets nil)
      (delete-region start omnigent-conversation--pending-start)
      (goto-char start)
      (dolist (request (omnigent-conversation-elicitations))
        (omnigent-conversation--request request))
      (set-marker omnigent-conversation--request-start start)
      (widget-setup)
      (when (or (omnigent-conversation--session-restricted-p)
                (and omnigent-conversation--invalid
                     (not
                      omnigent-conversation--stream-disconnected)))
        (dolist (widget omnigent-conversation--widgets)
          (widget-apply widget :deactivate)))
      (omnigent-conversation--restore-edit-hooks)
      (goto-char position)
      (when field-location
        (when-let* ((replacement
                     (cl-find-if
                      (lambda (widget)
                        (and (equal
                              (car field-location)
                              (widget-get widget :request-id))
                             (equal
                              (cadr field-location)
                              (widget-get widget :field-name))))
                      omnigent-conversation--widgets)))
          (goto-char
           (min (widget-get replacement :to)
                (+ (widget-get replacement :from)
                   (nth 2 field-location))))))
      (set-marker position nil))))

(add-hook
 'omnigent-conversation-mode-hook #'omnigent-conversation-setup)

(provide 'omnigent-conversation)
;;; omnigent-conversation.el ends here
