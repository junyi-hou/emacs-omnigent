;;; omnigent-buffers-test.el --- Frontend tests -*- lexical-binding: t; -*-

(require 'ert)
(require 'omnigent)

(ert-deftest omnigent-overview-side-chat ()
  "Request the side chat's own resources and retain usage on old servers."
  (with-temp-buffer
    (setq
     omnigent-conversation-session-id "side"
     omnigent-conversation-header-data
     '((side_chat_parent_id . "parent")
       (last_total_tokens . 12)
       (context_window . 100)))
    (let (requests
          result)
      (cl-letf (((symbol-function 'omnigent-transport--request)
                 (lambda (id method path callback &rest _)
                   (should (equal id "side"))
                   (should (equal method "GET"))
                   (should (string-prefix-p "/v1/sessions/side" path))
                   (push callback requests)))
                ((symbol-function 'message)
                 (lambda (&rest args)
                   (setq result (apply #'format args)))))
        (omnigent-session-overview)
        (should (= 4 (length requests)))
        (dolist (callback requests)
          (funcall callback 404 nil))
        (should (string-match-p "Context 12/100" result))
        (should (string-match-p "Changes unavailable" result))))))

(ert-deftest omnigent-overview-measurements ()
  "Keep estimates separate from measured totals and include untracked lines."
  (let ((text
         (omnigent--overview-text
          "s"
          '((total_cost_usd . 1.25)
            (usage_by_model
             (a (total_tokens . 10)) (b (total_tokens . 5))))
          '((measured
             (total_tokens . 40)
             (context_window . 100))
            (categories
             .
             [((kind . "history")
               (tokens . 41)
               (source . "estimated"))
              ((kind . "free") (tokens . 60) (source . "measured"))]))
          '((data
             .
             [((id . "s") (cost_usd . 1.25))
              ((id . "child") (estimated_cost_usd . 0.2))]))
          '((data
             .
             [((path . "a") (lines_added . 2) (lines_removed . 1))
              ((path . "b") (untracked_lines . 3))])))))
    (dolist (part
             '("Context 40/100"
               "history 41 (estimated)"
               "free 60"
               "15 tokens"
               "$1.2500"
               "child $0.2000 (estimated)"
               "2 files +5 -1"
               "b +3 -0"))
      (should (string-search part text)))))

(ert-deftest omnigent-session-age-uses-short-time-units ()
  "Show session ages from less than a minute to four weeks or more."
  (let* ((updated-at (encode-time 0 0 0 1 1 2025 t))
         (now (time-add updated-at (seconds-to-time (* 14 86400))))
         (timestamp
          (lambda (time)
            (format-time-string "%Y-%m-%dT%H:%M:%SZ" time t))))
    (cl-letf (((symbol-function 'current-time) (lambda () now)))
      (should
       (equal
        (omnigent--session-age (funcall timestamp updated-at)) "2w"))
      (should
       (equal
        (omnigent--session-age
         (funcall timestamp
                  (time-subtract now (seconds-to-time (* 3 86400)))))
        "3d"))
      (should
       (equal
        (omnigent--session-age
         (funcall timestamp
                  (time-subtract now (seconds-to-time (* 2 3600)))))
        "2hr"))
      (should
       (equal
        (omnigent--session-age
         (funcall timestamp (time-subtract now (seconds-to-time 59))))
        "<1m"))
      (should
       (equal
        (omnigent--session-age
         (funcall timestamp (time-subtract now (seconds-to-time 60))))
        "1m"))
      (should
       (equal
        (omnigent--session-age
         (funcall timestamp
                  (time-subtract now (seconds-to-time (* 4 604800)))))
        "4w+"))
      (should (equal (omnigent--session-age "invalid") "n/a")))))

(ert-deftest omnigent-selection-recovers-when-visible ()
  "Reconnect a dropped stream or refresh a stale snapshot when shown."
  (let ((omnigent-session--visiting nil)
        (omnigent-session--last-visits (make-hash-table :test 'equal))
        (omnigent--visible-conversations nil)
        (visibility t)
        (updates 10)
        calls)
    (save-window-excursion
      (with-temp-buffer
        (setq-local major-mode 'omnigent-conversation-mode)
        (setq-local omnigent-conversation-session-id "a")
        (setq-local omnigent-conversation--stream
                    (omnigent-transport--make-stream))
        (setq-local omnigent-conversation--workspace-context
                    '((updated_at . 10)))
        (setq-local omnigent-conversation--connected t)
        (set-window-buffer (selected-window) (current-buffer))
        (cl-letf (((symbol-function 'frame-visible-p)
                   (lambda (&optional _) visibility))
                  ((symbol-function 'omnigent-sessions--cached-row)
                   (lambda (_) `((updated_at . ,updates))))
                  ((symbol-function 'omnigent-session-render)
                   #'ignore)
                  ((symbol-function
                    'omnigent-transport-refresh-session-stream)
                   (lambda (_) (push 'refresh calls)))
                  ((symbol-function 'omnigent-conversation-reconnect)
                   (lambda () (push 'reconnect calls))))
          (omnigent--selection)
          (setq updates 11)
          (omnigent--selection)
          (should-not calls)
          (setq visibility 'icon)
          (omnigent--selection)
          (setq visibility t)
          (omnigent--selection)
          (should (equal calls '(refresh)))
          (setq
           omnigent-conversation--connected nil
           omnigent-conversation--stream-disconnected t)
          (let ((conversation (current-buffer)))
            (with-temp-buffer
              (set-window-buffer (selected-window) (current-buffer))
              (omnigent--selection)
              (set-window-buffer (selected-window) conversation)
              (omnigent--selection)))
          (omnigent--selection)
          (should (equal calls '(reconnect refresh))))))))

(ert-deftest omnigent-conversation-retries-visible-streams ()
  "Reconnect a closed stream while its buffer is visible or busy."
  (let ((omnigent-sessions-updates nil)
        (visibility t)
        predicate)
    (save-window-excursion
      (with-temp-buffer
        (setq-local major-mode 'omnigent-conversation-mode)
        (setq-local omnigent-conversation-session-id "a")
        (cl-letf (((symbol-function
                    'omnigent-transport-start-session-stream)
                   (lambda (&rest args)
                     (setq predicate (nth 7 args))
                     nil))
                  ((symbol-function 'frame-visible-p)
                   (lambda (&optional _) visibility)))
          (omnigent--conversation-connect)
          (should-not (funcall predicate))
          (set-window-buffer (selected-window) (current-buffer))
          (should (funcall predicate))
          (setq visibility 'icon)
          (should-not (funcall predicate))
          (setq-local omnigent-conversation--status "running")
          (should (funcall predicate)))))))

(ert-deftest omnigent-session-update-tracks-visible-revisits ()
  "Keep updates until the conversation is selected in a visible window."
  (let ((omnigent-session--visiting nil)
        (omnigent-session--last-visits (make-hash-table :test 'equal))
        (session
         (list '(id . "a") (cons 'updated_at "2026-01-01T00:00:01Z")))
        (now (date-to-time "2026-01-01T00:00:00Z"))
        (visibility t))
    (save-window-excursion
      (with-temp-buffer
        (setq-local major-mode 'omnigent-conversation-mode)
        (setq-local omnigent-conversation-session-id "a")
        (set-window-buffer (selected-window) (current-buffer))
        (cl-letf (((symbol-function 'frame-visible-p)
                   (lambda (&optional _) visibility))
                  ((symbol-function 'current-time) (lambda () now))
                  ((symbol-function 'omnigent-session-render)
                   #'ignore))
          (should-not
           (omnigent-session--updated-since-visit-p session))
          (omnigent--selection)
          (should-not
           (omnigent-session--updated-since-visit-p session))
          (setq now (date-to-time "2026-01-01T00:00:02Z"))
          (omnigent--selection)
          (should-not
           (omnigent-session--updated-since-visit-p session))
          (setq visibility 'icon)
          (omnigent--selection)
          (should-not
           (omnigent-session--updated-since-visit-p session))
          (setf (alist-get 'updated_at session)
                "2026-01-01T00:00:03Z")
          (omnigent--selection)
          (should (omnigent-session--updated-since-visit-p session))
          (setq visibility t)
          (omnigent--selection)
          (should-not
           (omnigent-session--updated-since-visit-p session)))))))

(ert-deftest omnigent-session-toggle-mute ()
  "Change only the viewer mute label from a row and a conversation."
  (let ((omnigent-sessions '(((id . "a") (labels (other . "keep")))))
        requests)
    (cl-letf (((symbol-function 'omnigent-transport--request)
               (lambda (id method path callback data)
                 (push (list id method path data) requests)
                 (funcall callback 200 nil)))
              ((symbol-function 'omnigent-transport-request)
               (lambda (_method _path callback)
                 (funcall callback 200 '((session_mute . t)))))
              ((symbol-function 'omnigent-sessions--watch) #'ignore)
              (omnigent-sessions-change-hook nil))
      (with-temp-buffer
        (insert (propertize "Example" 'omnigent-session-id "a"))
        (call-interactively #'omnigent-session-toggle-mute)
        (should
         (equal
          (pop requests)
          '("a"
            "PATCH"
            "/v1/sessions/a"
            (("labels" ("omnigent.muted" . "1"))))))
        (should
         (equal
          (alist-get
           'other (alist-get 'labels (omnigent-sessions-row "a")))
          "keep"))
        (setq-local major-mode 'omnigent-conversation-mode)
        (setq-local omnigent-conversation-session-id "a")
        (call-interactively #'omnigent-session-toggle-mute)
        (should
         (equal
          (pop requests)
          '("a"
            "PATCH"
            "/v1/sessions/a"
            (("labels" ("omnigent.muted" . ""))))))))))

(ert-deftest omnigent-session-toggle-project-mute ()
  "Preserve the current project configuration when muting a project."
  (let (request)
    (cl-letf (((symbol-function 'omnigent-transport-request)
               (lambda (method path callback &optional data)
                 (if (equal method "GET")
                     (funcall callback
                              200
                              (if (equal path "/v1/info")
                                  '((project_mute . t))
                                '((config (host_id . "h")))))
                   (setq request (list method path data))))))
      (with-temp-buffer
        (insert (propertize "Project" 'omnigent-session-project "p"))
        (call-interactively #'omnigent-session-toggle-mute)
        (should
         (equal
          request
          '("PATCH" "/v1/projects/p"
            (("config" (muted . t) (host_id . "h"))))))))))

(ert-deftest omnigent-session-mute-requires-viewer-support ()
  "Never send a shared label to a server without viewer mutes."
  (let ((omnigent-sessions '(((id . "a"))))
        (omnigent-sessions-error-hook nil))
    (cl-letf (((symbol-function 'omnigent-transport-request)
               (lambda (method path callback)
                 (should
                  (equal (list method path) '("GET" "/v1/info")))
                 (funcall callback 200 nil)))
              ((symbol-function 'omnigent-transport--request)
               #'ert-fail))
      (with-temp-buffer
        (insert (propertize "Example" 'omnigent-session-id "a"))
        (omnigent-session-toggle-mute)))))

(ert-deftest omnigent-session-mute-after-refresh ()
  "Suppress automatic unread marks but keep manual marks for muted rows."
  (let ((omnigent-sessions-projects
         '(((id . "p") (config (muted . t)))))
        (omnigent-session--last-visits (make-hash-table :test 'equal))
        (omnigent-session--visiting nil)
        (row '((id . "a") (updated_at . 2) (project_id . "p"))))
    (puthash "a" 1 omnigent-session--last-visits)
    (should-not (omnigent-session--updated-since-visit-p row))
    (setq omnigent-sessions-projects nil)
    (should (omnigent-session--updated-since-visit-p row))
    (push '(labels (omnigent.muted . "1")) row)
    (should-not (omnigent-session--updated-since-visit-p row))
    (puthash "a" 'unread omnigent-session--last-visits)
    (should (omnigent-session--updated-since-visit-p row))))

(ert-deftest omnigent-session-toggle-unread-from-row-and-conversation
    ()
  "Toggle the row marker and keep a manual mark until the next visit."
  (let* ((session '((id . "a") (title . "Example") (updated_at . 2)))
         (omnigent-sessions (list session))
         (omnigent-session--visiting "a")
         (omnigent-session--last-visits
          (make-hash-table :test 'equal)))
    (cl-letf (((symbol-function 'omnigent-session-render) #'ignore)
              ((symbol-function 'omnigent--session-age)
               (lambda (_) "1m"))
              ((symbol-function 'frame-visible-p)
               (lambda (&optional _) t))
              ((symbol-function 'current-time) (lambda () 3)))
      (save-window-excursion
        (with-temp-buffer
          (setq-local major-mode 'omnigent-conversation-mode)
          (setq-local omnigent-conversation-session-id "a")
          (set-window-buffer (selected-window) (current-buffer))
          (call-interactively #'omnigent-session-toggle-unread)
          (should (omnigent-session--updated-since-visit-p session))
          (with-temp-buffer
            (set-window-buffer (selected-window) (current-buffer))
            (omnigent--selection)
            (omnigent-session--insert-session-row session 80 0 nil)
            (goto-char (point-min))
            (should
             (eq
              (get-text-property (point) 'face)
              'omnigent-status-unread))
            (should (search-forward "● 1m" nil t))
            (call-interactively #'omnigent-session-toggle-unread)
            (should-not
             (omnigent-session--updated-since-visit-p session))
            (call-interactively #'omnigent-session-toggle-unread)
            (should
             (omnigent-session--updated-since-visit-p session)))
          (set-window-buffer (selected-window) (current-buffer))
          (omnigent--selection)
          (should-not
           (omnigent-session--updated-since-visit-p session)))))))

(ert-deftest omnigent-session-navigation-buttons ()
  "Keep point on the tree initially and preserve the selected button."
  (let ((omnigent-sessions '(((id . "a") (title . "First"))))
        (buffer (get-buffer-create "*omnigent-sessions*")))
    (unwind-protect
        (with-current-buffer buffer
          (omnigent-session-mode)
          (cl-letf (((symbol-function 'omnigent-workflows)
                     #'omnigent-automations))
            (omnigent-session-render)
            (should (looking-at "▾ Unassigned"))
            (goto-char (point-min))
            (dolist (label
                     '("⚙ [Workflows]"
                       "◷ [Automations]"
                       "◇ [Memory]"))
              (should
               (equal (button-label (button-at (point))) label))
              (forward-line 1))
            (forward-line -1)
            (omnigent-session-render)
            (should (looking-at (regexp-quote "◇ [Memory]")))
            (should (eq (key-binding (kbd "p")) #'previous-line))
            (should (eq (key-binding (kbd "n")) #'next-line))))
      (kill-buffer buffer))))

(ert-deftest omnigent-session-render-truncates-title-to-window-width
    ()
  "Keep a long session title on one line before its age label."
  (let ((omnigent-sessions
         '(((id . "a")
            (title . "A very long session title")
            (updated_at . "now"))))
        (omnigent-sessions-truncated nil))
    (unwind-protect
        (with-current-buffer (get-buffer-create "*omnigent-sessions*")
          (omnigent-session-mode)
          (cl-letf (((symbol-function 'frame-width)
                     (lambda (&rest _) 16))
                    ((symbol-function 'omnigent--session-age)
                     (lambda (_) "2d")))
            (omnigent-session-render))
          (should
           (equal
            (buffer-substring (point) (point-max))
            "▾ Unassigned\n    A ve… 2d\n")))
      (when-let* ((buffer (get-buffer "*omnigent-sessions*")))
        (kill-buffer buffer)))))

(ert-deftest omnigent-session-render-shows-only-project-ellipsis ()
  "Show one marker when only the project fetch identifies more rows."
  (let ((omnigent-sessions '(((id . "a") (title . "First"))))
        (omnigent-sessions-projects nil)
        (omnigent-sessions-truncated t)
        (omnigent-sessions--project-lists
         (make-hash-table :test 'equal)))
    (unwind-protect
        (with-current-buffer (get-buffer-create "*omnigent-sessions*")
          (omnigent-session-mode)
          (omnigent-session-render)
          (should-not (string-match-p "[.][.][.]" (buffer-string)))
          (puthash
           'unassigned
           (list 1 omnigent-sessions t)
           omnigent-sessions--project-lists)
          (omnigent-session-render)
          (should (string-suffix-p "\n  ...\n" (buffer-string)))
          (should
           (= (how-many "^ *[.][.][.]$" (point-min) (point-max)) 1))
          (should-not (get-text-property (- (point-max) 4) 'face)))
      (kill-buffer "*omnigent-sessions*"))))

(ert-deftest omnigent-session-render-checks-unassigned-pagination ()
  "Show the Unassigned marker after its initial pagination check."
  (let ((omnigent-sessions nil)
        (omnigent-sessions-projects nil)
        (omnigent-sessions-truncated nil)
        (omnigent-sessions--project-lists
         (make-hash-table :test 'equal))
        (omnigent-sessions--project-more
         (make-hash-table :test 'equal))
        (omnigent-sessions--buffers nil)
        (omnigent-sessions-change-hook '(omnigent-session-render))
        callback)
    (unwind-protect
        (with-current-buffer (get-buffer-create "*omnigent-sessions*")
          (omnigent-session-mode)
          (cl-letf (((symbol-function
                      'omnigent-sessions-refresh-projects)
                     #'ignore)
                    ((symbol-function
                      'omnigent-transport-list-sessions)
                     (lambda (fn project limit)
                       (should (equal project ""))
                       (should (= limit 1))
                       (setq callback fn))))
            (omnigent-sessions--refreshed
             omnigent-sessions--refresh-number 200
             '((data . [((id . "a") (title . "First"))])
               (has_more . t)))
            (should callback)
            (should-not (string-suffix-p "\n  ...\n" (buffer-string)))
            (funcall callback 200 '((has_more . t)))
            (should (string-suffix-p "\n  ...\n" (buffer-string)))))
      (kill-buffer "*omnigent-sessions*"))))

(ert-deftest omnigent-session-render-preserves-selection ()
  "Render statuses and attention while preserving the selected session."
  (let ((omnigent-sessions
         '(((id . "a")
            (title . "First")
            (status . "running")
            (updated_at . "2025-01-01")
            (pending_elicitations_count . 1))
           ((id . "b")
            (title . "Second")
            (status . "idle")
            (updated_at . "2025-01-02"))
           ((id . "archived")
            (title . "Archived")
            (archived . t)
            (updated_at . "2025-01-03"))))
        (omnigent-sessions--project-lists
         (make-hash-table :test 'equal)))
    (puthash
     'unassigned
     (list 3 omnigent-sessions t)
     omnigent-sessions--project-lists)
    (unwind-protect
        (with-current-buffer (get-buffer-create "*omnigent-sessions*")
          (omnigent-session-mode)
          (omnigent-session-render)
          (goto-char (point-min))
          (search-forward "First")
          (beginning-of-line)
          (should (looking-at "    First ! "))
          (should
           (eq
            (get-text-property (point) 'face)
            'omnigent-status-attention))
          (should-not omnigent--indicators)
          (setf (alist-get
                 'pending_elicitations_count (car omnigent-sessions))
                0)
          (omnigent-session-render)
          (let ((spinner (car omnigent--indicators)))
            (should (timerp omnigent--indicator-timer))
            (should (equal (overlay-get spinner 'display) "⣼"))
            (omnigent--indicator-tick (current-buffer))
            (should (equal (overlay-get spinner 'display) "⣹")))
          (omnigent-session-render)
          (beginning-of-line)
          (should (looking-at "    First ⣼ "))
          (should (equal (omnigent-session--session-id-at-point) "a"))
          (let ((omnigent-sessions
                 (cons
                  (cons
                   '(status . "idle") (car omnigent-sessions))
                  (cdr omnigent-sessions)))
                (omnigent-sessions--project-lists
                 (make-hash-table :test 'equal)))
            (omnigent-session-render)
            (should-not omnigent--indicators)
            (should-not omnigent--indicator-timer))
          (should
           (equal
            (mapcar
             (lambda (session)
               (get-text-property
                (save-excursion
                  (goto-char (point-min))
                  (search-forward (alist-get 'title session))
                  (line-beginning-position))
                'omnigent-session-id))
             (omnigent-sessions-visible))
            '("a" "b")))
          (should
           (save-excursion
             (goto-char (point-min))
             (search-forward "w")
             (eq
              (get-text-property (match-beginning 0) 'display) nil))))
      (when-let* ((buffer (get-buffer "*omnigent-sessions*")))
        (kill-buffer buffer)))))


(defmacro omnigent-conversation-test--buffer (&rest body)
  "Run BODY in an isolated conversation with no network or process activity."
  (declare (indent 0) (debug t))
  `(cl-letf (((symbol-function
               'omnigent-transport-start-session-stream)
              (lambda (&rest _) nil)))
     (with-temp-buffer
       (let ((omnigent-conversation--session-id "conv_test"))
         (omnigent-conversation-mode))
       (setq
        omnigent-conversation--loading nil
        omnigent-conversation--connected t
        buffer-read-only nil)
       ,@body)))
(ert-deftest omnigent-conversation-watchers ()
  "Track repeated and one-shot watches and request cancellation only at point."
  (omnigent-conversation-test--buffer
    (dolist (id '("watch_a" "watch_b"))
      (omnigent-conversation--put-item
       `((id . ,id) (type . "function_call") (call_id . ,id)
         (name . "sys_watch_set") (arguments . "{}")))
      (omnigent-conversation--put-item
       `((id . ,(concat id "-out")) (type . "function_call_output")
         (call_id . ,id)
         (output . ,(json-encode
                     `((watch_id . ,id) (status . "watching")
                       (repeat . ,(equal id "watch_b")) (note . "Check CI")))))))
    (omnigent-conversation--transcript-render)
    (goto-char (point-min))
    (should (search-forward "▶ Watch 2 background processes" nil t))
    (beginning-of-line)
    (should-error (omnigent-conversation-watch-cancel) :type 'user-error)
    (should (eq (key-binding (kbd "C-c C-k")) #'omnigent-conversation-interrupt))
    (omnigent-conversation-fold-at-point t)
    (should (search-forward "watch_b  Check CI" nil t))
    (beginning-of-line)
    (let ((command (key-binding (kbd "C-c C-k"))) confirm sent)
      (should (eq command #'omnigent-conversation-watch-cancel))
      (cl-letf (((symbol-function 'y-or-n-p) (lambda (_) confirm))
                ((symbol-function 'omnigent--conversation-message)
                 (lambda (text &rest _) (setq sent text))))
        (call-interactively command)
        (should-not sent)
        (setq confirm t)
        (call-interactively command)
        (should (string-match-p "sys_watch_cancel with watch_id watch_b" sent))))
    (dolist (id '("watch_a" "watch_b"))
      (omnigent-conversation--put-item
       `((id . ,(concat id "-wake")) (type . "message") (role . "user")
         (is_meta . t) (content . ,(format "[System: watch %s triggered]" id)))))
    (omnigent-conversation--transcript-render)
    (should (equal (mapcar #'car omnigent-conversation--watchers) '("watch_b")))
    (should (string-search "Watch 1 background process\n" (buffer-string)))
    (omnigent-conversation--put-item
     '((id . "cancel") (type . "function_call") (call_id . "stop")
       (name . "sys_watch_cancel") (arguments . "{}")))
    (omnigent-conversation--put-item
     '((id . "result") (type . "function_call_output") (call_id . "stop")
       (output . "{\"watch_id\":\"watch_b\",\"status\":\"cancelled\"}")))
    (omnigent-conversation--transcript-render)
    (should-not omnigent-conversation--watchers)
    (should-not (string-search "Watch 1 background" (buffer-string)))))


(ert-deftest omnigent-conversation-pending-reminders ()
  "Keep only active reminders for this session in scheduled order."
  (omnigent-conversation-test--buffer
    (let* ((task
            '((kind . "reminder")
              (state . "active")
              (session_id . "conv_test")
              (next_run_at . "2026-12-29T13:00:00+00:00")))
           (early
            (cons '(next_run_at . "2026-12-29T12:00:00+00:00") task)))
      (should
       (equal
        (omnigent-conversation--pending-reminders
         (list
          task
          (cons '(kind . "automation") task)
          (cons '(state . "completed") task)
          (cons '(session_id . "other") task)
          early))
        (list early task))))))

(ert-deftest omnigent-conversation-btw-opens-side-chat ()
  "Open a side chat for /btw and send its question when supplied."
  (dolist (question '(nil "What changed?"))
    (with-temp-buffer
      (let ((side (current-buffer))
            opened
            sent)
        (omnigent-conversation-test--buffer
          (cl-letf (((symbol-function
                      'omnigent-conversation-side-chat)
                     (lambda (callback)
                       (setq opened t)
                       (funcall callback 200 side)))
                    ((symbol-function
                      'omnigent--side-chat-send-question)
                     (lambda (text)
                       (should (eq (current-buffer) side))
                       (setq sent text))))
            (insert
             (if question
                 (concat "/btw " question)
               "/btw"))
            (omnigent-conversation-send)
            (should opened)
            (should (equal sent question))))))))

(ert-deftest omnigent-conversation-send-to-main-from-side-chat ()
  "Show the command in the empty composer and send the summary request."
  (cl-letf (((symbol-function 'omnigent-transport-start-session-stream)
             #'ignore))
    (with-temp-buffer
      (let ((omnigent-conversation--session-id "side")
            (omnigent--conversation-opening-side-chat 'new))
        (omnigent-conversation-mode))
      (setq
       omnigent-conversation--loading nil
       omnigent-conversation--connected t
       buffer-read-only nil)
      (let (requests
            opened)
        (cl-letf (((symbol-function 'omnigent-conversation-open)
                   (lambda (id) (setq opened id)))
                  ((symbol-function
                    'omnigent-transport-post-session-event)
                   (lambda (id event _callback)
                     (push (cons id event) requests))))
          (should-not omnigent-conversation--summary-hint)
          (should-error
           (omnigent-conversation-send-to-main)
           :type 'user-error)
          (setq omnigent-conversation--workspace-context
                '((id . "side")
                  (labels (omnigent.side_chat.source_id . "main"))))
          (run-hooks 'omnigent-conversation-change-hook)
          (should-not tab-line-format)
          (goto-char (point-max))
          (let ((hint
                 (overlay-get
                  omnigent-conversation--summary-hint 'after-string)))
            (should
             (equal
              hint " Use C-c C-s to send a summary to the main chat"))
            (should (eq (get-text-property 1 'face hint) 'shadow))
            (should
             (= (overlay-start omnigent-conversation--summary-hint)
                (point)))
            (should
             (= omnigent-conversation--prompt-start (point-max))))
          (insert " ")
          (should-not omnigent-conversation--summary-hint)
          (delete-char -1)
          (should omnigent-conversation--summary-hint)
          (setq omnigent-conversation--status "running")
          (should-error
           (omnigent-conversation-send-to-main)
           :type 'user-error)
          (setq omnigent-conversation--status "idle")
          (goto-char (point-max))
          (insert "keep this draft")
          (call-interactively (key-binding (kbd "C-c C-s")))
          (should (equal opened "main"))
          (should (= (length requests) 1))
          (should (equal (caar requests) "side"))
          (let ((text
                 (json-encode (cdar requests))))
            (should
             (string-search
              "send it to the main chat (session main) with sys_session_message"
              text)))
          (should
           (equal
            (buffer-substring-no-properties
             omnigent-conversation--prompt-start (point-max))
            "keep this draft")))))))

(ert-deftest omnigent-conversation-send-to-main-outside-side-chat ()
  "Refuse to send a summary from a main conversation and hide the hint."
  (omnigent-conversation-test--buffer
    (setq omnigent-conversation--workspace-context
          '((side_chat_parent_id . "main")))
    (run-hooks 'omnigent-conversation-change-hook)
    (should-not omnigent-conversation--summary-hint)
    (cl-letf (((symbol-function 'omnigent-transport-post-session-event)
               (lambda (&rest _) (ert-fail "Sent a message"))))
      (should-error
       (omnigent-conversation-send-to-main)
       :type 'user-error))))

(ert-deftest
    omnigent-conversation-side-chat-question-waits-for-connection
    ()
  "Keep the question in the composer until the side chat can send it."
  (omnigent-conversation-test--buffer
    (let (requests)
      (cl-letf (((symbol-function
                  'omnigent-transport-post-session-event)
                 (lambda (id event callback)
                   (push (cons id event) requests)
                   (funcall callback 400 '((detail . "Rejected"))))))
        (omnigent-conversation--connection-state 'connecting)
        (omnigent--side-chat-send-question "/literal question")
        (should-not requests)
        (omnigent-conversation--connection-state 'connected)
        (run-hooks 'omnigent-conversation-change-hook)
        (should (= (length requests) 1))
        (should
         (equal
          (alist-get "type" (cdar requests)
                     nil
                     nil
                     #'equal)
          "message"))
        (should
         (equal
          (buffer-substring-no-properties
           omnigent-conversation--prompt-start (point-max))
          "/literal question"))))))

(ert-deftest omnigent-conversation-header-tracks-session-data ()
  "Show snapshot settings and update them from partial stream events."
  (cl-letf (((symbol-function 'omnigent-transport--send-request)
             #'ignore))
    (omnigent-conversation-test--buffer
      (should
       (equal
        header-line-format
        "unknown [unknown] | unknown | unknown\nunknown [unknown]"))
      (should
       (eq
        (get-text-property 0 'face header-line-format) 'diff-header))
      (should
       (equal
        (mapcar
         #'omnigent-conversation--token-count
         '(10 1000 1001 1200 1000000 1050001))
        '("10" "1k" "1.1k" "1.2k" "1m" "1.1m")))
      (let ((omnigent-workspace--host-records nil)
            (omnigent-host-address-function
             (lambda (_) (ert-fail "Unexpected address lookup"))))
        (omnigent-workspace--remember-hosts
         omnigent-transport--generation
         [((host_id . "runner-id") (name . "Build runner"))])
        (omnigent-conversation--snapshot
         200
         '((title . "Test session")
           (workspace . "/srv/project/")
           (host_id . "runner-id")
           (harness . "codex-native")
           (llm_model . "model-a")
           (reasoning_effort . "high")
           (labels
            . ((omnigent.codex_native.approval_mode . "read-only")))
           (last_total_tokens . 100)
           (context_window . 1000)
           (items . [])
           (pending_inputs . [])
           (pending_elicitations . [])))
        (should
         (equal
          header-line-format
          (concat
           "model-a [high] | read-only | 100 / 1k (10%%)\n"
           "/srv/project [Build runner]")))
        (omnigent-conversation--event
         "session.model" '((model . "model-b")))
        (omnigent-conversation--event
         "session.reasoning_effort" '((reasoning_effort . "low")))
        (omnigent-conversation--event
         "session.codex_approval_mode"
         '((approval_mode . "full-access")))
        (omnigent-conversation--event
         "session.usage" '((context_tokens . 250)))
        (should
         (equal
          header-line-format
          (concat
           "model-b [low] | full-access | 250 / 1k (25%%)\n"
           "/srv/project [Build runner]"))))
      (omnigent-conversation--event
       "response.completed"
       '((response
          .
          ((model . "agent-name")
           (usage
            .
            ((model . "model-c")
             (context_tokens . 300)
             (total_tokens . 900)))))))
      (should
       (string-match-p "model-c.*300 / 1k (30%%)" header-line-format))
      (omnigent-conversation--snapshot
       200
       '((last_total_tokens . 42)
         (items . [])
         (pending_inputs . [])
         (pending_elicitations . [])))
      (should (string-match-p "42 / unknown" header-line-format))
      (omnigent-conversation--snapshot
       200
       '((context_window . 4096)
         (items . [])
         (pending_inputs . [])
         (pending_elicitations . [])))
      (should (string-match-p "unknown / 4.1k" header-line-format))
      (omnigent-conversation--event
       "response.completed"
       '((response . ((usage . ((total_tokens . 512)))))))
      (should
       (string-match-p "512 / 4.1k (12%%)" header-line-format)))))

(defun omnigent-conversation-test--status-prefix (id)
  "Return the spinner prefix of status block ID, or nil without one."
  (when-let* ((overlay
               (alist-get id omnigent-conversation--status-overlays
                          nil nil #'equal)))
    (overlay-get overlay 'line-prefix)))

(defun omnigent-conversation-test--status-line (text)
  "Return the start of the status section line that shows TEXT, or nil."
  (save-excursion
    (goto-char omnigent-conversation--pending-start)
    (when (search-forward text
                          omnigent-conversation--composer-label
                          t)
      (line-beginning-position))))

(defun omnigent-conversation-test--background-text ()
  "Return the visible text between the pending start and the composer."
  (let ((start (marker-position omnigent-conversation--pending-start))
        (end (marker-position omnigent-conversation--composer-label))
        (text ""))
    (while (< start end)
      (let ((next
             (next-single-char-property-change start 'invisible
                                               nil
                                               end)))
        (unless (invisible-p start)
          (setq text
                (concat
                 text (buffer-substring-no-properties start next))))
        (setq start next)))
    text))

(ert-deftest omnigent-conversation-goal-block-folds ()
  "Fold the objective independently of the processes and keep the draft."
  (omnigent-conversation-test--buffer
    (setq omnigent-conversation--workspace-context
          '((labels . ((omnigent.wrapper . "codex-native-ui")))))
    (insert "Draft")
    (omnigent-conversation--background-set
     '((background_task_count . 1)))
    (omnigent--conversation-goal-result
     (current-buffer)
     0
     nil
     nil
     200
     '((goal . ((status . "active") (objective . "Finish")))))
    (should-not
     (string-search "Goal:" omnigent-conversation-header-text))
    (should
     (equal
      (omnigent-conversation-test--background-text)
      "▶ Goal: active\n\n▶ 1 background process\n\n"))
    (goto-char omnigent-conversation--pending-start)
    (should (equal (get-text-property (point) 'line-prefix) "  "))
    (push-button)
    (should (looking-at "▼ Goal: active\nFinish"))
    (should
     (equal
      (omnigent-conversation-test--background-text)
      "▼ Goal: active\nFinish\n\n▶ 1 background process\n\n"))
    (omnigent-conversation-fold-at-point nil)
    (should (looking-at "▶ Goal: active"))
    (omnigent--conversation-goal-result
     (current-buffer) 0 nil nil 200 '((available . t) (goal)))
    (should
     (equal
      (omnigent-conversation-test--background-text)
      "▶ 1 background process\n\n"))
    (should
     (equal
      (buffer-substring-no-properties
       omnigent-conversation--prompt-start (point-max))
      "Draft"))))

(ert-deftest
    omnigent-conversation-background-block-tracks-server-count
    ()
  "Show background processes above the composer and not in the header."
  (cl-letf (((symbol-function 'omnigent-transport--send-request)
             #'ignore))
    (omnigent-conversation-test--buffer
      (omnigent-conversation--snapshot
       200
       '((workspace . "/srv/project")
         (background_task_count . 2)
         (background_tasks
          .
          [((id . "a")
            (status . "running")
            (description . "Wait for CI")
            (command . "sleep 120"))
           ((id . "b") (status . "running") (command . "make test"))])
         (items . [])
         (pending_inputs . [])
         (pending_elicitations . [])))
      (should
       (string-suffix-p "/srv/project [unknown]" header-line-format))
      (should
       (equal
        (omnigent-conversation-test--background-text)
        "▶ 2 background processes\n\n"))
      (let ((prefix
             (omnigent-conversation-test--status-prefix
              "background:")))
        (should
         (eq (get-text-property 0 'face prefix) 'omnigent-shadow)))
      (should
       (eq
        (get-text-property
         (marker-position omnigent-conversation--pending-start) 'face)
        'omnigent-shadow))
      (save-excursion
        (goto-char omnigent-conversation--pending-start)
        (search-forward "2 background")
        (should
         (eq
          (get-text-property (match-beginning 0) 'face)
          'omnigent-shadow)))
      (should (string-suffix-p "> " (buffer-string)))
      (ert-info
       ("The closed block leaves no hidden text before the composer")
       (should-not (string-search "Wait for CI" (buffer-string)))
       (should-not
        (invisible-p (1- omnigent-conversation--composer-label)))
       (should-not
        (get-text-property
         omnigent-conversation--composer-label 'line-prefix)))
      (omnigent-conversation--event
       "session.status" '((status . "running")))
      (should
       (string-prefix-p
        "▶ 2 background processes"
        (omnigent-conversation-test--background-text)))
      (omnigent-conversation--event
       "session.background_tasks" '((background_task_count . 1)))
      (should
       (equal
        (omnigent-conversation-test--background-text)
        "▶ 1 background process\n\n"))
      (omnigent-conversation--event
       "session.status"
       '((status . "idle") (background_task_count . 0)))
      (should
       (equal (omnigent-conversation-test--background-text) ""))
      (should-not
       (omnigent-conversation-test--status-prefix "background:"))
      (omnigent-conversation--event
       "session.background_tasks" '((background_task_count . 3)))
      (should
       (string-prefix-p
        "▶ 3 background processes"
        (omnigent-conversation-test--background-text)))
      (omnigent-conversation--event
       "session.status" '((status . "failed")))
      (should
       (equal (omnigent-conversation-test--background-text) "")))))

(ert-deftest omnigent-conversation-background-block-folds ()
  "Open the background block like a tool group, then a process command."
  (cl-letf (((symbol-function 'omnigent-transport--send-request)
             #'ignore))
    (omnigent-conversation-test--buffer
      (omnigent-conversation--event
       "session.background_tasks"
       '((background_task_count . 2)
         (background_tasks
          .
          [((id . "a")
            (status . "running")
            (description . "Wait for CI")
            (command . "sleep 120"))
           ((id . "b")
            (status . "failed")
            (command . "make test"))])))
      (goto-char omnigent-conversation--pending-start)
      (should (equal (get-text-property (point) 'line-prefix) "  "))
      (push-button)
      (should (= (point) omnigent-conversation--pending-start))
      (should
       (equal
        (omnigent-conversation-test--background-text)
        (concat
         "▼ 2 background processes\n\n"
         "▶ ⣼ Wait for CI\n\n"
         "▶ x make test\n\n")))
      (goto-char omnigent-conversation--pending-start)
      (search-forward "Wait")
      (should
       (eq
        (get-text-property (line-beginning-position) 'face)
        'omnigent-conversation-fold-marker))
      (should
       (equal
        (get-text-property
         (line-beginning-position) 'line-prefix)
        "    "))
      (should
       (equal (get-text-property (point) 'line-prefix) "     "))
      (let ((offset (- (point) omnigent-conversation--pending-start)))
        (omnigent-conversation-fold-at-point t)
        (should
         (= (point) (+ omnigent-conversation--pending-start offset))))
      (should
       (equal
        (omnigent-conversation-test--background-text)
        (concat
         "▼ 2 background processes\n\n"
         "▼ ⣼ Wait for CI\n"
         "sleep 120\n\n"
         "▶ x make test\n\n")))
      (goto-char omnigent-conversation--pending-start)
      (search-forward "sleep")
      (should
       (equal (get-text-property (point) 'line-prefix) "     "))
      (goto-char omnigent-conversation--pending-start)
      (search-forward "make test")
      (omnigent-conversation-fold-at-point t)
      (should
       (string-suffix-p
        "▼ x make test\nmake test\n\n"
        (omnigent-conversation-test--background-text)))
      (should (string-suffix-p "> " (buffer-string))))))

(defvar omnigent-conversation-test--journal-paths nil
  "Journal request paths that a test sent, newest first.")

(defun omnigent-conversation-test--journal-responder (statuses)
  "Return a fake session request function for a journal with STATUSES.
STATUSES is a list of status pages, each a vector of entries.  The plan
has the steps `look', `fix' and `ship'.  Record each path in
`omnigent-conversation-test--journal-paths'."
  (lambda (_id method path callback &rest _)
    (should (equal method "GET"))
    (push path omnigent-conversation-test--journal-paths)
    (cond
     ((string-search "kind=plan" path)
      (funcall callback
               200
               '((data
                  .
                  [((id . "p1")
                    (kind . "plan")
                    (content
                     .
                     ((name . "Fix the bug")
                      (steps
                       .
                       [((id . "look")
                         (name . "Investigate")
                         (goal . "Find the cause.")
                         (depends_on . []))
                        ((id . "fix")
                         (name . "Fix")
                         (goal . "Change the handler.")
                         (depends_on . ["look"]))
                        ((id . "ship")
                         (name . "Ship")
                         (goal . "Open a PR.")
                         (depends_on . ["fix"]))]))))])
                 (has_more . :json-false))))
     ((string-search "kind=status" path)
      (let* ((index
              (if (string-search "after=s2" path)
                  1
                0))
             (page (nth index statuses)))
        (funcall callback
                 200
                 `((data . ,page)
                   (last_id . ,(format "s%d" (* 2 (1+ index))))
                   (has_more
                    .
                    ,(if (< (1+ index) (length statuses))
                         t
                       :json-false))))))
     (t
      (ert-fail (format "Unexpected journal request %s" path))))))

(defun omnigent-conversation-test--status
    (id step status &optional text)
  "Return journal status entry ID for STEP with STATUS and TEXT."
  `((id . ,id)
    (kind . "status")
    (step . ,step)
    (content . ((status . ,status) (text . ,text)))))

(defmacro omnigent-conversation-test--with-journal
    (statuses &rest body)
  "Run BODY with a journal that has STATUSES and enabled workflows."
  (declare (indent 1) (debug t))
  `(let ((omnigent-conversation-test--journal-paths nil))
     (cl-letf (((symbol-function 'omnigent-transport-request)
                (lambda (method path callback &optional _data)
                  (should (equal method "GET"))
                  (should (equal path "/v1/info"))
                  (funcall callback 200 '((session_journal . t)))))
               ((symbol-function 'omnigent-transport--request)
                (omnigent-conversation-test--journal-responder
                 ,statuses)))
       ,@body)))

(ert-deftest omnigent-conversation-plan-block-shows-journal-plan ()
  "Load the plan and statuses, then list the steps and open one."
  (omnigent-conversation-test--buffer
    (insert "Draft")
    (omnigent-conversation-test--with-journal
        (list
         (vector
          (omnigent-conversation-test--status "s1" "look" "started")
          (omnigent-conversation-test--status "s2" "look" "done"
                                              "Found it"))
         (vector
          (omnigent-conversation-test--status "s3" "fix" "started")))
      (omnigent-conversation--journal-load)
      (ert-info
       ("Read every status page after the newest plan")
       (should
        (equal
         (reverse omnigent-conversation-test--journal-paths)
         '("/v1/sessions/conv_test/journal?kind=plan&order=desc&limit=1"
           "/v1/sessions/conv_test/journal?kind=status&order=asc&limit=1000"
           "/v1/sessions/conv_test/journal?kind=status&order=asc&limit=1000&after=s2")))
       (should-not omnigent-conversation--journal-loading)))
    (should
     (equal
      (omnigent-conversation-test--background-text)
      "▶ Plan: 1/3 done\n\n"))
    (goto-char omnigent-conversation--pending-start)
    (should (equal (get-text-property (point) 'line-prefix) "  "))
    (should (eq (get-text-property (point) 'face) 'omnigent-shadow))
    (search-forward "Plan")
    (should
     (eq
      (get-text-property (match-beginning 0) 'face) 'omnigent-shadow))
    (goto-char omnigent-conversation--pending-start)
    (push-button)
    (should (= (point) omnigent-conversation--pending-start))
    (should
     (equal
      (omnigent-conversation-test--background-text)
      (concat
       "▼ Plan: 1/3 done\n\n"
       "▶ ✓ Investigate\n\n"
       "▶ ⣼ Fix\n\n"
       "▶ ○ Ship\n\n")))
    (search-forward "Investigate")
    (should
     (eq
      (get-text-property (match-beginning 0) 'face)
      'omnigent-default))
    (search-backward "✓")
    (should (eq (get-text-property (point) 'face) 'omnigent-default))
    (omnigent-conversation-fold-at-point t)
    (should
     (string-search
      "▼ ✓ Investigate\nFound it\n\nFind the cause.\n\n"
      (omnigent-conversation-test--background-text)))
    (should
     (equal
      (buffer-substring-no-properties
       omnigent-conversation--prompt-start (point-max))
      "Draft"))))

(ert-deftest omnigent-conversation-plan-block-marks-failure-and-input
    ()
  "Show failed and waiting steps in the heading and on their lines.
Hide the block when every step is done."
  (omnigent-conversation-test--buffer
    (omnigent-conversation-test--with-journal
        (list
         (vector
          (omnigent-conversation-test--status "s1" "look" "done")
          (omnigent-conversation-test--status "s2" "fix" "failed"
                                              "Tests time out")
          (omnigent-conversation-test--status
           "s3" "ship" "needs_input")))
      (omnigent-conversation--journal-load))
    (puthash "plan:" t omnigent-conversation--folds)
    (omnigent-conversation--render-pending-inputs)
    (should
     (equal
      (omnigent-conversation-test--background-text)
      (concat
       "▼ Plan: 1/3 done, 1 needs input, 1 failed\n\n"
       "▶ ✓ Investigate\n\n"
       "▶ x Fix\n\n"
       "▶ ! Ship\n\n")))
    (goto-char omnigent-conversation--pending-start)
    (search-forward "Plan:")
    (should
     (eq
      (get-text-property (match-beginning 0) 'face)
      'omnigent-status-failed))
    (search-forward " Fix")
    (should
     (eq
      (get-text-property (1- (point)) 'face) 'omnigent-status-failed))
    (search-forward "! Ship")
    (should
     (eq
      (get-text-property (1- (point)) 'face)
      'omnigent-status-attention))
    (ert-info
     ("A waiting step without a failure uses the attention face")
     (omnigent-conversation--event
      "response.output_item.done"
      '((item
         .
         ((type . "resource_event")
          (event_type . "session.journal.task")
          (resource_type . "journal")
          (resource_id . "fix")
          (resource
           .
           ((name . "Fix")
            (status . "done")
            (text . "Fixed")
            (native . :json-false)))))))
     (goto-char omnigent-conversation--pending-start)
     (should (looking-at "▼ Plan: 2/3 done, 1 needs input$"))
     (search-forward "Plan:")
     (should
      (eq
       (get-text-property
        (match-beginning 0) 'face)
       'omnigent-status-attention)))
    (ert-info
     ("The block hides once every step is done")
     (omnigent-conversation--event
      "response.output_item.done"
      '((item
         .
         ((type . "resource_event")
          (event_type . "session.journal.task")
          (resource_type . "journal")
          (resource_id . "ship")
          (resource . ((status . "done") (native . :json-false)))))))
     (should
      (equal (omnigent-conversation-test--background-text) "")))))

(ert-deftest omnigent-conversation-plan-block-follows-journal-events
    ()
  "Reload the plan on a plan event, once more after a load in flight.
Ignore the harness's own task events and skip a disabled journal."
  (omnigent-conversation-test--buffer
    (let (pending)
      (omnigent-conversation-test--with-journal
          (list
           (vector
            (omnigent-conversation-test--status
             "s1" "look" "started")))
        (cl-letf (((symbol-function 'omnigent-transport-request)
                   (lambda (_method _path callback &optional _data)
                     (push callback pending))))
          (omnigent-conversation--journal-load)
          (ert-info
           ("A plan event during a load waits for it")
           (omnigent-conversation--event
            "response.output_item.done"
            '((item
               .
               ((type . "resource_event")
                (event_type . "session.journal.plan")
                (resource_type . "journal")
                (resource_id . "p2")
                (resource . ((change . "updated")))))))
           (should (= (length pending) 1))
           (funcall (pop pending) 200 '((session_journal . t)))
           (should (= (length pending) 1))
           (funcall (pop pending) 200 '((session_journal . t)))
           (should-not pending)
           (should-not omnigent-conversation--journal-loading)
           (should
            (= (cl-count-if
                (lambda (path) (string-search "kind=plan" path))
                omnigent-conversation-test--journal-paths)
               2))))
        (ert-info
         ("A task event of the harness's own list changes nothing")
         (omnigent-conversation--event
          "response.output_item.done"
          '((item
             .
             ((type . "resource_event")
              (event_type . "session.journal.task")
              (resource_type . "journal")
              (resource_id . "look")
              (resource . ((status . "done") (native . t)))))))
         (should
          (equal
           (omnigent-conversation-test--background-text)
           "▶ Plan: 0/3 done\n\n")))
        (ert-info
         ("Journal events are not transcript blocks")
         (should-not (string-search "journal" (buffer-string))))))
    (ert-info
     ("A server without the journal sends no journal request")
     (let ((omnigent-conversation-test--journal-paths nil))
       (cl-letf (((symbol-function 'omnigent-transport-request)
                  (lambda (_method _path callback &optional _data)
                    (funcall callback
                             200
                             '((session_journal . :json-false)))))
                 ((symbol-function 'omnigent-transport--request)
                  (lambda (&rest _)
                    (ert-fail "Requested a disabled journal"))))
         (omnigent-conversation--journal-load))
       (should
        (equal (omnigent-conversation-test--background-text) ""))))
    (ert-info
     ("A failed load keeps the last plan and reports the error")
     (omnigent-conversation-test--with-journal
         (list
          (vector
           (omnigent-conversation-test--status
            "s1" "look" "started")))
       (omnigent-conversation--journal-load))
     (let (messages)
       (cl-letf (((symbol-function 'omnigent-transport-request)
                  (lambda (_method _path callback &optional _data)
                    (funcall callback 500 '((detail . "Down")))))
                 ((symbol-function 'message)
                  (lambda (format &rest args)
                    (push
                     (apply #'format-message format args) messages))))
         (omnigent-conversation--journal-load))
       (should
        (string-match-p "Load the session plan: 500" (car messages)))
       (should-not omnigent-conversation--journal-loading)
       (should
        (equal
         (omnigent-conversation-test--background-text)
         "▶ Plan: 0/3 done\n\n"))))))

(ert-deftest omnigent-conversation-tasks-block-shows-todo-list ()
  "List the harness's own to-do items without folds and hide a done list."
  (cl-letf (((symbol-function 'omnigent-transport--send-request)
             #'ignore))
    (omnigent-conversation-test--buffer
      (omnigent-conversation--snapshot
       200
       '((todos
          .
          [((content . "Write tests")
            (status . "completed")
            (activeForm . "Writing tests"))
           ((content . "Fix the bug")
            (status . "in_progress")
            (activeForm . "Fixing the bug"))
           ((content . "Ship")
            (status . "pending")
            (activeForm . "Shipping"))])
         (items . [])
         (pending_inputs . [])
         (pending_elicitations . [])))
      (should
       (equal
        (omnigent-conversation-test--background-text)
        "▶ Tasks: 1/3 done\n\n"))
      (goto-char omnigent-conversation--pending-start)
      (should (eq (get-text-property (point) 'face) 'omnigent-shadow))
      (push-button)
      (should
       (equal
        (omnigent-conversation-test--background-text)
        (concat
         "▼ Tasks: 1/3 done\n\n"
         "✓ Write tests\n\n"
         "⣼ Fixing the bug\n\n"
         "○ Ship\n\n")))
      (search-forward "Write tests")
      (should
       (equal
        (get-text-property
         (line-beginning-position) 'line-prefix)
        "    "))
      (should-not
       (get-text-property (point) 'omnigent-conversation-fold-id))
      (ert-info
       ("A todos event replaces the list")
       (omnigent-conversation--event
        "session.todos"
        '((todos
           .
           [((content . "Ship")
             (status . "in_progress")
             (activeForm . "Shipping"))])))
       (should
        (equal
         (omnigent-conversation-test--background-text)
         "▼ Tasks: 0/1 done\n\n⣼ Shipping\n\n")))
      (ert-info
       ("The block hides when every item is completed")
       (omnigent-conversation--event
        "session.todos"
        '((todos
           .
           [((content . "Ship")
             (status . "completed")
             (activeForm . "Shipping"))])))
       (should
        (equal (omnigent-conversation-test--background-text) ""))))))

(ert-deftest omnigent-conversation-status-blocks-show-busy-spinners ()
  "Spin the goal, plan and tasks headings only while a turn runs."
  (cl-letf (((symbol-function 'omnigent-transport--send-request)
             #'ignore))
    (omnigent-conversation-test--buffer
      (setq omnigent-conversation--workspace-context
            '((labels . ((omnigent.wrapper . "codex-native-ui")))))
      (omnigent--conversation-goal-result
       (current-buffer)
       0
       nil
       nil
       200
       '((goal . ((status . "active") (objective . "Finish")))))
      (omnigent-conversation--event
       "session.todos"
       '((todos
          .
          [((content . "Fix")
            (status . "in_progress")
            (activeForm . "Fixing"))
           ((content . "Ship")
            (status . "pending")
            (activeForm . "Shipping"))])))
      (omnigent-conversation-test--with-journal
          (list
           (vector
            (omnigent-conversation-test--status
             "s1" "look" "started")))
        (omnigent-conversation--journal-load))
      (should
       (equal
        (omnigent-conversation-test--background-text)
        (concat
         "▶ Goal: active\n\n"
         "▶ Plan: 0/3 done\n\n"
         "▶ Tasks: 0/2 done\n\n")))
      (cl-flet
       ((spinner
         (id)
         (when-let* ((overlay
                      (alist-get
                       id omnigent-conversation--status-overlays
                       nil nil #'equal)))
           (overlay-get overlay 'line-prefix))))
       (ert-info
        ("Idle blocks show no spinner")
        (dolist (id '("goal:" "plan:" "tasks:"))
          (should-not (spinner id))))
       (omnigent-conversation--event
        "session.status" '((status . "running")))
       (ert-info
        ("A running turn spins every busy block")
        (dolist (id '("goal:" "plan:" "tasks:"))
          (should (spinner id))
          (should
           (eq
            (get-text-property 0 'face (spinner id))
            'omnigent-shadow))))
       (ert-info
        ("The spinner sits on the heading line")
        (let ((overlay
               (alist-get
                "plan:" omnigent-conversation--status-overlays
                nil nil #'equal)))
          (goto-char (overlay-start overlay))
          (should (looking-at "▶ Plan:"))))
       (omnigent-conversation--event
        "session.todos"
        '((todos
           .
           [((content . "Fix")
             (status . "completed")
             (activeForm . "Fixing"))
            ((content . "Ship")
             (status . "pending")
             (activeForm . "Shipping"))])))
       (ert-info
        ("A list without a started item stops spinning")
        (should-not (spinner "tasks:"))
        (should (spinner "plan:")))
       (omnigent-conversation--event
        "session.status" '((status . "idle")))
       (ert-info
        ("The spinners stop when the turn ends")
        (dolist (id '("goal:" "plan:" "tasks:"))
          (should-not (spinner id))))))))

(ert-deftest omnigent-conversation-header-font-reads-font-metrics ()
  "Read the pixel size, ascent, and line height from `font-info'.
Index 4 is the baseline offset, which is often 0, not the ascent."
  (cl-letf (((symbol-function 'face-font) (lambda (&rest _) "font"))
            ((symbol-function 'frame-char-height)
             (lambda (&rest _) 13))
            ((symbol-function 'font-info)
             (lambda (&rest _)
               ["name" "full name" 12 13 0 0 0 6 11 2 6 6])))
    (should
     (equal (omnigent-conversation--header-font) '(12 11 13)))))

(ert-deftest omnigent-conversation-header-reuses-unchanged-image ()
  "Draw the header rows once and reuse the image until a row changes."
  (let (drawn)
    (cl-letf (((symbol-function 'display-images-p)
               (lambda (&rest _) t))
              ((symbol-function 'svg-image)
               (lambda (svg &rest _)
                 (push svg drawn)
                 (list 'image :drawn (length drawn)))))
      (omnigent-conversation-test--buffer
        (should (= (length drawn) 1))
        (should
         (equal
          (get-text-property 0 'display
                             (cadr header-line-format))
          '(image :drawn 1)))
        (should
         (equal
          (get-text-property 0 'display
                             (car header-line-format))
          '(space :align-to 0)))
        (should-not
         (string-search "%" (format-mode-line header-line-format)))
        (should
         (equal
          omnigent-conversation-header-text
          (concat
           "unknown [unknown] | unknown | unknown\n"
           "unknown [unknown]")))
        (should
         (equal
          (mapcar
           (lambda (node) (car (last node)))
           (dom-by-tag (car drawn) 'text))
          '("unknown [unknown] | unknown | unknown"
            "unknown [unknown]")))
        (omnigent-conversation--header-line)
        (should (= (length drawn) 1))
        (omnigent-conversation--event
         "session.model" '((model . "model-b")))
        (should (= (length drawn) 2))
        (should
         (equal
          (get-text-property 0 'display
                             (cadr header-line-format))
          '(image :drawn 2)))))))

(ert-deftest
    omnigent-conversation-header-shows-main-and-linked-worktrees
    ()
  "Show the workspace path and host without requesting worktree names."
  (omnigent-conversation-test--buffer
    (let ((omnigent-workspace--host-records nil)
          requests)
      (cl-letf (((symbol-function 'omnigent-transport-request)
                 (lambda (method path callback &optional _data)
                   (push (list method path) requests)
                   (funcall callback
                            200
                            '((hosts
                               .
                               [((host_id . "runner-id")
                                 (name . "Build runner"))]))))))
        (dolist (workspace
                 '("/srv/project/" "/srv/checkouts/feature"))
          (omnigent-conversation--snapshot
           200
           `((workspace . ,workspace)
             (host_id . "runner-id")
             (items . [])
             (pending_inputs . [])
             (pending_elicitations . [])))
          (should
           (equal
            header-line-format
            (format
             "unknown [unknown] | unknown | unknown\n%s [Build runner]"
             (directory-file-name workspace)))))
        (should (equal requests '(("GET" "/v1/hosts"))))))))

(ert-deftest omnigent-conversation-message-label-faces ()
  "Use the prompt face for user and agent labels."
  (omnigent-conversation-test--buffer
    (let ((outputs (make-hash-table :test 'equal)))
      (let ((user-start (point-max)))
        (omnigent-conversation--item
         "user"
         '((type . "message")
           (role . "user")
           (content . "Hi"))
         outputs)
        (let ((user-face (get-text-property user-start 'face)))
          (let ((inhibit-read-only t))
            (erase-buffer))
          (let ((agent-start (point)))
            (omnigent-conversation--item
             "agent"
             '((type . "message")
               (role . "assistant")
               (agent_name . "codex-native-ui")
               (content . "Hello"))
             outputs)
            (should (eq user-face 'omnigent-conversation-prompt))
            (should
             (eq
              (get-text-property agent-start 'face)
              'omnigent-conversation-prompt))))))))

(ert-deftest omnigent-conversation-prompt-busy-indicator ()
  "Animate the prompt while a response is active and stop when it ends."
  (omnigent-conversation-test--buffer
    (unwind-protect
        (progn
          (should
           (equal
            (overlay-get
             omnigent-conversation--busy-overlay 'before-string)
            " "))
          (omnigent-conversation--event
           "response.created" '((response . ((id . "response")))))
          (should (timerp omnigent--indicator-timer))
          (omnigent-conversation--event
           "response.output_text.delta" '((delta . "streaming")))
          (omnigent-conversation--transcript-render)
          (should
           (= (overlay-start omnigent-conversation--busy-overlay)
              (marker-position
               omnigent-conversation--composer-label)))
          (should
           (equal
            (overlay-get
             omnigent-conversation--busy-overlay 'before-string)
            "⣼"))
          (omnigent--indicator-tick (current-buffer))
          (should
           (equal
            (overlay-get
             omnigent-conversation--busy-overlay 'before-string)
            "⣹"))
          (omnigent-conversation--event
           "response.completed" '((response . ((id . "response")))))
          (should-not omnigent--indicator-timer)
          (should
           (equal
            (overlay-get
             omnigent-conversation--busy-overlay 'before-string)
            " ")))
      (omnigent-conversation--busy-stop))))

(ert-deftest
    omnigent-conversation-busy-indicator-survives-steering-delivery
    ()
  "Keep animating when a steering message finishes delivery during a turn."
  (omnigent-conversation-test--buffer
    (unwind-protect
        (progn
          (omnigent-conversation--event
           "session.status"
           '((status . "running") (response_id . "native")))
          (omnigent-conversation--event
           "response.created" '((response . ((id . "delivery")))))
          (omnigent-conversation--event
           "response.completed" '((response . ((id . "delivery")))))
          (should (timerp omnigent--indicator-timer))
          (should-not
           (equal
            (overlay-get
             omnigent-conversation--busy-overlay 'before-string)
            " "))
          (omnigent-conversation--event
           "session.status"
           '((status . "idle") (response_id . "native")))
          (should-not omnigent--indicator-timer))
      (omnigent-conversation--busy-stop))))

(ert-deftest
    omnigent-conversation-busy-indicator-survives-follow-up-completion
    ()
  "Keep animating after a follow-up while the session is still running."
  (omnigent-conversation-test--buffer
    (omnigent-conversation--event
     "session.status" '((status . "running")))
    (should (timerp omnigent--indicator-timer))
    (omnigent-conversation--event
     "response.created" '((response . ((id . "follow-up")))))
    (should (timerp omnigent--indicator-timer))
    (omnigent-conversation--event
     "response.completed" '((response . ((id . "follow-up")))))
    (should (timerp omnigent--indicator-timer))
    (omnigent--indicator-tick (current-buffer))
    (should-not
     (equal
      (overlay-get
       omnigent-conversation--busy-overlay 'before-string)
      " "))
    (omnigent-conversation--event
     "session.status" '((status . "idle")))
    (should-not omnigent--indicator-timer)))

(ert-deftest omnigent-conversation-refreshes-session-tree-after-turn
    ()
  "Refresh the current session tree once when the busy indicator becomes idle."
  (let ((sidebar (get-buffer-create "*omnigent-sessions*"))
        (refreshes 0))
    (unwind-protect
        (omnigent-conversation-test--buffer
          (cl-letf (((symbol-function
                      'omnigent-sessions-refresh-after-turn)
                     (lambda (id)
                       (should (equal id "conv_test"))
                       (cl-incf refreshes))))
            (omnigent-conversation--event
             "session.status" '((status . "running")))
            (omnigent-conversation--event
             "response.created" '((response . ((id . "follow-up")))))
            (omnigent-conversation--event
             "response.completed"
             '((response . ((id . "follow-up")))))
            (omnigent-conversation--event
             "session.status" '((status . "waiting")))
            (should (= refreshes 0))
            (omnigent-conversation--event
             "session.status" '((status . "idle")))
            (should (= refreshes 1))
            (omnigent-conversation--event
             "session.status" '((status . "idle")))
            (should (= refreshes 1))))
      (kill-buffer sidebar))))

(ert-deftest
    omnigent-conversation-busy-indicator-recovers-session-status
    ()
  "Restore the prompt animation from the session snapshot."
  (omnigent-conversation-test--buffer
    (let ((snapshot
           '((items . [])
             (pending_inputs . [])
             (pending_elicitations . []))))
      (omnigent-conversation--snapshot
       200 (cons '(status . "running") snapshot))
      (should (timerp omnigent--indicator-timer))
      (omnigent-conversation--snapshot
       200 (cons '(status . "idle") snapshot))
      (should-not omnigent--indicator-timer))))

(ert-deftest
    omnigent-conversation-busy-indicator-ignores-late-session-list-update
    ()
  "Keep the prompt idle when the session list reports running after a turn."
  (cl-letf (((symbol-function 'omnigent-transport--send-request)
             #'ignore))
    (omnigent-conversation-test--buffer
      (let ((omnigent-sessions
             '(((id . "conv_test") (status . "idle"))))
            (omnigent-sessions--buffers
             (list (cons "conv_test" (current-buffer)))))
        (omnigent-conversation--event
         "session.status"
         '((status . "running") (response_id . "turn")))
        (should (timerp omnigent--indicator-timer))
        (omnigent-conversation--event
         "session.status" '((status . "idle") (response_id . "turn")))
        (should-not omnigent--indicator-timer)
        (omnigent-sessions--frame
         '((type . "changed")
           (items . [((id . "conv_test") (status . "running"))])))
        (should-not omnigent--indicator-timer)))))

(ert-deftest
    omnigent-conversation-sandbox-progress-recovers-and-clears
    ()
  "Show sandbox progress as a status block without writing transcript items.
Show the stage with a spinner and a shadowed heading, an action request
in the attention face and a failure in the error face, without a spinner."
  (omnigent-conversation-test--buffer
    (let ((snapshot
           '((items . [])
             (pending_inputs . [])
             (pending_elicitations . []))))
      (insert "draft")
      (omnigent-conversation--snapshot
       200 (cons '(sandbox_status (stage . "cloning")) snapshot))
      (should-not buffer-read-only)
      (should (timerp omnigent--indicator-timer))
      (ert-info
       ("A running stage shows in the status section with a spinner")
       (should
        (equal
         (omnigent-conversation-test--background-text)
         "  Cloning repositories\n\n"))
       (should
        (eq
         (get-text-property
          (+ 2 (omnigent-conversation-test--status-line "Cloning"))
          'face)
         'omnigent-shadow))
       (should
        (eq
         (get-text-property
          0 'face
          (omnigent-conversation-test--status-prefix "sandbox:"))
         'omnigent-shadow)))
      (omnigent-conversation--event
       "session.sandbox_status" '((stage . "action_required")))
      (should-not buffer-read-only)
      (should-not omnigent--indicator-timer)
      (ert-info
       ("An action request uses the attention face without a spinner")
       (should
        (equal
         (omnigent-conversation-test--background-text)
         "  Sandbox provisioning needs your attention\n\n"))
       (should
        (eq
         (get-text-property
          (+ 2 (omnigent-conversation-test--status-line "Sandbox"))
          'face)
         'omnigent-status-attention))
       (should-not
        (omnigent-conversation-test--status-prefix "sandbox:")))
      (omnigent-conversation--event
       "session.sandbox_status"
       '((stage . "action_required")
         (details . "Sign in to GitHub.\nThen retry.")))
      (ert-info
       ("Continuation lines of the instructions line up with the text")
       (goto-char
        (omnigent-conversation-test--status-line "Then retry"))
       (should
        (equal (get-text-property (point) 'line-prefix) "    "))
       (goto-char (omnigent-conversation-test--status-line "Sign in"))
       (should (equal (get-text-property (point) 'line-prefix) "  ")))
      (omnigent-conversation--event
       "session.sandbox_status"
       '((stage . "failed") (error . "Provider unavailable")))
      (should-not buffer-read-only)
      (should-not omnigent--indicator-timer)
      (ert-info
       ("A failure uses the error face without a spinner")
       (should
        (equal
         (omnigent-conversation-test--background-text)
         "  Sandbox provisioning failed (Provider unavailable)\n\n"))
       (should
        (eq
         (get-text-property
          (+ 2 (omnigent-conversation-test--status-line "Sandbox"))
          'face)
         'omnigent-status-failed)))
      (omnigent-conversation--event
       "session.sandbox_status" '((stage . "ready")))
      (should-not buffer-read-only)
      (should
       (equal (omnigent-conversation-test--background-text) ""))
      (should-not omnigent-conversation--status-overlays)
      (should-not omnigent-conversation--order)
      (should
       (equal
        (buffer-substring-no-properties
         omnigent-conversation--prompt-start (point-max))
        "draft")))))

(ert-deftest omnigent-conversation-status-section-shows-all-states ()
  "Show every active state as its own status block, in order.
Show background processes, compaction, sandbox provisioning and
reconnection together between the pending messages and the
composer, each with its own spinner."
  (cl-letf (((symbol-function 'omnigent-transport--send-request)
             #'ignore))
    (omnigent-conversation-test--buffer
      (omnigent-conversation--snapshot
       200
       '((background_task_count . 1)
         (background_tasks
          . [((id . "a") (status . "running") (command . "sleep 9"))])
         (sandbox_status (stage . "starting"))
         (items . [])
         (pending_inputs . [])
         (pending_elicitations . [])))
      (omnigent-conversation--event
       "response.compaction.in_progress" nil)
      (setq omnigent-conversation--reconnecting-send #'ignore)
      (omnigent-conversation--busy-update)
      (should
       (equal
        (omnigent-conversation-test--background-text)
        (concat
         "▶ 1 background process\n\n"
         "  Compacting conversation\n\n"
         "  Connecting host\n\n"
         "  Reconnecting session\n\n")))
      (ert-info
       ("Every busy block shows the running spinner")
       (dolist (id
                '("background:"
                  "compaction:"
                  "sandbox:"
                  "reconnect:"))
         (should
          (eq
           (get-text-property
            0 'face
            (omnigent-conversation-test--status-prefix id))
           'omnigent-shadow))))
      (ert-info
       ("Blocks without folds have no fold marker")
       (goto-char
        (omnigent-conversation-test--status-line "Reconnecting"))
       (should-not (get-text-property (point) 'button)))
      (setq omnigent-conversation--reconnecting-send nil)
      (omnigent-conversation--busy-update)
      (ert-info
       ("A cleared state removes only its block")
       (should
        (equal
         (omnigent-conversation-test--background-text)
         (concat
          "▶ 1 background process\n\n"
          "  Compacting conversation\n\n"
          "  Connecting host\n\n")))
       (should-not
        (omnigent-conversation-test--status-prefix "reconnect:"))))))

(ert-deftest omnigent-session-undo-and-redo-move-and-archive ()
  "Undo and redo a move and a mixed archive branch in order."
  (with-temp-buffer
    (omnigent-session-mode)
    (let ((inhibit-read-only t))
      (insert (propertize "Parent\n" 'omnigent-session-id "parent")))
    (goto-char (point-min))
    (let ((omnigent-sessions-projects
           '(((id . "project") (name . "Project"))))
          (omnigent-sessions '(((id . "parent") (title . "Parent"))))
          (states
           (copy-tree
            '(("parent" . :json-false)
              ("active" . :json-false)
              ("side" . :json-false)
              ("archived" . t))))
          project
          fail-archive-write)
      (cl-letf (((symbol-function 'omnigent-sessions-read-projects)
                 (lambda (done)
                   (funcall done
                            '(((id . "project")
                               (name . "Project"))))))
                ((symbol-function 'completing-read)
                 (lambda (&rest _) "Project"))
                ((symbol-function 'omnigent-transport-get-session)
                 (lambda (id done)
                   (funcall done
                            200
                            `((id . ,id)
                              (project_id . ,project)
                              (archived
                               . ,(cdr (assoc id states)))))))
                ((symbol-function
                  'omnigent-transport-list-child-sessions)
                 (lambda (id done &optional _after)
                   (funcall done
                            200
                            (if (equal id "parent")
                                '((data
                                   .
                                   [((id . "active"))
                                    ((id . "archived"))]))
                              '((data . []))))))
                ((symbol-function 'omnigent-transport--request)
                 (lambda (id method path done &optional body)
                   (if (equal method "GET")
                       (progn
                         (should (string-suffix-p "/side_chats" path))
                         (funcall done
                                  200
                                  (if (equal id "parent")
                                      '((data . [((id . "side"))]))
                                    '((data . [])))))
                     (should (equal method "PATCH"))
                     (setq project (cdr (assoc "project_id" body)))
                     (funcall done 200 nil))))
                ((symbol-function
                  'omnigent-transport-set-session-archived)
                 (lambda (id archived done)
                   (if fail-archive-write
                       (funcall done 500 "Write failed")
                     (setcdr
                      (assoc id states)
                      (if archived
                          t
                        :json-false))
                     (funcall done 200 nil))))
                ((symbol-function 'omnigent-session-refresh)
                 #'ignore))
        (omnigent-session-move-session)
        (should (equal project "project"))
        (omnigent-session-archive-at-point)
        (should
         (seq-every-p (lambda (entry) (eq (cdr entry) t)) states))
        (setq fail-archive-write t)
        (call-interactively (key-binding (kbd "u")))
        (should (= (length omnigent-session--undo-history) 2))
        (setq fail-archive-write nil)
        (omnigent-session-undo-action)
        (should
         (equal
          states
          '(("parent" . :json-false)
            ("active" . :json-false)
            ("side" . :json-false)
            ("archived" . t))))
        (should (equal project "project"))
        (omnigent-session-undo-action)
        (should (equal project ""))
        (should-error
         (omnigent-session-undo-action)
         :type 'user-error)
        (call-interactively (key-binding (kbd "C-r")))
        (should (equal project "project"))
        (setq fail-archive-write t)
        (omnigent-session-redo-action)
        (should (= (length omnigent-session--redo-history) 1))
        (setq fail-archive-write nil)
        (omnigent-session-redo-action)
        (should
         (seq-every-p (lambda (entry) (eq (cdr entry) t)) states))
        (should-error
         (omnigent-session-redo-action)
         :type 'user-error)
        (omnigent-session-undo-action)
        (should (eq (cdr (assoc "active" states)) :json-false))
        (omnigent-session-archive-at-point)
        (should-error
         (omnigent-session-redo-action)
         :type 'user-error)
        (omnigent-session-undo-action)
        (let ((omnigent-transport--generation
               (1+ omnigent-transport--generation)))
          (should-error
           (omnigent-session-redo-action)
           :type 'user-error)
          (should-error
           (omnigent-session-undo-action)
           :type 'user-error))))))

(ert-deftest omnigent-session-archive-and-delete-commands ()
  "Archive the selected session and require confirmation for permanent deletion."
  (dolist (conversation '(nil t))
    (with-temp-buffer
      (if conversation
          (setq
           major-mode 'omnigent-conversation-mode
           omnigent-conversation-session-id "target")
        (setq major-mode 'omnigent-session-mode)
        (insert (propertize "Target\n" 'omnigent-session-id "target"))
        (goto-char (point-min)))
      (let ((omnigent-sessions
             '(((id . "target") (title . "Target"))))
            (omnigent-sessions--buffers nil)
            archived
            deleted
            confirmation)
        (cl-letf (((symbol-function 'omnigent-sessions-toggle-archive)
                   (lambda (id callback &optional record)
                     (setq archived id)
                     (funcall callback
                              200
                              (if record
                                  '(("target" . :json-false))
                                '((archived . t))))))
                  ((symbol-function 'omnigent-sessions-delete)
                   (lambda (id callback)
                     (setq deleted id)
                     (funcall callback 204 nil)))
                  ((symbol-function 'y-or-n-p)
                   (lambda (prompt)
                     (should
                      (string-match-p
                       "Permanently delete session Target" prompt))
                     confirmation)))
          (omnigent-archive)
          (should (equal archived "target"))
          (omnigent-delete)
          (should-not deleted)
          (setq confirmation t)
          (omnigent-delete)
          (should (equal deleted "target")))))))

(ert-deftest omnigent-session-cleanup-stale-state ()
  "Confirm stale session cleanup once, including from the session list."
  (dolist (state '(disconnected loading failed action_required))
    (with-temp-buffer
      (setq
       major-mode 'omnigent-conversation-mode
       omnigent-conversation-session-id "target"
       omnigent-conversation--connected (not (eq state 'disconnected))
       omnigent-conversation--loading (eq state 'loading)
       omnigent-conversation--sandbox-status `((stage . ,(symbol-name state))))
      (let ((omnigent-sessions--buffers
             (list (cons "target" (current-buffer))))
            (omnigent-sessions
             '(((id . "target") (title . "Target"))))
            (stale (memq state '(disconnected loading)))
            prompts
            archived
            deleted
            confirm)
        (cl-letf (((symbol-function 'y-or-n-p)
                   (lambda (prompt)
                     (push prompt prompts)
                     confirm))
                  ((symbol-function 'omnigent-sessions-toggle-archive)
                   (lambda (id _callback &optional _record)
                     (setq archived id)))
                  ((symbol-function 'omnigent-sessions-delete)
                   (lambda (id _callback) (setq deleted id))))
          (when stale
            (with-temp-buffer
              (setq major-mode 'omnigent-session-mode)
              (insert
               (propertize "Target" 'omnigent-session-id "target"))
              (goto-char (point-min))
              (omnigent-archive)
              (omnigent-delete))
            (should-not archived)
            (should-not deleted)
            (should (= 2 (length prompts))))
          (setq
           confirm t
           prompts nil)
          (omnigent-archive)
          (omnigent-delete)
          (should (equal archived "target"))
          (should (equal deleted "target"))
          (should
           (= (length prompts)
              (if stale
                  2
                1)))
          (should
           (string-match-p
            "Permanently delete session Target" (car prompts)))
          (dolist (prompt prompts)
            (should
             (eq
              (not
               (string-match-p
                "still be running or have unread messages" prompt))
              (not stale)))))))))

(ert-deftest omnigent-conversation-user-permission ()
  "Keep drafts editable while enforcing session write permissions."
  (omnigent-conversation-test--buffer
    (insert "unsent draft")
    (omnigent-conversation--snapshot
     200
     '((permission_level . 1)
       (items . [])
       (pending_inputs . [])
       (pending_elicitations . [])))
    (should-not buffer-read-only)
    (should
     (string-prefix-p
      "unknown [unknown] | unknown |" header-line-format))
    (insert " more")
    (should-error (omnigent-conversation-send) :type 'user-error)
    (should-error (omnigent-conversation-interrupt) :type 'user-error)
    (should-error (omnigent-archive) :type 'user-error)
    (should-error (omnigent-delete) :type 'user-error)
    (omnigent-conversation--snapshot
     200
     '((permission_level . 2)
       (items . [])
       (pending_inputs . [])
       (pending_elicitations . [])))
    (should-not buffer-read-only)
    (should
     (string-prefix-p
      "unknown [unknown] | unknown |" header-line-format))
    (should
     (equal
      (buffer-substring-no-properties
       omnigent-conversation--prompt-start (point-max))
      "unsent draft more"))
    (omnigent-conversation--snapshot
     200
     '((permission_level . 4)
       (items . [])
       (pending_inputs . [])
       (pending_elicitations . [])))
    (should
     (string-prefix-p
      "unknown [unknown] | unknown |" header-line-format))))

(ert-deftest
    omnigent-conversation-transcript-stream-preserves-composer-and-fold
    ()
  "Render streamed blocks without replacing input or opening collapsed folds."
  (omnigent-conversation-test--buffer
    (insert "draft\ncontinued")
    (let ((position (point)))
      (omnigent-conversation--event
       "response.output_item.added"
       '((item
          .
          ((id . "r") (type . "reasoning") (content . "think")))))
      (should
       (equal
        (buffer-substring-no-properties
         omnigent-conversation--prompt-start (point-max))
        "draft\ncontinued"))
      (should (= (- (point-max) (point)) 0))
      (should (> (point) position))
      (goto-char (point-min))
      (should (search-forward "▶ Thinking" nil t))
      (forward-line 1)
      (should (invisible-p (point)))
      (omnigent-conversation--event
       "response.reasoning_text.delta"
       '((item_id . "r") (delta . " more")))
      (goto-char (point-min))
      (forward-line 1)
      (should (invisible-p (point)))
      (omnigent-conversation--fold-button (button-at (point-min)))
      (goto-char (point-min))
      (forward-line 1)
      (should-not (invisible-p (point)))
      (omnigent-conversation--snapshot
       200
       '((items
          . [((id . "r") (type . "reasoning") (content . "final"))])
         (pending_inputs . []) (pending_elicitations . [])))
      (goto-char (point-min))
      (forward-line 1)
      (should-not (invisible-p (point)))
      (should-error (delete-char 1) :type 'text-read-only))))

(ert-deftest omnigent-conversation-fold-commands-use-block-at-point ()
  "Open and close the fold that contains point."
  (omnigent-conversation-test--buffer
    (omnigent-conversation--event
     "response.output_item.added"
     '((item
        .
        ((id . "r") (type . "reasoning") (content . "think")))))
    (goto-char (point-min))
    (forward-line 1)
    (should (invisible-p (point)))
    (omnigent-conversation-open-block)
    (goto-char (point-min))
    (forward-line 1)
    (should-not (invisible-p (point)))
    (omnigent-conversation-close-block)
    (goto-char (point-min))
    (forward-line 1)
    (should (invisible-p (point)))))

(ert-deftest omnigent-conversation-fold-commands-work-at-indicator ()
  "Open and close a fold when point is on its indicator."
  (omnigent-conversation-test--buffer
    (omnigent-conversation--event
     "response.output_item.added"
     '((item
        .
        ((id . "r") (type . "reasoning") (content . "think")))))
    (goto-char (point-min))
    (should (eq (char-after) ?▶))
    (omnigent-conversation-open-block)
    (goto-char (point-min))
    (should (eq (char-after) ?▼))
    (omnigent-conversation-close-block)
    (goto-char (point-min))
    (should (eq (char-after) ?▶))))

(ert-deftest omnigent-conversation-fold-face-survives-fontification ()
  "Keep the fold marker face when fontification removes its explicit face."
  (with-temp-buffer
    (let ((omnigent-conversation--folds
           (make-hash-table :test 'equal)))
      (omnigent-conversation--fold "fold" "Heading" "Body"))
    (remove-text-properties (point-min) (point-max) '(face nil))
    (should
     (eq
      (get-char-property (point-min) 'face)
      'omnigent-conversation-fold-marker))
    (should-not
     (face-attribute 'omnigent-conversation-fold-marker :underline
                     nil t))))

(ert-deftest omnigent-conversation-fold-spacing-and-no-ellipsis ()
  "Keep visible blank lines between items with either fold state."
  (omnigent-conversation-test--buffer
    (omnigent-conversation--snapshot
     200
     '((items
        .
        [((id . "first")
          (type . "reasoning")
          (content . "first thought"))
         ((id . "second")
          (type . "reasoning")
          (content . "second thought"))
         ((id . "message") (role . "user") (content . "hello"))
         ((id . "error") (type . "error") (text . "failed"))])
       (pending_inputs . []) (pending_elicitations . [])))
    (dolist (open '(nil t))
      (puthash "first" open omnigent-conversation--folds)
      (puthash "second" open omnigent-conversation--folds)
      (omnigent-conversation--transcript)
      (let ((position (point-min))
            visible)
        (while (< position omnigent-conversation--request-start)
          (if (invisible-p position)
              (should (eq (invisible-p position) t))
            (push (char-after position) visible))
          (setq position (1+ position)))
        (should
         (equal
          (apply #'string (nreverse visible))
          (concat
           (if open
               "▼ Thinking\nfirst thought\n\n▼ Thinking\nsecond thought\n\n"
             "▶ Thinking\n\n▶ Thinking\n\n")
           "You:\nhello\n\nError:\nfailed\n\n")))))))

(ert-deftest omnigent-conversation-expanded-skill-folds ()
  "Show the command once and fold its expansion at two levels."
  (omnigent-conversation-test--buffer
    (omnigent-conversation--snapshot
     200
     '((items
        .
        [((id . "cmd")
          (type . "slash_command") (kind . "skill") (name . "review")
          (arguments . "check this"))
         ((id . "expanded")
          (type . "message") (role . "user")
          (content
           .
           "<skill>\n<name>review</name>\n<path>/tmp/SKILL.md</path>\nRead carefully.\n</skill>\n\n<user_request>\ncheck this\n</user_request>"))
         ((id . "call") (type . "function_call") (name . "shell"))])
       (pending_inputs . []) (pending_elicitations . [])))
    (should (= 1 (how-many "You:" (point-min) (point-max))))
    (goto-char (point-min))
    (search-forward "/review check this")
    (let ((case-fold-search nil))
      (search-forward "Used 1 skill"))
    (should
     (invisible-p
      (save-excursion
        (search-forward "review")
        (1- (point)))))
    (omnigent-conversation-fold-at-point t)
    (goto-char (point-min))
    (search-forward "▶ review")
    (should-not (invisible-p (1- (point))))
    (should
     (invisible-p
      (save-excursion
        (search-forward "Read carefully")
        (1- (point)))))
    (omnigent-conversation-fold-at-point t)
    (goto-char (point-min))
    (search-forward "▼ review")
    (dolist (detail
             '("cwd: /tmp/SKILL.md"
               "skills:\nRead carefully."
               "additional prompt:\ncheck this"))
      (search-forward detail)
      (should-not (invisible-p (1- (point)))))))

(ert-deftest omnigent-conversation-reasoning-trims-trailing-newlines
    ()
  "Do not add blank lines after reasoning text that ends in newlines."
  (omnigent-conversation-test--buffer
    (omnigent-conversation--snapshot
     200
     '((items
        .
        [((id . "alone")
          (type . "reasoning")
          (content . "lone thought\n\n"))
         ((id . "grouped")
          (type . "reasoning")
          (response_id . "response")
          (content . "grouped thought\n\n"))
         ((id . "call")
          (type . "function_call")
          (response_id . "response")
          (name . "shell")
          (arguments . "pwd"))])
       (pending_inputs . []) (pending_elicitations . [])))
    (puthash "alone" t omnigent-conversation--folds)
    (puthash "grouped" t omnigent-conversation--folds)
    (omnigent-conversation--transcript)
    (let ((text (buffer-string)))
      (should (string-search "lone thought\n\n▼" text))
      (should (string-search "grouped thought\n\n" text))
      (should-not (string-search "thought\n\n\n" text)))))

(ert-deftest
    omnigent-conversation-closed-tool-group-ends-before-separator
    ()
  "Keep hidden tool text off the next paragraph and composer lines."
  (dolist (follow-up '(nil t))
    (omnigent-conversation-test--buffer
      (omnigent-conversation--snapshot
       200
       `((items
          .
          ,(vconcat
            '(((id . "call")
               (type . "function_call")
               (name . "shell")))
            (when follow-up
              '(((id . "message")
                 (content . "Follow-up paragraph"))))))
         (pending_inputs . []) (pending_elicitations . [])))
      (let ((boundary
             (if follow-up
                 (nth
                  1 (gethash "message" omnigent-conversation--blocks))
               omnigent-conversation--composer-label)))
        (should (invisible-p (- boundary 3)))
        (should
         (equal
          (buffer-substring-no-properties
           (- boundary 2) boundary)
          "\n\n"))
        (should-not (invisible-p (- boundary 2)))
        (should-not (invisible-p (1- boundary)))))))

(ert-deftest omnigent-conversation-tool-output-merges-and-bounds ()
  "Merge tool outputs into one fold and apply both deterministic size limits."
  (omnigent-conversation-test--buffer
    (omnigent-conversation--event
     "response.output_item.done"
     '((item
        .
        ((id . "call")
         (type . "function_call")
         (call_id . "c")
         (name . "shell")
         (arguments . "pwd")))))
    (omnigent-conversation--event
     "response.output_item.done"
     '((item
        .
        ((id . "output")
         (type . "function_call_output")
         (call_id . "c")
         (output . "workspace")))))
    (should (= (how-many "▶ ✓ shell" (point-min) (point-max)) 1))
    (should (string-match-p "✓ shell pwd" (buffer-string)))
    (should
     (string-match-p
      "Arguments:\npwd\n\nOutput:\nworkspace" (buffer-string)))
    (let* ((line (make-string 33000 ?x))
           (text
            (mapconcat #'identity (cons line (make-list 1100 "short"))
                       "\n"))
           (bounded (omnigent-conversation--bounded-output text)))
      (should (string-match-p "32600 characters omitted" bounded))
      (should (string-match-p "301 lines omitted" bounded))
      (should (= (length (split-string bounded "\n")) 801)))))

(ert-deftest omnigent-conversation-groups-streamed-thinking-and-tools
    ()
  "Keep reasoning and calls in one fold as the response streams."
  (omnigent-conversation-test--buffer
    (omnigent-conversation--event
     "response.created" '((response . ((id . "response")))))
    (omnigent-conversation--event
     "response.reasoning_text.delta"
     '((message_id . "preview") (delta . "First thought")))
    (omnigent-conversation--transcript-render)
    (goto-char (point-min))
    (omnigent-conversation-open-block)
    (dolist (item
             '(((id . "one")
                (type . "function_call")
                (name . "shell")
                (arguments . "pwd"))
               ((id . "more")
                (type . "reasoning")
                (content . "Second thought"))
               ((id . "two")
                (type . "function_call")
                (name . "shell")
                (arguments . "ls"))
               ((id . "next")
                (type . "reasoning")
                (response_id . "next")
                (content . "Unrelated thought"))))
      (omnigent-conversation--event
       "response.output_item.added" `((item . ,item)))
      (omnigent-conversation--transcript-render)
      (when (equal (alist-get 'id item) "one")
        (omnigent-conversation--event
         "response.output_item.done"
         '((message_id . "preview")
           (item
            .
            ((id . "thought")
             (type . "reasoning")
             (content . "First thought")))))
        (omnigent-conversation--transcript-render)
        (goto-char (point-min))
        (should (looking-at "▼ Thought, ran 1 command"))))
    (goto-char (point-min))
    (should (looking-at "▼ Thought, ran 2 commands"))
    (dolist (text
             '("First thought"
               "shell pwd"
               "Second thought"
               "shell ls"))
      (search-forward text)
      (should-not (invisible-p (match-beginning 0))))
    (should (search-forward "▶ Thinking"))
    (search-backward "Second thought")
    (omnigent-conversation-close-block)
    (omnigent-conversation--transcript-render)
    (goto-char (point-min))
    (should (looking-at "▶ Thought, ran 2 commands"))
    (dolist (text
             '("First thought"
               "shell pwd"
               "Second thought"
               "shell ls"))
      (search-forward text)
      (should (invisible-p (match-beginning 0))))))

(ert-deftest omnigent-conversation-fired-reminder ()
  "Recognize the native reminder header in history and live input."
  (omnigent-conversation-test--buffer
    (omnigent-conversation--put-item
     '((id . "old")
       (type . "message")
       (data
        .
        ((role . "user")
         (content
          .
          [((type . "input_text")
            (text
             .
             "[Reminder set for 2026-05-10 14:30 UTC]\nOld prompt"))])))))
    (omnigent-conversation--event
     "session.input.consumed"
     '((data
        .
        ((item_id . "new")
         (type . "message")
         (data
          .
          ((role . "user")
           (content
            .
            "[Reminder: CI — set for 2026-05-10 14:30 UTC]\nNew prompt")))))))
    (omnigent-conversation--transcript-render)
    (goto-char (point-min))
    (let ((stamp
           (format-time-string "%Y-%m-%d %H:%M"
                               (encode-time 0 30 14 10 5 2026 t))))
      (should (search-forward (concat "▶ Reminder  " stamp) nil t))
      (should (search-forward "Old prompt" nil t))
      (should (invisible-p (1- (point))))
      (should
       (search-forward (concat "▶ Reminder: CI  " stamp) nil t))
      (should (search-forward "New prompt" nil t)))))

(ert-deftest omnigent-conversation-peer-message-display ()
  "Display snapshot and streamed peer messages according to the user option."
  (omnigent-conversation-test--buffer
    (let ((omnigent-conversation-peer-message-display 'collapse))
      (cl-letf (((symbol-function 'omnigent-sessions-visible)
                 (lambda ()
                   '(((id . "reviewer") (title . "Reviewer")))))
                ((symbol-function 'omnigent-transport-get-session)
                 #'ignore))
        (omnigent-conversation--put-item
         '((id . "snapshot-peer")
           (type . "message")
           (data
            .
            ((role . "user")
             (content
              .
              [((type . "input_text")
                (text
                 .
                 "[Message from session reviewer]\nSnapshot report"))])))))
        (omnigent-conversation--event
         "session.input.consumed"
         '((data
            .
            ((item_id . "stream-peer")
             (type . "message")
             (data
              .
              ((role . "user")
               (content
                .
                "[Message from session builder]\nStream report")))))))
        (omnigent-conversation--transcript-render)
        (goto-char (point-min))
        (should (looking-at "Peer Agent:\n▶ From @Reviewer"))
        (forward-line)
        (omnigent-conversation-fold-at-point t)
        (goto-char (point-min))
        (should (looking-at "Peer Agent:\n▼ From @Reviewer"))
        (search-forward "Snapshot report")
        (should-not (invisible-p (match-beginning 0)))
        (search-forward "Peer Agent:\n▶ From @builder")
        (search-forward "Stream report")
        (should (invisible-p (match-beginning 0)))
        (setq omnigent-conversation-peer-message-display 'show)
        (omnigent-conversation--transcript-render)
        (goto-char (point-min))
        (should (looking-at "Peer Agent:\nFrom @Reviewer"))
        (search-forward "Stream report")
        (should-not (invisible-p (match-beginning 0)))
        (setq omnigent-conversation-peer-message-display 'hide)
        (omnigent-conversation--transcript-render)
        (goto-char (point-min))
        (should-not (search-forward "Peer Agent:" nil t))
        (should-not (search-forward "From @" nil t))
        (should-not (search-forward "Stream report" nil t))))))

(ert-deftest omnigent-conversation-peer-title-fetches-unlisted-sender
    ()
  "Fetch an unlisted sender's title once and show it after rendering again."
  (omnigent-conversation-test--buffer
    (let ((omnigent-conversation-peer-message-display 'show)
          (requests 0)
          callback)
      (cl-letf (((symbol-function 'omnigent-sessions-visible)
                 #'ignore)
                ((symbol-function 'omnigent-transport-get-session)
                 (lambda (id cb)
                   (should (equal id "shared"))
                   (setq
                    requests (1+ requests)
                    callback cb))))
        (omnigent-conversation--put-item
         '((id . "peer")
           (type . "message")
           (data
            .
            ((role . "user")
             (content . "[Message from session shared]\nHello")))))
        (omnigent-conversation--transcript-render)
        (goto-char (point-min))
        (should (looking-at "Peer Agent:\nFrom @shared"))
        (omnigent-conversation--transcript-render)
        (should (= requests 1))
        (funcall callback
                 200
                 '((id . "shared") (title . "Shared reviewer")))
        (goto-char (point-min))
        (should (looking-at "Peer Agent:\nFrom @Shared reviewer"))
        (should (= requests 1))))))

(ert-deftest omnigent-conversation-session-message-tool-heading ()
  "Title a session message tool call with a link to its destination."
  (omnigent-conversation-test--buffer
    (let (opened)
      (cl-letf (((symbol-function 'omnigent-sessions-visible)
                 (lambda ()
                   '(((id . "conv_reviewer") (title . "Reviewer")))))
                ((symbol-function 'omnigent-transport-get-session)
                 #'ignore)
                ((symbol-function 'omnigent-conversation-open)
                 (lambda (id title) (setq opened (list id title)))))
        (omnigent-conversation--event
         "response.output_item.done"
         '((item
            .
            ((id . "out")
             (type . "function_call")
             (call_id . "c1")
             (name . "mcp__omnigent__sys_session_message")
             (arguments
              .
              "{\"session_id\":\"conv_reviewer\",\"message\":\"Rebased\"}")))))
        (omnigent-conversation--transcript-render)
        (goto-char (point-min))
        (should (looking-at "▶ Messaged 1 session"))
        (search-forward "Message @Reviewer")
        (should-not (search-forward "sys_session_message" nil t))
        (goto-char (point-min))
        (search-forward "@Reviewer")
        (push-button (match-beginning 0))
        (should (equal opened '("conv_reviewer" "Reviewer")))))))

(ert-deftest
    omnigent-conversation-activity-heading-lowercases-later-parts
    ()
  "Capitalize only the first part of an activity heading."
  (should
   (equal
    (omnigent-conversation--activity-heading
     '(((type . "function_call")
        (name . "custom_tool"))
       ((type . "function_call")
        (name . "sys_session_message")
        (arguments
         . "{\"session_id\":\"conv_a\",\"message\":\"hi\"}"))))
    "Called 1 tool, messaged 1 session")))
(should
 (equal
  (omnigent-conversation--activity-heading
   '(((type . "function_call")
      (name . "mcp__omnigent__sys_session_create")
      (arguments . "{}"))
     ((type . "function_call")
      (name . "sys_session_create")
      (arguments . "{}"))))
  "Created 2 sessions"))

(ert-deftest omnigent-conversation-session-create-tool-heading ()
  "Title a session create call with a link to the session it created."
  (omnigent-conversation-test--buffer
    (let (opened)
      (cl-letf (((symbol-function 'omnigent-sessions-visible)
                 #'ignore)
                ((symbol-function 'omnigent-transport-get-session)
                 #'ignore)
                ((symbol-function 'omnigent-conversation-open)
                 (lambda (id title) (setq opened (list id title)))))
        (omnigent-conversation--event
         "response.output_item.done"
         '((item
            .
            ((id . "create")
             (type . "function_call")
             (call_id . "c1")
             (name . "mcp__omnigent__sys_session_create")
             (arguments . "{\"title\":\"Worker\"}")))))
        (omnigent-conversation--transcript-render)
        (goto-char (point-min))
        (should (looking-at "▶ Created 1 session"))
        (search-forward "Create session")
        (should-not (looking-at " @"))
        (omnigent-conversation--event
         "response.output_item.done"
         '((item
            .
            ((id . "create-output")
             (type . "function_call_output") (call_id . "c1")
             (output
              .
              "{\"conversation_id\":\"conv_worker\",\"title\":\"Worker\"}")))))
        (omnigent-conversation--transcript-render)
        (goto-char (point-min))
        (search-forward "Create session @Worker")
        (should-not (search-forward "sys_session_create" nil t))
        (goto-char (point-min))
        (search-forward "@Worker")
        (push-button (match-beginning 0))
        (should (equal opened '("conv_worker" "Worker")))))))

(ert-deftest omnigent-conversation-tool-output-failed-p ()
  "Detect failed tool results from the forms harnesses write."
  (dolist
      (text
       '("Exit code 128\nfatal: not a git repository"
         "<tool_use_error>File does not exist.</tool_use_error>"
         "make: *** [test] Error 2\n[exit code: 2]"
         "build failed\nProcess exited with code 1\n"
         "{\"error\": \"session_not_found\"}"
         "[{\"type\":\"text\",\"text\":\"{\\\"error\\\": \\\"refused\\\"}\"}]"
         "{\"output\": \"\", \"exit_code\": 3}"
         "{\"success\": false}"))
    (should
     (omnigent-conversation--tool-output-failed-p
      `((output . ,text)))))
  (dolist
      (text
       '("Exit code 0\nok"
         "all tests pass"
         "{\"queued\": true}"
         "[{\"type\":\"text\",\"text\":\"{\\\"queued\\\": true}\"}]"
         "{\"error\": null, \"exit_code\": 0}"
         "{\"error\": false}"
         "[1, 2]"))
    (should-not
     (omnigent-conversation--tool-output-failed-p
      `((output . ,text)))))
  (should
   (omnigent-conversation--tool-output-failed-p '((is_error . t))))
  (should-not (omnigent-conversation--tool-output-failed-p nil)))

(ert-deftest omnigent-conversation-tool-failed-result-icon ()
  "Mark a tool row as failed when its result reports a failure."
  (omnigent-conversation-test--buffer
    (cl-letf (((symbol-function 'omnigent-sessions-visible)
               (lambda ()
                 '(((id . "conv_reviewer") (title . "Reviewer")))))
              ((symbol-function 'omnigent-transport-get-session)
               #'ignore))
      (omnigent-conversation--event
       "response.output_item.done"
       '((item
          .
          ((id . "send")
           (type . "function_call")
           (call_id . "c1")
           (name . "mcp__omnigent__sys_session_message")
           (arguments
            .
            "{\"session_id\":\"conv_reviewer\",\"message\":\"hi\"}")))))
      (omnigent-conversation--event
       "response.output_item.done"
       '((item
          .
          ((id . "send-output")
           (type . "function_call_output") (call_id . "c1")
           (output
            .
            "[{\"type\":\"text\",\"text\":\"{\\\"error\\\": \\\"refused\\\"}\"}]")))))
      (omnigent-conversation--transcript-render)
      (goto-char (point-min))
      (should (search-forward "x Message @Reviewer" nil t))
      (should
       (eq
        (get-text-property (match-beginning 0) 'face)
        'omnigent-status-failed)))))

(ert-deftest omnigent-conversation-tool-headings-cover-pi-harness ()
  "Group Pi tool calls and preserve their independently expanded bodies."
  (omnigent-conversation-test--buffer
    (dolist (tool
             '(("bash" . "{\"command\":\"ls -la\"}")
               ("read" . "{\"path\":\"src/a.el\"}")
               ("edit" . "{\"path\":\"src/a.el\"}")))
      (omnigent-conversation--event
       "response.output_item.done"
       `((item
          .
          ((id . ,(concat "call-" (car tool)))
           (type . "function_call")
           (call_id . ,(concat "c-" (car tool)))
           (name . ,(car tool))
           (arguments . ,(cdr tool))))))
      (omnigent-conversation--event
       "response.output_item.done"
       `((item
          .
          ((id
            .
            ,(concat "out-" (car tool)))
           (type . "function_call_output")
           (call_id
            . ,(concat "c-" (car tool)))
           (output . "done"))))))
    (goto-char (point-min))
    (should (looking-at "▶ Ran 1 command, read 1 file, made 1 edit"))
    (should
     (eq (get-text-property (+ (point) 2) 'face) 'omnigent-shadow))
    (search-forward "ls -la")
    (should (invisible-p (match-beginning 0)))
    (goto-char (point-min))
    (omnigent-conversation-fold-at-point t)
    (should
     (looking-at "▼ Ran 1 command, read 1 file, made 1 edit\n\n▶"))
    (should
     (eq (get-text-property (+ (point) 2) 'face) 'omnigent-shadow))
    (forward-line 2)
    (should (equal (get-text-property (point) 'line-prefix) "    "))
    (should (equal (get-text-property (point) 'wrap-prefix) "     "))
    (should-not
     (eq (get-text-property (+ (point) 2) 'face) 'omnigent-shadow))
    (search-forward "ls -la")
    (goto-char (match-beginning 0))
    (should-not (invisible-p (point)))
    (omnigent-conversation-fold-at-point t)
    (search-forward "ls -la")
    (should-not (invisible-p (match-beginning 0)))
    (goto-char (point-min))
    (omnigent-conversation-fold-at-point nil)
    (search-forward "ls -la")
    (should (invisible-p (match-beginning 0)))
    (goto-char (point-min))
    (omnigent-conversation-fold-at-point t)
    (search-forward
     "```sh
ls -la
```")
    (should-not (invisible-p (match-beginning 0)))
    (should (string-match-p "edit src/a.el" (buffer-string)))
    (should (string-match-p "read src/a.el" (buffer-string)))
    (omnigent-conversation--event
     "response.output_item.added"
     '((item
        .
        ((id . "next-call")
         (type . "function_call")
         (call_id . "next")
         (name . "bash")
         (arguments . "{\"command\":\"pwd\"}")))))
    (goto-char (point-min))
    (should (looking-at "▼ Ran 2 commands, read 1 file, made 1 edit"))
    (search-forward
     "```sh
ls -la
```")
    (should-not (invisible-p (match-beginning 0)))
    (search-forward "pwd")
    (should-not (invisible-p (match-beginning 0)))))

(ert-deftest omnigent-conversation-keeps-tools-in-transcript-order ()
  "Keep consecutive tool calls between their surrounding messages."
  (omnigent-conversation-test--buffer
    (omnigent-conversation--event
     "response.created" '((response . ((id . "response")))))
    (dolist (item
             '(((id . "progress")
                (type . "message")
                (role . "assistant")
                (phase . "commentary")
                (content . "First update"))
               ((id . "one")
                (type . "function_call")
                (name . "shell"))
               ((id . "two")
                (type . "function_call")
                (name . "shell"))
               ((id . "update")
                (type . "message")
                (role . "assistant")
                (phase . "commentary")
                (content . "Second update"))
               ((id . "three")
                (type . "function_call")
                (name . "shell"))))
      (omnigent-conversation--event
       "response.output_item.done"
       `((item . ((response_id . "response") ,@item)))))
    (dolist (event
             '(("response.output_item.added" .
                ((item
                  .
                  ((id . "final")
                   (type . "message")
                   (role . "assistant")
                   (phase . "final_answer")
                   (response_id . "response")))))
               ("response.output_text.delta"
                .
                ((item_id . "final") (delta . "Final answer")))
               ("response.output_item.done" .
                ((item
                  .
                  ((id . "final")
                   (type . "message")
                   (role . "assistant")
                   (phase . "final_answer")
                   (response_id . "response")
                   (content . "Final answer")))))
               ("response.completed"
                .
                ((response . ((id . "response")))))))
      (omnigent-conversation--transcript-flush (current-buffer))
      (goto-char (point-min))
      (should (= 2 (how-many "^▶ Ran " (point-min) (point-max))))
      (dolist (label
               '("First update"
                 "Ran 2 commands"
                 "Second update"
                 "Ran 1 command"))
        (should (search-forward label nil t)))
      (omnigent-conversation--event (car event) (cdr event)))
    (goto-char (point-min))
    (should (= 1 (how-many "^Agent:$" (point-min) (point-max))))
    (dolist (label
             '("First update"
               "Ran 2 commands"
               "Second update"
               "Ran 1 command"
               "Final answer"))
      (should (search-forward label nil t)))))

(ert-deftest omnigent-conversation-tool-heading-precedence ()
  "Prefer descriptions, then MCP summaries, then generic headings."
  (omnigent-conversation-test--buffer
    (dolist
        (call
         '(("mcp__linear__get_issue"
            "{\"id\":123,\"description\":\"Find the issue\"}"
            "Find the issue")
           ("mcp__linear__get_issue"
            "{\"apiToken\":\"private\",\"id\":123,\"limit\":20,\"fields\":[\"title\"],\"query\":\"Open issues\"}"
            "Get issue · 123 · Open issues [linear]")
           ("linear__get_issue" "{}" "Get issue [linear]")
           ("other_tool"
            "{\"query\":\"hello\"}"
            "other_tool {\"query\":\"hello\"}")))
      (pcase-let ((`(,name ,arguments ,heading) call))
        (omnigent-conversation--event
         "response.output_item.done"
         `((item
            .
            ((id . ,heading)
             (call_id . ,heading)
             (type . "function_call")
             (name . ,name)
             (arguments . ,arguments)))))
        (should
         (string-match-p
          (concat
           "^▶ .* " (regexp-quote heading) "$")
          (buffer-string)))))))

(ert-deftest omnigent-conversation-native-tool-dispatch ()
  "Render native tool folds with adapter-specific arguments."
  (omnigent-conversation-test--buffer
    (dolist
        (call
         '(("shell"
            "{\"command\":\"/bin/zsh -lc 'pwd'\",\"cwd\":\"/repo\"}"
            "pwd"
            "cwd: /repo\n\n```sh\npwd\n```\n\nOutput:\n```\nresult\n```")
           ("Bash"
            "{\"command\":\"python -c 'print(1)'\",\"description\":\"Run Python\"}"
            "Run Python"
            "```python\nprint(1)\n```")
           ("web_search"
            "{\"query\":\"codex\"}"
            "Web Search"
            "{\"query\":\"codex\"}")
           ("WebSearch"
            "{\"query\":\"claude\"}"
            "Web Search"
            "{\"query\":\"claude\"}")
           ("WebFetch"
            "{\"url\":\"https://example.test\"}"
            "Web Fetch"
            "{\"url\":\"https://example.test\"}")
           ("apply_patch"
            "{\"changes\":[{\"path\":\"a.el\"},{\"path\":\"b.el\"}]}"
            "edit a.el, b.el"
            "Arguments:")
           ("Edit"
            "{\"file_path\":\"/repo/edit.el\"}"
            "edit /repo/edit.el"
            "Arguments:")
           ("Write"
            "{\"file_path\":\"/repo/write.el\"}"
            "edit /repo/write.el"
            "Arguments:")
           ("Read"
            "{\"file_path\":\"/repo/read.el\",\"offset\":2}"
            "Read /repo/read.el"
            "Arguments:\n{\"file_path\":\"/repo/read.el\",\"offset\":2}\n\nOutput:\nresult")
           ("turn_diff" "{}" nil nil)))
      (pcase-let* ((`(,name ,arguments ,heading ,body) call)
                   (item
                    `((name . ,name)
                      (arguments . ,arguments)
                      (call_id . ,name)))
                   (outputs (make-hash-table :test 'equal))
                   (inhibit-read-only t)
                   (start (point)))
        (puthash name '((output . "result")) outputs)
        (puthash name t omnigent-conversation--folds)
        (omnigent-conversation--tool-dispatch name item outputs)
        (let ((text (buffer-substring start (point))))
          (if heading
              (progn
                (should
                 (string-prefix-p
                  (concat "▼ ✓ " heading "\n" body) text))
                (when (member name '("shell" "Bash"))
                  (let ((fence (string-search "```" text)))
                    (should (get-text-property fence 'face text))))
                (when (member
                       name '("web_search" "WebSearch" "WebFetch"))
                  (should
                   (equal
                    text (concat "▼ ✓ " heading "\n" body "\n\n")))))
            (should (string-empty-p text))))))))

(ert-deftest omnigent-conversation-edit-tool-renders-diff-mode-patch
    ()
  "Keep edit details folded and render parsed patches with Diff mode faces."
  (omnigent-conversation-test--buffer
    (let
        ((item
          '((name . "Edit")
            (arguments
             .
             "{\"file_path\":\"/repo/file.el\",\"patch\":\"--- a/file.el\\n+++ b/file.el\\n@@ -1 +1 @@\\n-old\\n+new\\n\"}")
            (call_id . "edit")))
         (outputs (make-hash-table :test 'equal)))
      (puthash "edit" '((output . "Updated file.el")) outputs)
      (omnigent-conversation--tool-dispatch "edit" item outputs)
      (let* ((text (buffer-string))
             (patch-start (string-match "--- a/file.el" text)))
        (should (string-match-p "▶ ✓ edit /repo/file.el" text))
        (should patch-start)
        (should (get-text-property patch-start 'invisible text))
        (puthash "edit" t omnigent-conversation--folds)
        (let ((inhibit-read-only t))
          (erase-buffer)
          (omnigent-conversation--tool-dispatch "edit" item outputs))
        (let ((added (string-match "new" (buffer-string))))
          (should added)
          (should
           (memq
            'diff-indicator-added
            (ensure-list
             (or (get-text-property added 'face)
                 (get-text-property added 'font-lock-face))))))))))

(ert-deftest omnigent-conversation-shell-heading-prefers-description
    ()
  "Use the shell description when present and unwrap the command otherwise."
  (omnigent-conversation-test--buffer
    (omnigent-conversation--event
     "response.output_item.done"
     '((item
        .
        ((id . "described")
         (type . "function_call")
         (call_id . "c-described")
         (name . "shell")
         (arguments
          .
          "{\"command\":\"/bin/zsh -lc 'pwd'\",\"description\":\"Show current directory\"}")))))
    (omnigent-conversation--event
     "response.output_item.done"
     '((item
        .
        ((id . "fallback")
         (type . "function_call")
         (call_id . "c-fallback")
         (name . "shell")
         (arguments . "{\"command\":\"/bin/zsh -lc 'ls -la'\"}")))))
    (let ((text (buffer-string)))
      (should (string-match-p "^▶ .* Show current directory$" text))
      (should (string-match-p "^▶ .* ls -la$" text)))))

(ert-deftest
    omnigent-conversation-shell-heading-unwraps-quoted-login-shell
    ()
  "Strip /bin/zsh, -lc, and shell quotes from the tool heading."
  (should
   (equal
    (omnigent-conversation--unwrap-shell-command
     "/bin/zsh -lc \"rg -n pattern\\; echo done\"")
    "rg -n pattern\\; echo done"))
  (should
   (equal
    (omnigent-conversation--unwrap-shell-command
     "/bin/zsh -lc \"echo one\" \"echo two\"")
    "echo one\" \"echo two"))
  (should
   (equal
    (omnigent-conversation--unwrap-shell-command
     "/bin/zsh -lc \"unbalanced quote")
    "/bin/zsh -lc \"unbalanced quote"))
  (should
   (equal
    (omnigent-conversation--unwrap-shell-command
     "/bin/zsh -lc \"echo \\\"\"'foo\"")
    "echo \\\"\"'foo"))
  (should
   (equal
    (omnigent-conversation--unwrap-shell-command
     "/bin/zsh -lc \"python3 - <<'PY'\nprint(\\\"<\"'!doctype")
    "/bin/zsh -lc \"python3 - <<'PY'\nprint(\\\"<\"'!doctype"))
  (should
   (equal
    (omnigent-conversation--unwrap-shell-command
     "/bin/zsh -lc \"python3 - <<'PY'\nprint(\\\"<\"'!doctype\nPY'")
    "python3 - <<'PY'\nprint(\\\"<!doctype\nPY")))

(ert-deftest
    omnigent-conversation-inline-forms-survive-output-and-failure
    ()
  "Keep field edits and composer text while streaming and a resolve is pending."
  (omnigent-conversation-test--buffer
    (insert "composer")
    (omnigent-conversation--event
     "response.elicitation_request"
     '((elicitation_id . "question")
       (params
        .
        ((message . "Your name?")
         (requestedSchema
          .
          ((type . "object")
           (required . ["name"])
           (properties . ((name . ((type . "string")))))))))))
    (should
     (string-match-p "# Question\n\n> Your name?" (buffer-string)))
    (let* ((field
            (cl-find
             "name"
             omnigent-conversation--widgets
             :key
             (lambda (widget) (widget-get widget :field-name))
             :test #'equal))
           callback)
      (widget-value-set field "Alice")
      (omnigent-conversation--field-notify field)
      (omnigent-conversation--event
       "response.output_item.done"
       '((item
          .
          ((id . "a") (type . "message") (content . "answer")))))
      (should
       (equal
        (gethash
         "name" (omnigent-conversation-elicitation-draft "question"))
        "Alice"))
      (should (equal (widget-value field) "Alice"))
      (cl-letf (((symbol-function 'omnigent-transport--request)
                 (lambda (_session-id _method _path cb _data)
                   (setq callback cb))))
        (omnigent-conversation-elicitation-submit
         "question" 'accept nil)
        (should
         (string-match-p "Submitting\\.\\.\\." (buffer-string)))
        (funcall callback 500 '((detail . "No")))
        (should
         (gethash "question" omnigent-conversation--elicitations))
        (should (string-match-p "Alice" (buffer-string))))
      (goto-char (point-max))
      (insert " suffix")
      (should
       (equal
        (buffer-substring-no-properties
         omnigent-conversation--prompt-start (point-max))
        "composer suffix"))
      (omnigent-conversation--event
       "response.elicitation_resolved"
       '((elicitation_id . "question")))
      (should-not (string-match-p "Your name?" (buffer-string)))
      (should
       (equal
        (buffer-substring-no-properties
         omnigent-conversation--prompt-start (point-max))
        "composer suffix")))))

(ert-deftest omnigent-conversation-secret-stays-out-of-text-and-undo
    ()
  "Read a secret into the draft without retaining clear text in buffer or undo."
  (omnigent-conversation-test--buffer
    (buffer-enable-undo)
    (omnigent-conversation--event
     "response.elicitation_request"
     '((elicitation_id . "secret")
       (params
        .
        ((requestedSchema
          .
          ((type . "object")
           (properties
            .
            ((token
              .
              ((type . "string") (format . "password")))))))))))
    (let ((field
           (cl-find
            "token"
            omnigent-conversation--widgets
            :key
            (lambda (widget) (widget-get widget :field-name))
            :test #'equal)))
      (cl-letf (((symbol-function 'read-passwd)
                 (lambda (&rest _) "sensitive-value")))
        (omnigent-conversation--secret field)))
    (should
     (equal
      (gethash
       "token" (omnigent-conversation-elicitation-draft "secret"))
      "sensitive-value"))
    (should-not (string-match-p "sensitive-value" (buffer-string)))
    (should-not
     (string-match-p
      "sensitive-value" (format "%S" buffer-undo-list)))))

(ert-deftest
    omnigent-conversation-requests-arrive-in-order-without-moving-point
    ()
  "Keep pending requests oldest first and retain the point inside the composer."
  (omnigent-conversation-test--buffer
    (insert "draft")
    (dolist (id '("first" "second"))
      (omnigent-conversation--event
       "response.elicitation_request"
       `((elicitation_id . ,id) (params . ((message . ,id))))))
    (should (= (point) (point-max)))
    (should
     (equal
      (mapcar
       (lambda (request)
         (alist-get 'elicitation_id request))
       (omnigent-conversation-elicitations))
      '("first" "second")))
    (should
     (string-match-p
      "first\n\n.*\n\n# Question\n\n> second" (buffer-string)))))

(ert-deftest omnigent-conversation-schema-validation-shows-all-errors
    ()
  "Display every invalid field and select the first invalid field."
  (omnigent-conversation-test--buffer
    (omnigent-conversation--event
     "response.elicitation_request"
     '((elicitation_id . "q")
       (params
        .
        ((requestedSchema
          .
          ((type . "object")
           (required . ["first" "second"])
           (properties
            .
            ((first . ((type . "string")))
             (second . ((type . "string")))))))))))
    (let ((submit
           (cl-find
            'accept
            omnigent-conversation--widgets
            :key
            (lambda (widget) (widget-get widget :response-action)))))
      (omnigent-conversation--submit-widget submit)
      (should (= (how-many "Required" (point-min) (point-max)) 2))
      (should
       (= (point)
          (widget-get
           (cl-find
            "first"
            omnigent-conversation--widgets
            :key
            (lambda (widget) (widget-get widget :field-name))
            :test #'equal)
           :from))))))

(ert-deftest omnigent-conversation-forwarded-approval-options ()
  "Offer server-provided persistence choices and resolve against the child."
  (omnigent-conversation-test--buffer
    (omnigent-conversation--event
     "response.elicitation_request"
     '((elicitation_id . "forwarded")
       (params
        .
        ((target_session_id . "conv_child")
         (policy_name . "codex_native_mcp_elicitation")
         (_meta
          .
          ((codex_approval_kind . "mcp_tool_call")
           (persist . ["session" "always"])))))))
    (let ((buttons
           (mapcar #'widget-value omnigent-conversation--widgets))
          payload)
      (should (member "Approve for this session" buttons))
      (should (member "Always allow" buttons))
      (cl-letf
          (((symbol-function 'omnigent-transport--request)
            (lambda (session _method path _callback data)
              (should (equal session "conv_child"))
              (should
               (equal
                path
                "/v1/sessions/conv_child/elicitations/forwarded/resolve"))
              (setq payload data))))
        (widget-apply
         (cl-find
          "Always allow"
          omnigent-conversation--widgets
          :key #'widget-value
          :test #'equal)
         :action))
      (should
       (equal
        (json-parse-string (json-encode payload) :object-type 'alist)
        '((_meta . ((persist . "always"))) (action . "accept")))))))

(ert-deftest omnigent-conversation-command-remember-approval ()
  "Send the remember response that matches the server's approval fields."
  (dolist (case
           '((nil . ((execpolicy_amendment . ["git" "switch"])))
             ("fingerprint" .
              ((remember . t)
               (request_fingerprint . "fingerprint")))))
    (omnigent-conversation-test--buffer
      (omnigent-conversation--event
       "response.elicitation_request"
       `((elicitation_id . "command")
         (params
          .
          ((policy_name . "codex_native_command_approval")
           (execpolicy_amendment . ["git" "switch"]) ,@
           (when (car case)
             `((approval_request_fingerprint . ,(car case))))))))
      (let ((button
             (cl-find-if
              (lambda (widget)
                (string-prefix-p
                 "Approve and remember"
                 (widget-get widget :approval-choice)))
              (seq-filter
               (lambda (widget) (widget-get widget :approval-choice))
               omnigent-conversation--widgets)))
            payload)
        (should button)
        (cl-letf (((symbol-function 'omnigent-transport--request)
                   (lambda (_session _method _path _callback data)
                     (setq payload data))))
          (widget-apply button :action))
        (should
         (equal
          (json-parse-string (json-encode payload)
                             :object-type 'alist)
          `((content . ,(cdr case)) (action . "accept"))))))))

(ert-deftest omnigent-conversation-legacy-question-uses-question-text
    ()
  "Render legacy questions and send answers under their question text."
  (omnigent-conversation-test--buffer
    (omnigent-conversation--event
     "response.elicitation_request"
     '((elicitation_id . "legacy")
       (params
        .
        ((policy_name . "claude_native_ask_user_question")
         (content_preview
          .
          "AskUserQuestion({\"questions\":[{\"question\":\"Pick one\",\"options\":[{\"label\":\"One\"}]}]})")))))
    (let ((field
           (cl-find
            "Pick one"
            omnigent-conversation--widgets
            :key
            (lambda (widget) (widget-get widget :field-name))
            :test #'equal)))
      (should field)
      (widget-value-set field "One")
      (omnigent-conversation--field-notify field)
      (should-not
       (omnigent-conversation-elicitation-validate "legacy"))
      ;; Simulate a refresh interrupted after deleting the buttons.
      (let ((inhibit-read-only t))
        (dolist (widget omnigent-conversation--widgets)
          (when (eq (car widget) 'push-button)
            (widget-delete widget))))
      (omnigent-conversation--event
       "response.elicitation_resolved" '((elicitation_id . "legacy")))
      (should-not (string-match-p "Pick one" (buffer-string))))))

(ert-deftest omnigent-conversation-questions-other-and-multiple-values
    ()
  "Use question IDs and transmit editable Other answers and multiple choices."
  (omnigent-conversation-test--buffer
    (omnigent-conversation--event
     "response.elicitation_request"
     '((elicitation_id . "q")
       (params
        .
        ((policy_name . "codex_native_request_user_input")
         (message . "Codex needs input")
         (ask_user_question
          .
          ((questions
            .
            [((id . "choice")
              (question . "Pick")
              (isOther . t)
              (options . [((label . "One")) ((label . "Two"))]))
             ((id . "many")
              (question . "Several")
              (multiSelect . t)
              (isOther . :json-false)
              (options . [((label . "A")) ((label . "B"))]))])))))))
    (should
     (string-match-p
      "# Question\n\n> Codex needs input" (buffer-string)))
    (should (string-match-p "Submit" (buffer-string)))
    (dolist (label '("One" "Two" "Other"))
      (should (string-match-p label (buffer-string))))
    (should (omnigent-conversation-elicitation-validate "q"))
    (dolist (entry '(("choice" . "Custom") ("many" . ("A" "B"))))
      (let ((field
             (cl-find
              (car entry)
              omnigent-conversation--widgets
              :key
              (lambda (widget) (widget-get widget :field-name))
              :test #'equal)))
        (widget-value-set field (cdr entry))
        (omnigent-conversation--field-notify field)
        (dolist (property '(line-prefix wrap-prefix))
          (should
           (equal
            (get-text-property
             (widget-get field :from) property)
            "   ")))))
    (should-not (omnigent-conversation-elicitation-validate "q"))
    (let (payload)
      (cl-letf (((symbol-function 'omnigent-transport--request)
                 (lambda (_session-id _method _path _callback data)
                   (setq payload data))))
        (omnigent-conversation-elicitation-submit "q" 'accept nil))
      (let ((content (alist-get "content" payload nil nil #'equal)))
        (should (equal (gethash "choice" content) "Custom"))
        (should (equal (gethash "many" content) ["A" "B"]))))))

(ert-deftest
    omnigent-conversation-external-url-has-no-response-actions
    ()
  "Render external URLs as links and internal approval URLs as actions."
  (omnigent-conversation-test--buffer
    (omnigent-conversation--event
     "response.elicitation_request"
     '((elicitation_id . "external")
       (params . ((url . "https://example.test/")))))
    (should-not
     (cl-some
      (lambda (widget)
        (widget-get widget :response-action))
      omnigent-conversation--widgets))
    (omnigent-conversation--event
     "response.elicitation_request"
     '((elicitation_id . "approval")
       (params . ((url . "/approve/id")))))
    (goto-char omnigent-conversation--request-start)
    (should
     (search-forward "# Approval required\n\n[Approve] [Decline]"
                     omnigent-conversation--pending-start t))))

(ert-deftest
    omnigent-conversation-approval-card-renders-structured-command-details
    ()
  "Render command details as Markdown and keep the response buttons active."
  (omnigent-conversation-test--buffer
    (omnigent-conversation--event
     "response.elicitation_request"
     '((elicitation_id . "command")
       (params
        .
        ((policy_name . "internal-policy")
         (phase . "internal-phase")
         (content_preview . "raw-preview")
         (message . "Run a command")
         (reason . "First line\nSecond line")
         (command . "printf '%s' value")
         (cwd . "/work tree")))))
    (goto-char omnigent-conversation--request-start)
    (should
     (looking-at-p
      (regexp-quote
       (concat
        "# Approval required\n\n> First line\n> Second line\n\n"
        "```\nprintf '%s' value\n```\n\n> cwd: `/work tree`\n\n[Approve] [Decline]"))))
    (should
     (get-text-property (point) 'omnigent-conversation-markdown-done))
    (should (equal (get-text-property (point) 'line-prefix) "   "))
    (should (equal (get-text-property (point) 'wrap-prefix) "   "))
    (should-not
     (re-search-forward
      "internal-policy\\|internal-phase\\|raw-preview"
      omnigent-conversation--pending-start t))
    (should
     (equal
      (mapcar
       (lambda (widget)
         (widget-get widget :response-action))
       omnigent-conversation--widgets)
      '(decline accept)))))

(defun omnigent-conversation-test--approval-text (params)
  "Return the approval block rendered for PARAMS without its buttons."
  (omnigent-conversation-test--buffer
    (omnigent-conversation--event
     "response.elicitation_request"
     `((elicitation_id . "whole-call") (params . ,params)))
    (goto-char omnigent-conversation--request-start)
    (buffer-substring-no-properties
     (point) (search-forward "[Approve]"))))

(ert-deftest omnigent-conversation-approval-shows-whole-claude-command
    ()
  "Show a Claude command and its other input from `tool_input'."
  (let ((command (concat "echo " (make-string 2000 ?x))))
    (should
     (equal
      (omnigent-conversation-test--approval-text
       `((policy_name . "claude_native_permission")
         (message . "Claude wants to call **Bash**")
         (content_preview . "Bash({\"command\": \"echo xx")
         (tool_input
          .
          ((command . ,command)
           (description . "Print a long line")
           (timeout . 600)))))
      (concat
       "# Approval required\n\n"
       "> Claude wants to call **Bash**\n\n"
       "> Print a long line\n\n"
       "```\n"
       command
       "\n```\n\n"
       "Input:\n\n```json\n{\n  \"timeout\": 600\n}\n```\n\n"
       "[Approve]")))))

(ert-deftest omnigent-conversation-approval-shows-whole-tool-input ()
  "Show a non-shell tool's whole `tool_input' as JSON."
  (should
   (equal
    (omnigent-conversation-test--approval-text
     '((policy_name . "claude_native_permission")
       (message . "Claude wants to call **WebFetch**")
       (tool_input
        . ((url . "https://example.com") (prompt . "Summarize")))))
    (concat
     "# Approval required\n\n"
     "> Claude wants to call **WebFetch**\n\n"
     "Input:\n\n```json\n{\n  \"url\": \"https://example.com\",\n"
     "  \"prompt\": \"Summarize\"\n}\n```\n\n"
     "[Approve]"))))

(ert-deftest omnigent-conversation-approval-shows-codex-grants ()
  "Show Codex grants without repeating its command or reason."
  (should
   (equal
    (omnigent-conversation-test--approval-text
     '((policy_name . "codex_native_permission")
       (message . "Codex wants to run a command")
       (reason . "Install the package")
       (command . "pip install foo")
       (cwd . "/repo")
       (tool_input
        .
        ((command . "pip install foo")
         (kind . "command")
         (networkApprovalContext
          . ((host . "pypi.org") (protocol . "https")))
         (additionalPermissions
          .
          ((fileSystem . ((write . ["/repo/build"])))
           (network . ((enabled . t)))))
         (environmentId . "env_1")
         (description . "Install the package")))))
    (concat
     "# Approval required\n\n"
     "> Install the package\n\n"
     "```\npip install foo\n```\n\n"
     "> cwd: `/repo`\n\n"
     "Grants requested:\n\n"
     "- Network host: `https://pypi.org`\n"
     "- File system write: `/repo/build`\n"
     "- Network: enabled\n"
     "- Environment: `env_1`\n\n"
     "[Approve]"))))

(ert-deftest omnigent-conversation-approval-shows-file-edit-diff ()
  "Show a Claude file edit as a diff of its whole input."
  (should
   (equal
    (omnigent-conversation-test--approval-text
     '((policy_name . "claude_native_permission")
       (message . "Claude wants to call **Edit**")
       (file_edit
        .
        ((tool_name . "Edit")
         (tool_input
          .
          ((file_path . "/repo/a.el")
           (old_string . "(old)\n(same)")
           (new_string . "(new)")))))))
    (concat
     "# Approval required\n\n"
     "> Claude wants to call **Edit**\n\n"
     "> File: `/repo/a.el`\n\n"
     "```diff\n-(old)\n-(same)\n+(new)\n```\n\n"
     "[Approve]")))
  (should
   (string-search
    "```diff\n-a\n+b\n@@ @@\n-c\n+d\n```"
    (omnigent-conversation-test--approval-text
     '((policy_name . "claude_native_permission")
       (file_edit
        .
        ((tool_name . "MultiEdit")
         (tool_input
          .
          ((file_path . "/repo/a.el")
           (edits
            .
            [((old_string . "a") (new_string . "b"))
             ((old_string . "c") (new_string . "d"))])))))))))
  (should
   (string-search
    "> File: `/repo/new.el`\n\n```diff\n+line 1\n+line 2\n```"
    (omnigent-conversation-test--approval-text
     '((policy_name . "claude_native_permission")
       (file_edit
        .
        ((tool_name . "Write")
         (tool_input
          .
          ((file_path . "/repo/new.el")
           (content . "line 1\nline 2\n"))))))))))

(ert-deftest omnigent-conversation-quote-response-appends-to-prompt ()
  "Quote selected agent lines after the draft and before attachments."
  (omnigent-conversation-test--buffer
    (omnigent-conversation--snapshot
     200
     '((items
        .
        [((id . "reply")
          (type . "message") (role . "assistant")
          (content . "First line\n\nLast line"))])
       (pending_inputs . []) (pending_elicitations . [])))
    (let (start
          end)
      (goto-char (point-min))
      (search-forward "First line")
      (setq start (match-beginning 0))
      (search-forward "Last line")
      (setq end (point))
      (omnigent-conversation-quote-response start end)
      (should (= (point) (point-max)))
      (should
       (equal
        (buffer-substring-no-properties
         omnigent-conversation--prompt-start (point-max))
        "> First line\n> \n> Last line"))
      (insert "\n\nWhat about this?")
      (omnigent--attachment-set '("notes.txt"))
      (goto-char start)
      (omnigent-conversation-quote-response start end)
      (should
       (equal
        (buffer-substring-no-properties
         omnigent-conversation--prompt-start
         (car (omnigent--attachment-bounds)))
        (concat
         "> First line\n> \n> Last line"
         "\n\nWhat about this?\n\n"
         "> First line\n> \n> Last line")))
      (should (= (point) (car (omnigent--attachment-bounds))))
      (should (equal (omnigent--attachment-paths) '("notes.txt")))
      (should-error
       (omnigent-conversation-quote-response
        omnigent-conversation--prompt-start (point-max))
       :type 'user-error))))

(defun omnigent-conversation-test--quote-snapshot ()
  "Load one agent reply with the text \"Selected text\"."
  (omnigent-conversation--snapshot
   200
   '((items
      .
      [((id . "reply")
        (type . "message") (role . "assistant")
        (content . "Selected text"))])
     (pending_inputs . []) (pending_elicitations . []))))

(defun omnigent-conversation-test--quote (&optional prefix)
  "Quote \"Selected text\" with PREFIX as the prefix argument."
  (goto-char (point-min))
  (search-forward "Selected text")
  (let ((current-prefix-arg prefix)
        (transient-mark-mode t))
    (push-mark (match-beginning 0) nil t)
    (cl-letf (((symbol-function 'pop-to-buffer) #'ignore))
      (call-interactively #'omnigent-conversation-quote-response))))

(ert-deftest
    omnigent-conversation-quote-response-prefix-uses-edit-buffer
    ()
  "Open an edit buffer with a prefix and keep appending to it afterwards."
  (omnigent-conversation-test--buffer
    (omnigent-conversation-test--quote-snapshot)
    (insert "Keep this draft")
    (omnigent-conversation-test--quote '(4))
    (let ((edit omnigent-conversation--quote-edit-buffer))
      (should (buffer-live-p edit))
      (should
       (equal
        (buffer-local-value 'major-mode edit)
        'omnigent-quote-edit-mode))
      (with-current-buffer edit
        (should (derived-mode-p 'markdown-mode))
        (should (string-match-p "C-c C-c" header-line-format))
        (should (string-match-p "C-c C-s" header-line-format))
        (should (string-match-p "C-c C-k" header-line-format)))
      (omnigent-conversation-test--quote)
      (should (eq edit omnigent-conversation--quote-edit-buffer))
      (should
       (equal
        (with-current-buffer edit
          (buffer-string))
        "> Selected text\n\n> Selected text"))
      (should
       (equal
        (buffer-substring-no-properties
         omnigent-conversation--prompt-start (point-max))
        "Keep this draft"))
      (kill-buffer edit)
      (omnigent-conversation-test--quote)
      (should
       (equal
        (buffer-substring-no-properties
         omnigent-conversation--prompt-start (point-max))
        "Keep this draft\n\n> Selected text")))))

(ert-deftest omnigent-quote-edit-commit-sends-from-composer ()
  "Send the edited text from the composer and drop the edit buffer.
Pass the prefix argument through to choose steering or queueing."
  (omnigent-conversation-test--buffer
    (omnigent-conversation-test--quote-snapshot)
    (omnigent-conversation-test--quote '(4))
    (let ((source (current-buffer))
          (edit omnigent-conversation--quote-edit-buffer)
          sent)
      (with-current-buffer edit
        (goto-char (point-max))
        (insert "\n\nWhy?\n")
        (cl-letf (((symbol-function 'quit-window) #'ignore)
                  ((symbol-function 'pop-to-buffer) #'ignore)
                  ((symbol-function 'omnigent-conversation-send)
                   (lambda (&optional invert)
                     (push (list
                            (current-buffer)
                            (buffer-substring-no-properties
                             omnigent-conversation--prompt-start
                             (point-max))
                            invert)
                           sent))))
          (let ((current-prefix-arg '(4)))
            (call-interactively #'omnigent-quote-edit-commit))))
      (should-not (buffer-live-p edit))
      (should (equal sent `((,source "> Selected text\n\nWhy?" (4)))))
      (should (eq source (current-buffer))))))


(ert-deftest omnigent-quote-edit-completes-mentions ()
  "Complete @ mentions in the edit buffer as in the composer.
A completed file goes in an attachment block that DEL removes, later
quotes go before the block, and commit moves the block to the composer."
  (omnigent-conversation-test--buffer
    (omnigent-conversation-test--quote-snapshot)
    (omnigent-conversation-test--quote '(4))
    (let* ((source (current-buffer))
           (id omnigent-conversation-session-id)
           (edit omnigent-conversation--quote-edit-buffer)
           (omnigent--file-search-support
            (list
             omnigent-transport--generation
             (cons (list id) 'unsupported)))
           sent)
      (with-current-buffer edit
        (should (equal omnigent-conversation-session-id id))
        (puthash
         ""
         '(((name . "README.md")) ((name . "NOTES.md")))
         omnigent--file-completion-cache)
        (goto-char (point-max))
        (let ((completion-in-region-function #'completion--in-region)
              (completion-cycle-threshold nil))
          (insert "\n\nSee @NOT")
          (completion-at-point)
          (should (equal (omnigent--attachment-paths) '("NOTES.md")))
          ;; Delete the attachment from just after its name.
          (goto-char (1- (point-max)))
          (call-interactively (key-binding (kbd "DEL")))
          (should-not (omnigent--attachment-paths))
          (goto-char (point-max))
          (insert "@READ")
          (completion-at-point))
        (should (equal (omnigent--attachment-paths) '("README.md"))))
      (omnigent-conversation-test--quote)
      (with-current-buffer edit
        (should
         (string-prefix-p
          "> Selected text\n\nSee \n\n> Selected text\n\n[Attached"
          (buffer-substring-no-properties (point-min) (point-max))))
        (cl-letf (((symbol-function 'quit-window) #'ignore)
                  ((symbol-function 'pop-to-buffer) #'ignore)
                  ((symbol-function 'omnigent-conversation-send)
                   (lambda (&optional _invert)
                     (push (list
                            (buffer-substring-no-properties
                             omnigent-conversation--prompt-start
                             (car (omnigent--attachment-bounds)))
                            (omnigent--attachment-paths))
                           sent))))
          (omnigent-quote-edit-commit)))
      (should-not (buffer-live-p edit))
      (should
       (equal
        sent
        '(("> Selected text\n\nSee \n\n> Selected text"
           ("README.md")))))
      (should (eq source (current-buffer))))))

(ert-deftest omnigent-quote-edit-side-chat-sends-in-side-chat ()
  "Send the edited text in a new side chat with the prefix argument."
  (omnigent-conversation-test--buffer
    (let ((side (current-buffer))
          callback
          sent
          quit-windows)
      (omnigent-conversation-test--buffer
        (omnigent-conversation-test--quote-snapshot)
        (omnigent-conversation-test--quote '(4))
        (let ((edit omnigent-conversation--quote-edit-buffer))
          (cl-letf (((symbol-function
                      'omnigent-conversation-side-chat)
                     (lambda (result) (setq callback result)))
                    ((symbol-function 'quit-window)
                     (lambda (&optional _kill window)
                       (push window quit-windows)))
                    ((symbol-function 'omnigent-conversation-send)
                     (lambda (&optional invert)
                       (push (list
                              (current-buffer)
                              (buffer-substring-no-properties
                               omnigent-conversation--prompt-start
                               (point-max))
                              invert)
                             sent))))
            (with-current-buffer edit
              (let ((current-prefix-arg '(4)))
                (call-interactively #'omnigent-quote-edit-side-chat)))
            (should callback)
            (should-not sent)
            (funcall callback 200 side))
          (should-not (buffer-live-p edit))
          ;; The side chat may hold the selected window: never quit it.
          (should-not (memq nil quit-windows))))
      (should (equal sent `((,side "> Selected text" (4))))))))

(ert-deftest
    omnigent-conversation-composer-continuation-indentation-is-display-only
    ()
  "Indent both explicit and visual continuations without changing sent text."
  (omnigent-conversation-test--buffer
    (should
     (= (+ (string-width
            (overlay-get
             omnigent-conversation--busy-overlay 'before-string))
           (- omnigent-conversation--prompt-start
              omnigent-conversation--composer-label))
        3))
    (insert "first\nsecond")
    (should
     (equal
      (buffer-substring-no-properties
       omnigent-conversation--prompt-start (point-max))
      "first\nsecond"))
    (should-not
     (get-text-property
      omnigent-conversation--prompt-start 'line-prefix))
    (should
     (equal
      (get-text-property
       (+ omnigent-conversation--prompt-start 6) 'line-prefix)
      "   "))
    (should
     (equal
      (get-text-property
       omnigent-conversation--prompt-start 'wrap-prefix)
      "   "))))

(ert-deftest omnigent-diff-reuses-buffer-and-keeps-it-on-failure ()
  "Keep the Omnigent Diff buffer when a PR diff fetch fails."
  (save-window-excursion
    (let (buffer)
      (unwind-protect
          (progn
            (omnigent--diff-result
             "diff-test" "file" 200 "first diff\n")
            (setq buffer (current-buffer))
            (should (eq major-mode 'omnigent-diff-mode))
            (omnigent--diff-result "diff-test" "file" 500 "bad")
            (should (equal (buffer-string) "first diff\n"))
            (omnigent--diff-result
             "diff-test" "file" 200 "new diff\n")
            (should (eq buffer (current-buffer)))
            (should (equal (buffer-string) "new diff\n")))
        (when (buffer-live-p buffer)
          (kill-buffer buffer))))))

(ert-deftest omnigent-workspace-diff-keymaps ()
  "Display the workspace patch from both keymaps with the local home directory."
  (let ((omnigent-sessions
         '(((id . "diff-test")
            (title . "Diff test")
            (workspace . "/workspace")
            (host_id . "runner"))))
        (omnigent-host-address-function
         (lambda (_) (ert-fail "Unexpected workspace host lookup")))
        displayed)
    (cl-letf (((symbol-function 'omnigent-transport-request)
               (lambda (_method _path callback)
                 (funcall callback 403 nil)))
              ((symbol-function 'omnigent-workspace--fetch-diff)
               (lambda (id callback)
                 (should (equal id "diff-test"))
                 (funcall callback 200 "workspace patch")))
              ((symbol-function 'pop-to-buffer)
               (lambda (buffer &rest _) (push buffer displayed))))
      (unwind-protect
          (progn
            (omnigent-conversation-test--buffer
              (setq omnigent-conversation-session-id "diff-test")
              (call-interactively (key-binding (kbd "C-c C-g"))))
            (with-temp-buffer
              (omnigent-session-mode)
              (let ((inhibit-read-only t))
                (insert
                 (propertize "Diff test"
                             'omnigent-session-id
                             "diff-test")))
              (goto-char (point-min))
              (call-interactively #'omnigent-workspace-diff))
            (should (= (length displayed) 2))
            (should (eq (car displayed) (cadr displayed)))
            (with-current-buffer (car displayed)
              (should (eq major-mode 'omnigent-diff-mode))
              (should (equal (buffer-string) "workspace patch"))
              (should
               (equal default-directory (expand-file-name "~/")))))
        (when-let* ((buffer
                     (get-buffer
                      "*omnigent-diff: diff-test:workspace*")))
          (kill-buffer buffer))))))

(ert-deftest omnigent-workspace-diff-fetches-and-displays-server-patch
    ()
  "Display the patch from the changed path and file contents returned by the server."
  (let (paths
        displayed)
    (omnigent-conversation-test--buffer
      (cl-letf (((symbol-function 'omnigent-transport--request)
                 (lambda (_id method path callback &optional _)
                   (if (string-suffix-p "/GetCapabilities" path)
                       (funcall callback 200 '((capabilities . [])))
                     (should (equal method "GET"))
                     (push path paths)
                     (if (string-suffix-p "/changes" path)
                         (funcall callback
                                  200
                                  '((data
                                     . [((path . "src/some file"))])))
                       (funcall callback
                                200
                                '((before . "old\n")
                                  (after . "new\n")))))))
                ((symbol-function 'pop-to-buffer)
                 (lambda (buffer &rest _) (setq displayed buffer))))
        (call-interactively (key-binding (kbd "C-c C-g")))
        (should
         (equal
          (nreverse paths)
          '("/v1/sessions/conv_test/resources/environments/default/changes"
            "/v1/sessions/conv_test/resources/environments/default/diff/src/some%20file")))
        (should (buffer-live-p displayed))
        (unwind-protect
            (with-current-buffer displayed
              (should (eq major-mode 'omnigent-diff-mode))
              (should (equal omnigent--workspace-id "conv_test"))
              (should (search-forward "-old\n+new"))
              (let ((transient-mark-mode t)
                    (patch (current-buffer)))
                (set-mark (line-beginning-position))
                (activate-mark)
                (with-temp-buffer
                  (let ((draft (current-buffer)))
                    (setq-local omnigent-conversation--prompt-start 1)
                    (insert "Existing draft")
                    (with-current-buffer patch
                      (cl-letf (((symbol-function 'read-string)
                                 (lambda (&rest _) "Explain this"))
                                ((symbol-function
                                  'omnigent-conversation-open)
                                 (lambda (id)
                                   (should (equal id "conv_test"))
                                   draft)))
                        (call-interactively
                         (key-binding (kbd "C-c a")))))
                    (should
                     (equal
                      (buffer-string)
                      "Existing draft\nsrc/some file:1 (new): Explain this\n"))))))
          (kill-buffer displayed))))))

(ert-deftest omnigent-workspace-diff-directory ()
  "Use the local home directory for a pull request diff."
  (save-window-excursion
    (let ((omnigent-sessions
           '(((id . "mapping")
              (host_id . "runner")
              (workspace . "/workspace"))))
          (omnigent-host-address-function
           (lambda (_) (ert-fail "Unexpected workspace host lookup")))
          buffer)
      (unwind-protect
          (progn
            (omnigent--diff-result "mapping" "src/file" 200 "diff\n")
            (setq buffer (current-buffer))
            (should
             (equal default-directory (expand-file-name "~/"))))
        (when (buffer-live-p buffer)
          (kill-buffer buffer))))))

(ert-deftest omnigent-session-list-opens-before-websocket ()
  "Show the session list and load its REST rows before the WebSocket opens."
  (save-window-excursion
    (let ((omnigent-sessions-updates nil)
          (omnigent--refresh-timer nil)
          (omnigent-open-session-list-on-connect t)
          (omnigent-sessions nil)
          (omnigent-sessions--watched-ids nil)
          (omnigent-sessions--project-lists
           (make-hash-table :test 'equal))
          (omnigent-sessions--refresh-number 0)
          (omnigent-sessions-change-hook '(omnigent-session-render))
          opened
          rest-response)
      (unwind-protect
          (cl-letf (((symbol-function
                      'omnigent-transport-start-session-updates)
                     (lambda (_frame _error callback)
                       (setq opened callback)
                       (omnigent-transport--make-session-updates)))
                    ((symbol-function
                      'omnigent-transport-list-sessions)
                     (lambda (callback &rest _)
                       (setq rest-response callback)))
                    ((symbol-function
                      'omnigent-session--refresh-resources)
                     #'ignore)
                    ((symbol-function
                      'omnigent-sessions-refresh-projects)
                     #'ignore)
                    ((symbol-function 'run-at-time) #'ignore))
            (omnigent--start)
            (should (get-buffer-window "*omnigent-sessions*"))
            (funcall rest-response
                     200
                     '((data
                        .
                        [((id . "conv_initial")
                          (title . "Initial session"))])))
            (should
             (equal
              (omnigent-session-updates-session-ids
               omnigent-sessions-updates)
              '("conv_initial")))
            (with-current-buffer "*omnigent-sessions*"
              (should
               (string-match-p "Initial session" (buffer-string))))
            (omnigent-session-list)
            (should-not (get-buffer-window "*omnigent-sessions*"))
            (funcall opened)
            (should-not (get-buffer-window "*omnigent-sessions*")))
        (when-let* ((buffer (get-buffer "*omnigent-sessions*")))
          (kill-buffer buffer))))))

(ert-deftest omnigent-session-list-stays-closed-when-disabled ()
  "Keep the session list closed when automatic opening is disabled."
  (save-window-excursion
    (let ((omnigent-sessions-updates nil)
          (omnigent--refresh-timer nil)
          (omnigent-open-session-list-on-connect nil)
          opened)
      (cl-letf (((symbol-function
                  'omnigent-transport-start-session-updates)
                 (lambda (_frame _error callback)
                   (setq opened callback)
                   'updates))
                ((symbol-function 'omnigent-session-refresh) #'ignore)
                ((symbol-function 'omnigent-sessions-refresh-projects)
                 #'ignore)
                ((symbol-function 'run-at-time) #'ignore))
        (omnigent--start)
        (funcall opened)
        (should-not (get-buffer-window "*omnigent-sessions*"))))))

(ert-deftest omnigent-refresh-timer-restarts-and-stops-on-reset ()
  "Schedule the next refresh in 60 seconds and cancel the timer on reset."
  (let ((omnigent--refresh-timer nil)
        (omnigent-session--resource-timer nil)
        (omnigent-sessions--refresh-state nil)
        (omnigent-sessions-updates 'updates)
        (calls 0)
        canceled)
    (cl-letf (((symbol-function 'run-at-time)
               (lambda (seconds repeat function)
                 (should (= seconds 60))
                 (should-not repeat)
                 (should (eq function #'omnigent-session-refresh))
                 (cl-incf calls)
                 'timer))
              ((symbol-function 'timerp)
               (lambda (timer) (eq timer 'timer)))
              ((symbol-function 'cancel-timer)
               (lambda (timer) (setq canceled timer)))
              ((symbol-function 'omnigent-transport-list-sessions)
               (lambda (callback)
                 (funcall callback 200 '((data . [])))))
              ((symbol-function 'omnigent-sessions--refreshed)
               #'ignore))
      (omnigent--start)
      (omnigent--start)
      (should (= calls 1))
      (omnigent-session-refresh)
      (should (= calls 2))
      (should (eq canceled 'timer))
      (setq canceled nil)
      (omnigent--reset)
      (should (eq canceled 'timer))
      (should-not omnigent--refresh-timer))))

(ert-deftest omnigent-session-row-indicator-column ()
  "Align pending and unread indicators and propagate root requests."
  (let ((omnigent-session--last-visits (make-hash-table :test 'equal))
        (omnigent-session--visiting nil)
        (omnigent-session--folded-projects nil)
        (omnigent-sessions
         '(((id . "pending")
            (title . "Pending")
            (updated_at . 3)
            (pending_elicitations_count . 1))
           ((id . "updated") (title . "Updated") (updated_at . 2)))))
    (puthash "pending" 1 omnigent-session--last-visits)
    (puthash "updated" 1 omnigent-session--last-visits)
    (unwind-protect
        (with-current-buffer (get-buffer-create "*omnigent-sessions*")
          (omnigent-session-mode)
          (cl-letf (((symbol-function 'omnigent--session-age)
                     (lambda (_) "1hr")))
            (omnigent-session-render)
            (goto-char (point-min))
            (dolist (row
                     '(("Pending ! 1hr" omnigent-status-attention)
                       ("Updated ● 1hr" omnigent-status-unread)))
              (search-forward (car row))
              (should
               (eq
                (get-text-property (- (point) 5) 'face) (cadr row)))
              (should
               (equal
                (get-text-property
                 (- (point) 6) 'display)
                '(space :align-to (- right 6)))))
            (let ((omnigent-session--folded-projects '(unassigned)))
              (omnigent-session-render)
              (should (looking-at "▸ Unassigned !$"))
              (should
               (eq
                (get-text-property (point) 'face)
                'omnigent-status-attention)))
            (setq omnigent-session--visiting "updated")
            (omnigent-session-render)
            (goto-char (point-min))
            (search-forward "Updated")
            (should
             (equal
              (get-text-property (1- (point)) 'face)
              '(omnigent-session-current omnigent-default)))
            (should
             (equal
              (get-text-property (line-end-position) 'face)
              '(omnigent-session-current omnigent-default)))
            (setq omnigent-session--visiting "pending")
            (omnigent-session-render)
            (goto-char (point-min))
            (search-forward "Pending")
            (should
             (equal
              (get-text-property (1- (point)) 'face)
              '(omnigent-session-current omnigent-status-attention)))
            (search-forward "!")
            (should
             (equal
              (get-char-property (1- (point)) 'face)
              '(omnigent-session-current omnigent-status-attention)))
            (search-forward "Updated")
            (should
             (eq
              (get-text-property (1- (point)) 'face)
              'omnigent-status-unread))
            (should-not (overlays-at (line-beginning-position)))))
      (kill-buffer "*omnigent-sessions*"))))

(ert-deftest omnigent-session-updated-age-has-dot-only-when-idle ()
  "Place a dot before the age of an updated idle session."
  (let ((omnigent-session--last-visits (make-hash-table :test 'equal))
        (omnigent-sessions-truncated nil))
    (unwind-protect
        (with-current-buffer (get-buffer-create "*omnigent-sessions*")
          (omnigent-session-mode)
          (puthash "updated" 1 omnigent-session--last-visits)
          (cl-letf (((symbol-function 'omnigent--session-age)
                     (lambda (_) "1hr")))
            (dolist (state
                     '(nil
                       ((busy . t) (current_task_status . "failed"))
                       ((status . "running"))
                       ((status . "waiting"))
                       ((status . "idle") (busy . t))))
              (let ((omnigent-sessions
                     (list
                      (append
                       '((id . "updated")
                         (title . "Title")
                         (updated_at . 2))
                       state))))
                (omnigent-session-render)
                (goto-char (point-min))
                (search-forward "Title ")
                (should
                 (eq
                  (not (null omnigent--indicators))
                  (not
                   (null
                    (and state
                         (not (assq 'archived state))
                         (not (member '(status . "idle") state)))))))
                (should
                 (eq
                  (get-text-property (line-beginning-position) 'face)
                  (cond
                   ((member '(status . "idle") state)
                    'omnigent-default)
                   (state
                    'omnigent-status-running)
                   (t
                    'omnigent-status-unread))))
                (should
                 (looking-at
                  (cond
                   ((not state)
                    "● 1hr$")
                   ((member '(status . "idle") state)
                    "1hr$")
                   (t
                    "⣼ 1hr$"))))))))
      (kill-buffer "*omnigent-sessions*"))))

(ert-deftest omnigent-session-side-window-size ()
  "Pass the configured width to the session side window."
  (let ((omnigent-side-window-width 32)
        action)
    (unwind-protect
        (cl-letf (((symbol-function 'display-buffer-in-side-window)
                   (lambda (_buffer settings)
                     (setq action settings))))
          (omnigent-session-list)
          (should (equal (alist-get 'window-width action) 32)))
      (when-let* ((buffer (get-buffer "*omnigent-sessions*")))
        (kill-buffer buffer)))))

(ert-deftest omnigent-open-keeps-session-side-window ()
  "Open the selected conversation in the main window, leaving sessions visible."
  (save-window-excursion
    (let ((omnigent-sessions
           '(((id . "side-test") (title . "Side test"))))
          (omnigent-sessions--buffers nil)
          buffer)
      (cl-letf (((symbol-function 'omnigent-transport--send-request)
                 #'ignore)
                ((symbol-function
                  'omnigent-transport-start-session-stream)
                 (lambda (&rest _) nil)))
        (unwind-protect
            (progn
              (omnigent-session-list)
              (select-window
               (get-buffer-window "*omnigent-sessions*"))
              (forward-line 1)
              (omnigent-session-open-at-point)
              (setq buffer (current-buffer))
              (should (derived-mode-p 'omnigent-conversation-mode))
              (should-not
               (window-parameter (selected-window) 'window-side))
              (should (get-buffer-window "*omnigent-sessions*")))
          (when (buffer-live-p buffer)
            (kill-buffer buffer))
          (when (get-buffer "*omnigent-sessions*")
            (kill-buffer "*omnigent-sessions*")))))))

(ert-deftest omnigent-conversation-incoming-request-keeps-field-point
    ()
  "Preserve edited field text and its cursor offset when another request arrives."
  (omnigent-conversation-test--buffer
    (omnigent-conversation--event
     "response.elicitation_request"
     '((elicitation_id . "first")
       (params
        .
        ((requestedSchema
          .
          ((type . "object")
           (properties . ((name . ((type . "string")))))))))))
    (let ((field
           (cl-find
            "name"
            omnigent-conversation--widgets
            :key
            (lambda (widget) (widget-get widget :field-name))
            :test #'equal)))
      (widget-value-set field "Alice")
      (omnigent-conversation--field-notify field)
      (goto-char (+ (widget-get field :from) 2)))
    (omnigent-conversation--event
     "response.elicitation_request"
     '((elicitation_id . "second") (params . ((message . "Next")))))
    (let ((field
           (cl-find
            "name"
            omnigent-conversation--widgets
            :key
            (lambda (widget) (widget-get widget :field-name))
            :test #'equal)))
      (should (= (point) (+ (widget-get field :from) 2)))
      (should (equal (widget-value field) "Alice")))))

(ert-deftest
    omnigent-conversation-stream-final-keeps-expanded-provisional-fold
    ()
  "Retain a user-expanded fold when the final server item adopts its stable ID."
  (omnigent-conversation-test--buffer
    (omnigent-conversation--event
     "response.in_progress" '((response . ((id . "turn")))))
    (omnigent-conversation--event
     "response.reasoning_text.delta" '((delta . "think")))
    (omnigent-conversation--transcript-flush (current-buffer))
    (omnigent-conversation--fold-button (button-at (point-min)))
    (omnigent-conversation--event
     "response.output_item.done"
     '((item
        .
        ((id . "final")
         (type . "reasoning")
         (content . "thinking")
         (response_id . "turn")))))
    (omnigent-conversation--transcript-flush (current-buffer))
    (should (gethash "final" omnigent-conversation--folds))
    (goto-char (point-min))
    (forward-line 1)
    (should-not (invisible-p (point)))))

(ert-deftest omnigent-session-resources-follow-their-session-fold ()
  "Add resources to the owning branch and preserve its fold through updates."
  (let ((omnigent-sessions '(((id . "parent") (title . "Polly"))))
        (omnigent-sessions--children (make-hash-table :test 'equal))
        (omnigent-session--pull-requests
         (make-hash-table :test 'equal))
        (omnigent-session--pull-requests-pending
         (make-hash-table :test 'equal))
        (url "https://github.com/example/project/pull/42")
        request
        opened)
    (puthash
     "parent"
     '(((id . "child") (title . "Implement fix")))
     omnigent-sessions--children)
    (unwind-protect
        (with-current-buffer (get-buffer-create "*omnigent-sessions*")
          (omnigent-session-mode)
          (omnigent-session-render)
          (should-not (search-forward "Implement fix" nil t))
          (goto-char (point-min))
          (search-forward "Polly")
          (omnigent-session-toggle-tree)
          (should (re-search-forward "^      Implement fix" nil t))
          (should-not (omnigent-session--session-branch-p "child"))
          (cl-letf (((symbol-function 'omnigent-transport--request)
                     (lambda (id method path callback &optional _)
                       (should
                        (equal
                         (list id method path)
                         '("child"
                           "GET"
                           "/v1/sessions/child/pull-requests")))
                       (setq request callback))))
            (omnigent-session--refresh-pull-requests "child")
            (funcall request
                     200
                     `((data
                        .
                        [((url . ,url)
                          (number . 42)
                          (state . "OPEN")
                          (title . "Parser fix"))]))))
          (should (looking-at "    ▸ Implement fix"))
          (should-not (search-forward "#42" nil t))
          (omnigent-session-toggle-tree)
          (should (looking-at "    ▾ Implement fix"))
          (forward-line 1)
          (should
           (looking-at-p
            (concat (regexp-quote "        PR #42 [open]") "$")))
          (cl-letf (((symbol-function 'browse-url)
                     (lambda (target &rest _) (setq opened target))))
            (button-activate (button-at (+ (point) 8)))
            (should (equal opened url))
            (setq opened nil)
            (call-interactively (key-binding (kbd "RET")))
            (should (equal opened url)))
          (cl-letf
              (((symbol-function 'omnigent-transport--request)
                (lambda (_id _method _path callback &optional _)
                  (funcall
                   callback
                   200
                   `((data
                      .
                      [((url . ,url)
                        (number . 42)
                        (state . "MERGED")
                        (title . "Parser fix"))
                       ((url
                         .
                         "https://github.com/example/project/pull/43")
                        (number . 43)
                        (state . "OPEN")
                        (title . "Second fix"))]))))))
            (omnigent-session--refresh-pull-requests "child"))
          (should
           (looking-at-p
            (concat (regexp-quote "        PR #42 [merged]") "$")))
          (save-excursion
            (forward-line 1)
            (should
             (looking-at-p
              (concat (regexp-quote "        PR #43 [open]") "$"))))
          (forward-line -1)
          (omnigent-session-toggle-tree)
          (omnigent-session-render)
          (should (looking-at "    ▸ Implement fix"))
          (should-not (search-forward "#42" nil t))
          (omnigent-session-toggle-tree)
          (should (search-forward "PR #42 [merged]" nil t)))
      (when-let* ((buffer (get-buffer "*omnigent-sessions*")))
        (kill-buffer buffer)))))

(ert-deftest
    omnigent-session-pr-status-refreshes-without-session-updates
    ()
  "Update the cached PR state on a timer while the sidebar is visible."
  (let ((omnigent-session--pull-requests
         (make-hash-table :test 'equal))
        (omnigent-session--pull-requests-pending
         (make-hash-table :test 'equal))
        (omnigent-session--resource-checked
         (make-hash-table :test 'equal))
        (omnigent-session--resource-timer nil)
        (now 100)
        (visible t)
        (state "open")
        tick
        cancelled)
    (cl-letf (((symbol-function 'get-buffer-window)
               (lambda (&rest _) visible))
              ((symbol-function 'float-time)
               (lambda (&optional _) now))
              ((symbol-function 'omnigent-sessions-visible)
               (lambda () '(((id . "test")))))
              ((symbol-function 'omnigent-sessions-children) #'ignore)
              ((symbol-function 'omnigent-session-render) #'ignore)
              ((symbol-function 'run-at-time)
               (lambda (delay repeat callback)
                 (should (= delay repeat 30))
                 (should-not tick)
                 (setq tick callback)
                 'resource-timer))
              ((symbol-function 'cancel-timer)
               (lambda (timer)
                 (should (eq timer 'resource-timer))
                 (setq cancelled t)))
              ((symbol-function 'omnigent-transport--request)
               (lambda (_id _method _path callback &optional _)
                 (funcall callback
                          200
                          `((data
                             .
                             [((url . "https://example.com/pr/42")
                               (number . 42) (state . ,state))]))))))
      (omnigent-session--refresh-resources)
      (setq
       state "merged"
       now 101)
      (omnigent-session--refresh-resources)
      (should
       (equal
        (alist-get
         'state
         (car (gethash "test" omnigent-session--pull-requests)))
        "open"))
      (setq now 130)
      (should tick)
      (funcall tick)
      (should
       (equal
        (alist-get
         'state
         (car (gethash "test" omnigent-session--pull-requests)))
        "merged"))
      (setq
       visible nil
       now 160
       state "closed")
      (funcall tick)
      (should cancelled)
      (should-not omnigent-session--resource-timer)
      (should
       (equal
        (alist-get
         'state
         (car (gethash "test" omnigent-session--pull-requests)))
        "merged")))))

(ert-deftest omnigent-session-pr-checks-follow-the-current-list ()
  "Refresh checks for open GitHub PRs and ignore superseded replies."
  (let ((omnigent-session--pull-requests
         (make-hash-table :test 'equal))
        (omnigent-session--pull-requests-pending
         (make-hash-table :test 'equal))
        (url "https://github.com/example/project/pull/42")
        (state "OPEN")
        callbacks)
    (cl-letf (((symbol-function 'omnigent-session-render) #'ignore)
              ((symbol-function 'omnigent-transport--request)
               (lambda (id method path callback &optional _)
                 (should (equal (list id method) '("test" "GET")))
                 (if (equal path "/v1/sessions/test/pull-requests")
                     (funcall callback
                              200
                              `((data
                                 .
                                 [((url . ,url)
                                   (number . 42)
                                   (state . ,state)
                                   (provider . "github"))])))
                   (should
                    (equal
                     path
                     (concat
                      "/v1/sessions/test/resources/github?pr_url="
                      (url-hexify-string url))))
                   (push callback callbacks)))))
      (omnigent-session--refresh-pull-requests "test")
      (omnigent-session--refresh-pull-requests "test")
      (should (= (length callbacks) 2))
      (funcall (car callbacks)
               200
               `((pr
                  .
                  ((url . ,url)
                   (checks_supported . t)
                   (checks . ((failing . 1) (pending . 1)))))))
      (funcall (cadr callbacks)
               200
               `((pr
                  .
                  ((url . ,url)
                   (checks_supported . t)
                   (checks . ((passing . 1)))))))
      (should
       (equal
        (alist-get
         'checks
         (car (gethash "test" omnigent-session--pull-requests)))
        "failed"))
      (setq state "MERGED")
      (omnigent-session--refresh-pull-requests "test")
      (should (= (length callbacks) 2))
      (should-not
       (alist-get
        'checks
        (car (gethash "test" omnigent-session--pull-requests)))))))

(ert-deftest omnigent-session-failed-row ()
  "Identify a failed session without color."
  (with-temp-buffer
    (omnigent-session--insert-session-row
     '((id . "failed")
       (title . "Build")
       (status . "failed"))
     80 0 nil)
    (goto-char (point-min))
    (search-forward "Build x")
    (should
     (eq
      (get-text-property (match-beginning 0) 'face)
      'omnigent-status-failed))))

(ert-deftest omnigent-session-pr-status-faces ()
  "Keep the PR state and check result distinct in one button."
  (let ((omnigent-session--pull-requests
         (make-hash-table :test 'equal))
        (url "https://github.com/example/project/pull/42"))
    (pcase-dolist (`(,state ,draft ,checks ,status ,face)
                   '(("OPEN" :json-false nil "open" omnigent-default)
                     ("OPEN"
                      nil
                      "passed"
                      "open · checks passed"
                      omnigent-default)
                     ("OPEN"
                      nil
                      "failed"
                      "open · checks failed"
                      omnigent-default)
                     ("OPEN"
                      nil
                      "running"
                      "open · checks running"
                      omnigent-default)
                     ("OPEN" t nil "draft" omnigent-shadow)
                     ("OPEN"
                      t
                      "passed"
                      "draft · checks passed"
                      omnigent-shadow)
                     ("OPEN"
                      t
                      "failed"
                      "draft · checks failed"
                      omnigent-shadow)
                     ("OPEN"
                      t
                      "running"
                      "draft · checks running"
                      omnigent-shadow)
                     ("MERGED" nil nil "merged" omnigent-resolved)
                     ("CLOSED" t nil "closed" omnigent-resolved)))
      (puthash
       "items"
       `(((url . ,url)
          (number . 42)
          (state . ,state)
          (is_draft . ,draft)
          (checks . ,checks)))
       omnigent-session--pull-requests)
      (with-temp-buffer
        (setq omnigent-session--expanded-sessions '("items"))
        (omnigent-session--insert-session-row
         '((id . "items") (title . "Fix parser")) 80 0 nil)
        (goto-char (point-min))
        (let ((label (format "PR #42 [%s]" status)))
          (search-forward label)
          (let ((button (button-at (1- (point)))))
            (should button)
            (should (equal (button-label button) label))
            (should
             (eq
              (get-text-property (button-start button) 'face) face))
            (when checks
              (search-backward "checks")
              (should
               (eq
                (get-text-property (point) 'face)
                (pcase checks
                  ("passed" 'omnigent-status-succeeded)
                  ("failed" 'omnigent-status-failed)
                  ("running" 'omnigent-status-running)))))))))))

(ert-deftest omnigent-session-list-hides-session-operations ()
  "Expose session operations only through the row action menu."
  (dolist (key '("d" "C-c C-g"))
    (should-not (lookup-key omnigent-session-mode-map (kbd key)))))

(ert-deftest omnigent-session-diff-workspace-row ()
  "Show the workspace patch for the session row at point."
  (with-temp-buffer
    (omnigent-session-mode)
    (let (opened)
      (cl-letf (((symbol-function 'omnigent-workspace-diff)
                 (lambda () (setq opened t))))
        (call-interactively #'omnigent-session-diff-at-point)
        (should opened)))))

(ert-deftest omnigent-session-pr-commit-diff ()
  "Select a PR commit by title and fetch its patch by full SHA."
  (let* ((url "https://github.com/example/project/pull/42")
         (head (make-string 40 ?a))
         (sha (make-string 40 ?b))
         (omnigent-session--pull-requests
          (make-hash-table :test 'equal))
         (current-prefix-arg '(4))
         (query (concat "?pr_url=" (url-hexify-string url)))
         (responses
          (list
           (cons (concat query) `((pr (head_sha . ,head))))
           (cons
            (concat "/commits" query "&head_sha=" head)
            `((data . [((sha . ,sha) (title . "Fix parser"))])))
           (cons
            (concat
             "/commit-diff" query "&commit_sha=" sha)
            '((patch . "Commit patch")))))
         displayed)
    (puthash
     "items" `(((url . ,url))) omnigent-session--pull-requests)
    (with-temp-buffer
      (insert
       (propertize "PR #42"
                   'omnigent-session-resource
                   (cons "items" url)))
      (omnigent-session-mode)
      (cl-letf (((symbol-function 'omnigent-transport--request)
                 (lambda (id method path callback)
                   (should (equal (list id method) '("items" "GET")))
                   (let ((response (pop responses)))
                     (should
                      (equal
                       path
                       (concat
                        "/v1/sessions/items/resources/github"
                        (car response))))
                     (funcall callback 200 (cdr response)))))
                ((symbol-function 'completing-read)
                 (lambda (_prompt choices _predicate require-match)
                   (should require-match)
                   (let ((choice "[0] bbbbbbb Fix parser"))
                     (should
                      (member choice (all-completions "" choices)))
                     choice)))
                ((symbol-function 'omnigent--diff-result)
                 (lambda (id target status patch)
                   (setq displayed (list id target status patch)))))
        (call-interactively #'omnigent-session-diff-at-point)
        (should-not responses)
        (should
         (equal
          displayed
          (list
           "items"
           (concat url "/commits/" sha)
           200
           "Commit patch")))))))

(ert-deftest omnigent-session-pr-comparison-diff ()
  "Compare a selected PR boundary to the pinned head with a double prefix."
  (let* ((url "https://github.com/example/project/pull/42")
         (head (make-string 40 ?a))
         (sha (make-string 40 ?b))
         (omnigent-session--pull-requests
          (make-hash-table :test 'equal))
         (current-prefix-arg '(16))
         (query (concat "?pr_url=" (url-hexify-string url)))
         (responses
          (list
           (cons (concat query) `((pr (head_sha . ,head))))
           (cons
            (concat "/commits" query "&head_sha=" head)
            `((data
               .
               [((sha . ,sha)
                 (title . "Fix parser")
                 (head_of . [((number . 41))]))])))
           (cons
            (concat
             "/compare-diff" query "&head_sha=" head "&from_sha=" sha)
            '((patch . "Comparison patch")))))
         displayed)
    (puthash
     "items" `(((url . ,url))) omnigent-session--pull-requests)
    (with-temp-buffer
      (insert
       (propertize "PR #42"
                   'omnigent-session-resource
                   (cons "items" url)))
      (omnigent-session-mode)
      (cl-letf (((symbol-function 'omnigent-transport--request)
                 (lambda (id method path callback)
                   (should (equal (list id method) '("items" "GET")))
                   (let ((response (pop responses)))
                     (should
                      (equal
                       path
                       (concat
                        "/v1/sessions/items/resources/github"
                        (car response))))
                     (funcall callback 200 (cdr response)))))
                ((symbol-function 'completing-read)
                 (lambda (prompt choices _predicate require-match)
                   (should
                    (equal prompt "Compare base commit to PR HEAD: "))
                   (should require-match)
                   (let ((choice
                          "[0] bbbbbbb Fix parser (head of PR #41)"))
                     (should
                      (member choice (all-completions "" choices)))
                     choice)))
                ((symbol-function 'omnigent--diff-result)
                 (lambda (id target status patch)
                   (setq displayed (list id target status patch)))))
        (call-interactively #'omnigent-session-diff-at-point)
        (should-not responses)
        (should
         (equal
          displayed
          (list
           "items"
           (concat url "/compare/" sha ".." head)
           200
           "Comparison patch")))))))

(ert-deftest omnigent-session-pr-diff ()
  "Use the owning session on a PR row and fetch the PR patch with d."
  (let ((omnigent-session--pull-requests
         (make-hash-table :test 'equal))
        (omnigent-sessions '(((id . "items") (title . "Fix parser"))))
        (url "https://github.com/example/project/pull/42")
        displayed)
    (puthash
     "items"
     `(((url . ,url) (number . 42)))
     omnigent-session--pull-requests)
    (unwind-protect
        (with-current-buffer (get-buffer-create "*omnigent-sessions*")
          (omnigent-session-mode)
          (omnigent-session-render)
          (search-forward "Fix parser")
          (omnigent-session-toggle-tree)
          (should (search-forward "#42" nil t))
          (should
           (equal (omnigent-workspace--session-at-point) "items"))
          (should
           (equal
            (omnigent--action-target) '("items" . "Fix parser")))
          (cl-letf
              (((symbol-function 'omnigent-transport--request)
                (lambda (id method path callback &optional _)
                  (should (equal (list id method) '("items" "GET")))
                  (let ((query
                         (concat "?pr_url=" (url-hexify-string url))))
                    (cond
                     ((equal
                       path
                       (concat
                        "/v1/sessions/items/resources/github" query))
                      (funcall callback
                               200
                               '((pr
                                  (base_sha . "base")
                                  (head_sha . "head")))))
                     (t
                      (should
                       (equal
                        path
                        (concat
                         "/v1/sessions/items/resources/github/diff"
                         query
                         "&base_sha=base&head_sha=head")))
                      (funcall callback
                               200
                               '((patch . "PR patch")
                                 (base_sha . "base")
                                 (head_sha . "head"))))))))
               ((symbol-function 'omnigent--diff-result)
                (lambda (id target status patch revision)
                  (setq displayed
                        (list id target status patch revision)))))
            (call-interactively #'omnigent-session-diff-at-point)
            (should
             (equal
              displayed
              (list
               "items"
               url
               200
               "PR patch"
               (list url "base" "head"))))))
      (kill-buffer "*omnigent-sessions*"))))

(ert-deftest omnigent-removal-freezes-draft-and-rejects-late-prs ()
  "Freeze a removed session and discard its pending PR response."
  (omnigent-conversation-test--buffer
    (insert "keep draft")
    (let ((omnigent-sessions--buffers
           (list (cons "conv_test" (current-buffer))))
          (omnigent-session--pull-requests
           (make-hash-table :test 'equal))
          (omnigent-session--pull-requests-pending
           (make-hash-table :test 'equal))
          callback)
      (cl-letf (((symbol-function 'omnigent-transport--request)
                 (lambda (_id _method _path cb &optional _)
                   (setq callback cb))))
        (omnigent-session--refresh-pull-requests "conv_test"))
      (omnigent--frame '((type . "removed") (ids . ["conv_test"])))
      (should-not buffer-read-only)
      (should-error (omnigent-conversation-send) :type 'user-error)
      (should (string-suffix-p "keep draft" (buffer-string)))
      (funcall callback
               200
               '((data . [((url . "https://example.com/pr"))])))
      (should-not
       (gethash "conv_test" omnigent-session--pull-requests)))))

(ert-deftest
    omnigent-conversation-send-uses-server-state-not-session-status
    ()
  "Display queued input for every session status and commit it exactly once."
  (dolist (status '("idle" "running" "waiting" "failed" nil))
    (omnigent-conversation-test--buffer
      (let ((omnigent-sessions
             `(((id . "conv_test") (status . ,status)))))
        (insert "sent message")
        (cl-letf (((symbol-function
                    'omnigent-transport-post-session-event)
                   (lambda (_id _event callback)
                     (funcall callback
                              202
                              '((queued . t)
                                (pending_id . "pending"))))))
          (omnigent-conversation-send))
        (should-not omnigent-conversation--order)
        (should
         (string-match-p
          "\\[steering\\] > sent message" (buffer-string)))
        (omnigent-conversation-test--consume
         "committed" "sent message"
         "pending")
        (omnigent-conversation-test--consume
         "committed" "sent message"
         "pending")
        (should-not omnigent-conversation--pending-inputs)
        (should (equal omnigent-conversation--order '("committed")))
        (should (= (how-many "You:" (point-min) (point-max)) 1))))))

(ert-deftest omnigent-conversation-question-reply-display ()
  "Keep questions with their answers and preserve unknown reply formats."
  (let ((open "<send_user_message_question_reply>\n")
        (close "\n</send_user_message_question_reply>"))
    (should
     (equal
      (omnigent-conversation--user-display-text
       (concat
        open
        "[{\"question\":\"Proceed?\",\"answer\":\"Yes\",\"questionItemId\":\"id\"},"
        "{\"question\":\"When?\",\"answer\":\"Now\"}]"
        close))
      "Question: Proceed?\n\nAnswer: Yes\n\nQuestion: When?\n\nAnswer: Now"))
    (dolist (body '("invalid" "[{}]" "[]"))
      (let ((text (concat open body close)))
        (should
         (equal
          text (omnigent-conversation--user-display-text text)))))))

(ert-deftest omnigent-conversation-snapshot-hides-resource-events ()
  "Do not render resource events as empty agent messages after refresh."
  (omnigent-conversation-test--buffer
    (omnigent-conversation--snapshot
     200
     '((items
        .
        [((id . "resource")
          (type . "resource_event")
          (event_type . "session.resource.created"))
         ((id . "user")
          (type . "message")
          (role . "user")
          (content . "Hello"))])
       (pending_inputs . []) (pending_elicitations . [])))
    (omnigent-conversation--transcript-render)
    (should
     (equal
      (buffer-substring-no-properties
       (point-min) omnigent-conversation--request-start)
      "You:\nHello\n\n"))))

(ert-deftest omnigent-conversation-copy-code ()
  "Omit hidden code delimiters but keep literal backticks and links."
  (omnigent-conversation-test--buffer
    (let ((begin (point-max))
          (text "`pwd` [link](https://example.org)\n\n```bash\n  echo `date`\n```\n"))
      (goto-char begin)
      (insert (propertize text 'omnigent-assistant-message t))
      (omnigent-conversation--markdown-apply begin (point-max) t)
      (should (equal (filter-buffer-substring begin (+ begin 4)) "pwd"))
      (should (equal (filter-buffer-substring (+ begin 5) (1+ begin)) "pwd"))
      (goto-char begin)
      (search-forward "```b")
      (should
       (equal (filter-buffer-substring (point) (point-max))
              "  echo `date`\n"))
      (should
       (equal (filter-buffer-substring begin (point-max))
              "pwd [link](https://example.org)\n\n  echo `date`\n"))
      (should (equal (buffer-substring begin (point-max)) text)))))

(ert-deftest omnigent-conversation-markdown-preserves-preview-point ()
  "Keep point inside a streamed reply when its final item gets a new ID."
  (omnigent-conversation-test--buffer
    (setq omnigent-conversation--response-id "response")
    (omnigent-conversation--event
     "response.output_text.delta"
     '((message_id . "preview") (delta . "**Reading here**")))
    (omnigent-conversation--transcript-render)
    (goto-char (point-min))
    (search-forward "Reading ")
    (let ((position (point)))
      (omnigent-conversation--event
       "response.output_item.done"
       '((message_id . "preview")
         (item
          .
          ((id . "final")
           (type . "message")
           (role . "assistant")
           (content . "**Reading here**")))))
      (omnigent-conversation--transcript-render)
      (should (= (point) position))
      (omnigent-conversation--markdown-fontify
       (point-min) (point-max))
      (should (= (point) position))
      (should (looking-at "here")))))

(ert-deftest omnigent-conversation-transcript-renders-error-messages
    ()
  "Show committed diagnostic messages and live error text in the transcript."
  (omnigent-conversation-test--buffer
    (omnigent-conversation--snapshot
     200
     '((items
        .
        [((id . "diagnostic")
          (type . "error")
          (message . "Model unavailable."))])
       (pending_inputs . []) (pending_elicitations . [])))
    (omnigent-conversation--event
     "response.error" '((error . "Live stream error.")))
    (omnigent-conversation--transcript-render)
    (should
     (equal
      (buffer-substring-no-properties
       (point-min) omnigent-conversation--request-start)
      "Error:\nModel unavailable.\n\nError:\nLive stream error.\n\n"))))

(ert-deftest omnigent-conversation-transcript-renders-compaction ()
  "Show a server compaction item as its own block without a fold marker."
  (omnigent-conversation-test--buffer
    (omnigent-conversation--snapshot
     200
     '((items
        .
        [((id . "call")
          (type . "function_call") (call_id . "c1") (name . "Bash")
          (arguments . "{\"description\":\"List files\"}"))
         ((id . "compact")
          (type . "compaction")
          (summary . "User asked to list files.")
          (last_item_id . "call")
          (token_count . 6))
         ((id . "user")
          (type . "message")
          (role . "user")
          (content . "Hello"))])
       (pending_inputs . []) (pending_elicitations . [])))
    (omnigent-conversation--transcript-render)
    (let ((text
           (buffer-substring-no-properties
            (point-min) omnigent-conversation--request-start)))
      (should
       (string-suffix-p
        "\n\n✓ Conversation compacted\n\nYou:\nHello\n\n" text))
      (should-not (string-match-p "User asked" text)))))

(defun omnigent-conversation-test--transcript-text ()
  "Return the rendered transcript text of the current buffer."
  (omnigent-conversation--transcript-render)
  (buffer-substring-no-properties
   (point-min) omnigent-conversation--request-start))

(ert-deftest omnigent-conversation-compaction-events-track-progress ()
  "Show running compaction in the status section and the result in history.
While compaction runs, show one status block with a spinner and leave
the transcript unchanged.  On completion, hide the block and add a done
block to the transcript."
  (omnigent-conversation-test--buffer
    (omnigent-conversation--snapshot
     200
     '((items . [])
       (pending_inputs . [])
       (pending_elicitations . [])))
    (omnigent-conversation--event
     "response.compaction.in_progress" '((started_at . 10)))
    (omnigent-conversation--event
     "response.compaction.in_progress" '((started_at . 10)))
    (ert-info
     ("Running compaction shows one status block")
     (should (equal (omnigent-conversation-test--transcript-text) ""))
     (should
      (equal
       (omnigent-conversation-test--background-text)
       "  Compacting conversation\n\n"))
     (should
      (eq
       (get-text-property
        0 'face
        (omnigent-conversation-test--status-prefix "compaction:"))
       'omnigent-shadow))
     (should (timerp omnigent--indicator-timer)))
    (omnigent-conversation--event
     "response.compaction.completed" '((total_tokens . 8)))
    (ert-info
     ("Completed compaction moves to the transcript")
     (should
      (equal
       (omnigent-conversation-test--transcript-text)
       "✓ Conversation compacted\n\n"))
     (should
      (eq (get-text-property (point-min) 'face) 'omnigent-shadow))
     (should (equal (omnigent-conversation-test--background-text) ""))
     (should-not omnigent--indicator-timer))))

(ert-deftest omnigent-conversation-compaction-failure-removes-block ()
  "Remove the compaction status block when compaction fails.
Add nothing to the transcript."
  (omnigent-conversation-test--buffer
    (omnigent-conversation--snapshot
     200
     '((items
        .
        [((id . "user")
          (type . "message")
          (role . "user")
          (content . "Hello"))])
       (pending_inputs . []) (pending_elicitations . [])))
    (omnigent-conversation--event
     "response.compaction.in_progress" nil)
    (omnigent-conversation--event "response.compaction.failed" nil)
    (should
     (equal
      (omnigent-conversation-test--transcript-text)
      "You:\nHello\n\n"))
    (should (equal (omnigent-conversation-test--background-text) ""))
    (should-not omnigent-conversation--compacting)))

(ert-deftest
    omnigent-conversation-compaction-completed-without-progress
    ()
  "Add a done compaction block when only the completion event arrives."
  (omnigent-conversation-test--buffer
    (omnigent-conversation--snapshot
     200
     '((items . [])
       (pending_inputs . [])
       (pending_elicitations . [])))
    (omnigent-conversation--event
     "response.compaction.completed" '((summary . "Summary.")))
    (should
     (equal
      (omnigent-conversation-test--transcript-text)
      "✓ Conversation compacted\n\n"))))

(ert-deftest omnigent-conversation-refresh-preserves-active-region ()
  "Keep both ends of a selection when the reply and earlier text grow."
  (omnigent-conversation-test--buffer
    (let ((transient-mark-mode t))
      (omnigent-conversation--snapshot
       200
       '((items
          .
          [((id . "a") (type . "message") (content . "first"))
           ((id . "b")
            (type . "message")
            (content . "select this text"))])
         (pending_inputs . []) (pending_elicitations . [])))
      (goto-char (point-min))
      (search-forward "select this")
      (push-mark (point) t t)
      (backward-char 4)
      (let ((deactivate-mark nil))
        (omnigent-conversation--snapshot
         200
         '((items
            .
            [((id . "a")
              (type . "message")
              (content . "first expanded"))
             ((id . "b")
              (type . "message")
              (content . "select this text again"))])
           (pending_inputs . []) (pending_elicitations . [])))
        (should (region-active-p))
        (should-not deactivate-mark)
        (should
         (equal
          (buffer-substring-no-properties (point) (mark)) "this"))))))

(ert-deftest
    omnigent-conversation-refresh-preserves-evil-visual-selection
    ()
  "Keep the Visual selection and its highlight as the selected reply streams."
  (require 'evil)
  (omnigent-conversation-test--buffer
    (save-window-excursion
      (switch-to-buffer (current-buffer))
      (omnigent-conversation--snapshot
       200
       '((items
          .
          [((id . "reply")
            (type . "message")
            (content . "some text"))])
         (pending_inputs . []) (pending_elicitations . [])))
      (evil-local-mode 1)
      (unwind-protect
          (progn
            (evil-normal-state)
            (goto-char (point-min))
            (search-forward "some ")
            (execute-kbd-macro (kbd "vlll"))
            (let ((deactivate-mark nil))
              (omnigent-conversation--snapshot
               200
               '((items
                  .
                  [((id . "reply")
                    (type . "message")
                    (content . "some text continues"))])
                 (pending_inputs . []) (pending_elicitations . [])))
              (should
               (equal
                (buffer-substring-no-properties
                 (overlay-start evil-visual-overlay)
                 (overlay-end evil-visual-overlay))
                "text"))
              (evil-visual-post-command)
              (should (evil-visual-state-p))
              (should
               (equal
                (buffer-substring-no-properties
                 (mark) (1+ (point)))
                "text"))))
        (evil-local-mode -1)))))

(ert-deftest
    omnigent-conversation-scrolled-transcript-keeps-reading-position
    ()
  "Preserve point by item ID when transcript output is refreshed above the composer."
  (omnigent-conversation-test--buffer
    (omnigent-conversation--snapshot
     200
     '((items
        .
        [((id . "first")
          (type . "message")
          (content . "first text"))
         ((id . "second")
          (type . "message")
          (content . "second text"))])
       (pending_inputs . []) (pending_elicitations . [])))
    (goto-char (point-min))
    (search-forward "second te")
    (let ((offset
           (- (point)
              (previous-single-property-change
               (point) 'omnigent-conversation-item-id))))
      (omnigent-conversation--snapshot
       200
       '((items
          .
          [((id . "first")
            (type . "message")
            (content . "a longer first text"))
           ((id . "second")
            (type . "message")
            (content . "second text"))])
         (pending_inputs . []) (pending_elicitations . [])))
      (should
       (equal
        (get-text-property
         (point) 'omnigent-conversation-item-id)
        "second"))
      (should
       (= offset
          (- (point)
             (previous-single-property-change
              (point) 'omnigent-conversation-item-id)))))))

(ert-deftest omnigent-conversation-initial-history-shows-context ()
  "Show recent history above the composer when a session first loads."
  (save-window-excursion
    (omnigent-conversation-test--buffer
      (switch-to-buffer (current-buffer))
      (omnigent-conversation--snapshot
       200
       `((items
          .
          [((id . "history")
            (content
             .
             ,(mapconcat #'number-to-string (number-sequence 1 100)
                         "\n")))])
         (pending_inputs . []) (pending_elicitations . [])))
      (should
       (< (window-start) omnigent-conversation--composer-label))
      (should omnigent-conversation--history-positioned))))

(ert-deftest omnigent-conversation-history-reserves-prompt-columns ()
  "Align history text and fold indicators with the composer."
  (omnigent-conversation-test--buffer
    (omnigent-conversation--snapshot
     200
     '((items
        .
        [((id . "message") (content . "text"))
         ((id . "reason")
          (type . "reasoning")
          (content . "thought"))])
       (pending_inputs . []) (pending_elicitations . [])))
    (goto-char (point-min))
    (should (equal (get-text-property (point) 'line-prefix) "   "))
    (search-forward "▶")
    (should
     (equal (get-text-property (1- (point)) 'line-prefix) "  "))
    (forward-line 1)
    (should (equal (get-text-property (point) 'line-prefix) "   "))
    (should (equal (get-text-property (point) 'wrap-prefix) "   "))))

(ert-deftest
    omnigent-conversation-transcript-shortened-item-keeps-point
    ()
  "Keep point inside its transcript item when that item becomes shorter."
  (omnigent-conversation-test--buffer
    (omnigent-conversation--snapshot
     200
     '((items
        .
        [((id . "first") (content . "a long first item"))
         ((id . "second") (content . "second item"))])
       (pending_inputs . []) (pending_elicitations . [])))
    (goto-char (point-min))
    (search-forward "long first item")
    (omnigent-conversation--snapshot
     200
     '((items
        .
        [((id . "first") (content . "x"))
         ((id . "second") (content . "second item"))])
       (pending_inputs . []) (pending_elicitations . [])))
    (should
     (equal
      (get-text-property
       (point) 'omnigent-conversation-item-id)
      "first"))))

(ert-deftest
    omnigent-conversation-transcript-does-not-recenter-reading-point
    ()
  "Preserve the view for transcript and composer point without forced recentering."
  (save-window-excursion
    (omnigent-conversation-test--buffer
      (set-window-buffer (selected-window) (current-buffer))
      (omnigent-conversation--snapshot
       200
       '((items . [((id . "first") (content . "text"))])
         (pending_inputs . [])
         (pending_elicitations . [])))
      (dolist (position
               (list (point-min) omnigent-conversation--prompt-start))
        (goto-char position)
        (let ((recentered nil)
              (start (window-start)))
          (cl-letf (((symbol-function 'window-end)
                     (lambda (&rest _) (point-max)))
                    ((symbol-function 'recenter)
                     (lambda (&rest _) (setq recentered t))))
            (omnigent-conversation--transcript))
          (should-not recentered)
          (should (= (point) position))
          (should (= (window-start) start)))))))

(ert-deftest omnigent-conversation-composer-line-start-stays-in-input
    ()
  "Keep line-start motion and deletion inside the editable composer."
  (omnigent-conversation-test--buffer
    (insert "first\nsecond")
    (goto-char (+ omnigent-conversation--prompt-start 2))
    (beginning-of-line)
    (should (= (point) omnigent-conversation--prompt-start))
    (kill-line)
    (should
     (equal
      (buffer-substring-no-properties
       omnigent-conversation--prompt-start (point-max))
      "\nsecond"))
    (should
     (equal
      (buffer-substring-no-properties
       omnigent-conversation--composer-label
       omnigent-conversation--prompt-start)
      "> "))))

(ert-deftest omnigent-conversation-composer-evil-line-edits ()
  "Keep the prompt protected while Evil changes or deletes composer lines."
  (require 'evil)
  (dolist (case
           '(("first\nsecond" "dd" "second")
             ("first" "dd" "")
             ("" "dd" "")
             ("first\nsecond" "2dd" "")
             ("first\nsecond" "ccnew <escape>" "new\nsecond")
             ("first" "ccnew <escape>" "new\n")
             ("" "ccnew <escape>" "new\n")
             ("first\nsecond\nthird" "2ccnew <escape>" "new\nthird")
             ("first\nsecond" "Vd" "second")
             ("first\nsecond" "Vcnew <escape>" "new\nsecond")
             ("first\nsecond" "D" "\nsecond")
             ("first\nsecond" "Cnew <escape>" "new\nsecond")))
    (ert-info
     ((format "Input and keys: %S" case))
     (omnigent-conversation-test--buffer
       (save-window-excursion
         (switch-to-buffer (current-buffer))
         (omnigent-conversation--snapshot
          200
          '((items . [((id . "history") (content . "protected"))])
            (pending_inputs . [])
            (pending_elicitations . [])))
         (insert (car case))
         (goto-char omnigent-conversation--prompt-start)
         (evil-local-mode 1)
         (unwind-protect
             (progn
               (evil-normal-state)
               (execute-kbd-macro (kbd (cadr case)))
               (should
                (equal
                 (buffer-substring-no-properties
                  omnigent-conversation--prompt-start (point-max))
                 (nth 2 case)))
               (should
                (equal
                 (buffer-substring-no-properties
                  omnigent-conversation--composer-label
                  omnigent-conversation--prompt-start)
                 "> "))
               (goto-char (point-min))
               (should-error (delete-char 1) :type 'text-read-only))
           (evil-local-mode -1)))))))

(ert-deftest
    omnigent-conversation-rejected-edit-does-not-lock-composer
    ()
  "A rejected transcript edit must not install widget-only editing on the composer."
  (omnigent-conversation-test--buffer
    (omnigent-conversation--event
     "response.output_item.done"
     '((item . ((id . "a") (content . "protected")))))
    (goto-char (point-min))
    (should-error (insert "forbidden") :type 'text-read-only)
    (run-hooks 'post-command-hook)
    (goto-char (point-max))
    (insert "still editable")
    (should (string-suffix-p "still editable" (buffer-string)))))

(ert-deftest omnigent-conversation-real-field-edit-updates-draft ()
  "Normal field typing must update request state without explicit notification."
  (omnigent-conversation-test--buffer
    (omnigent-conversation--event
     "response.elicitation_request"
     '((elicitation_id . "q")
       (params
        .
        ((requestedSchema
          .
          ((type . "object")
           (properties . ((name . ((type . "string")))))))))))
    (let ((field
           (cl-find
            "name"
            omnigent-conversation--widgets
            :key
            (lambda (widget) (widget-get widget :field-name))
            :test #'equal)))
      (goto-char (widget-field-start field))
      (insert "typed")
      (should
       (equal
        (gethash
         "name" (omnigent-conversation-elicitation-draft "q"))
        "typed")))))

(defun omnigent-conversation-test--consume
    (id text &optional pending-id meta)
  "Deliver consumption of ID with TEXT, optional PENDING-ID and META flag."
  (omnigent-conversation--event
   "session.input.consumed"
   `((data
      .
      ((item_id . ,id)
       (type . "message") (cleared_pending_id . ,pending-id)
       (data
        . ((role . "user") (content . ,text) (is_meta . ,meta))))))))

(ert-deftest omnigent-conversation-hides-sub-agent-notices ()
  "Hide sub-agent notices from live events and snapshots."
  (omnigent-conversation-test--buffer
    (let
        ((notice
          "[System: sub-agent pi/inspect-upstream-mock-deps finished (completed) — 1 result waiting in inbox. Call sys_read_inbox to collect.]"))
      (omnigent-conversation-test--consume "live" notice)
      (should-not (string-match-p "You:\n" (buffer-string)))
      (should-not
       (string-match-p (regexp-quote notice) (buffer-string)))
      (omnigent-conversation--snapshot
       200
       '((items
          .
          [((id . "saved")
            (type . "message")
            (data
             .
             ((role . "user")
              (content . "[System: sub-agent finished]"))))
           ((id . "user")
            (type . "message")
            (role . "user")
            (content . "[System: example]"))])
         (pending_inputs . []) (pending_elicitations . [])))
      (omnigent-conversation--transcript-render)
      (should
       (equal
        (buffer-substring-no-properties
         (point-min) omnigent-conversation--request-start)
        "You:\n[System: example]\n\n")))))

(ert-deftest omnigent-conversation-pending-order-forms-and-draft ()
  "Keep output, forms, queued input and composer separate."
  (omnigent-conversation-test--buffer
    (let ((next 0))
      (cl-letf (((symbol-function
                  'omnigent-transport-post-session-event)
                 (lambda (_id _event callback)
                   (funcall callback
                            202
                            `((queued . t)
                              (pending_id
                               .
                               ,(number-to-string
                                 (cl-incf next))))))))
        (dolist (text '("first" "second"))
          (goto-char (point-max))
          (insert text)
          (omnigent-conversation-send))))
    (insert "draft")
    (omnigent-conversation--event
     "response.elicitation_request"
     '((elicitation_id . "q") (params . ((message . "Approval")))))
    (omnigent-conversation--event
     "response.output_item.done"
     '((item . ((id . "answer") (content . "output")))))
    (should
     (string-match-p
      "output\n\n# Question\n\n> Approval" (buffer-string)))
    (should
     (string-match-p
      "\\[steering\\] > first\n\n\\[steering\\] > second\n\n> draft"
      (buffer-string)))
    (should (= (point) (point-max)))
    (goto-char omnigent-conversation--pending-start)
    (should-error (insert "edit") :type 'text-read-only)
    (run-hooks 'post-command-hook)
    (should
     (equal
      (buffer-substring-no-properties
       omnigent-conversation--prompt-start (point-max))
      "draft"))
    (omnigent-conversation--event
     "response.elicitation_resolved" '((elicitation_id . "q")))
    (should
     (string-match-p
      "output\n\n\\[steering\\] > first" (buffer-string)))
    (omnigent-conversation-test--consume "first" "first" "1")
    (should (= (length omnigent-conversation--pending-inputs) 1))))

(ert-deftest omnigent-conversation-preserves-point-in-queue ()
  "Keep point on the same queued message when earlier input disappears."
  (omnigent-conversation-test--buffer
    (setq
     omnigent-conversation--status "running"
     omnigent-conversation--queue
     (list
      '((text . "first")) '((text . "second")) '((text . "third"))))
    (omnigent-conversation--render-pending-inputs)
    (goto-char (point-min))
    (search-forward "seco")
    (pop omnigent-conversation--queue)
    (run-hooks 'omnigent-conversation-change-hook)
    (should (looking-at "nd"))
    (omnigent-conversation-queue-delete)
    (should
     (equal omnigent-conversation--queue '(((text . "third")))))))

(ert-deftest
    omnigent-conversation-new-transcript-items-stay-above-queued-inputs
    ()
  "Keep new transcript items above queued input."
  (omnigent-conversation-test--buffer
    (omnigent-conversation--event
     "response.created" '((response . ((id . "active")))))
    (cl-letf (((symbol-function
                'omnigent-transport-post-session-event)
               (lambda (_id _event callback)
                 (funcall callback
                          202
                          '((queued . t) (pending_id . "p"))))))
      (insert "queued")
      (omnigent-conversation-send))
    (omnigent-conversation--event
     "response.elicitation_request"
     '((elicitation_id . "q") (params . ((message . "Question")))))
    (omnigent-conversation--event
     "response.output_text.delta" '((delta . "current message")))
    (omnigent-conversation--transcript-flush (current-buffer))
    (should
     (= (overlay-start omnigent-conversation--busy-overlay)
        (marker-position omnigent-conversation--composer-label)))
    (should
     (overlay-get omnigent-conversation--busy-overlay 'before-string))
    (should
     (< (string-match "Agent:\ncurrent message" (buffer-string))
        (string-match "\\[steering\\] > queued" (buffer-string))))))

(ert-deftest omnigent-conversation-consumption-before-post-response ()
  "Do not recreate consumed input when its POST acknowledgement arrives late."
  (dolist (pending-id '(nil "pending"))
    (omnigent-conversation-test--buffer
      (let (callback)
        (insert "same")
        (cl-letf (((symbol-function
                    'omnigent-transport-post-session-event)
                   (lambda (_id _event cb) (setq callback cb))))
          (omnigent-conversation-send))
        (omnigent-conversation-test--consume "committed" "same"
                                             pending-id)
        (insert " suffix")
        (with-temp-buffer
          (funcall callback
                   202
                   `((queued . t) (pending_id . ,pending-id))))
        (should-not omnigent-conversation--pending-inputs)
        (should (equal omnigent-conversation--order '("committed")))
        (should
         (equal
          (buffer-substring-no-properties
           omnigent-conversation--prompt-start (point-max))
          " suffix"))
        (should (= (how-many "You:" (point-min) (point-max)) 1))))))

(ert-deftest
    omnigent-conversation-snapshot-is-authoritative-for-pending-input
    ()
  "Replace local input records, then ignore already-recovered FIFO consumption."
  (omnigent-conversation-test--buffer
    (insert "draft")
    (setq omnigent-conversation--pending-inputs
          '(((state . queued) (content . "local"))))
    (dolist (cleared-id '("pending-a" nil))
      (setq omnigent-conversation--loading t)
      (omnigent-conversation-test--consume "a" "same" cleared-id)
      (omnigent-conversation--snapshot
       200
       '((items
          .
          [((id . "a")
            (type . "message")
            (data . ((role . "user") (content . "same"))))])
         (pending_inputs
          .
          [((pending_id . "pending-b")
            (content . [((type . "input_text") (text . "same"))]))])
         (pending_elicitations . [])))
      (should (= (length omnigent-conversation--pending-inputs) 1))
      (should
       (equal
        (alist-get
         'pending_id (car omnigent-conversation--pending-inputs))
        "pending-b"))
      (should
       (= (how-many "\\[steering\\] > same" (point-min) (point-max))
          1)))
    (omnigent-conversation-test--consume "unrelated" "other"
                                         "unknown-id")
    (should (= (length omnigent-conversation--pending-inputs) 1))
    (omnigent-conversation--snapshot
     200
     '((items . [])
       (pending_inputs . [])
       (pending_elicitations . [])))
    (should-not omnigent-conversation--pending-inputs)
    (omnigent-conversation--snapshot 500 nil)
    (should omnigent-conversation--invalid)
    (should-not buffer-read-only)
    (should
     (equal
      (buffer-substring-no-properties
       omnigent-conversation--prompt-start (point-max))
      "draft"))))

(ert-deftest
    omnigent-conversation-fifo-skips-markers-and-keeps-identical-inputs
    ()
  "Only new user consumption can remove one eligible FIFO input."
  (omnigent-conversation-test--buffer
    (setq omnigent-conversation--pending-inputs
          (list
           (list '(state . queued) '(content . "same"))
           (list '(state . queued) '(content . "same"))))
    (omnigent-conversation-test--consume "meta" "injected context"
                                         nil
                                         t)
    (omnigent-conversation-test--consume
     "marker" "[System: task completed]")
    (should (= (length omnigent-conversation--pending-inputs) 2))
    (omnigent-conversation-test--consume "a" "same")
    (should (= (length omnigent-conversation--pending-inputs) 1))
    (omnigent-conversation-test--consume "a" "same")
    (should (= (length omnigent-conversation--pending-inputs) 1))
    (omnigent-conversation-test--consume "b" "same")
    (should-not omnigent-conversation--pending-inputs)
    (should
     (equal
      omnigent-conversation--order '("meta" "marker" "a" "b")))))

(ert-deftest
    omnigent-conversation-send-outcomes-and-late-response-after-snapshot
    ()
  "Trust response IDs, retain uncertain drafts and do not restore superseded input."
  (dolist (response
           '((202 (queued . t) (item_id . "saved"))
             (202 (queued . t) (pending_id . "pending"))
             (202 (denied . t) (reason . "Denied"))
             (403 (detail . "Denied"))
             (nil)
             (500)))
    (omnigent-conversation-test--buffer
      (insert "message")
      (let ((requests 0))
        (cl-letf (((symbol-function
                    'omnigent-transport-post-session-event)
                   (lambda (_id _event callback)
                     (cl-incf requests)
                     (funcall callback
                              (car response)
                              (cdr response)))))
          (call-interactively (key-binding (kbd "C-c C-c")))
          (should (= requests 1))))
      (cond
       ((alist-get 'item_id (cdr response))
        (should (equal omnigent-conversation--order '("saved")))
        (should-not omnigent-conversation--pending-inputs))
       ((alist-get 'pending_id (cdr response))
        (should
         (string-match-p "\\[steering\\] > message" (buffer-string))))
       ((memq (car response) '(nil 500))
        (should
         (string-match-p
          "\\[unconfirmed\\] > message" (buffer-string)))
        (should
         (string-match-p "server may have accepted" (buffer-string))))
       (t
        (should-not
         (string-match-p "\\[steering\\] > message" (buffer-string)))
        (should-not
         (string-match-p
          "\\[unconfirmed\\] > message" (buffer-string)))))
      (should
       (equal
        (buffer-substring-no-properties
         omnigent-conversation--prompt-start (point-max))
        (if (and (equal (car response) 202)
                 (not (eq (alist-get 'denied (cdr response)) t)))
            ""
          "message")))))
  (omnigent-conversation-test--buffer
    (let (callback)
      (insert "message")
      (cl-letf (((symbol-function
                  'omnigent-transport-post-session-event)
                 (lambda (_id _event cb) (setq callback cb))))
        (omnigent-conversation-send))
      (omnigent-conversation--snapshot
       200
       '((pending_inputs . [])
         (items . [])
         (pending_elicitations . [])))
      (funcall callback 202 '((queued . t) (pending_id . "old")))
      (should-not omnigent-conversation--pending-inputs))))

(ert-deftest omnigent-conversation-interrupt-refresh-buffers-events ()
  "Refresh after interruption without losing later buffered consumption events."
  (omnigent-conversation-test--buffer
    (let ((buffer (current-buffer))
          (reads 0))
      (setq omnigent-conversation--stream
            (omnigent-transport--make-stream
             :attempt 1
             :connect-callback
             (lambda ()
               (with-current-buffer buffer
                 (setq
                  omnigent-conversation--loading t
                  omnigent-conversation--pending-events nil)))))
      (cl-letf (((symbol-function
                  'omnigent-transport--stream-load-snapshot)
                 (lambda (stream attempt)
                   (should (eq stream omnigent-conversation--stream))
                   (should (= attempt 1))
                   (cl-incf reads)
                   (funcall
                    (omnigent-stream-connect-callback stream)))))
        ;; An interrupt queued during initial recovery starts another snapshot.
        (setq omnigent-conversation--loading t)
        (omnigent-conversation--event "session.interrupted" nil)
        (omnigent-conversation-test--consume "b" "queued" "pending-b")
        (omnigent-conversation--snapshot
         200
         '((pending_inputs
            . [((pending_id . "pending-b") (content . "queued"))])
           (items . []) (pending_elicitations . [])))
        (should (= reads 1))
        (should omnigent-conversation--loading)
        (should (= (length omnigent-conversation--pending-events) 1))
        (omnigent-conversation--snapshot
         200
         '((pending_inputs
            . [((pending_id . "pending-b") (content . "queued"))])
           (items . []) (pending_elicitations . [])))
        (should-not omnigent-conversation--loading)
        (should-not omnigent-conversation--pending-inputs)
        (should (equal omnigent-conversation--order '("b"))))
      (setf (omnigent-stream-stopped omnigent-conversation--stream)
            t))))

(ert-deftest omnigent-conversation-send-hook-errors-and-raw-failure ()
  "Dispatch despite observer errors and retain a draft on a raw transport failure."
  (omnigent-conversation-test--buffer
    (insert "draft")
    (let ((omnigent-conversation-change-hook
           (list (lambda () (error "Frontend failed"))))
          callback
          warnings)
      (cl-letf (((symbol-function 'display-warning)
                 (lambda (_type text &rest _) (push text warnings)))
                ((symbol-function
                  'omnigent-transport-post-session-event)
                 (lambda (_id _event cb) (setq callback cb))))
        (omnigent-conversation-send)
        (should callback)
        (funcall callback nil "Response lost")
        (should-not omnigent-conversation--sending)
        (should
         (eq
          (alist-get
           'state (car omnigent-conversation--pending-inputs))
          'unconfirmed))
        (should (string-suffix-p "draft" (buffer-string)))
        (should (= (length warnings) 2))))))

(ert-deftest
    omnigent-conversation-invalid-pending-snapshot-keeps-visible-state
    ()
  "Reject malformed queue arrays or identifiers without deleting visible input."
  (dolist (pending
           '(nil
             "invalid"
             [((content . "missing id"))]
             [((pending_id . "id"))]))
    (omnigent-conversation-test--buffer
      (insert "draft")
      (omnigent-conversation--snapshot
       200
       '((pending_inputs
          . [((pending_id . "keep") (content . "queued"))])
         (items . []) (pending_elicitations . [])))
      (omnigent-conversation--snapshot
       200
       `((pending_inputs . ,pending)
         (items . [])
         (pending_elicitations . [])))
      (should
       (equal
        (alist-get
         'pending_id (car omnigent-conversation--pending-inputs))
        "keep"))
      (should
       (string-match-p "\\[steering\\] > queued" (buffer-string)))
      (should (string-suffix-p "draft" (buffer-string))))))

(ert-deftest
    omnigent-conversation-select-model-and-effort-from-session-catalog
    ()
  "Fetch choices asynchronously and patch the selected model or its effort."
  (dolist (setting '(model effort))
    (omnigent-conversation-test--buffer
      (let (loaded
            prompted
            request)
        (cl-letf (((symbol-function 'omnigent-transport-get-session)
                   (lambda (_id callback) (setq loaded callback)))
                  ((symbol-function 'completing-read)
                   (lambda (_prompt
                            choices _predicate required &rest _)
                     (should required)
                     (should
                      (equal
                       choices
                       (if (eq setting 'model)
                           '("first" "second")
                         '("low" "high"))))
                     (setq prompted t)
                     (if (eq setting 'model)
                         "second"
                       "high")))
                  ((symbol-function 'omnigent-transport--request)
                   (lambda (_session-id method path _callback body)
                     (setq request (list method path body)))))
          (call-interactively
           (if (eq setting 'model)
               #'omnigent-conversation-set-model
             #'omnigent-conversation-set-effort))
          (should loaded)
          (should-not prompted)
          (should-not request)
          (funcall loaded
                   200
                   '((llm_model . "first")
                     (model_options
                      .
                      [((id . "first")
                        (supportedReasoningEfforts
                         .
                         [((reasoningEffort . "low"))
                          ((reasoningEffort . "high"))]))
                       ((id . "second")
                        (supportedReasoningEfforts
                         . [((reasoningEffort . "ultra"))]))])))
          (should prompted)
          (should
           (equal
            request
            (list
             "PATCH" "/v1/sessions/conv_test"
             (if (eq setting 'model)
                 '(("model_override" . "second"))
               '(("reasoning_effort" . "high")))))))))))

(provide 'omnigent-buffers-test)
;;; omnigent-buffers-test.el ends here

(ert-deftest
    omnigent-conversation-transcript-updates-only-changed-blocks
    ()
  "Preserve old text properties while appending and replacing individual items."
  (omnigent-conversation-test--buffer
    (dotimes (index 2000)
      (omnigent-conversation--put-item
       `((id . ,(format "item-%d" index))
         (type . "message")
         (content . "unchanged"))))
    (omnigent-conversation--transcript-render)
    (let ((inhibit-read-only t))
      (put-text-property 1 2 'omnigent-test-retained t))
    (let ((calls 0)
          (render (symbol-function 'omnigent-conversation--item)))
      (cl-letf (((symbol-function 'omnigent-conversation--item)
                 (lambda (&rest arguments)
                   "Count item renders with ARGUMENTS."
                   (cl-incf calls)
                   (apply render arguments))))
        (omnigent-conversation--put-item
         '((id . "new") (type . "message") (content . "new text")))
        (omnigent-conversation--transcript-render)
        (should (= calls 1))
        (setf (alist-get
               'content (gethash "new" omnigent-conversation--items))
              "updated text")
        (omnigent-conversation--transcript-render)
        (should (= calls 2))
        (omnigent-conversation--transcript-render)
        (should (= calls 2))
        (should (get-text-property 1 'omnigent-test-retained))
        (goto-char (point-min))
        (should (search-forward "updated text" nil t))))))

(ert-deftest
    omnigent-conversation-transcript-reconciles-reordered-and-removed-items
    ()
  "Reconcile snapshot removals and reordering without duplicate text."
  (omnigent-conversation-test--buffer
    (dolist (id '("a" "b" "c"))
      (omnigent-conversation--put-item
       `((id . ,id) (type . "message") (content . ,id))))
    (omnigent-conversation--transcript-render)
    (remhash "b" omnigent-conversation--items)
    (setq omnigent-conversation--order '("c" "a"))
    (omnigent-conversation--transcript-render)
    (should
     (equal
      (buffer-substring-no-properties
       (point-min) omnigent-conversation--request-start)
      "Agent:\nc\n\nAgent:\na\n\n"))
    (should (= (hash-table-count omnigent-conversation--blocks) 2))
    (omnigent-conversation--transcript-render)
    (should
     (equal
      (buffer-substring-no-properties
       (point-min) omnigent-conversation--request-start)
      "Agent:\nc\n\nAgent:\na\n\n"))))

(ert-deftest omnigent-conversation-markdown-opens-transcript-links ()
  "Open a rendered agent link with RET or a mouse click."
  (omnigent-conversation-test--buffer
    (omnigent-conversation--put-item
     '((id . "link")
       (type . "message")
       (content . "[Example](https://example.com)")))
    (omnigent-conversation--transcript-render)
    (goto-char (point-min))
    (search-forward "Example")
    (backward-char)
    (omnigent-conversation--markdown-fontify (point-min) (point-max))
    (let ((link-position (point))
          (link-map (get-text-property (point) 'keymap))
          opened)
      (should (eq (lookup-key link-map [follow-link]) 'mouse-face))
      (cl-letf (((symbol-function 'browse-url)
                 (lambda (url &rest _) (push url opened))))
        (let ((last-command-event ?\r))
          (call-interactively (key-binding (kbd "RET"))))
        (save-window-excursion
          (set-window-buffer (selected-window) (current-buffer))
          (goto-char (point-min))
          (let ((last-command-event
                 (list
                  'mouse-2
                  (list (selected-window) link-position '(0 . 0) 0))))
            (call-interactively (lookup-key link-map [mouse-2])))))
      (should
       (equal
        opened '("https://example.com" "https://example.com"))))))

(ert-deftest omnigent-conversation-markdown-opens-session-links ()
  "Read the linked session before opening it in the source window."
  (dolist (status '(200 403 404))
    (omnigent-conversation-test--buffer
      (let ((omnigent-server-url "https://example.com")
            opened
            failure)
        (omnigent-conversation--put-item
         '((id . "link")
           (type . "message")
           (content
            . "[Worker](omnigent://EXAMPLE.com:443/c/conv_worker)")))
        (omnigent-conversation--transcript-render)
        (goto-char (point-min))
        (search-forward "Worker")
        (backward-char)
        (omnigent-conversation--markdown-fontify
         (point-min) (point-max))
        (save-window-excursion
          (set-window-buffer (selected-window) (current-buffer))
          (cl-letf (((symbol-function 'omnigent-transport-get-session)
                     (lambda (id callback)
                       (should (equal id "conv_worker"))
                       (funcall callback
                                status
                                (if (= status 200)
                                    '((title . "Worker"))
                                  '((detail
                                     . "Session unavailable"))))))
                    ((symbol-function 'omnigent-conversation-open)
                     (lambda (id title)
                       (should
                        (equal
                         display-buffer-overriding-action
                         '(display-buffer-same-window)))
                       (setq opened (list id title))))
                    ((symbol-function 'message)
                     (lambda (format-string &rest args)
                       (setq failure
                             (apply #'format format-string args)))))
            (let ((last-command-event ?\r))
              (call-interactively (key-binding (kbd "RET"))))))
        (if (= status 200)
            (should (equal opened '("conv_worker" "Worker")))
          (should-not opened)
          (should
           (equal
            failure
            (format "Open linked session: %d (Session unavailable)"
                    status))))))))

(ert-deftest
    omnigent-conversation-markdown-rejects-other-session-links
    ()
  "Reject cross-server links and invalid session link forms before reading."
  (let ((omnigent-server-url "http://example.com:8080"))
    (cl-letf (((symbol-function 'omnigent-transport-get-session)
               (lambda (&rest _)
                 (ert-fail "Unexpected session read"))))
      (dolist (url
               '("omnigent://other.example.com:8080/c/worker"
                 "omnigent://example.com/c/worker"
                 "omnigent://example.com:8080/c/worker?key=value"
                 "omnigent://user@example.com:8080/c/worker"
                 "omnigent://example.com:8080/c/.."))
        (cl-letf (((symbol-function 'markdown-link-url)
                   (lambda () url)))
          (should-error
           (omnigent-conversation-follow-link)
           :type 'user-error))))))

(ert-deftest
    omnigent-conversation-markdown-waits-for-message-completion
    ()
  "Keep active text plain and render completed text only when requested."
  (omnigent-conversation-test--buffer
    (setq
     omnigent-conversation--response-id "response"
     omnigent-conversation--section-id "active")
    (omnigent-conversation--put-item
     '((id . "active") (type . "message") (content . "**bold**")))
    (omnigent-conversation--transcript-render)
    (goto-char (point-min))
    (search-forward "**bold**")
    (should-not
     (get-text-property
      (- (point) 5) 'omnigent-conversation-markdown))
    (setq omnigent-conversation--section-id "next")
    (omnigent-conversation--transcript-render)
    (goto-char (point-min))
    (search-forward "**bold**")
    (let ((begin (- (point) 8)))
      (should
       (get-text-property begin 'omnigent-conversation-markdown))
      (should-not
       (get-text-property begin 'omnigent-conversation-markdown-done))
      (omnigent-conversation--markdown-fontify begin (+ begin 2))
      (should
       (get-text-property begin 'omnigent-conversation-markdown-done))
      (should (get-text-property begin 'invisible))
      (should
       (equal
        (buffer-substring-no-properties
         begin (+ begin 8))
        "**bold**"))
      (let ((calls 0))
        (cl-letf (((symbol-function
                    'omnigent-conversation--markdown-apply)
                   (lambda (&rest _arguments)
                     "Count unnecessary repeat renders."
                     (cl-incf calls))))
          (font-lock-fontify-region begin (+ begin 2))
          (should (= calls 0))
          (should (get-text-property (+ begin 2) 'face))))
      (setf (alist-get
             'content
             (gethash "active" omnigent-conversation--items))
            "**corrected**")
      (omnigent-conversation--transcript-render)
      (should-not
       (get-text-property begin 'omnigent-conversation-markdown-done))
      (omnigent-conversation--markdown-fontify begin (+ begin 2))
      (should
       (get-text-property
        begin 'omnigent-conversation-markdown-done)))))

(ert-deftest omnigent-conversation-markdown-composer-preserves-edits
    ()
  "Highlight composer text and invalidate properties after an edit."
  (omnigent-conversation-test--buffer
    (insert "**draft**")
    (let ((begin
           (marker-position omnigent-conversation--prompt-start)))
      (omnigent-conversation--markdown-fontify begin (point-max))
      (should (get-text-property (+ begin 2) 'face))
      (should-not (get-text-property begin 'invisible))
      (should
       (get-text-property begin 'omnigent-conversation-markdown-done))
      (goto-char (point-max))
      (insert " more")
      (should-not
       (get-text-property begin 'omnigent-conversation-markdown-done))
      (omnigent-conversation--markdown-fontify begin (point-max))
      (should
       (equal
        (buffer-substring-no-properties
         begin (point-max))
        "**draft** more")))))

(ert-deftest omnigent-conversation-markdown-aligns-rendered-tables ()
  "Align visible cell text while keeping the Markdown source and links."
  (let ((source
         (concat
          "| **A** | N |\n"
          "| --- | ---: |\n"
          "| [Long](https://example.org) | 12 |\n"
          "| x\\|y | 3 |\n\n"
          "```text\n| A | B |\n| --- | --- |\n```\n")))
    (dolist (hide '(nil t))
      (with-temp-buffer
        (insert source)
        (omnigent-conversation--markdown-apply
         (point-min) (point-max) hide)
        (should
         (equal
          (buffer-substring-no-properties
           (point-min) (point-max))
          source))
        (goto-char (point-min))
        (should
         (equal (get-text-property (point) 'display) (and hide "| ")))
        (search-forward "| N")
        (should
         (equal
          (get-text-property (- (point) 3) 'display)
          (and hide "    |  ")))
        (forward-line 1)
        (should
         (equal
          (get-text-property (point) 'display)
          (and hide "+------+----+")))
        (forward-line 1)
        (when hide
          (should
           (equal
            (car (get-text-property (point) 'face))
            (list :background (face-background 'default nil t)))))
        (search-forward "Long")
        (when hide
          (should
           (eq
            (get-text-property (1- (point)) 'keymap)
            omnigent-conversation-markdown-link-map)))
        (search-forward "x\\|y")
        (should-not (get-text-property (- (point) 2) 'display))
        (search-forward "```text\n")
        (should-not (get-text-property (point) 'display))))))

(ert-deftest omnigent-conversation-markdown-pads-wide-glyph-cells ()
  "Pad table cells by the drawn width of glyphs from fallback fonts."
  (with-temp-buffer
    (insert "| A | B |\n| --- | --- |\n| \u2713 | x |\n")
    (cl-letf (((symbol-function 'string-pixel-width)
               (lambda (string &rest _)
                 (* 2 (frame-char-width) (length string)))))
      (omnigent-conversation--markdown-apply
       (point-min) (point-max) t))
    (goto-char (point-min))
    (search-forward "A |")
    (should (equal (get-text-property (1- (point)) 'display) "  | "))
    (forward-line 1)
    (should (equal (get-text-property (point) 'display) "+----+---+"))
    (search-forward "\u2713")
    (should
     (equal
      (get-text-property (1- (point)) 'display)
      `(min-width ((,(* 2 (frame-char-width)))))))))

(ert-deftest omnigent-conversation-markdown-reflows-on-resize ()
  "Reflow tables in both directions without invalidating prose."
  (save-window-excursion
    (omnigent-conversation-test--buffer
      (set-window-buffer (selected-window) (current-buffer))
      (dolist
          (item
           '(((id . "prose") (type . "message") (content . "Hello"))
             ((id . "table")
              (type . "message")
              (content
               .
               "| Name | N |\n| --- | ---: |\n| alpha beta gamma | 12 |"))))
        (omnigent-conversation--put-item item))
      (omnigent-conversation--transcript-render)
      (let ((width 60)
            (source
             (buffer-substring-no-properties
              (point-min) (point-max))))
        (cl-letf (((symbol-function 'window-max-chars-per-line)
                   (lambda (&rest _) width)))
          (omnigent-conversation--markdown-fontify
           (point-min) (point-max))
          (goto-char (point-min))
          (let ((prose (1- (search-forward "Hello"))))
            (search-forward "alpha beta gamma")
            (beginning-of-line)
            (should (equal (get-text-property (point) 'display) "| "))
            (dolist (size '(23 23 60))
              (setq width size)
              (let ((before (get-text-property (point) 'display)))
                (run-hook-with-args 'window-size-change-functions
                                    (selected-window))
                (should
                 (get-text-property
                  prose 'omnigent-conversation-markdown-done))
                (omnigent-conversation--markdown-fontify
                 (point) (1+ (point)))
                (let ((row (get-text-property (point) 'display)))
                  (if (= size 60)
                      (should (equal row "| "))
                    (should (string-match-p "\n" row))
                    (when (string-match-p "\n" before)
                      (should (eq before row)))))))
            (should
             (equal
              source
              (buffer-substring-no-properties
               (point-min) (point-max))))))))))

(ert-deftest omnigent-conversation-markdown-skips-prose-width ()
  "Avoid window measurements for plain request text and drafts."
  (with-temp-buffer
    (insert "> Prepare the release?\n")
    (cl-letf (((symbol-function 'window-max-chars-per-line)
               (lambda (&rest _)
                 (ert-fail "Unexpected width query"))))
      (omnigent-conversation--markdown-apply
       (point-min) (point-max) t)
      (insert "| A | B |\n| --- | --- |\n")
      (omnigent-conversation--markdown-apply
       (point-min) (point-max) nil))))

(ert-deftest omnigent-conversation-markdown-wraps-wide-table-cells ()
  "Wrap cells within their columns and preserve the source rows."
  (let ((source
         (concat
          "| Name | N |\n| --- | ---: |\n"
          "| **alpha beta** [gamma](https://example.org) | 12 |\n")))
    (with-temp-buffer
      (insert source)
      (put-text-property (point-min) (point-max) 'line-prefix "   ")
      (cl-letf (((symbol-function 'window-max-chars-per-line)
                 (lambda (&rest _) 23)))
        (omnigent-conversation--markdown-apply
         (point-min) (point-max) t))
      (should
       (equal
        (buffer-substring-no-properties
         (point-min) (point-max))
        source))
      (goto-char (point-min))
      (forward-line 2)
      (let ((row (get-text-property (point) 'display)))
        (should
         (equal row "| alpha beta  | 12 |\n| gamma       |    |"))
        (should (get-text-property 2 'face row))
        (let* ((link (string-match "gamma" row))
               (offset
                (get-text-property
                 link 'omnigent-conversation-link-offset
                 row)))
          (should
           (eq
            (get-text-property link 'keymap row)
            omnigent-conversation-markdown-link-map))
          (forward-char offset)
          (should
           (equal (markdown-link-url) "https://example.org")))))))

(ert-deftest
    omnigent-conversation-markdown-colon-prose-is-not-metadata
    ()
  "Keep first-paragraph colon prose free of implicit document metadata faces."
  (dolist (hide '(nil t))
    (with-temp-buffer
      (insert "for kind: subscription\n\n**bold** and `code`\n")
      (omnigent-conversation--markdown-apply
       (point-min) (point-max) hide)
      (should-not (get-text-property (point-min) 'face))
      (goto-char (point-min))
      (search-forward "subscription")
      (should-not (get-text-property (1- (point)) 'face))
      (search-forward "bold")
      (should (get-text-property (1- (point)) 'face))
      (search-forward "code")
      (should (get-text-property (1- (point)) 'face)))))

(ert-deftest omnigent-session-renders-family-subagents-and-side-chats
    ()
  "Group family siblings, subagents, and saved side chats in the same tree."
  (let ((omnigent-sessions
         '(((id . "sibling")
            (title . "Family sibling")
            (updated_at . "2026-12-10T02:00:00Z")
            (family (id . "family") (representative_id . "root")))
           ((id . "root")
            (title . "Family root")
            (updated_at . "2026-12-10T01:00:00Z")
            (family (id . "family") (representative_id . "root")))
           ((id . "standalone") (title . "Standalone"))))
        (omnigent-sessions--children (make-hash-table :test 'equal))
        (omnigent-sessions--side-chats (make-hash-table :test 'equal))
        (buffer (get-buffer-create "*omnigent-sessions*")))
    (puthash
     "sibling"
     '(((id . "agent")
        (title . "Subagent")
        (parent_session_id . "sibling")))
     omnigent-sessions--children)
    (puthash
     "sibling"
     '(((id . "side") (omnigent-side-chat . t)))
     omnigent-sessions--side-chats)
    (unwind-protect
        (with-current-buffer buffer
          (omnigent-session-mode)
          (omnigent-session-render)
          (should (string-match-p "^  ▸ Family root" (buffer-string)))
          (should-not
           (string-match-p "Family sibling" (buffer-string)))
          (should (string-match-p "Standalone" (buffer-string)))
          (forward-line 1)
          (omnigent-session-toggle-tree)
          (should
           (string-match-p "^    ▸ Family sibling" (buffer-string)))
          (should-not (string-match-p "Subagent" (buffer-string)))
          (forward-line 1)
          (omnigent-session-toggle-tree)
          (should
           (string-match-p "^        Subagent" (buffer-string)))
          (should
           (string-match-p "^        Side chat" (buffer-string)))
          (should
           (alist-get
            'omnigent-side-chat (omnigent-sessions-row "side")))
          (should-not (omnigent-sessions-children "root"))
          (should
           (equal
            (alist-get
             'id (omnigent-sessions-row "sibling"))
            "sibling")))
      (kill-buffer buffer))))

(ert-deftest
    omnigent-session-child-branches-default-folded-and-preserve-folds
    ()
  "Display nested branches and move child attention to a folded ancestor."
  (let ((omnigent-sessions '(((id . "parent") (title . "Parent"))))
        (omnigent-sessions--children (make-hash-table :test 'equal))
        (omnigent-sessions--watched-ids '("grandchild"))
        (buffer (get-buffer-create "*omnigent-sessions*")))
    (unwind-protect
        (with-current-buffer buffer
          (omnigent-session-mode)
          (omnigent-session-render)
          (forward-line 1)
          (omnigent-session-toggle-tree)
          (should
           (equal (omnigent-session--session-id-at-point) "parent"))
          (puthash
           "parent"
           '(((id . "child")
              (title . "Child")
              (parent_session_id . "parent")))
           omnigent-sessions--children)
          (puthash
           "child"
           '(((id . "grandchild")
              (title . "Grandchild")
              (parent_session_id . "child")
              (pending_elicitations_count . 1)))
           omnigent-sessions--children)
          (omnigent-session-render)
          (should (string-match-p "▸ Parent !" (buffer-string)))
          (should-not (string-match-p "Child" (buffer-string)))
          (omnigent-session-toggle-tree)
          (should (string-match-p "▸ Child !" (buffer-string)))
          (should-not (string-match-p "Grandchild" (buffer-string)))
          (forward-line 1)
          (omnigent-session-toggle-tree)
          (should
           (string-match-p "^        Grandchild !" (buffer-string)))
          (forward-line -1)
          (omnigent-session-toggle-tree)
          (should
           (equal (omnigent-session--session-id-at-point) "parent"))
          (should (string-match-p "▸ Parent !" (buffer-string)))
          (should-not (string-match-p "Grandchild" (buffer-string)))
          (setq omnigent-sessions--watched-ids nil)
          (omnigent-session-render)
          (should (string-match-p "▸ Parent" (buffer-string)))
          (omnigent-session-toggle-tree)
          (should
           (string-match-p "^        Grandchild" (buffer-string))))
      (kill-buffer buffer))))

(ert-deftest omnigent-goal-command-follows-native-capability ()
  "Give the native Goal command precedence only in eligible sessions."
  (with-temp-buffer
    (setq-local omnigent-conversation-session-id "session")
    (let (submitted
          inspected)
      (cl-letf (((symbol-function 'omnigent--conversation-submit)
                 (lambda (_text event) (setq submitted event)))
                ((symbol-function 'omnigent--conversation-prompt-goal)
                 (lambda (text) (setq inspected text)))
                ((symbol-function 'omnigent-transport--request)
                 (lambda (_id _method _path callback)
                   (funcall callback
                            200
                            '((skills . [((name . "goal"))])
                              (warnings . []))))))
        (omnigent--conversation-dispatch "/goal Finish")
        (should
         (equal (cdr (assoc "type" submitted)) "slash_command"))
        (setq omnigent-conversation--workspace-context
              '((labels . ((omnigent.wrapper . "codex-native-ui")))))
        (omnigent--conversation-dispatch "/goal Finish")
        (should
         (equal
          submitted
          (omnigent-transport--user-message-event
           "/goal Finish" nil)))
        (omnigent--conversation-dispatch "/goal")
        (should (equal inspected "/goal"))))))

(ert-deftest omnigent-claude-native-goal-preserves-draft ()
  "Send Claude goals verbatim and clear only submitted composer input."
  (with-temp-buffer
    (setq-local major-mode 'omnigent-conversation-mode)
    (setq
     omnigent-conversation-header-data '((harness . "claude-native"))
     omnigent-conversation--connected t
     omnigent-conversation--prompt-start (copy-marker (point)))
    (let (sent)
      (cl-letf (((symbol-function 'read-string)
                 (lambda (&rest _) "Finish"))
                ((symbol-function 'omnigent--conversation-message)
                 (lambda (text verbatim)
                   (setq sent
                         (list
                          text
                          verbatim
                          omnigent--conversation-submitted-draft)))))
        (insert "/goal")
        (omnigent--conversation-dispatch "/goal")
        (should (equal (buffer-string) "/goal"))
        (should (equal sent '("/goal Finish" t "/goal")))
        (omnigent--conversation-dispatch "/goal Other")
        (should (equal sent '("/goal Other" t nil)))
        (should-not (omnigent-conversation--goal-supported-p))))))

(ert-deftest omnigent-goal-response-preserves-later-draft ()
  "Publish a confirmed goal and retain a draft edited during the request."
  (with-temp-buffer
    (setq-local omnigent-conversation--prompt-start
                (copy-marker (point)))
    (insert "Later draft")
    (let ((omnigent-conversation--folds
           (make-hash-table :test #'equal)))
      (omnigent--conversation-goal-result
       (current-buffer)
       0
       "Set Goal"
       "/goal"
       200
       '((goal . ((objective . "Finish") (status . "active")))))
      (should (equal (buffer-string) "Later draft"))
      (should
       (equal
        (alist-get 'status omnigent-conversation--goal) "active"))
      (omnigent--conversation-goal-result
       (current-buffer)
       0
       nil
       nil
       200
       '((available . :json-false) (goal)))
      (should omnigent-conversation--goal)
      (omnigent--conversation-goal-result
       (current-buffer) 0 nil nil 200 '((available . t) (goal)))
      (should-not omnigent-conversation--goal))))
