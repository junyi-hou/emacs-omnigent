;;; omnigent.el --- Omnigent for Emacs -*- lexical-binding: t; -*-

;; Package-Requires: ((emacs "29.1") (websocket "1.16") (markdown-mode "2.6") (transient "0.4.0") (posframe "1.4.0"))

;;; Commentary:
;; Start or connect to an Omnigent server.

;;; Code:

(require 'subr-x)
(require 'button)
(require 'mailcap)
(require 'cl-lib)
(require 'project)
(require 'parse-time)
(require 'transient)
(require 'omnigent-options)
(require 'omnigent-faces)

(declare-function consult--read "consult" (table &rest options))
(declare-function consult--lookup-member "consult"
                  (selected candidates &rest ignored))
(defvar consult-async-split-style)

(declare-function corfu-mode "corfu" (&optional arg))
(require 'omnigent-transport)
(require 'omnigent-sessions)
(require 'omnigent-automations)
(require 'omnigent-memory)
(require 'omnigent-workflows)
(require 'omnigent-workspace)
(require 'omnigent-conversation)
(require 'omnigent-diff)
(require 'url-parse)
(require 'url-util)
(require 'term)

(defvar omnigent--refresh-timer nil
  "Timer for the next automatic session list refresh.")

(defun omnigent--reset-refresh-timer ()
  "Schedule a session list refresh in 60 seconds."
  (when (timerp omnigent--refresh-timer)
    (cancel-timer omnigent--refresh-timer))
  (setq omnigent--refresh-timer
        (run-at-time 60 nil #'omnigent-session-refresh)))

(defvar omnigent--changing-windows nil)
(defun omnigent--start ()
  "Load server data and show the session list if enabled."
  (unless omnigent-sessions-updates
    (when (and omnigent-open-session-list-on-connect
               (not (get-buffer-window "*omnigent-sessions*")))
      (omnigent-session-list))
    (omnigent-sessions-start))
  (unless omnigent--refresh-timer
    (omnigent--reset-refresh-timer)))

(defun omnigent--reset ()
  "Stop frontend timers and discard cached session resources."
  (when-let* ((buffer (get-buffer "*omnigent-sessions*")))
    (with-current-buffer buffer
      (setq
       omnigent-session--folded-projects nil
       omnigent-session--expanded-sessions nil)))
  (when (timerp omnigent--refresh-timer)
    (cancel-timer omnigent--refresh-timer))
  (setq
   omnigent--refresh-timer nil
   omnigent-session--visiting nil)
  (clrhash omnigent-session--last-visits)
  (omnigent-session--stop-resource-timer)
  (clrhash omnigent-session--pull-requests)
  (clrhash omnigent-session--pull-requests-pending)
  (clrhash omnigent-session--resource-checked)
  (dolist (buffer (buffer-list))
    (with-current-buffer buffer
      ;; Transport reset discards pending callbacks. Keep any draft editable.
      (when (and (derived-mode-p 'omnigent-automation-edit-mode)
                 omnigent-automations--saving)
        (setq
         omnigent-automations--saving nil
         buffer-read-only nil)
        (message
         "Automation save interrupted. Verify server state before retrying"))
      (when omnigent--workspace-id
        (kill-buffer buffer))))
  (omnigent-session-render))

(defun omnigent--open (id &optional title side-chat)
  "Open ID with TITLE in a non-side window and select its composer.
When SIDE-CHAT is non-nil, open it in side chat mode."
  (let ((window (or (get-mru-window nil nil t) (selected-window))))
    (when (window-parameter window 'window-side)
      (setq window (window-main-window)))
    (with-selected-window window
      (pop-to-buffer
       (omnigent--conversation-buffer id title side-chat)))
    (select-window (get-buffer-window (omnigent-sessions-buffer id)))
    (omnigent--selection)))

(defun omnigent--created (session)
  "Open the newly created SESSION."
  (let ((omnigent-conversation--initial-sandbox-status
         (alist-get 'sandbox_status session)))
    (omnigent--open (alist-get 'id session)
                    (alist-get 'title session))))

(defvar omnigent--visible-conversations nil
  "Conversation buffers shown in visible frames at the last check.")

(defun omnigent--visible-conversations ()
  "Return conversation buffers shown in windows of visible frames."
  (let (buffers)
    (dolist (frame (frame-list))
      (when (eq (frame-visible-p frame) t)
        (dolist (window (window-list frame 'no-minibuf))
          (let ((buffer (window-buffer window)))
            (when (and (not (memq buffer buffers))
                       (with-current-buffer buffer
                         (derived-mode-p
                          'omnigent-conversation-mode)))
              (push buffer buffers))))))
    buffers))

(defun omnigent--conversation-focus ()
  "Recover a disconnected stream or refresh an outdated snapshot.
Do nothing unless `omnigent-conversation--retry-p' allows it."
  (when (and omnigent-conversation--stream
             (not omnigent-conversation--loading)
             (omnigent-conversation--retry-p))
    (cond
     (omnigent-conversation--invalid
      (when (and omnigent-conversation--retry-wanted
                 (not omnigent-conversation--retry-timer))
        (omnigent-conversation-reconnect)))
     (omnigent-conversation--connected
      (when-let* ((snapshot
                   (omnigent-session--update-time
                    omnigent-conversation--workspace-context))
                  (latest
                   (omnigent-session--update-time
                    (omnigent-sessions--cached-row
                     omnigent-conversation-session-id)))
                  ((time-less-p snapshot latest)))
        (omnigent-transport-refresh-session-stream
         omnigent-conversation--stream)))
     ((and omnigent-conversation--stream-disconnected
           (not (omnigent-stream-timer omnigent-conversation--stream))
           (not
            (omnigent-stream-process omnigent-conversation--stream)))
      (omnigent-conversation-reconnect)))))

(defun omnigent--recover-conversations ()
  "Recover each open conversation that the retry rule allows."
  (dolist (entry omnigent-sessions--buffers)
    (when (buffer-live-p (cdr entry))
      (with-current-buffer (cdr entry)
        (omnigent--conversation-focus)))))

(defun omnigent--selection (&rest _ignored)
  "Track conversation visits and recover buffers when they become visible."
  (unless omnigent--changing-windows
    (let* ((window (selected-window))
           (buffer (window-buffer window))
           (id
            (when (eq (frame-visible-p (window-frame window)) t)
              (with-current-buffer buffer
                (when (derived-mode-p 'omnigent-conversation-mode)
                  omnigent-conversation-session-id))))
           (previous omnigent--visible-conversations))
      (setq omnigent--visible-conversations
            (omnigent--visible-conversations))
      (dolist (visible omnigent--visible-conversations)
        (unless (memq visible previous)
          (with-current-buffer visible
            (omnigent--conversation-focus))))
      (unless (equal id omnigent-session--visiting)
        (when (and omnigent-session--visiting
                   (not
                    (eq
                     (gethash
                      omnigent-session--visiting
                      omnigent-session--last-visits)
                     'unread)))
          (puthash
           omnigent-session--visiting
           (current-time)
           omnigent-session--last-visits))
        (setq omnigent-session--visiting id)
        (when (eq (gethash id omnigent-session--last-visits) 'unread)
          (remhash id omnigent-session--last-visits))
        (omnigent-session-render)))))

(defun omnigent-session-toggle-mute ()
  "Toggle mute for the project heading, session row or open conversation.
A project mute also applies to future sessions in the project."
  (interactive)
  (let* ((project (omnigent-session--project-at-point))
         (id
          (if (derived-mode-p 'omnigent-conversation-mode)
              omnigent-conversation-session-id
            (omnigent-session--session-id-at-point)))
         (feature
          (if project
              'project_mute
            'session_mute)))
    (unless (if project
                (stringp project)
              id)
      (user-error "No session or server project at point"))
    (when (and id
               (omnigent-session--project-muted-p
                (alist-get
                 'project_id (omnigent-sessions--cached-row id))))
      (user-error "Unmute the project from its heading first"))
    (omnigent-transport-request
     "GET" "/v1/info"
     (lambda (status info)
       (cond
        ((not (omnigent-transport-success-p status))
         (omnigent-sessions--error "Check mute support" status info))
        ((not (and (listp info) (eq (alist-get feature info) t)))
         (omnigent-sessions--error
          "Toggle mute" nil "Server does not support this mute"))
        (project
         (omnigent-sessions--toggle-project-mute project))
        (t
         (omnigent-sessions--toggle-mute id)))))))

(defun omnigent-session-toggle-unread ()
  "Toggle unread status for the session row or conversation at point."
  (interactive)
  (let ((id
         (if (derived-mode-p 'omnigent-conversation-mode)
             omnigent-conversation-session-id
           (get-text-property
            (line-beginning-position) 'omnigent-session-id))))
    (unless id
      (user-error "No session at point"))
    (let ((session (or (omnigent-sessions-row id) `((id . ,id)))))
      (puthash
       id
       (if (omnigent-session--updated-since-visit-p session)
           (or (omnigent-session--update-time session) (current-time))
         'unread)
       omnigent-session--last-visits))
    (omnigent-session-render)))

(defun omnigent--action-target (&optional cleanup)
  "Return the current session ID and display title as a pair.
For CLEANUP, check write permission independently of conversation state."
  (let* ((conversation (derived-mode-p 'omnigent-conversation-mode))
         (id
          (if conversation
              omnigent-conversation-session-id
            (omnigent-session--session-id-at-point)))
         (row (omnigent-sessions-row id))
         (buffer
          (if conversation
              (current-buffer)
            (omnigent-sessions-buffer id))))
    (unless id
      (user-error "No session at point"))
    (when (or (equal (alist-get 'permission_level row) 1)
              (and buffer
                   (with-current-buffer buffer
                     (if cleanup
                         omnigent-conversation--permission-read-only
                       (omnigent-conversation--write-blocked-p)))))
      (user-error "This session is read-only"))
    (cons id (or (alist-get 'title row) "Untitled"))))

(defun omnigent--cleanup-warning (id)
  "Return a warning if the conversation for ID may be out of date."
  (when-let* ((buffer
               (if (derived-mode-p 'omnigent-conversation-mode)
                   (current-buffer)
                 (omnigent-sessions-buffer id))))
    (with-current-buffer buffer
      (when (or omnigent-conversation--loading
                (not omnigent-conversation--connected))
        (concat
         "Session status may be out of date. "
         "The session may still be running or have unread messages. ")))))

(defun omnigent--action-result (action title status body)
  "Report failed ACTION on TITLE with STATUS and BODY diagnostics."
  (unless (omnigent-transport-success-p status)
    (message "%s"
             (omnigent-transport-error-message
              (format "%s session %s" action title) status body))))


(defun omnigent--frame (frame)
  "Freeze removed sessions and clear their resource caches for FRAME."
  (when (equal (alist-get 'type frame) "removed")
    (dolist (id (append (alist-get 'ids frame) nil))
      (when-let* ((buffer (omnigent-sessions-buffer id)))
        (with-current-buffer buffer
          (omnigent-conversation--freeze)
          (dolist (widget omnigent-conversation--widgets)
            (widget-apply widget :deactivate))))
      (remhash id omnigent-session--pull-requests)
      (remhash id omnigent-session--pull-requests-pending)
      (remhash id omnigent-session--resource-checked))))

(defun omnigent--session-age (updated-at)
  "Return a short age label for UPDATED-AT."
  (when updated-at
    (condition-case nil
        (let*
            ((time
              (if (numberp updated-at)
                  (seconds-to-time updated-at)
                (let ((date (parse-time-string updated-at)))
                  ;; `date-to-time' fills in missing calendar fields.
                  (unless (and (decoded-time-day date)
                               (decoded-time-month date)
                               (decoded-time-year date))
                    (error "Incomplete session timestamp"))
                  (date-to-time updated-at))))
             (seconds
              (max 0
                   (floor
                    (float-time
                     (time-subtract (current-time) time))))))
          (cond
           ((< seconds 60)
            "<1m")
           ((< seconds 3600)
            (format "%dm" (/ seconds 60)))
           ((< seconds 86400)
            (format "%dhr" (/ seconds 3600)))
           ((< seconds 604800)
            (format "%dd" (/ seconds 86400)))
           (t
            (if (>= seconds (* 4 604800))
                "4w+"
              (format "%dw" (/ seconds 604800))))))
      (error
       "n/a"))))

(add-hook 'omnigent-sessions-frame-hook #'omnigent--frame)
(add-hook 'window-selection-change-functions #'omnigent--selection)
(add-hook 'window-buffer-change-functions #'omnigent--selection)
(add-hook 'window-configuration-change-hook #'omnigent--selection)
(add-function
 :after after-focus-change-function #'omnigent--selection)

(add-hook 'omnigent-sessions-open-hook #'omnigent--created)
(add-hook
 'omnigent-sessions-connect-hook #'omnigent--recover-conversations)

(defun omnigent--conversation-follow-session-link (url)
  "Open the session in URL through the current server connection."
  (unless (string-match
           (concat
            "\\`omnigent://"
            "\\([a-zA-Z0-9.-]+\\|\\[[0-9a-fA-F:.]+\\]\\)"
            "\\(?::\\([0-9]\\{1,5\\}\\)\\)?"
            "/c/\\([a-zA-Z0-9_-]+\\)/?\\'")
           url)
    (user-error "Invalid Omnigent session link"))
  (let* ((host (downcase (match-string 1 url)))
         (port (match-string 2 url))
         (id (match-string 3 url))
         (origin (omnigent-transport--origin))
         (window (selected-window))
         (buffer (current-buffer)))
    (unless (and (equal host (nth 1 origin))
                 (= (if port
                        (string-to-number port)
                      (if (equal (car origin) "https")
                          443
                        80))
                    (nth 2 origin)))
      (user-error
       "Omnigent session link points to a different server"))
    (omnigent-transport-get-session
     id
     (lambda (status session)
       (if (omnigent-transport-success-p status)
           (when (and (window-live-p window)
                      (eq (window-buffer window) buffer))
             (with-selected-window window
               (let ((display-buffer-overriding-action
                      '(display-buffer-same-window)))
                 (omnigent-conversation-open id
                                             (alist-get
                                              'title session)))))
         (message "%s"
                  (omnigent-transport-error-message
                   "Open linked session" status session)))))))

(defun omnigent-conversation-follow-link (&optional event)
  "Follow the Markdown link at point or at the mouse EVENT."
  (interactive (list
                (when (mouse-event-p last-command-event)
                  last-command-event)))
  (when event
    (mouse-set-point event)
    (when-let* ((hit (posn-string (event-start event)))
                (offset
                 (get-text-property
                  (cdr hit) 'omnigent-conversation-link-offset
                  (car hit))))
      (back-to-indentation)
      (forward-char offset)))
  (let* ((url (markdown-link-url))
         (line
          (when (and url (string-match ":\\([0-9]+\\)\\'" url))
            (string-to-number (match-string 1 url))))
         (target
          (if line
              (substring url 0 (match-beginning 0))
            url))
         (parsed (and target (url-generic-parse-url target)))
         (path (and parsed (car (url-path-and-query parsed)))))
    (cond
     ((and url (string-prefix-p "omnigent:" url t))
      (omnigent--conversation-follow-session-link url))
     ((and path
           (not (string-empty-p path))
           (not (or (url-type parsed) (url-fullness parsed))))
      (omnigent--workspace-open-file
       omnigent-conversation-session-id
       (omnigent--workspace-link-path
        (funcall markdown-translate-filename-function path))
       line))
     (t
      (markdown-follow-thing-at-point nil)))))

(defun omnigent--workspace-link-path (path)
  "Return PATH relative to the current conversation workspace.
Return an absolute PATH outside the workspace unchanged, for a read
from a child session's workspace."
  (when (file-remote-p path)
    (user-error "Expected a path in the session workspace"))
  (let ((root
         (alist-get
          'workspace
          (or omnigent-conversation--workspace-context
              (omnigent-sessions-row
               omnigent-conversation-session-id)))))
    (if (and (stringp root) (string-prefix-p "/" root))
        (let* ((directory (file-name-as-directory root))
               (absolute (expand-file-name path directory)))
          ;; The server resolves other paths against family workspaces.
          (if (string-prefix-p directory absolute)
              (substring absolute (length directory))
            absolute))
      (when (file-name-absolute-p path)
        (user-error "Session workspace root is unavailable"))
      path)))

(defun omnigent--message-image-open (button)
  "Open the workspace image named by BUTTON."
  (omnigent--workspace-open-file
   omnigent-conversation-session-id
   (omnigent--workspace-link-path
    (button-get button 'omnigent-workspace-path))))

(defvar-local omnigent--workspace-file-source nil
  "Connection generation, session ID, and server path of this preview.")

(defvar-local omnigent--workspace-file-base nil
  "Server bytes on which the current edits are based.")

(defvar-local omnigent--workspace-file-merged nil
  "Non-nil after merging server changes until the upload succeeds.")

(defvar-local omnigent--workspace-file-uploading nil
  "Connection generation of this copy's upload in progress, or nil.")

(defvar-local omnigent--workspace-file-upload-again nil
  "Non-nil when the copy was saved again during an upload.")

(defun omnigent--workspace-open-file (session-id path &optional line)
  "Download PATH from SESSION-ID and open an editable copy at LINE.
Saving the copy uploads it to PATH."
  (unless (stringp session-id)
    (user-error "No session at point"))
  (let ((generation omnigent-transport--generation)
        (source (current-buffer)))
    (funcall (if (file-name-absolute-p path)
                 #'omnigent-workspace-read-family-file
               #'omnigent-workspace-read-file)
             session-id path
             (lambda (status body)
               (when (and (= generation
                             omnigent-transport--generation)
                          (buffer-live-p source))
                 (if (omnigent-transport-success-p status)
                     (condition-case err
                         (omnigent--workspace-visit-copy
                          session-id path line body)
                       (error
                        (message "Open workspace file: %s"
                                 (error-message-string err))))
                   (message "%s"
                            (omnigent-transport-error-message
                             "Open workspace file" status body))))))))

(defun omnigent--workspace-visit-copy (session-id path line bytes)
  "Visit a local copy of BYTES from SESSION-ID and PATH at LINE."
  (let* ((default-directory temporary-file-directory)
         (directory (make-temp-file "omnigent-workspace-" t))
         (file
          (expand-file-name (file-name-nondirectory path) directory))
         buffer)
    (unwind-protect
        (progn
          (let ((coding-system-for-write 'no-conversion))
            (write-region bytes nil file nil 'silent))
          (let ((enable-local-variables nil)
                (enable-local-eval nil))
            (setq buffer (find-file-noselect file)))
          (with-current-buffer buffer
            (setq
             omnigent--workspace-file-source (list omnigent-transport--generation session-id path)
             omnigent--workspace-file-base bytes)
            (add-hook 'write-contents-functions
                      #'omnigent--workspace-check-save
                      nil
                      t)
            (add-hook 'after-save-hook #'omnigent--workspace-upload
                      nil
                      t)
            (add-hook 'kill-buffer-hook
                      (lambda ()
                        (omnigent--workspace-delete-copy
                         file directory))
                      nil t)
            (when line
              (goto-char (point-min))
              (forward-line (1- line))))
          (pop-to-buffer buffer))
      (unless buffer
        (omnigent--workspace-delete-copy file directory)))))

(defun omnigent--workspace-current-bytes ()
  "Read the server copy before saving or comparing the current buffer."
  (pcase-let ((`(,generation ,id ,path)
               omnigent--workspace-file-source)
              (reply nil))
    (funcall (if (file-name-absolute-p path)
                 #'omnigent-workspace-read-family-file
               #'omnigent-workspace-read-file)
             id
             path
             (lambda (status body) (setq reply (cons status body))))
    (with-timeout (omnigent-transport-snapshot-timeout
                   (user-error "Workspace file check timed out"))
      (while (and (not reply)
                  (eql generation omnigent-transport--generation))
        (accept-process-output nil 0.05)))
    (unless (eql generation omnigent-transport--generation)
      (user-error "Server connection changed, reopen %s" path))
    (unless (omnigent-transport-success-p (car reply))
      (user-error "%s"
                  (omnigent-transport-error-message
                   "Check workspace file" (car reply) (cdr reply))))
    (cdr reply)))

(defun omnigent--workspace-compare (path &optional bytes)
  "Offer to compare the edited buffer with the latest BYTES from PATH."
  (when (y-or-n-p
         (format
          "%s changed in the session workspace.  Compare edits? "
          path))
    (let ((edits (current-buffer))
          (latest (or bytes (omnigent--workspace-current-bytes)))
          (coding buffer-file-coding-system))
      (with-temp-buffer
        (insert (decode-coding-string latest coding))
        (diff (current-buffer) edits "-u")))))

(defun omnigent--workspace-merge (path remote)
  "Merge REMOTE bytes for PATH into the edited buffer before saving."
  (let ((edits (current-buffer))
        (local
         (buffer-substring-no-properties (point-min) (point-max)))
        (base
         (decode-coding-string
          omnigent--workspace-file-base buffer-file-coding-system))
        (latest
         (decode-coding-string remote buffer-file-coding-system))
        (git (executable-find "git"))
        status)
    (with-temp-buffer
      (when git
        (let ((default-directory
               (file-name-as-directory
                (make-temp-file "omnigent-merge-" t)))
              (coding-system-for-write 'utf-8-unix)
              (coding-system-for-read 'utf-8-unix))
          (unwind-protect
              (setq status
                    (condition-case nil
                        (progn
                          (write-region local nil "local" nil 'silent)
                          (write-region base nil "base" nil 'silent)
                          (write-region latest nil "remote"
                                        nil
                                        'silent)
                          (call-process git
                                        nil
                                        '(t nil)
                                        nil
                                        "merge-file"
                                        "-p"
                                        "-L"
                                        "Local"
                                        "-L"
                                        "Base"
                                        "-L"
                                        "Remote"
                                        "local"
                                        "base"
                                        "remote"))
                      (file-error
                       nil)))
            (delete-directory default-directory t))))
      (unless (and (integerp status)
                   (<= 0 status 127)
                   (or (zerop status)
                       (save-excursion
                         (goto-char (point-min))
                         (re-search-forward "^<<<<<<< Local$"
                                            nil
                                            t))))
        (with-current-buffer edits
          (omnigent--workspace-compare path remote))
        (user-error "Cannot merge %s, edits kept" path))
      (let ((result (current-buffer)))
        (with-current-buffer edits
          (undo-boundary)
          (atomic-change-group
            (replace-buffer-contents result))
          (setq
           omnigent--workspace-file-base remote
           omnigent--workspace-file-merged t))))
    (unless (zerop status)
      (smerge-mode 1)
      (goto-char (point-min))
      (re-search-forward "^<<<<<<< Local$" nil t)
      (beginning-of-line)
      (user-error "Resolve the conflicts in %s and save again"
                  path))))

(defun omnigent--workspace-check-save ()
  "Merge server changes before writing the local workspace copy."
  (save-restriction
    (widen)
    (when (and omnigent--workspace-file-merged
               (save-excursion
                 (goto-char (point-min))
                 (re-search-forward
                  "^\\(<<<<<<< Local\\|>>>>>>> Remote\\)$"
                  nil t)))
      (user-error "Resolve the workspace conflicts before saving"))
    ;; Queued uploads use the ETag from the preceding successful upload.
    (pcase-let ((`(,generation ,_ ,path)
                 omnigent--workspace-file-source))
      (when (and (eql generation omnigent-transport--generation)
                 (not omnigent--workspace-file-uploading))
        (let ((remote (omnigent--workspace-current-bytes)))
          (unless (equal remote omnigent--workspace-file-base)
            (omnigent--workspace-merge path remote))))))
  nil)

(defun omnigent--workspace-upload ()
  "Upload the saved workspace copy to its session and server path.
Keep the buffer modified when the upload fails, so the edits stay
unsaved.  Refuse the upload when the server file changed after the
copy last matched it."
  (pcase-let ((`(,generation ,session-id ,path)
               omnigent--workspace-file-source)
              (buffer (current-buffer)))
    (cond
     ((eql
       omnigent--workspace-file-uploading
       omnigent-transport--generation)
      (setq omnigent--workspace-file-upload-again t))
     ((not (eql generation omnigent-transport--generation))
      (set-buffer-modified-p t)
      (message
       "Save workspace file: the server connection changed; reopen %s"
       path))
     (t
      (let* ((file buffer-file-name)
             (bytes
              (with-temp-buffer
                (set-buffer-multibyte nil)
                (insert-file-contents-literally file)
                (buffer-string))))
        (setq
         omnigent--workspace-file-uploading generation
         omnigent--workspace-file-upload-again nil)
        (omnigent-workspace-write-file
         session-id
         path
         bytes
         (omnigent-workspace-etag omnigent--workspace-file-base)
         (lambda (status body)
           (when (buffer-live-p buffer)
             (with-current-buffer buffer
               (setq omnigent--workspace-file-uploading nil)
               (cond
                ((omnigent-transport-success-p status)
                 (setq omnigent--workspace-file-base bytes)
                 (if omnigent--workspace-file-upload-again
                     (omnigent--workspace-upload)
                   (message
                    (if omnigent--workspace-file-merged
                        "Merged workspace changes and saved %s"
                      "Saved %s to the session workspace")
                    path)
                   (setq omnigent--workspace-file-merged nil)))
                (t
                 (set-buffer-modified-p t)
                 (if (eql status 412)
                     (omnigent--workspace-compare path)
                   (message "%s"
                            (omnigent-transport-error-message
                             "Save workspace file"
                             status
                             body))))))))))))))

(defun omnigent--workspace-delete-copy (file directory)
  "Remove preview FILE and its private DIRECTORY if empty."
  (ignore-errors
    (delete-file file))
  (ignore-errors
    (delete-directory directory)))

;;;###autoload
(defun omnigent-conversation-open-block ()
  "Open the fold for the transcript block at point."
  (interactive)
  (omnigent-conversation-fold-at-point t))

;;;###autoload
(defun omnigent-conversation-close-block ()
  "Close the fold for the transcript block at point."
  (interactive)
  (omnigent-conversation-fold-at-point nil))

(defun omnigent--conversation-title (title)
  "Rename the current conversation buffer to TITLE."
  (when (and omnigent-conversation-session-id
             (or (null title) (stringp title)))
    (rename-buffer (format "*omnigent: %s [%s]*"
                           (if (or (null title)
                                   (string-empty-p title))
                               "Untitled"
                             title)
                           (substring
                            omnigent-conversation-session-id
                            0
                            (min 9
                                 (length
                                  omnigent-conversation-session-id))))
                   t)))

(defun omnigent--conversation-title-event (name data)
  "Apply title from conversation SSE event NAME and DATA."
  (when (equal name "session.title")
    (omnigent--conversation-title (alist-get 'title data))))

(defvar-local omnigent--conversation-rewind-pending nil
  "Non-nil while this client is processing a rewind in the current session.")

(defun omnigent--conversation-superseded-event (name data)
  "Open the new conversation from SSE event NAME and DATA."
  (when (and (equal name "session.superseded")
             (not
              (and omnigent--conversation-rewind-pending
                   (equal (alist-get 'reason data) "rewind")))
             (equal
              (alist-get 'conversation_id data)
              omnigent-conversation-session-id)
             (stringp (alist-get 'target_conversation_id data)))
    (let ((window (get-buffer-window (current-buffer) t)))
      (when (window-live-p window)
        (with-selected-window window
          (let ((display-buffer-overriding-action
                 '(display-buffer-same-window)))
            (omnigent-conversation-open
             (alist-get 'target_conversation_id data))))))))

(defun omnigent--conversation-title-watch ()
  "Watch title events in the current conversation buffer."
  (add-hook 'omnigent-conversation-event-hook
            #'omnigent--conversation-title-event
            nil
            t))

(defun omnigent--conversation-superseded-watch ()
  "Watch session supersession in the current conversation buffer."
  (add-hook 'omnigent-conversation-event-hook
            #'omnigent--conversation-superseded-event
            nil
            t))

(defun omnigent--sessions-title-frame (frame)
  "Apply session titles from update FRAME to open conversation buffers."
  (when (member (alist-get 'type frame) '("snapshot" "changed"))
    (dolist (session (append (alist-get 'items frame) nil))
      (when-let* ((buffer
                   (omnigent-sessions-buffer
                    (alist-get 'id session))))
        (with-current-buffer buffer
          (omnigent--conversation-title
           (alist-get 'title session)))))))

(add-hook
 'omnigent-conversation-mode-hook
 #'omnigent--conversation-title-watch)
(add-hook
 'omnigent-conversation-mode-hook
 #'omnigent--conversation-superseded-watch)
(add-hook
 'omnigent-sessions-frame-hook #'omnigent--sessions-title-frame)

(defvar omnigent-start-process nil
  "CLI process that is starting the local Omnigent server.")

(defun omnigent--select-server (url)
  "Reset frontend state and select the Omnigent server at URL."
  (mapc
   (lambda (entry)
     (when (buffer-live-p (cdr entry))
       (kill-buffer (cdr entry))))
   (copy-sequence omnigent-sessions--buffers))
  (omnigent-sessions-reset)
  (omnigent-transport-reset)
  (omnigent--reset)
  (setq omnigent-server-url (string-remove-suffix "/" url))
  (omnigent--start)
  (message "Using Omnigent server %s" omnigent-server-url))

(defun omnigent--launch-host (name url buffer sentinel)
  "Launch the CLI host for URL as NAME with BUFFER and SENTINEL.
An empty URL tells the CLI to start or reuse the local server."
  (let ((default-directory temporary-file-directory))
    (make-process
     :name name
     :buffer buffer
     :stderr buffer
     :command
     (list
      (or (executable-find omnigent-executable)
          (user-error "Cannot find Omnigent CLI: %s"
                      omnigent-executable))
      "host"
      "--server"
      url
      "--background"
      "--no-open"
      "--non-interactive")
     :connection-type 'pipe
     :noquery t
     :sentinel sentinel)))

(defun omnigent--register-host-sentinel (process _event)
  "Report the result of host registration PROCESS.  Ignore _EVENT."
  (when (memq (process-status process) '(exit signal))
    (let ((buffer (process-buffer process)))
      (if (= (process-exit-status process) 0)
          (when (buffer-live-p buffer)
            (kill-buffer buffer))
        (message "Omnigent host registration failed. See %s."
                 (if (buffer-live-p buffer)
                     (buffer-name buffer)
                   "the CLI output"))))))

(defun omnigent--host-login-prompt (process generation field deadline)
  "Read FIELD for login PROCESS in GENERATION, or show its terminal.
Wait for the corresponding CLI prompt until DEADLINE."
  (let ((terminal (process-buffer process)))
    (when (and (process-live-p process) (buffer-live-p terminal))
      (cond
       ((/= generation omnigent-transport--generation)
        (delete-process process))
       ((active-minibuffer-window)
        (run-at-time 0.1 nil #'omnigent--host-login-prompt
                     process
                     generation
                     field
                     deadline))
       ((and (memq field '(username password))
             (with-current-buffer terminal
               (save-excursion
                 (goto-char (point-max))
                 (beginning-of-line)
                 (and
                  (looking-at-p
                   (if (eq field 'username)
                       "Username\\(?: \\[.*\\]\\)?:[ 	]*\\'"
                     "Password:[ 	]*\\'"))
                  (or
                   (eq field 'username)
                   (not
                    (save-excursion
                      (goto-char (point-min))
                      (re-search-forward
                       "GetPassWarning\\|Password input may be echoed"
                       nil t))))))))
        (condition-case nil
            (let
                ((input
                  (if (eq field 'username)
                      (read-string "Omnigent CLI username: "
                                   omnigent-username)
                    ;; Click's hidden prompt uses getpass, which turns
                    ;; off terminal echo before it writes the prompt.
                    (read-passwd "Omnigent CLI password: "))))
              (when (process-live-p process)
                (cond
                 ((/= generation omnigent-transport--generation)
                  (delete-process process))
                 ((string-match-p "[[:cntrl:]]" input)
                  (pop-to-buffer terminal))
                 (t
                  (process-send-string process (concat input "\n"))
                  (run-at-time 0.1 nil #'omnigent--host-login-prompt
                               process generation
                               (if (eq field 'username)
                                   'password
                                 'complete)
                               (+ (float-time) 12))))))
          (quit
           (delete-process process))))
       ((>= (float-time) deadline)
        (pop-to-buffer terminal))
       (t
        (run-at-time 0.1 nil #'omnigent--host-login-prompt
                     process
                     generation
                     field
                     deadline))))))

(defun omnigent--register-host-login (url buffer generation)
  "Sign the CLI in to URL and retry registration in BUFFER for GENERATION."
  (let* ((default-directory temporary-file-directory)
         (executable
          (or (executable-find omnigent-executable)
              (user-error "Cannot find Omnigent CLI")))
         (terminal
          (make-term (format "Omnigent CLI Login %d"
                             generation)
                     executable
                     nil "login" "--" url))
         (process (get-buffer-process terminal))
         (sentinel (process-sentinel process)))
    (with-current-buffer terminal
      (term-char-mode))
    (set-process-sentinel
     process
     (lambda (login event)
       (when sentinel
         (funcall sentinel login event))
       (when (and (eq (process-status login) 'exit)
                  (not (zerop (process-exit-status login)))
                  (= generation omnigent-transport--generation)
                  (buffer-live-p terminal))
         (message "Omnigent CLI login failed. See %s."
                  (buffer-name terminal)))
       (when (and (eq (process-status login) 'exit)
                  (zerop (process-exit-status login))
                  (= generation omnigent-transport--generation)
                  (buffer-live-p terminal)
                  (buffer-live-p buffer))
         (condition-case err
             (omnigent--launch-host
              "omnigent-host-register"
              url
              buffer
              #'omnigent--register-host-sentinel)
           (error
            (message "Omnigent host registration failed. %s."
                     (error-message-string err)))))))
    (run-at-time 0 nil #'omnigent--host-login-prompt
                 process
                 generation
                 'username
                 (+ (float-time) 12))
    t))

(defun omnigent--register-host-with-login
    (process event url generation)
  "Report PROCESS EVENT or try CLI login once for URL and GENERATION."
  (unless
      (and
       (eq (process-status process) 'exit)
       (not (zerop (process-exit-status process)))
       (= generation omnigent-transport--generation)
       (string-prefix-p "https://" url)
       (buffer-live-p (process-buffer process))
       (with-current-buffer (process-buffer process)
         (save-excursion
           (goto-char (point-min))
           (re-search-forward
            "^Connection refused (HTTP 403): \\(your stored login\\|the server repeatedly rejected the host tunnel\\)"
            nil t)))
       (condition-case nil
           (omnigent--register-host-login
            url
            (process-buffer process) generation)
         (error
          nil)
         (quit
          nil)))
    (omnigent--register-host-sentinel process event)))

;;;###autoload
(defun omnigent-connect (url)
  "Select the Omnigent server at URL.
URL must start with http:// or https://.  Close conversation buffers and
reset session and transport state before selecting the server.
Register this machine on a remote server if `omnigent-auto-register-host'
is non-nil."
  (interactive (list
                (read-string "Omnigent server URL: "
                             omnigent-server-url)))
  (unless (string-match-p "\\`https?://" url)
    (user-error "Server URL must start with http:// or https://"))
  (omnigent--select-server url)
  (when (and omnigent-auto-register-host
             (not
              (member
               (downcase
                (url-host (url-generic-parse-url url)))
               '("localhost" "127.0.0.1" "::1" "[::1]"))))
    (let ((buffer
           (generate-new-buffer "*Omnigent Host Registration*"))
          (server omnigent-server-url)
          (generation omnigent-transport--generation))
      (condition-case err
          (omnigent--launch-host
           "omnigent-host-register" server buffer
           (lambda (process event)
             (omnigent--register-host-with-login
              process event server generation)))
        (error
         (kill-buffer buffer)
         (message "Omnigent host registration failed. %s"
                  (error-message-string err)))))))

(defun omnigent--stop-remote-hosts ()
  "Stop this machine's remote host daemons and clear their CLI records."
  (let ((default-directory temporary-file-directory))
    (when-let* ((executable (executable-find omnigent-executable)))
      (with-temp-buffer
        (unless (eql
                 0
                 (call-process executable
                               nil
                               (list t nil)
                               nil
                               "host"
                               "status"
                               "--all"
                               "--json"))
          (error "Could not list Omnigent host daemons"))
        (goto-char (point-min))
        (let ((daemons
               (alist-get
                'daemons
                (json-parse-buffer
                 :object-type 'alist
                 :array-type 'list)))
              failed)
          (dolist (daemon daemons)
            (when (equal (alist-get 'mode daemon) "server")
              (let ((target (alist-get 'target daemon)))
                (unless (eql
                         0
                         (call-process executable
                                       nil
                                       nil
                                       nil
                                       "host"
                                       "stop"
                                       "--daemon-only"
                                       "--server"
                                       target))
                  (push target failed)))))
          (when failed
            (error
             "Could not stop Omnigent hosts for %s"
             (string-join (nreverse failed) ", "))))))))

;;;###autoload
(defun omnigent-disconnect ()
  "Close client connections, conversation and side windows, and server buffers.
Stop this machine's remote host daemons.  Keep the local host and server
running.  Unsent drafts are lost."
  (interactive)
  (mapc
   (lambda (entry)
     (when (buffer-live-p (cdr entry))
       (dolist (window (get-buffer-window-list (cdr entry) nil t))
         (when (eq (window-deletable-p window) t)
           (delete-window window)))
       (kill-buffer (cdr entry))))
   (copy-sequence omnigent-sessions--buffers))
  (omnigent-sessions-reset)
  (omnigent-transport-reset)
  (let ((omnigent--changing-windows t))
    (dolist (frame (frame-list))
      (dolist (window (window-list frame))
        (when (and (window-parameter window 'window-side)
                   (with-current-buffer (window-buffer window)
                     (derived-mode-p 'omnigent-session-mode)))
          (delete-window window)))))
  (omnigent--reset)
  (condition-case err
      (progn
        (omnigent--stop-remote-hosts)
        (message "Disconnected from Omnigent"))
    (error
     (message "Disconnected Emacs from Omnigent. %s"
              (error-message-string err)))))

(defun omnigent--server-url-from-output (buffer)
  "Return the first HTTP URL in BUFFER, or nil if none exists."
  (with-current-buffer buffer
    (goto-char (point-min))
    (when (re-search-forward "https?://[^[:space:]]+" nil t)
      (match-string-no-properties 0))))

(defun omnigent--start-server-sentinel (process _event)
  "Select the local server URL when startup PROCESS exits successfully.
Report a startup failure otherwise.  Ignore _EVENT."
  (when (memq (process-status process) '(exit signal))
    (when (eq process omnigent-start-process)
      (setq omnigent-start-process nil))
    (let* ((buffer (process-buffer process))
           (url
            (and (= (process-exit-status process) 0)
                 (buffer-live-p buffer)
                 (omnigent--server-url-from-output buffer))))
      (if url
          (progn
            (kill-buffer buffer)
            (omnigent--select-server url))
        (message "Omnigent startup failed; see %s"
                 (if (buffer-live-p buffer)
                     (buffer-name buffer)
                   "process output"))))))

;;;###autoload
(defun omnigent-start-server ()
  "Start or reuse the local Omnigent server and local execution host.
Select the server URL.  Session creation discovers hosts through the server.
The CLI runs asynchronously; saved remote-server defaults are not used."
  (interactive)
  (if (process-live-p omnigent-start-process)
      (message "Omnigent server startup is already in progress")
    (let ((buffer (get-buffer-create "*Omnigent Server Startup*")))
      (with-current-buffer buffer
        (erase-buffer))
      (setq omnigent-start-process
            (omnigent--launch-host
             "omnigent-server-start"
             ""
             buffer
             #'omnigent--start-server-sentinel))
      (message "Starting or reusing the local Omnigent server..."))))

(defun omnigent-session-refresh ()
  "Refresh the session tree and its PR rows, or queue a follow-up refresh."
  (interactive)
  (when omnigent--refresh-timer
    (omnigent--reset-refresh-timer))
  (if omnigent-sessions--refresh-state
      (setcdr omnigent-sessions--refresh-state t)
    (let ((number (cl-incf omnigent-sessions--refresh-number))
          started)
      (setq
       omnigent-sessions--refresh-state (cons number nil)
       omnigent-sessions--refresh-live-rows (make-hash-table :test 'equal))
      (unwind-protect
          (progn
            (omnigent--request-session-list number)
            (setq started t))
        (unless started
          (omnigent--finish-session-list-refresh number)))
      (omnigent-session--refresh-resources t)
      (dolist (entry omnigent-sessions--buffers)
        (omnigent-sessions-refresh-children (car entry))))))

(defun omnigent--finish-session-list-refresh (number)
  "Finish refresh NUMBER and start a queued refresh for the same server."
  (when (eql number (car omnigent-sessions--refresh-state))
    (let ((pending (cdr omnigent-sessions--refresh-state)))
      (setq
       omnigent-sessions--refresh-state nil
       omnigent-sessions--refresh-live-rows nil)
      (when pending
        (omnigent-session-refresh)))))

(defun omnigent--request-session-list (number)
  "Send refresh NUMBER and apply its response."
  (omnigent-transport-list-sessions
   (lambda (status body)
     (unwind-protect
         (omnigent-sessions--refreshed number status body)
       (omnigent--finish-session-list-refresh number)))))

(defvar omnigent--create-draft nil
  "Current creation draft as a cons of server generation and fields.")

(defun omnigent--create-managed-p ()
  "Return non-nil when the draft requests a managed sandbox."
  (equal
   (alist-get 'host_type (cdr omnigent--create-draft)) "managed"))

(defun omnigent--create-fork-p ()
  "Return non-nil when the creation draft forks an existing session."
  (alist-get 'fork_source (cdr omnigent--create-draft)))

(defun omnigent--create-unset-label (field)
  "Describe an unset FIELD in the creation draft.
A fork inherits the agent, model, effort and launch arguments."
  (if (and (omnigent--create-fork-p)
           (memq
            field
            '(agent_id
              model_override reasoning_effort terminal_launch_args)))
      "Inherit"
    "Server default"))

(defvar omnigent--create-draft-agent-overrides nil
  "Pair of the current creation draft and its captured agent overrides.")

(defun omnigent--create-default-fields ()
  "Return a fresh draft from the session creation user options."
  (let* ((sandbox omnigent-session-default-sandbox)
         (profile (alist-get 'sandbox_profile_id sandbox))
         (workspaces (alist-get 'workspaces sandbox)))
    `((host_type
       . ,(or omnigent-session-default-host-type "external"))
      (host_id . ,omnigent-session-default-host)
      (workspace . ,omnigent-session-default-workspace)
      ,(cons 'routing 'pending)
      (agent_reference . ,omnigent-session-default-agent)
      (sandbox_provider . ,(alist-get 'sandbox_provider sandbox))
      (sandbox_profile_id . ,profile)
      (sandbox_profile_revision
       . ,(and profile (alist-get 'sandbox_profile_revision sandbox)))
      (workspaces . ,(and workspaces (vconcat workspaces))))))

(defun omnigent--create-use-row-location (draft session)
  "Set DRAFT location from SESSION when its host and workspace are known."
  (let ((host (alist-get 'host_id session))
        (workspace (alist-get 'workspace session)))
    (when (and (stringp host)
               (not (string-empty-p host))
               (stringp workspace)
               (not (string-empty-p workspace)))
      ;; The server starts a runner on the existing host, including a sandbox.
      (setf
       (alist-get 'host_id (cdr draft)) host
       (alist-get 'workspace (cdr draft)) workspace
       (alist-get 'git (cdr draft)) nil)
      t)))

(defun omnigent--project-repository-url (project)
  "Return the configured repository URL for PROJECT, if available."
  (let* ((row
          (cl-find
           project
           omnigent-sessions-projects
           :key (lambda (item) (alist-get 'id item))
           :test #'equal))
         (config (alist-get 'config row))
         (url (alist-get 'url (alist-get 'repository config))))
    (and (stringp url) (not (string-empty-p url)) url)))

(defun omnigent--create-project-defaults (draft project finish)
  "Set creation defaults for PROJECT in DRAFT, then call FINISH."
  (let ((fields (cdr draft)))
    (when-let* ((url (omnigent--project-repository-url project)))
      (setf (alist-get 'workspaces fields) (vector url)))
    (if (omnigent--create-managed-p)
        (funcall finish)
      (setf
       (alist-get 'host_id fields) nil
       (alist-get 'workspace fields) nil)
      (let ((rows
             (append
              (cadr
               (gethash project omnigent-sessions--project-lists))
              omnigent-sessions))
            locations)
        (dolist (row
                 (seq-uniq rows
                           (lambda (a b)
                             (equal
                              (alist-get 'id a) (alist-get 'id b)))))
          (let ((host (alist-get 'host_id row))
                (workspace (alist-get 'workspace row)))
            (when (and (equal
                        (omnigent-sessions-project-key row) project)
                       (stringp host)
                       (not (string-empty-p host))
                       (stringp workspace)
                       (not (string-empty-p workspace)))
              (push (cons host workspace) locations))))
        (if locations
            (omnigent--create-discover
             draft "/v1/hosts"
             (lambda (status body)
               (let* ((hosts
                       (and (omnigent-transport-success-p status)
                            (seq-filter
                             (lambda (host)
                               (and
                                (equal
                                 (alist-get 'status host) "online")
                                (not
                                 (alist-get 'sandbox_provider host))))
                             (alist-get 'hosts body))))
                      (labels
                       (omnigent-sessions--host-choices
                        (append hosts nil)))
                      (available
                       (seq-filter
                        (lambda (location)
                          (rassoc (car location) labels))
                        (delete-dups locations))))
                 (omnigent--create-project-worktrees
                  draft available labels finish))))
          (funcall finish))))))

(defun omnigent--create-project-worktrees
    (draft locations hosts finish)
  "Resolve LOCATIONS in DRAFT to main worktrees and call FINISH.
Use HOSTS to label the choices when several main worktrees are available."
  (let ((pending (length locations))
        choices)
    (if (zerop pending)
        (funcall finish)
      (dolist (location locations)
        (let ((host (car location)))
          (omnigent--create-discover
           draft (omnigent--create-worktrees-path host (cdr location))
           (lambda (status body)
             (when-let* ((main
                          (omnigent--create-main-worktree
                           status body))
                         (path (alist-get 'path main)))
               (let ((label
                      (format "%s: %s"
                              (car (rassoc host hosts))
                              path)))
                 (push (cons label (cons host path)) choices)))
             (when (zerop (cl-decf pending))
               (let* ((choices
                       (sort (delete-dups choices)
                             (lambda (a b)
                               (string-lessp (car a) (car b)))))
                      (target
                       (if (cdr choices)
                           (condition-case nil
                               (cdr
                                (assoc
                                 (completing-read
                                  "Project workspace: " choices
                                  nil t)
                                 choices))
                             (quit
                              nil))
                         (cdar choices))))
                 (when target
                   (setf
                    (alist-get 'host_id (cdr draft)) (car target)
                    (alist-get 'workspace (cdr draft)) (cdr target)))
                 (when (or target (null choices))
                   (funcall finish)))))))))))

;;;###autoload
(defun omnigent-sessions-create (&optional edit)
  "Create a session using the configured host type.
Use the selected session location or the project defaults when available.
With a prefix argument EDIT, open the session creation menu."
  (interactive "P")
  (let* ((id (omnigent-session--session-id-at-point))
         (session (and id (omnigent-sessions-row id)))
         (host
          (or (alist-get 'host_id session)
              (and (derived-mode-p 'omnigent-conversation-mode)
                   omnigent-conversation-host-id)))
         (workspace
          (or (alist-get 'workspace session)
              (and (derived-mode-p 'omnigent-conversation-mode)
                   (alist-get
                    'workspace omnigent-conversation-header-data))))
         (project-row
          (and (derived-mode-p 'omnigent-session-mode)
               (omnigent-session--project-at-point)))
         (project
          (cond
           ((derived-mode-p 'omnigent-session-mode)
            (or project-row (omnigent-sessions-project-key session)))
           ((derived-mode-p 'omnigent-conversation-mode)
            (omnigent-sessions-project-key
             omnigent-conversation-header-data))))
         (fields (omnigent--create-default-fields))
         (configured-host (alist-get 'host_id fields))
         (row-id (and (derived-mode-p 'omnigent-session-mode) id))
         (finish
          (if edit
              #'omnigent--create-open-menu
            #'omnigent--create-submit)))
    (when (stringp project)
      (setf (alist-get 'project_id fields) project))
    (when (and id (derived-mode-p 'omnigent-session-mode))
      (setf (alist-get 'excluded_pull_requests fields)
            (delete-dups
             (delq
              nil
              (cons
               (alist-get 'url (alist-get 'pull_request session))
               (mapcar
                (lambda (pr) (alist-get 'url pr))
                (gethash id omnigent-session--pull-requests)))))))
    (unless configured-host
      (setf (alist-get 'host_id fields) host))
    (when (and (not (alist-get 'workspace fields))
               (or (not configured-host)
                   (equal configured-host host)))
      (setf (alist-get 'workspace fields) workspace))
    (let ((draft (cons omnigent-transport--generation fields)))
      (setq
       omnigent--create-draft draft
       omnigent--create-draft-agent-overrides (cons draft omnigent-session-agent-overrides))
      (cond
       ((stringp project-row)
        (omnigent--create-project-defaults draft project-row finish))
       ((and row-id
             (not (omnigent--create-use-row-location draft session))
             (not (omnigent--create-managed-p)))
        (omnigent-transport-get-session
         row-id
         (lambda (status body)
           (when (and (eq draft omnigent--create-draft)
                      (= (car draft) omnigent-transport--generation))
             (if (omnigent-transport-success-p status)
                 (progn
                   (omnigent--create-use-row-location draft body)
                   (funcall finish))
               (message "%s"
                        (omnigent-transport-error-message
                         "Read selected session" status body)))))))
       (t
        (funcall finish))))))

;;;###autoload
(defun omnigent-sessions-create-from-file (&optional edit)
  "Create an unassigned session from the current buffer.
If the buffer visits no file, use `default-directory'.
Use the project root or buffer directory on the matching execution host.
With a prefix argument EDIT, open the session creation menu."
  (interactive "P")
  (let* ((remote
          (file-remote-p (or buffer-file-name default-directory)))
         (default-directory
          (if (and remote buffer-file-name)
              (file-name-directory buffer-file-name)
            default-directory))
         (project (project-current nil))
         (workspace
          (expand-file-name
           (if project
               (project-root project)
             default-directory)))
         (fields (omnigent--create-default-fields))
         (draft (cons omnigent-transport--generation fields)))
    (unless (equal remote (file-remote-p workspace))
      (user-error "The project and buffer use different hosts"))
    (setf
     (alist-get 'host_type fields) "external"
     (alist-get 'workspace fields) (file-local-name workspace)
     (alist-get 'git (cdr draft)) nil
     (alist-get 'worktree_selection (cdr draft)) (list (alist-get 'workspace fields)))
    (setq
     omnigent--create-draft draft
     omnigent--create-draft-agent-overrides (cons draft omnigent-session-agent-overrides))
    (omnigent--create-pick-location
     draft
     (lambda (target)
       (when target
         (unless (equal
                  (or remote 'local)
                  (omnigent-workspace-host-mapping fields))
           (user-error
            "Select an execution host that matches the current buffer"))
         (if edit
             (omnigent--create-open-menu)
           (omnigent--create-submit))))
     nil
     t
     (or remote 'local))))

(defun omnigent--create-pick-location
    (draft callback &optional session keep file-mapping)
  "Update DRAFT location using SESSION context, then call CALLBACK.
When KEEP is non-nil, retain any location settings already in DRAFT.
When supplied, FILE-MAPPING determines the eligible hosts."
  (let* ((fields (cdr draft))
         (host (alist-get 'host_id fields))
         (workspace (and keep (alist-get 'workspace fields)))
         (selected
          (lambda (target)
            (when (and (eq draft omnigent--create-draft)
                       (= (car draft) omnigent-transport--generation))
              (when target
                (unless (or keep
                            (and (equal
                                  (car target)
                                  (alist-get 'host_id fields))
                                 (equal
                                  (cdr target)
                                  (alist-get 'workspace fields))))
                  (setf
                   (alist-get 'git (cdr draft)) nil
                   (alist-get 'worktree_selection (cdr draft)) nil))
                (setf
                 (alist-get 'host_id (cdr draft)) (car target)
                 (alist-get 'workspace (cdr draft)) (cdr target)))
              (funcall callback target)))))
    (cond
     (file-mapping
      (omnigent-sessions--read-workspace
       selected session nil workspace file-mapping))
     ((or host workspace)
      (omnigent-sessions--read-workspace
       selected session host workspace))
     (session
      (omnigent-sessions--read-workspace selected session))
     (t
      (omnigent-sessions--read-workspace selected)))))

(defun omnigent--create-apply-agent (draft agent &optional keep)
  "Apply AGENT and its overrides to DRAFT.
When KEEP is non-nil, retain fields already set in the draft."
  (let ((overrides
         (if (eq draft (car omnigent--create-draft-agent-overrides))
             (cdr omnigent--create-draft-agent-overrides)
           omnigent-session-agent-overrides)))
    (dolist (field
             (alist-get (alist-get 'name agent) overrides
                        nil
                        nil
                        #'equal))
      (unless (or (eq (car field) 'host_type)
                  (and keep (assq (car field) (cdr draft))))
        (when (memq (car field) '(host_id workspace git))
          (setf (alist-get 'worktree_selection (cdr draft)) nil))
        (setf (alist-get (car field) (cdr draft))
              (copy-tree (cdr field) t))))
    (setf
     (alist-get 'agent_id (cdr draft)) (alist-get 'id agent)
     (alist-get 'skill_harness (cdr draft)) (alist-get 'harness agent)
     (alist-get 'agent_reference (cdr draft)) nil)))

(defun omnigent--create-routing (info)
  "Return the initial routing choice for server INFO, or nil if unavailable."
  (when (and (eq (alist-get 'smart_routing_enabled info) t)
             (or (not (assq 'smart_routing_sources info))
                 (eq
                  (alist-get
                   'external (alist-get 'smart_routing_sources info))
                  t)))
    (if (eq omnigent-session-default-smart-routing t)
        'on
      'off)))

(defun omnigent--create-check-routing (continue)
  "Check routing once for the current draft before calling CONTINUE."
  (let ((draft omnigent--create-draft)
        (default omnigent-session-default-smart-routing))
    (omnigent--create-discover
     draft "/v1/info"
     (lambda (status body)
       (let ((info
              (and (omnigent-transport-success-p status)
                   (listp body)
                   body))
             (omnigent-session-default-smart-routing default))
         (setf (alist-get 'routing (cdr draft))
               (omnigent--create-routing info))
         (funcall continue))))))

(defun omnigent--create-routing-p ()
  "Return non-nil for a routed top-level draft."
  (let ((fields (cdr omnigent--create-draft)))
    (and (not (alist-get 'parent_session_id fields))
         (eq (alist-get 'routing fields) 'on))))

(defun omnigent--create-toggle-routing ()
  "Toggle Smart Routing for this draft."
  (interactive)
  (setf (alist-get 'routing (cdr omnigent--create-draft))
        (if (omnigent--create-routing-p)
            'off
          'on))
  (omnigent--create-menu))

(defun omnigent--create-resolve (draft &optional session menu)
  "Resolve DRAFT using SESSION context and submit.
When MENU is non-nil, restore the draft after a failed request."
  (unless (= (car draft) omnigent-transport--generation)
    (user-error "Server changed during session creation"))
  (let ((fields (cdr draft)))
    (cond
     ((and (not (alist-get 'parent_session_id fields))
           (not (omnigent--create-managed-p))
           (not
            (and (alist-get 'host_id fields)
                 (alist-get 'workspace fields))))
      (omnigent--create-pick-location draft
                                      (lambda (target)
                                        (cond
                                         (target
                                          (omnigent--create-resolve
                                           draft
                                           nil menu))
                                         (menu
                                          (omnigent--create-menu))))
                                      session t))
     ((and (omnigent--create-routing-p)
           (not (alist-get 'routing_agent fields)))
      ;; The server replaces this native wrapper after routing.
      (omnigent-sessions--read-agent
       (car draft)
       (lambda (id)
         (when (and id (eq draft omnigent--create-draft))
           (setf (alist-get 'routing_agent (cdr draft)) id)
           (omnigent--create-resolve draft nil menu)))
       nil "claude-native-ui"))
     ((and (not (omnigent--create-routing-p))
           (not (alist-get 'agent_id fields)))
      (omnigent-sessions--read-agent
       (car draft)
       (lambda (agent)
         (when (eq draft omnigent--create-draft)
           (cond
            (agent
             (omnigent--create-apply-agent draft agent t)
             (omnigent--create-resolve draft nil menu))
            (menu
             (omnigent--create-menu)))))
       nil (alist-get 'agent_reference fields) t))
     ((and (not (alist-get 'parent_session_id fields))
           (omnigent--create-managed-p)
           (not (alist-get 'sandbox_profile_id fields)))
      (omnigent--create-read-profile draft
                                     (lambda ()
                                       (omnigent--create-send
                                        draft menu))
                                     nil
                                     (when menu
                                       #'omnigent--create-menu)))
     (t
      (omnigent--create-default-worktree
       draft
       (lambda () (omnigent--create-send draft menu))
       (when menu
         #'omnigent--create-menu))))))

(defun omnigent--create-send (draft menu)
  "Send DRAFT and restore MENU after a failed request when non-nil."
  (let*
      ((fields (copy-alist (cdr draft)))
       (selection (alist-get 'worktree_selection fields))
       (routing (omnigent--create-routing-p))
       ;; External hosts accept skills through session events.  Managed
       ;; hosts consume initial_input while provisioning the runner.
       (workflow
        (and (alist-get 'workflow_id fields)
             (equal (alist-get 'host_type fields) "external")
             (alist-get 'initial_input fields)))
       (prompt
        (and routing
             (read-string "First message to route and send: "))))
    (when routing
      (when (string-blank-p prompt)
        (user-error "Smart Routing requires a first message"))
      (dolist (key
               '(agent_reference
                 model_override
                 reasoning_effort
                 terminal_launch_args
                 permission_mode
                 approval_mode
                 automatic_approval))
        (setq fields (assq-delete-all key fields)))
      (setf
       (alist-get 'agent_id fields) (alist-get 'routing_agent fields)
       (alist-get 'harness_override fields) "auto"
       (alist-get 'cost_control_mode_override fields) "on"
       (alist-get 'smart_routing_message fields) prompt))
    (dolist (key
             '(worktree_selection
               skill_harness routing routing_agent))
      (setq fields (assq-delete-all key fields)))
    (cond
     ((alist-get 'parent_session_id fields)
      ;; A child uses its parent's runner.
      (setq fields
            (seq-remove
             (lambda (field)
               (memq
                (car field)
                '(host_type
                  host_id workspace git excluded_pull_requests)))
             fields)))
     ((and selection (equal (alist-get 'host_type fields) "external"))
      (setf
       (alist-get 'workspace fields) (car selection)
       (alist-get 'git fields) (cdr selection))))
    (let ((host (alist-get 'host_id fields))
          (path (alist-get 'workspace fields))
          (agent (alist-get 'agent_id fields))
          (harness
           (unless routing
             (alist-get 'skill_harness (cdr draft))))
          buffer
          preview)
      ;; Either request can finish first. Never delay creation for skills.
      (when (and (= (car draft) omnigent-transport--generation)
                 (equal (alist-get 'host_type fields) "external")
                 host
                 path
                 harness
                 agent)
        (ignore-errors
          (omnigent-transport-request
           "GET"
           (format
            "/v1/skills?host_id=%s&harness=%s&path=%s&agent_id=%s"
            (url-hexify-string host)
            (url-hexify-string harness)
            (url-hexify-string path)
            (url-hexify-string agent))
           (lambda (status body)
             (when (omnigent-transport-success-p status)
               (setq preview body)
               (when buffer
                 (omnigent--conversation-command-catalog-result
                  buffer status body
                  t)))))))
      (omnigent-sessions--submit-create
       (car draft) fields
       (lambda (status body)
         (omnigent-sessions--created status body)
         (when (and (or harness prompt workflow)
                    (omnigent-transport-success-p status)
                    (listp body)
                    (alist-get 'id body))
           (setq buffer
                 (omnigent-sessions-buffer (alist-get 'id body)))
           (when (and workflow buffer)
             (with-current-buffer buffer
               (omnigent--conversation-submit
                (concat
                 "/workflow "
                 (alist-get 'arguments (alist-get 'data workflow)))
                workflow)))
           (when (and prompt buffer)
             (with-current-buffer buffer
               (omnigent--conversation-message prompt t)))
           (when preview
             (omnigent--conversation-command-catalog-result
              buffer status preview
              t)))
         (when (and menu
                    (not (omnigent-transport-success-p status))
                    (eq draft omnigent--create-draft)
                    (= (car draft) omnigent-transport--generation))
           (omnigent--create-menu)))))))

(defun omnigent--create-submit ()
  "Submit the active creation draft."
  (interactive)
  (if (omnigent--create-fork-p)
      (omnigent--fork-resolve omnigent--create-draft)
    (if (and (eq omnigent-session-default-smart-routing t)
             (eq
              (alist-get 'routing (cdr omnigent--create-draft))
              'pending))
        (omnigent--create-check-routing #'omnigent--create-submit)
      (omnigent--create-resolve omnigent--create-draft nil t))))

(defun omnigent--create-host ()
  "Choose a connected execution host for this draft."
  (interactive)
  (let ((draft omnigent--create-draft))
    (omnigent-sessions--read-host
     (lambda (host)
       (when (and (eq draft omnigent--create-draft)
                  (= (car draft) omnigent-transport--generation))
         (when (and host
                    (not
                     (equal host (alist-get 'host_id (cdr draft)))))
           (setf
            (alist-get 'host_id (cdr draft)) host
            (alist-get 'workspace (cdr draft)) nil
            (alist-get 'git (cdr draft)) nil
            (alist-get 'worktree_selection (cdr draft)) nil))
         (omnigent--create-menu))))))

(defun omnigent--create-workspace ()
  "Choose a workspace on the draft's execution host."
  (interactive)
  (omnigent--create-pick-location omnigent--create-draft
                                  (lambda (_)
                                    (omnigent--create-open-menu))
                                  (cdr omnigent--create-draft)))

(defun omnigent--create-parent ()
  "Choose an active parent session or clear the parent for this draft."
  (interactive)
  (let ((draft omnigent--create-draft))
    (omnigent-transport-request
     "GET"
     (concat
      "/v1/sessions?limit=1000&sort_by=updated_at"
      "&order=desc&kind=any&visibility=mine")
     (lambda (status body)
       (when (and (eq draft omnigent--create-draft)
                  (= (car draft) omnigent-transport--generation))
         (cond
          ((not (omnigent-transport-success-p status))
           (omnigent-sessions--error
            "List parent sessions" status body))
          ((not (omnigent-sessions--rows-p body 'data 'id))
           (omnigent-sessions--error
            "List parent sessions"
            nil
            "Invalid session list response"))
          (t
           (let* ((choices
                   (cons
                    '("None")
                    (mapcar
                     (lambda (row)
                       (let ((id (alist-get 'id row)))
                         (cons
                          (format "%s [%s]"
                                  (or (alist-get 'title row)
                                      "Untitled")
                                  id)
                          id)))
                     (alist-get 'data body))))
                  (table
                   (lambda (string predicate action)
                     (if (eq action 'metadata)
                         '(metadata
                           (display-sort-function . identity)
                           (cycle-sort-function . identity))
                       (complete-with-action
                        action choices string predicate))))
                  (selection
                   (condition-case nil
                       (assoc
                        (completing-read "Parent session: " table
                                         nil t)
                        choices)
                     (quit
                      nil))))
             (when (and selection
                        (eq draft omnigent--create-draft)
                        (= (car draft)
                           omnigent-transport--generation))
               (setf (alist-get 'parent_session_id (cdr draft))
                     (cdr selection))))))
         (when (and (eq draft omnigent--create-draft)
                    (= (car draft) omnigent-transport--generation))
           (omnigent--create-open-menu)))))))

(defun omnigent--create-project ()
  "Choose a server project for this draft or leave it unassigned."
  (interactive)
  (let ((draft omnigent--create-draft))
    (omnigent-sessions-read-projects
     (lambda (projects)
       (when (and (eq draft omnigent--create-draft)
                  (= (car draft) omnigent-transport--generation))
         (let ((project
                (condition-case nil
                    (omnigent--read-project "Project: " projects t)
                  (quit
                   nil))))
           (when (and (eq draft omnigent--create-draft)
                      (= (car draft) omnigent-transport--generation))
             (when project
               (setf (alist-get 'project_id (cdr draft))
                     (unless (eq project 'unassigned)
                       (alist-get 'id project))))
             (omnigent--create-menu))))))))

(defun omnigent--create-agent ()
  "Choose a registered agent for this draft."
  (interactive)
  (let ((draft omnigent--create-draft))
    (omnigent-sessions--read-agent
     (car draft)
     (lambda (agent)
       (when (eq draft omnigent--create-draft)
         (when agent
           (let ((id
                  (unless (eq agent 'inherit)
                    (alist-get 'id agent))))
             (unless (equal id (alist-get 'agent_id (cdr draft)))
               (dolist (field
                        '(model_override
                          reasoning_effort terminal_launch_args))
                 (setf (alist-get field (cdr draft)) nil)))
             (cond
              ;; A fork keeps its location, so skip agent overrides.
              ((alist-get 'fork_source (cdr draft))
               (setf (alist-get 'agent_id (cdr draft)) id))
              (id
               (omnigent--create-apply-agent draft agent)))))
         (omnigent--create-open-menu)))
     (when (omnigent--create-fork-p)
       "Source agent")
     nil t)))

(defun omnigent--create-edit-field
    (field label &optional choices parse)
  "Edit FIELD using LABEL, optional CHOICES and optional PARSE function."
  (let ((current (alist-get field (cdr omnigent--create-draft)))
        (unset (omnigent--create-unset-label field)))
    (condition-case nil
        (let* ((prompt
                (format "%s (empty for %s): " label (downcase unset)))
               (input
                (if choices
                    (completing-read prompt choices
                                     nil
                                     t
                                     nil
                                     nil
                                     unset)
                  (read-string prompt
                               (if (and parse
                                        (sequencep current)
                                        (not (stringp current)))
                                   (mapconcat
                                    #'shell-quote-argument current
                                    " ")
                                 current))))
               (value
                (unless (member input (list "" unset))
                  (if parse
                      (funcall parse input)
                    input))))
          (setf (alist-get field (cdr omnigent--create-draft)) value)
          (unless (equal current value)
            (when (eq field 'model_override)
              (setf (alist-get
                     'reasoning_effort (cdr omnigent--create-draft))
                    nil))
            (when (memq field '(sandbox_provider sandbox_profile_id))
              (setf (alist-get
                     'sandbox_profile_revision
                     (cdr omnigent--create-draft))
                    nil)
              (when (eq field 'sandbox_provider)
                (setf (alist-get
                       'sandbox_profile_id
                       (cdr omnigent--create-draft))
                      nil)))))
      (quit
       nil))
    (omnigent--create-menu)))

(defun omnigent--create-label (field label)
  "Show LABEL and the draft value of FIELD."
  (format "%s (%s)"
          label
          (or (alist-get field (cdr omnigent--create-draft))
              (and (eq field 'agent_id)
                   (alist-get
                    'agent_reference (cdr omnigent--create-draft)))
              (omnigent--create-unset-label field))))

(defun omnigent--create-host-type ()
  "Toggle the execution host type for this session."
  (interactive)
  (setf (alist-get 'host_type (cdr omnigent--create-draft))
        (if (omnigent--create-managed-p)
            "external"
          "managed"))
  (omnigent--create-open-menu))

(defun omnigent--create-discover (draft path callback)
  "Fetch PATH for DRAFT and call CALLBACK with status and data."
  (omnigent-transport-request
   "GET" path
   (lambda (status body)
     (when (and (eq draft omnigent--create-draft)
                (= (car draft) omnigent-transport--generation))
       (funcall callback status body)))))

(defun omnigent--create-provider ()
  "Choose a sandbox provider from the connected server."
  (interactive)
  (omnigent--create-discover
   omnigent--create-draft "/v1/info"
   (lambda (status body)
     (if (omnigent-transport-success-p status)
         (omnigent--create-edit-field
          'sandbox_provider "Sandbox provider"
          (cons
           "Server default"
           (append (alist-get 'sandbox_providers body) nil)))
       (omnigent-sessions--error "List sandbox providers" status body)
       (omnigent--create-menu)))))

(defun omnigent--create-read-profile
    (draft callback &optional edit cancel)
  "Resolve the sandbox profile for DRAFT, then call CALLBACK on success.
With EDIT, prompt even if the provider does not require a profile.
Call CANCEL on cancellation during required profile selection."
  (let ((provider (alist-get 'sandbox_provider (cdr draft))))
    (if provider
        (omnigent--create-profiles
         draft provider callback edit cancel)
      (omnigent--create-discover
       draft "/v1/info"
       (lambda (status body)
         (cond
          ((and (omnigent-transport-success-p status)
                (alist-get 'sandbox_provider body))
           (omnigent--create-profiles
            draft
            (alist-get 'sandbox_provider body) callback edit cancel))
          ((not edit)
           (funcall callback))
          (t
           (omnigent-sessions--error
            "Discover default sandbox provider" status body)
           (funcall callback))))))))

(defun omnigent--create-profiles (draft provider callback edit cancel)
  "Resolve a PROVIDER profile for DRAFT and call CALLBACK.
When EDIT is non-nil, allow clearing the selection.
Call CANCEL when required selection does not complete."
  (omnigent--create-discover
   draft
   (concat
    "/v1/sandbox-profiles?provider=" (url-hexify-string provider))
   (lambda (status body)
     (cond
      ((and (not edit)
            (or (equal status 404)
                (and (omnigent-transport-success-p status)
                     (not
                      (seq-contains-p
                       (alist-get
                        'managed_providers body)
                       provider)))))
       (funcall callback))
      ((not (omnigent-transport-success-p status))
       (omnigent-sessions--error "List sandbox profiles" status body)
       (when edit
         (funcall callback)))
      (t
       (let* ((choices
               (mapcar
                (lambda (profile)
                  (cons
                   (format "%s [%s]"
                           (alist-get 'name profile)
                           (alist-get 'id profile))
                   profile))
                (alist-get 'profiles body)))
              (selection
               (cond
                ((or edit choices)
                 (condition-case nil
                     (completing-read "Sandbox profile: "
                                      (if edit
                                          (cons
                                           (list
                                            "Server default")
                                           choices)
                                        choices)
                                      nil t)
                   (quit
                    nil)))
                (t
                 (omnigent-sessions--error
                  "Create session" "No sandbox profiles available")
                 nil)))
              (profile (cdr (assoc selection choices))))
         (when selection
           (setf
            (alist-get 'sandbox_profile_id (cdr draft)) (alist-get 'id profile)
            (alist-get 'sandbox_profile_revision (cdr draft)) (alist-get 'revision profile)))
         (if (or edit profile)
             (funcall callback)
           (when cancel
             (funcall cancel)))))))))

(defun omnigent--create-profile ()
  "Choose an authorized sandbox profile."
  (interactive)
  (omnigent--create-read-profile
   omnigent--create-draft #'omnigent--create-menu
   t))

(defun omnigent--create-repository ()
  "Choose sandbox repositories from GitHub or enter their URLs."
  (interactive)
  (let ((draft omnigent--create-draft))
    (omnigent--create-discover
     draft "/v1/info"
     (lambda (status body)
       (if (and (omnigent-transport-success-p status)
                (seq-contains-p
                 (alist-get 'enabled_connections body) "github"))
           (omnigent--create-discover
            draft "/v1/connections/github/repos"
            (lambda (repo-status catalog)
              (omnigent--create-read-repositories
               draft
               (when (and (omnigent-transport-success-p repo-status)
                          (eq (alist-get 'connected catalog) t))
                 (alist-get 'repos catalog)))))
         (omnigent--create-read-repositories draft nil))))))

(defun omnigent--create-read-repositories (draft repos)
  "Read repository URLs for DRAFT, with completion from REPOS."
  (let ((choices
         (seq-keep
          (lambda (repo)
            (when-let* ((url (alist-get 'clone_url repo)))
              (cons (alist-get 'full_name repo) url)))
          repos)))
    (if (null choices)
        (omnigent--create-edit-field 'workspaces "Git repository URLs"
                                     nil
                                     (lambda (input)
                                       (vconcat
                                        (split-string-shell-command
                                         input))))
      (condition-case nil
          (let
              ((selected
                (completing-read-multiple
                 "Git repositories (names or URLs, comma-separated): "
                 choices
                 nil
                 nil
                 (string-join (alist-get 'workspaces (cdr draft))
                              ","))))
            (setf (alist-get 'workspaces (cdr draft))
                  (when selected
                    (vconcat
                     (mapcar
                      (lambda (name)
                        (or (cdr (assoc name choices)) name))
                      selected)))))
        (quit
         nil))
      (omnigent--create-menu))))

(defun omnigent--create-model ()
  "Set the model id for this session."
  (interactive)
  (omnigent--create-edit-field 'model_override "Model ID"))

(defun omnigent--create-effort ()
  "Set the reasoning effort for this session."
  (interactive)
  (omnigent--create-edit-field
   'reasoning_effort "Reasoning effort"
   `(,(omnigent--create-unset-label 'reasoning_effort)
     ;; A fork resets to the agent default.
     ,@
     (when (omnigent--create-fork-p)
       '("default"))
     "none" "minimal" "low" "medium" "high" "xhigh" "max" "ultra")))

(defun omnigent--create-title ()
  "Set the title for this session."
  (interactive)
  (omnigent--create-edit-field 'title "Title"))

(defun omnigent--create-args ()
  "Set the native launch arguments for this session."
  (interactive)
  (omnigent--create-edit-field
   'terminal_launch_args "Native launch arguments"
   nil (lambda (input) (vconcat (split-string-shell-command input)))))

(defun omnigent--create-worktrees-path (host workspace)
  "Return the worktree discovery path for HOST and WORKSPACE."
  (format "/v1/hosts/%s/worktrees?path=%s"
          (url-hexify-string host)
          (url-hexify-string workspace)))

(defun omnigent--create-main-worktree (status body)
  "Return the main worktree from a successful STATUS and BODY response."
  (and (omnigent-transport-success-p status)
       (seq-find
        (lambda (row) (eq (alist-get 'is_main row) t))
        (alist-get 'data body))))

(defun omnigent--create-list-worktrees (draft callback)
  "Read the host worktrees for DRAFT and call CALLBACK with status and data."
  (let ((host (alist-get 'host_id (cdr draft)))
        (workspace (alist-get 'workspace (cdr draft))))
    (omnigent--create-discover
     draft (omnigent--create-worktrees-path host workspace)
     (lambda (status body)
       (when (and (not (omnigent--create-managed-p))
                  (equal host (alist-get 'host_id (cdr draft)))
                  (equal
                   workspace (alist-get 'workspace (cdr draft))))
         (funcall callback status body))))))

(defun omnigent--create-random-branch ()
  "Return a random branch name for a new worktree."
  (format "worktree-%08x" (random (ash 1 32))))

(defun omnigent--create-default-worktree
    (draft callback &optional cancel)
  "Use the main checkout as DRAFT's workspace before calling CALLBACK.
Set a fresh branch by default when requested.
Call CANCEL after reporting a worktree lookup failure."
  (let ((fields (cdr draft)))
    (if (and (not (omnigent--create-managed-p))
             (not (alist-get 'parent_session_id fields))
             (alist-get 'host_id fields)
             (alist-get 'workspace fields)
             (not
              (alist-get 'existing_worktree (alist-get 'git fields)))
             (not (alist-get 'worktree_selection fields)))
        (omnigent--create-list-worktrees
         draft
         (lambda (status body)
           (if (or (omnigent-transport-success-p status)
                   (equal status 400))
               (let ((main
                      (omnigent--create-main-worktree status body)))
                 (unless (alist-get 'worktree_selection (cdr draft))
                   (when main
                     (setf (alist-get 'workspace (cdr draft))
                           (alist-get 'path main)))
                   (unless (alist-get 'git (cdr draft))
                     (setf
                      (alist-get 'worktree_selection (cdr draft))
                      (cons
                       (alist-get 'workspace (cdr draft))
                       (when
                           (and main
                                omnigent-session-use-random-worktree)
                         (list
                          (cons
                           'branch_name
                           (omnigent--create-random-branch))))))))
                 (funcall callback))
             (omnigent-sessions--error "List worktrees" status body)
             (when cancel
               (funcall cancel)))))
      (funcall callback))))

(defun omnigent--create-open-menu ()
  "Resolve the default worktree when possible and show the draft menu."
  (if (eq (alist-get 'routing (cdr omnigent--create-draft)) 'pending)
      (omnigent--create-check-routing #'omnigent--create-open-menu)
    (omnigent--create-default-worktree
     omnigent--create-draft #'omnigent--create-menu
     #'omnigent--create-menu)))

(defun omnigent--create-worktree ()
  "Pick the current checkout, another checkout, or a fresh worktree."
  (interactive)
  (let ((draft omnigent--create-draft))
    (omnigent--create-list-worktrees
     draft
     (lambda (status body)
       (if (or (omnigent-transport-success-p status)
               (equal status 400))
           (let* ((fields (cdr draft))
                  (workspace (alist-get 'workspace fields))
                  (rows
                   (and (omnigent-transport-success-p status)
                        (alist-get 'data body)))
                  (main
                   (seq-find
                    (lambda (row)
                      (eq (alist-get 'is_main row) t))
                    rows))
                  (current (format "Current (%s)" workspace))
                  (selection (alist-get 'worktree_selection fields))
                  (git
                   (if selection
                       (cdr selection)
                     (alist-get 'git fields)))
                  (new-git
                   (unless (alist-get 'existing_worktree git)
                     git))
                  (branch
                   (and main
                        (or (alist-get 'branch_name new-git)
                            (omnigent--create-random-branch))))
                  (fresh
                   (and branch (format "New worktree (%s)" branch)))
                  (choices (list (list current workspace))))
             (dolist (row (append rows nil))
               (let* ((path (alist-get 'path row))
                      (name (alist-get 'branch row))
                      (main-p (eq (alist-get 'is_main row) t))
                      (existing
                       (cons
                        path
                        (when (and name (not main-p))
                          (list
                           (cons 'branch_name name)
                           '(existing_worktree . t))))))
                 (if (equal
                      (directory-file-name path)
                      (directory-file-name workspace))
                     (setcdr
                      (assoc current choices)
                      (cons workspace (cdr existing)))
                   (push (cons
                          (format "%s (%s)"
                                  (or name "Detached HEAD")
                                  path)
                          existing)
                         choices))))
             (when fresh
               (push (list
                      fresh
                      (alist-get 'path main)
                      (cons 'branch_name branch))
                     choices))
             (condition-case nil
                 (let* ((choice
                         (completing-read "Worktree: " choices
                                          nil
                                          t
                                          nil
                                          nil
                                          current))
                        (selection (cdr (assoc choice choices))))
                   (when (and fresh (equal choice fresh))
                     (let
                         ((name
                           (read-string "New worktree branch: "
                                        branch))
                          (base
                           (read-string
                            "Base branch (empty for main checkout HEAD): "
                            (alist-get 'base_branch new-git))))
                       (setq selection
                             (cons
                              (car selection)
                              (append
                               (list
                                (cons
                                 'branch_name
                                 (if (string-empty-p name)
                                     branch
                                   name)))
                               (unless (string-empty-p base)
                                 (list (cons 'base_branch base))))))))
                   (setf (alist-get 'worktree_selection (cdr draft))
                         selection))
               (quit
                nil)))
         (omnigent-sessions--error "List worktrees" status body))
       (omnigent--create-menu)))))

(defun omnigent--create-worktree-label ()
  "Describe the checkout selected for the external draft."
  (let* ((fields (cdr omnigent--create-draft))
         (selection (alist-get 'worktree_selection fields))
         (git
          (if selection
              (cdr selection)
            (alist-get 'git fields)))
         (branch (alist-get 'branch_name git)))
    (cond
     ((and branch (not (alist-get 'existing_worktree git)))
      (format "New worktree (%s)" branch))
     ((or (car selection) (alist-get 'workspace fields))
      (format "Worktree (%s)"
              (or (car selection) (alist-get 'workspace fields))))
     (t
      "Worktree (Choose workspace)"))))

(transient-define-prefix
 omnigent--create-menu
 ()
 "Review and edit the session creation draft."
 ["Execution"
  :if
  (lambda ()
    (not (alist-get 'parent_session_id (cdr omnigent--create-draft))))
  ("t" omnigent--create-host-type
   :description
   (lambda ()
     (omnigent--create-label 'host_type "Execution host type")))]
 [:class
  transient-columns
  :if
  (lambda ()
    (not (alist-get 'parent_session_id (cdr omnigent--create-draft))))
  [:description
   (lambda ()
     (if (omnigent--create-managed-p)
         (propertize "External host" 'face 'shadow)
       "External host"))
   ("h" omnigent--create-host
    :description
    (lambda ()
      (let* ((id (alist-get 'host_id (cdr omnigent--create-draft)))
             (hosts omnigent-workspace--host-records)
             (label
              (when (eql (car hosts) omnigent-transport--generation)
                (car
                 (rassoc
                  id
                  (omnigent-sessions--host-choices (cdr hosts)))))))
        (format "Execution host (%s)" (or label id "Choose host"))))
    :inapt-if omnigent--create-managed-p)
   ("w" omnigent--create-workspace
    :description
    (lambda ()
      (format "Workspace (%s)"
              (or (alist-get 'workspace (cdr omnigent--create-draft))
                  "Choose workspace")))
    :inapt-if
    (lambda ()
      (or (omnigent--create-managed-p)
          (not (alist-get 'host_id (cdr omnigent--create-draft))))))
   ("g" omnigent--create-worktree
    :inapt-if
    (lambda ()
      (or (omnigent--create-managed-p)
          (not
           (and (alist-get 'host_id (cdr omnigent--create-draft))
                (alist-get
                 'workspace (cdr omnigent--create-draft))))))
    :description omnigent--create-worktree-label)]
  [:description
   (lambda ()
     (if (omnigent--create-managed-p)
         "Managed sandbox"
       (propertize "Managed sandbox" 'face 'shadow)))
   ("s" omnigent--create-provider
    :inapt-if-not omnigent--create-managed-p
    :description
    (lambda ()
      (omnigent--create-label 'sandbox_provider "Sandbox provider")))
   ("i" omnigent--create-profile
    :inapt-if-not omnigent--create-managed-p
    :description
    (lambda ()
      (omnigent--create-label
       'sandbox_profile_id "Sandbox profile ID")))
   ("r" omnigent--create-repository
    :if-not omnigent--create-fork-p
    :inapt-if-not omnigent--create-managed-p
    :description
    (lambda ()
      (omnigent--create-label 'workspaces "Git repositories")))]]
 ["Session" ("p" omnigent--create-parent
   :if-not omnigent--create-fork-p
   :description
   (lambda ()
     (format "Parent session (%s)"
             (or (alist-get
                  'parent_session_id (cdr omnigent--create-draft))
                 "None"))))
  ("P" omnigent--create-project
   :if-not omnigent--create-fork-p
   :description
   (lambda ()
     (let* ((id (alist-get 'project_id (cdr omnigent--create-draft)))
            (project
             (and id
                  (or (cl-find
                       id omnigent-sessions--project-catalog
                       :key
                       (lambda (row) (alist-get 'id row))
                       :test #'equal)
                      (cl-find
                       id
                       omnigent-sessions-projects
                       :key
                       (lambda (row) (alist-get 'id row))
                       :test #'equal)))))
       (format "Project (%s)"
               (or (alist-get 'name project) id "Unassigned")))))
  ("R" omnigent--create-toggle-routing
   :if
   (lambda ()
     (let ((fields (cdr omnigent--create-draft)))
       (and (not (alist-get 'parent_session_id fields))
            (memq (alist-get 'routing fields) '(off on)))))
   :description
   (lambda ()
     (if (omnigent--create-routing-p)
         "Smart Routing (on)"
       "Smart Routing (off)")))
  ("a"
   omnigent--create-agent
   :if-not omnigent--create-routing-p
   :description (lambda () (omnigent--create-label 'agent_id "Agent")))
  ("H" omnigent--create-history
   :if omnigent--create-fork-p
   :description
   (lambda ()
     (format "History (%s)"
             (or (alist-get
                  'up_to_response_id (cdr omnigent--create-draft))
                 "Full history"))))
  ("m"
   omnigent--create-model
   :if-not omnigent--create-routing-p
   :description (lambda () (omnigent--create-label 'model_override "Model ID")))
  ("e" omnigent--create-effort
   :if-not omnigent--create-routing-p
   :description
   (lambda ()
     (omnigent--create-label 'reasoning_effort "Reasoning effort")))
  ("T"
   omnigent--create-title
   :description (lambda () (omnigent--create-label 'title "Title")))
  ("l" omnigent--create-args
   :if-not omnigent--create-routing-p
   :description
   (lambda ()
     (omnigent--create-label
      'terminal_launch_args "Native launch arguments")))]
 ["Actions" ("RET" omnigent--create-submit
   :description
   (lambda ()
     (if (omnigent--create-fork-p)
         "Fork session"
       "Create session")))])

(defvar omnigent--move-draft nil
  "Destination and source session for the active host menu.")

(defun omnigent--move-repository-url-p (url)
  "Return non-nil if URL is a repository URL for a sandbox move."
  (string-match-p
   "\\`\\(?:https://[^/@[:space:]]+/\\|git@[^:[:space:]]+:\\)[^#[:space:]]+\\'"
   url))

(defun omnigent--move-providers (info)
  "Return sandbox providers that accept session moves according to INFO."
  (when (and (eq t (alist-get 'managed_sandboxes_enabled info))
             (eq t (alist-get 'move_to_managed_sandbox info)))
    (seq-filter
     (lambda (name)
       (eq
        t
        (alist-get
         'accepts_session_move
         (alist-get
          (intern name)
          (alist-get 'sandbox_provider_capabilities info)))))
     (append (alist-get 'sandbox_providers info) nil))))

(defun omnigent--move-current-p (draft)
  "Return non-nil when DRAFT still belongs to the active server and buffer."
  (and (eq draft omnigent--move-draft)
       (= (alist-get 'generation draft)
          omnigent-transport--generation)
       (buffer-live-p (alist-get 'buffer draft))
       (equal
        (alist-get 'id (alist-get 'source draft))
        (buffer-local-value
         'omnigent-conversation-session-id
         (alist-get 'buffer draft)))))

(defun omnigent--move-session (id callback)
  "Fetch current binding metadata for ID and pass it to CALLBACK."
  (omnigent-transport--request
   id "GET"
   (concat
    (omnigent-transport--session-path id) "?include_items=false")
   (lambda (status session)
     (cond
      ((not (omnigent-transport-success-p status))
       (omnigent-sessions--error "Read session" status session))
      ((not (and (listp session) (equal id (alist-get 'id session))))
       (message "Invalid session metadata"))
      ((or (equal (alist-get 'kind session) "sub_agent")
           (alist-get 'side_chat_parent_id session)
           (alist-get
            'omnigent.side_chat.source_id
            (alist-get 'labels session)))
       (message "Move the parent session instead"))
      ((equal (alist-get 'permission_level session) 1)
       (message "Cannot move a read-only session"))
      (t
       (funcall callback session))))))

;;;###autoload
(defun omnigent-session-move-to-host ()
  "Move the current conversation or reconnect it to a machine.
In the session list, open the session at point and move it.
The destination must have its own files.  A new sandbox can clone a
repository.  Keep the session ID and the unsent composer draft."
  (interactive)
  (unless (and (derived-mode-p 'omnigent-conversation-mode)
               omnigent-conversation-session-id)
    (let* ((id (omnigent-session--session-id-at-point))
           (session (and id (omnigent-sessions-row id))))
      (unless session
        (user-error "No Omnigent conversation or session at point"))
      (omnigent--open id
                      (alist-get 'title session)
                      (alist-get 'omnigent-side-chat session))))
  (let ((buffer (current-buffer))
        (managed omnigent-conversation--managed)
        (generation omnigent-transport--generation))
    (message "Reading session and host options...")
    (omnigent--move-session
     omnigent-conversation-session-id
     (lambda (source)
       (omnigent-transport-request
        "GET" "/v1/info"
        (lambda (status info)
          (when (and (buffer-live-p buffer)
                     (= generation omnigent-transport--generation))
            (with-current-buffer buffer
              (setq omnigent--move-draft
                    `((buffer . ,buffer)
                      (generation . ,generation)
                      (source . ,source)
                      (host)
                      (directory)
                      (provider)
                      (repository
                       .
                       ,(when-let* ((url
                                     (omnigent--project-repository-url
                                      (alist-get 'project_id source)))
                                    ((omnigent--move-repository-url-p
                                      url)))
                          url))
                      (branch)
                      (providers
                       .
                       ,(and (not managed)
                             (alist-get 'host_id source)
                             (alist-get 'workspace source)
                             (omnigent-transport-success-p status)
                             (listp info)
                             (omnigent--move-providers info)))))
              (omnigent--move-menu)))))))))

(defun omnigent--move-sandbox-p ()
  "Return the selected provider for a sandbox destination."
  (when (alist-get 'managed omnigent--move-draft)
    (alist-get 'provider omnigent--move-draft)))

(defun omnigent--move-type ()
  "Switch between machine and sandbox destinations."
  (interactive)
  (when-let* ((providers (alist-get 'providers omnigent--move-draft)))
    (unless (alist-get 'provider omnigent--move-draft)
      (setf (alist-get 'provider omnigent--move-draft)
            (car providers)))
    (setf (alist-get 'managed omnigent--move-draft)
          (not (omnigent--move-sandbox-p))))
  (omnigent--move-menu))

(defun omnigent--move-host ()
  "Select an online machine and discard a directory from another host."
  (interactive)
  (let ((draft omnigent--move-draft))
    (omnigent-sessions--read-host
     (lambda (host)
       (when (omnigent--move-current-p draft)
         (when (and host (not (equal host (alist-get 'host draft))))
           (setf
            (alist-get 'host draft) host
            (alist-get 'directory draft) nil))
         (omnigent--move-menu))))))

(defun omnigent--move-directory ()
  "Browse the destination through the host filesystem API."
  (interactive)
  (let ((draft omnigent--move-draft))
    (omnigent-sessions--read-workspace
     (lambda (target)
       (when (omnigent--move-current-p draft)
         (when target
           (setf
            (alist-get 'host draft) (car target)
            (alist-get 'directory draft) (cdr target)))
         (omnigent--move-menu)))
     (alist-get 'source draft) (alist-get 'host draft))))

(defun omnigent--move-provider ()
  "Select a provider that supports moving sessions."
  (interactive)
  (setf (alist-get 'provider omnigent--move-draft)
        (completing-read
         "Provider: " (alist-get 'providers omnigent--move-draft)
         nil t nil nil (omnigent--move-sandbox-p)))
  (omnigent--move-menu))

(defun omnigent--move-repository ()
  "Read a Git URL for the new sandbox or leave it empty."
  (interactive)
  (let ((url
         (string-trim
          (read-string "Repository URL: "
                       (alist-get
                        'repository omnigent--move-draft)))))
    (unless (or (string-empty-p url)
                (omnigent--move-repository-url-p url))
      (user-error
       "Use an HTTPS or git@host:path URL and set the branch separately"))
    (setf
     (alist-get 'repository omnigent--move-draft)
     (unless (string-empty-p url)
       url)
     (alist-get 'branch omnigent--move-draft) nil))
  (omnigent--move-menu))

(defun omnigent--move-branch ()
  "Select the repository branch to clone."
  (interactive)
  (let ((branch
         (string-trim
          (read-string "Branch: "
                       (alist-get 'branch omnigent--move-draft)))))
    (when (string-match-p "[#[:space:]]" branch)
      (user-error "Invalid branch"))
    (setf (alist-get 'branch omnigent--move-draft)
          (unless (string-empty-p branch)
            branch)))
  (omnigent--move-menu))

(defun omnigent--move-action ()
  "Describe the action for the current binding."
  (if (alist-get 'runner_id (alist-get 'source omnigent--move-draft))
      "Move"
    "Reconnect"))

(defun omnigent--move-submit ()
  "Confirm the destination and check the binding before changing runners."
  (interactive)
  (let* ((draft omnigent--move-draft)
         (buffer (alist-get 'buffer draft))
         (source (alist-get 'source draft))
         (id (alist-get 'id source))
         (provider (omnigent--move-sandbox-p))
         (host
          (unless provider
            (alist-get 'host draft)))
         (repo (alist-get 'repository draft))
         (branch (alist-get 'branch draft))
         (workspace
          (if provider
              (if branch
                  (concat repo "#" branch)
                repo)
            (alist-get 'directory draft))))
    (unless (omnigent--move-current-p draft)
      (user-error "Open the host menu again"))
    (unless (or provider (and host workspace))
      (user-error "Choose a host and directory"))
    (when
        (and
         (yes-or-no-p
          (format
           "%s to %s (%s)? Local files stay behind. %s"
           (omnigent--move-action)
           (or provider host)
           (or workspace "empty sandbox")
           (if (alist-get 'runner_id source)
               (if (eq (alist-get 'host_online source) :json-false)
                   "The offline runner may still be running. Continue? "
                 "Stop the current runner? ")
             "")))
         (omnigent--move-current-p draft))
      (omnigent--move-session
       id
       (lambda (current)
         (when (omnigent--move-current-p draft)
           (if (seq-some
                (lambda (key)
                  (not
                   (equal
                    (alist-get key source) (alist-get key current))))
                '(host_id runner_id workspace host_online))
               (message
                "Session binding changed. Open the host menu again")
             (setq omnigent--move-draft nil)
             (message "Changing session host...")
             (omnigent-sessions-move-host
              current host workspace provider
              (lambda (status body)
                (when (buffer-live-p buffer)
                  (with-current-buffer buffer
                    (when (equal id omnigent-conversation-session-id)
                      (when (omnigent-transport-success-p status)
                        (setq omnigent-conversation--managed
                              (and provider t)))
                      (omnigent-conversation-reconnect))))
                (omnigent-session-refresh)
                (unless (omnigent-transport-success-p status)
                  (omnigent-sessions--error
                   "Change host failed. Check the binding before retrying"
                   status
                   body)))))))))))

(defun omnigent--move-label (label key)
  "Show LABEL and the selected KEY in the host menu."
  (format "%s: %s"
          label
          (or (alist-get key omnigent--move-draft) "Choose")))

(transient-define-prefix
 omnigent--move-menu
 ()
 "Choose where to run the current conversation."
 ["Destination" ("t" omnigent--move-type
   :inapt-if-not (lambda () (alist-get 'providers omnigent--move-draft))
   :description
   (lambda ()
     (if (omnigent--move-sandbox-p)
         "Execution host type (New managed sandbox)"
       "Execution host type (External host)")))]
 [[:description
   (lambda ()
     (if (omnigent--move-sandbox-p)
         (propertize "External host" 'face 'shadow)
       "External host"))
   ("h"
    omnigent--move-host
    :inapt-if omnigent--move-sandbox-p
    :description (lambda () (omnigent--move-label "Host" 'host)))
   ("w"
    omnigent--move-directory
    :inapt-if omnigent--move-sandbox-p
    :description (lambda () (omnigent--move-label "Directory" 'directory)))]
  [:description
   (lambda ()
     (cond
      ((omnigent--move-sandbox-p)
       "New managed sandbox")
      ((alist-get 'providers omnigent--move-draft)
       (propertize "New managed sandbox" 'face 'shadow))
      (t
       (propertize "New managed sandbox (unavailable)"
                   'face
                   'shadow))))
   ("s"
    omnigent--move-provider
    :inapt-if-not omnigent--move-sandbox-p
    :description (lambda () (omnigent--move-label "Sandbox provider" 'provider)))
   ("r" omnigent--move-repository
    :inapt-if-not omnigent--move-sandbox-p
    :description
    (lambda ()
      (format "Repository: %s"
              (or (alist-get 'repository omnigent--move-draft)
                  "Server default"))))
   ("b" omnigent--move-branch
    :inapt-if-not
    (lambda ()
      (and (omnigent--move-sandbox-p)
           (alist-get 'repository omnigent--move-draft)))
    :description
    (lambda ()
      (format "Branch: %s"
              (or (alist-get 'branch omnigent--move-draft)
                  "Default"))))]
  ["Actions"
   ("RET" omnigent--move-submit :description omnigent--move-action)
   ("q" "Cancel" transient-quit-one)]])

(defun omnigent--fork-launched (session status body)
  "Open fork SESSION after launch STATUS, or report failure BODY."
  (unwind-protect
      (omnigent-session-refresh)
    (if (omnigent-transport-success-p status)
        (omnigent--created session)
      (omnigent-sessions--error
       (format "Fork %s created; runner launch failed"
               (alist-get 'id session))
       status body))))

(defun omnigent--fork-created (host workspace git status session)
  "Launch SESSION on HOST in WORKSPACE with optional GIT after STATUS.
GIT holds the worktree options from the creation draft."
  (cond
   ((not (omnigent-transport-success-p status))
    (omnigent-sessions--error "Fork session" status session))
   ((not
     (and (listp session)
          (stringp (alist-get 'id session))
          (not (string-empty-p (alist-get 'id session)))))
    (omnigent-sessions--error
     "Fork session" nil "Invalid fork response"))
   (t
    (message "Launching fork %s..." (alist-get 'id session))
    (omnigent-sessions-launch-fork
     (alist-get 'id session)
     host
     workspace
     git
     (apply-partially #'omnigent--fork-launched session)))))

;; A fork uses the creation draft and menu.  The `fork_source' field
;; marks the draft as a fork of that session.
(defun omnigent--fork-request (draft)
  "Create the fork in DRAFT and attach an external runner when required."
  (let* ((generation (car draft))
         (fields (cdr draft))
         (selection (alist-get 'worktree_selection fields))
         (host (alist-get 'host_id fields))
         (workspace
          (or (car selection) (alist-get 'workspace fields)))
         (git
          (if selection
              (cdr selection)
            (alist-get 'git fields)))
         (managed (equal (alist-get 'host_type fields) "managed"))
         options)
    (unless (= generation omnigent-transport--generation)
      (user-error "Server changed during fork setup"))
    (unless (or managed
                (and (stringp host)
                     (not (string-empty-p host))
                     (stringp workspace)
                     (not (string-empty-p workspace))))
      (user-error "Choose an execution host and workspace"))
    (dolist (field
             (append
              '(agent_id
                up_to_response_id
                model_override
                reasoning_effort
                title
                terminal_launch_args)
              (when managed
                '(host_type
                  sandbox_provider
                  sandbox_profile_id
                  sandbox_profile_revision))))
      (when-let* ((value (alist-get field fields)))
        (push (cons (symbol-name field) value) options)))
    (message "Forking session...")
    (omnigent-sessions-fork
     (alist-get 'fork_source fields) (nreverse options)
     (lambda (status session)
       (when (= generation omnigent-transport--generation)
         (if (and managed
                  (omnigent-transport-success-p status)
                  (listp session)
                  (stringp (alist-get 'id session))
                  (not (string-empty-p (alist-get 'id session))))
             (omnigent--fork-launched
              (omnigent-sessions--seed-sandbox-status session)
              status
              nil)
           (omnigent--fork-created
            host workspace git status session)))))))

(defun omnigent--fork-resolve (draft)
  "Resolve the sandbox profile or worktree for fork DRAFT, then create it.
Return to the creation menu if the user cancels a required choice."
  (unless (= (car draft) omnigent-transport--generation)
    (user-error "Server changed during fork setup"))
  (if (omnigent--create-managed-p)
      (if (alist-get 'sandbox_profile_id (cdr draft))
          (omnigent--fork-request draft)
        (omnigent--create-read-profile draft
                                       (lambda ()
                                         (omnigent--fork-request
                                          draft))
                                       nil #'omnigent--create-menu))
    (omnigent--create-default-worktree draft
                                       (lambda ()
                                         (omnigent--fork-request
                                          draft))
                                       #'omnigent--create-menu)))

;;;###autoload
(defun omnigent-conversation-fork (edit)
  "Fork the current session on its host and workspace.
With prefix argument EDIT, open the session creation menu for the fork."
  (interactive "P")
  (unless (derived-mode-p 'omnigent-conversation-mode)
    (user-error "No Omnigent conversation in this buffer"))
  (let (responses)
    (when (and edit (hash-table-p omnigent-conversation--items))
      (maphash
       (lambda (_ item)
         (when-let* ((id (alist-get 'response_id item)))
           (when (stringp id)
             (push id responses))))
       omnigent-conversation--items))
    (let*
        ((workspace
          (alist-get 'workspace omnigent-conversation-header-data))
         (draft
          (cons
           omnigent-transport--generation
           `((fork_source . ,omnigent-conversation-session-id)
             (fork_responses . ,(delete-dups responses))
             (host_type
              .
              ,(if (and edit omnigent-conversation--managed)
                   "managed"
                 "external"))
             (host_id . ,omnigent-conversation-host-id)
             (workspace . ,workspace)
             ;; Keep the source checkout until the user picks another.
             (worktree_selection . ,(list workspace))))))
      (setq omnigent--create-draft draft)
      (if edit
          (omnigent--create-menu)
        (omnigent--fork-request draft)))))

(defun omnigent--create-history ()
  "Choose the last response to include in the fork."
  (interactive)
  (condition-case nil
      (let ((value
             (completing-read
              "Fork through response: "
              (cons
               "Full history"
               (alist-get
                'fork_responses (cdr omnigent--create-draft)))
              nil t nil nil "Full history")))
        (setf (alist-get
               'up_to_response_id (cdr omnigent--create-draft))
              (unless (equal value "Full history")
                value)))
    (quit
     nil))
  (omnigent--create-menu))

;;;###autoload
(defun omnigent-conversation-archive ()
  "Toggle the current session's archived state.
Close this conversation buffer after the session becomes archived."
  (interactive)
  (unless (derived-mode-p 'omnigent-conversation-mode)
    (user-error "No Omnigent conversation in this buffer"))
  (let ((buffer (current-buffer)))
    (omnigent-sessions-toggle-archive
     omnigent-conversation-session-id
     (lambda (status body)
       (when (and (buffer-live-p buffer)
                  (omnigent-transport-success-p status)
                  (eq (alist-get 'archived body) t))
         (kill-buffer buffer))))))

(defvar omnigent--conversation-opening-side-chat nil
  "Non-nil while initializing a side chat, or 'new for a fresh fork.")

(define-derived-mode omnigent-conversation-mode text-mode "Omnigent"
  "Major mode for a conversation transcript and composer.
Use `omnigent-conversation-open' to create a conversation buffer."
  (unless omnigent-conversation--session-id
    (error "A session ID is required"))
  (setq
   default-directory (expand-file-name "~/" "/")
   omnigent-conversation-session-id omnigent-conversation--session-id
   omnigent--conversation-side-chat-p (and omnigent--conversation-opening-side-chat t)
   omnigent--conversation-skip-history (eq omnigent--conversation-opening-side-chat 'new)
   omnigent-conversation--sandbox-status omnigent-conversation--initial-sandbox-status
   omnigent-conversation--managed (and omnigent-conversation--initial-sandbox-status t)
   omnigent-conversation--items (make-hash-table :test 'equal)
   omnigent-conversation--elicitations (make-hash-table :test 'equal)
   omnigent-conversation--elicitation-drafts (make-hash-table :test 'equal)
   omnigent-conversation--elicitation-submitting (make-hash-table :test 'equal)
   omnigent-conversation--loading t
   omnigent-conversation--connected nil
   omnigent-conversation--prompt-start (copy-marker (point-min))
   omnigent-conversation--prompt-end (copy-marker (point-max) t))
  (add-hook
   'post-command-hook #'omnigent--conversation-queue-echo-help
   nil t)
  (add-hook 'kill-buffer-hook #'omnigent-conversation--close nil t)
  (add-hook
   'kill-buffer-query-functions #'omnigent--conversation-kill-query
   nil t)
  (add-hook 'omnigent-conversation-change-hook
            #'omnigent--conversation-queue-drain
            t
            t)
  (add-hook 'completion-at-point-functions
            #'omnigent--conversation-command-capf
            nil
            t)
  (add-hook 'completion-at-point-functions #'omnigent--workflow-capf
            nil
            t)
  (add-hook 'post-self-insert-hook #'omnigent--workflow-trigger nil t)
  (setq-local omnigent--file-completion-cache
              (make-hash-table :test 'equal))
  (add-hook 'completion-at-point-functions #'omnigent--file-capf
            nil
            t)
  (omnigent--path-setup)
  (omnigent-conversation--setup-completion)
  (condition-case err
      (omnigent--conversation-connect)
    (error
     (omnigent-conversation--connection-state 'disconnected)
     (message "%s" (error-message-string err)))))

(defun omnigent-conversation--setup-completion ()
  "Enable the configured completion frontend."
  (when (eq omnigent-completion-frontend 'corfu)
    (require 'omnigent-corfu)
    (omnigent-corfu-setup)))

(defvar-local omnigent--file-completion-cache nil)

(defun omnigent--file-completion-result
    (buffer directory after entries status body)
  "Store ENTRIES and results from STATUS and BODY for BUFFER and DIRECTORY.
AFTER is the cursor used for the current page."
  (when (buffer-live-p buffer)
    (with-current-buffer buffer
      (if (and (omnigent-transport-success-p status)
               (vectorp (alist-get 'data body)))
          (let ((entries
                 (append entries (append (alist-get 'data body) nil)))
                (cursor (alist-get 'last_id body)))
            (if (eq (alist-get 'has_more body) t)
                (if (and (stringp cursor) (not (equal cursor after)))
                    (omnigent--file-completion-request directory
                                                       cursor
                                                       entries)
                  (remhash directory omnigent--file-completion-cache)
                  (message "Invalid workspace directory pagination"))
              (puthash
               directory entries omnigent--file-completion-cache)
              (when (eq omnigent-completion-frontend 'corfu)
                (omnigent-corfu-refresh directory))))
        (remhash directory omnigent--file-completion-cache)
        (message "Could not load workspace directory: %s"
                 (omnigent-transport-error-message
                  "List files" status body))))))

(defun omnigent--file-completion-request
    (directory &optional after entries)
  "Request direct children of DIRECTORY after AFTER, accumulating ENTRIES."
  (puthash directory 'loading omnigent--file-completion-cache)
  (condition-case err
      (omnigent-transport--request
       omnigent-conversation-session-id "GET"
       (concat
        (omnigent-workspace--path
         omnigent-conversation-session-id "filesystem")
        (unless (string-empty-p directory)
          (concat
           "/"
           (mapconcat
            #'url-hexify-string (split-string directory "/" t)
            "/")))
        "?limit=1000&order=asc"
        (when after
          (concat "&after=" (url-hexify-string after))))
       (apply-partially #'omnigent--file-completion-result
                        (current-buffer)
                        directory
                        after
                        entries))
    (error
     (remhash directory omnigent--file-completion-cache)
     (message "Could not load workspace directory: %s"
              (error-message-string err)))))

(defun omnigent--file-completion-context ()
  "Return the bounds and directory of the file mention at point."
  (when (and omnigent-conversation--prompt-start
             (>= (point) omnigent-conversation--prompt-start))
    (save-excursion
      (let ((end (point)))
        (skip-chars-backward "^ \t\n@"
                             omnigent-conversation--prompt-start)
        (when (and (eq (char-before) ?@)
                   (or (= (1- (point))
                          omnigent-conversation--prompt-start)
                       (memq
                        (char-before (1- (point))) '(?\s ?\t ?\n))))
          (let* ((start (1- (point)))
                 (query (buffer-substring-no-properties (point) end))
                 (directory (or (file-name-directory query) "")))
            (list start end (directory-file-name directory))))))))

(defun omnigent--session-mention-candidates ()
  "Return completion names and markers for cached sessions and subagents."
  (let* ((children
          (omnigent-sessions-children
           omnigent-conversation-session-id))
         (rows (append children (omnigent-sessions-visible)))
         (files (gethash "" omnigent--file-completion-cache))
         (seen (list omnigent-conversation-session-id))
         candidates)
    (dolist (row rows)
      (let ((id (alist-get 'id row)))
        (unless (member id seen)
          (push id seen)
          (let* ((title
                  (string-trim
                   (replace-regexp-in-string
                    (rx (+ (any "\"[]" space)))
                    " "
                    (or (alist-get 'title row) ""))))
                 (title
                  (if (string-empty-p title)
                      "Untitled session"
                    title))
                 (subagent (memq row children))
                 (name
                  (format "%s (%s: %s)"
                          (replace-regexp-in-string "/" " " title)
                          (if subagent
                              "subagent"
                            "session")
                          id)))
            (while (and (listp files)
                        (cl-find
                         name files
                         :key
                         (lambda (file) (alist-get 'name file))
                         :test #'equal))
              (setq name (concat name " (mention)")))
            (push (cons
                   (concat "@" name)
                   (format "[Session: \"%s\" id=%s subagent=%s]"
                           title id
                           (if subagent
                               "yes"
                             "no")))
                  candidates)))))
    (nreverse candidates)))

(defvar omnigent--file-search-support nil
  "Connection generation and file search support by host or session.")

(defun omnigent--file-search-key (id)
  "Return the execution host key for ID or isolate an unknown host by session."
  (unless (eql
           (car omnigent--file-search-support)
           omnigent-transport--generation)
    (setq omnigent--file-search-support
          (list omnigent-transport--generation)))
  (or (alist-get 'host_id (omnigent-sessions-row id)) (list id)))

(defun omnigent--file-search (id query callback)
  "Find QUERY in ID and call CALLBACK with status and paths or error details.
An unsupported host returns the status symbol `unsupported'."
  (let ((key (omnigent--file-search-key id))
        (generation omnigent-transport--generation))
    (if (eq
         (alist-get key (cdr omnigent--file-search-support)
                    nil
                    nil
                    #'equal)
         'unsupported)
        (funcall callback 'unsupported nil)
      (omnigent-workspace-find-paths
       id query
       (lambda (status body)
         (when (= generation omnigent-transport--generation)
           (when (or (eq status 501)
                     (and (eq status 404)
                          (or (null body)
                              (equal body "Not Found")
                              (and
                               (listp body)
                               (member
                                (alist-get 'detail body)
                                '("Not Found"
                                  "Unknown workspace method"
                                  "The workspace API is disabled")))))
                     (and (memq status '(404 400))
                          (listp body)
                          (equal
                           (alist-get 'code body) "unimplemented")))
             (setq status 'unsupported))
           (when (or (eq status 'unsupported)
                     (omnigent-transport-success-p status))
             (setf (alist-get key (cdr omnigent--file-search-support)
                              nil
                              nil
                              #'equal)
                   (if (eq status 'unsupported)
                       'unsupported
                     'supported)))
           (funcall callback status body)))))))

(defvar-local omnigent--path-query nil)
(defvar-local omnigent--path-timer nil)
(defvar-local omnigent--path-results nil)
(defvar-local omnigent--path-revision nil)

(defun omnigent--path-update (id query refresh)
  "Search ID for QUERY and call REFRESH in the source buffer for current results."
  (let ((buffer (current-buffer))
        (generation omnigent-transport--generation)
        (revision (list query)))
    (unless (equal omnigent--path-query (cons generation query))
      (when omnigent--path-timer
        (cancel-timer omnigent--path-timer))
      (unless (eql generation (car omnigent--path-query))
        (setq omnigent--path-results nil))
      (setq omnigent--path-revision revision)
      (let ((initial (null omnigent--path-query)))
        (setq omnigent--path-query (cons generation query))
        (cl-labels
         ((current
           ()
           (and (buffer-live-p buffer)
                (= generation omnigent-transport--generation)
                (eq
                 revision
                 (buffer-local-value
                  'omnigent--path-revision buffer))))
          (request
           ()
           (when (current)
             (omnigent--file-search
              id query
              (lambda (status body)
                (when (current)
                  (with-current-buffer buffer
                    (cond
                     ((eq status 'unsupported)
                      (funcall refresh status))
                     ((omnigent-transport-success-p status)
                      (setq omnigent--path-results body)
                      (funcall refresh status))
                     (t
                      (setq omnigent--path-query nil)
                      (message "%s"
                               (omnigent-transport-error-message
                                "Find files" status body)))))))))))
         (if initial
             (request)
           (setq omnigent--path-timer
                 (run-at-time
                  omnigent-workspace-search-delay
                  nil
                  #'request))))))))

(defun omnigent--path-all (string table pred _point)
  "Return server-ranked matches for STRING from TABLE using PRED."
  (let ((matches (all-completions string table pred)))
    (when matches
      (nconc matches 0))))

(defun omnigent--path-try (string table pred point)
  "Complete STRING at POINT from TABLE with PRED without filtering ranked paths."
  (let ((matches (all-completions string table pred)))
    (cond
     ((member string matches)
      t)
     ((cdr matches)
      (cons string point))
     (matches
      (cons (car matches) (length (car matches)))))))

(add-to-list
 'completion-styles-alist
 '(omnigent-path
   omnigent--path-try
   omnigent--path-all
   "Use workspace matches in server order."))

(defun omnigent--path-setup ()
  "Use server matching only for workspace path completions in this buffer."
  (setq-local completion-category-overrides
              (cons
               '(omnigent-path (styles omnigent-path))
               completion-category-overrides)))

(defun omnigent--path-candidates (paths string pred action)
  "Complete STRING from ranked PATHS with PRED and ACTION."
  (if (eq action 'metadata)
      '(metadata
        (category . omnigent-path)
        (display-sort-function . identity)
        (cycle-sort-function . identity))
    (complete-with-action
     action paths
     (if (eq action t)
         ""
       string)
     pred)))

(defun omnigent--refresh-mentions (status)
  "Refresh the active mention for search STATUS."
  (when-let* ((context (omnigent--file-completion-context))
              (directory (nth 2 context)))
    (when (equal directory ".")
      (setq directory ""))
    (if (eq status 'unsupported)
        (omnigent--file-completion-request directory)
      (when (eq omnigent-completion-frontend 'corfu)
        (omnigent-corfu-refresh directory)))))

(defun omnigent--file-candidates (string predicate action)
  "Complete STRING with PREDICATE and ACTION using workspace or directory results."
  (let* ((id omnigent-conversation-session-id)
         (key (omnigent--file-search-key id))
         (query (string-remove-prefix "@" string)))
    (if (eq
         (alist-get key (cdr omnigent--file-search-support)
                    nil
                    nil
                    #'equal)
         'unsupported)
        (omnigent--directory-candidates string predicate action)
      (when (and (memq action '(t metadata))
                 (string-prefix-p "@" string))
        (omnigent--path-update id query #'omnigent--refresh-mentions))
      (omnigent--path-candidates
       (append
        (unless (string-match-p "/" query)
          (all-completions
           string
           (mapcar #'car (omnigent--session-mention-candidates))))
        (mapcar
         (lambda (path) (concat "@" path)) omnigent--path-results))
       string predicate action))))

(defun omnigent--directory-candidates (string predicate action)
  "Complete STRING with PREDICATE and ACTION using cached mentions."
  (let* ((query (string-remove-prefix "@" string))
         (directory
          (directory-file-name (or (file-name-directory query) "")))
         (directory
          (if (equal directory ".")
              ""
            directory))
         (entries
          (gethash directory omnigent--file-completion-cache
                   'missing)))
    (when (eq entries 'missing)
      (omnigent--file-completion-request directory))
    (complete-with-action
     action
     (append
      (when (string-empty-p directory)
        (mapcar #'car (omnigent--session-mention-candidates)))
      (mapcar
       (lambda (entry)
         (concat
          "@"
          (unless (string-empty-p directory)
            (concat directory "/"))
          (alist-get 'name entry)
          (when (equal (alist-get 'type entry) "directory")
            "/")))
       (if (listp entries)
           entries
         nil)))
     string predicate)))

(defun omnigent--mention-completion-exit (candidate status)
  "Insert a session marker or attach a file for CANDIDATE and STATUS."
  (when (memq status '(finished exact))
    (let ((marker
           (and (not (string-match-p "/" candidate))
                (cdr
                 (assoc
                  candidate (omnigent--session-mention-candidates)))))
          (start (- (point) (length candidate))))
      (if marker
          (when (and (>= start omnigent-conversation--prompt-start)
                     (equal
                      (buffer-substring-no-properties
                       start (point))
                      candidate))
            (delete-region start (point))
            (insert (omnigent-conversation--mention-text marker)))
        (omnigent--file-completion-exit candidate status)))))

(defun omnigent--file-capf ()
  "Complete sessions, subagents, and workspace files in the composer."
  (when-let* ((context (omnigent--file-completion-context)))
    (list
     (car context)
     (cadr context)
     #'omnigent--file-candidates
     :exit-function #'omnigent--mention-completion-exit
     :company-prefix-length t)))

(defun omnigent--attachment-bounds ()
  "Return the bounds of the attachment block in the composer."
  (let ((start
         (text-property-any
          omnigent-conversation--prompt-start
          (point-max)
          'omnigent-attachment-block
          t)))
    (when start
      (cons
       start
       (or (next-single-property-change
            start 'omnigent-attachment-block
            nil (point-max))
           (point-max))))))

(defun omnigent--attachment-paths ()
  "Return workspace paths and stored attachment blocks from the composer."
  (when-let* ((bounds (omnigent--attachment-bounds)))
    (let ((pos (car bounds))
          paths)
      (while (< pos (cdr bounds))
        (let* ((path
                (get-text-property pos 'omnigent-attachment-path))
               (end
                (next-single-property-change
                 pos 'omnigent-attachment-path
                 nil (cdr bounds))))
          (when path
            (push (if (eq path t)
                      (buffer-substring-no-properties pos end)
                    path)
                  paths))
          (setq pos end)))
      (nreverse paths))))

(defun omnigent-workspace-default-directory (&optional session)
  "Return a directory suitable for binding `default-directory'.
SESSION is a session row.  With no argument, use the current conversation
or the session at point.  Signal an error if the workspace is unavailable.
Construct the path without checking it on the runner."
  (let ((context
         (or session
             omnigent-conversation--workspace-context
             (when-let* ((id
                          (or
                           omnigent-conversation-session-id
                           (omnigent-session--session-id-at-point))))
               (omnigent-sessions-row id)))))
    (file-name-as-directory
     (omnigent-workspace-local-filename
      (alist-get 'workspace context)
      ""
      (omnigent-workspace-host-mapping context)))))

(defun omnigent--attachment-open (button)
  "Open the file named by BUTTON in the session workspace."
  (let ((path (button-label button))
        line)
    (when (string-match "\\`\\(.*\\):\\([0-9]+\\)-[0-9]+\\'" path)
      (setq
       line (string-to-number (match-string 2 path))
       path (match-string 1 path)))
    (omnigent--workspace-open-file
     omnigent-conversation-session-id path
     line)))

(defun omnigent--attachment-set (paths)
  "Replace the composer attachments with workspace paths or blocks in PATHS."
  (let ((bounds (omnigent--attachment-bounds)))
    (save-excursion
      (when bounds
        (delete-region (car bounds) (cdr bounds)))
      (when paths
        (goto-char (point-max))
        (let ((start (point)))
          (insert "\n\n[Attached (files): ")
          (let ((first t))
            (dolist (path paths)
              (unless first
                (insert ", "))
              (setq first nil)
              (if (stringp path)
                  (insert-text-button path
                                      'action
                                      #'omnigent--attachment-open
                                      'follow-link
                                      t
                                      'omnigent-attachment-path
                                      t
                                      'rear-nonsticky
                                      t)
                (insert
                 (propertize (alist-get 'filename path)
                             'omnigent-attachment-path
                             path)))))
          (insert "]")
          (add-text-properties
           start
           (point)
           '(omnigent-attachment-block t rear-nonsticky t))
          (put-text-property
           start
           (point)
           'font-lock-face
           'omnigent-conversation-attachment)
          (put-text-property
           start (point) 'face 'omnigent-conversation-attachment)
          (let ((pos start))
            (while (< pos (point))
              (let ((next
                     (next-single-property-change
                      pos 'omnigent-attachment-path
                      nil (point))))
                (when (get-text-property
                       pos 'omnigent-attachment-path)
                  (put-text-property pos next 'face 'link)
                  (put-text-property pos next 'font-lock-face 'link))
                (setq pos next)))))))))

(defun omnigent--file-completion-exit (candidate status)
  "Attach file CANDIDATE after completion STATUS."
  (when (and (memq status '(finished exact))
             (string-prefix-p "@" candidate)
             (not (string-suffix-p "/" candidate)))
    (let ((start (- (point) (length candidate)))
          (path (substring-no-properties candidate 1)))
      (when (and (>= start omnigent-conversation--prompt-start)
                 (equal
                  (buffer-substring-no-properties start (point))
                  candidate))
        (delete-region start (point))
        (let ((position (copy-marker (point))))
          (omnigent--attachment-set
           (delete-dups
            (append (omnigent--attachment-paths) (list path))))
          (goto-char position)
          (set-marker position nil))))))

(defun omnigent-conversation-delete-backward (arg)
  "Delete the previous mention, attachment, or ARG characters."
  (interactive "p")
  (let* ((previous
          (and (= arg 1) (> (point) (point-min)) (1- (point))))
         (path
          (and previous
               (get-text-property
                previous 'omnigent-attachment-path))))
    (cond
     ((and previous
           (get-text-property previous 'omnigent-session-mention)
           (>= previous omnigent-conversation--prompt-start))
      (delete-region
       (or (previous-single-property-change
            (1+ previous) 'omnigent-session-mention
            nil omnigent-conversation--prompt-start)
           omnigent-conversation--prompt-start)
       (next-single-property-change previous 'omnigent-session-mention
                                    nil (point-max))))
     ((and path
           (not
            (get-text-property (point) 'omnigent-attachment-path)))
      (let* ((end (point))
             (start
              (or (previous-single-property-change
                   end 'omnigent-attachment-path
                   nil omnigent-conversation--prompt-start)
                  omnigent-conversation--prompt-start))
             (name (buffer-substring-no-properties start end))
             (paths (omnigent--attachment-paths))
             (attachment
              (get-text-property start 'omnigent-attachment-path)))
        (omnigent--attachment-set
         (delete
          (if (eq attachment t)
              name
            attachment)
          paths))))
     (t
      (backward-delete-char-untabify arg)))))

(defvar omnigent--conversation-submitted-draft nil)

(defvar-local omnigent--conversation-skill-pending nil)
(defvar-local omnigent--conversation-session-skills-loaded nil)
(defvar-local omnigent--conversation-command-skills nil
  "Alist of cached skill commands and their descriptions.")

(defun omnigent--conversation-command-catalog-result
    (buffer status body &optional preview)
  "Cache skills from STATUS and BODY in BUFFER.
Ignore a host PREVIEW once the session supplies its own catalog."
  (when (buffer-live-p buffer)
    (with-current-buffer buffer
      (unless preview
        (setq omnigent--conversation-skill-pending nil))
      (when (and (not omnigent-conversation--invalid)
                 (not
                  (and preview
                       omnigent--conversation-session-skills-loaded))
                 (omnigent-transport-success-p status)
                 (listp body)
                 (vectorp (alist-get 'skills body))
                 (vectorp (alist-get 'warnings body))
                 (cl-every
                  (lambda (skill)
                    (and (listp skill)
                         (stringp (alist-get 'name skill))))
                  (alist-get 'skills body)))
        (unless preview
          (setq omnigent--conversation-session-skills-loaded t))
        (setq omnigent--conversation-command-skills
              (mapcar
               (lambda (skill)
                 (cons
                  (concat "/" (alist-get 'name skill))
                  (alist-get 'description skill)))
               (alist-get 'skills body)))
        (when (> (length (alist-get 'warnings body)) 0)
          (message "Skill discovery incomplete: %s"
                   (mapconcat #'identity (alist-get 'warnings body)
                              "; ")))))))

(defun omnigent--conversation-refresh-skills (buffer)
  "Refresh completion skills in BUFFER and keep cached skills on failure."
  (when (buffer-live-p buffer)
    (with-current-buffer buffer
      (unless (or omnigent-conversation--invalid
                  omnigent--conversation-skill-pending)
        (setq omnigent--conversation-skill-pending t)
        (condition-case nil
            (omnigent-transport--request
             omnigent-conversation-session-id "GET"
             (concat
              "/v1/skills?session_id="
              (url-hexify-string omnigent-conversation-session-id))
             (apply-partially
              #'omnigent--conversation-command-catalog-result
              buffer))
          (error
           (setq omnigent--conversation-skill-pending nil)))))))

(defvar-local omnigent--conversation-goal-request 0
  "Sequence number of the last goal request.")

(defvar-local omnigent--conversation-goal-pending nil
  "Non-nil while an explicit goal request is pending.")

(defun omnigent--overview-sum (counts)
  "Sum COUNTS only when every count is available."
  (if (seq-every-p #'numberp counts)
      (apply #'+ counts)
    "unavailable"))

(defun omnigent--overview-changes (changes)
  "Describe file and line totals from CHANGES."
  (let ((files (alist-get 'data changes))
        added
        removed
        rows)
    (if (not (vectorp files))
        "Changes unavailable"
      (seq-doseq (file files)
        (let ((new (alist-get 'untracked_lines file)))
          (push (or new (alist-get 'lines_added file)) added)
          (push (if new
                    0
                  (alist-get 'lines_removed file))
                removed)
          (push (format "%s +%s -%s%s"
                        (alist-get 'path file)
                        (or (car added) "unavailable")
                        (or (car removed) "unavailable")
                        (if new
                            " (untracked)"
                          ""))
                rows)))
      (string-join (cons
                    (format "Changes %d files +%s -%s"
                            (length files)
                            (omnigent--overview-sum added)
                            (omnigent--overview-sum removed))
                    (nreverse rows))
                   "\n"))))

(defun omnigent--overview-cost (cost)
  "Format a reported dollar COST."
  (if (numberp cost)
      (format "$%.4f" cost)
    "unavailable"))

(defun omnigent--overview-text (id session context agents changes)
  "Summarize SESSION, CONTEXT, AGENTS and CHANGES for ID."
  (let* ((measured (alist-get 'measured context))
         (categories (alist-get 'categories context))
         (models (alist-get 'usage_by_model session))
         (hidden (eq t (alist-get 'cost_hidden session)))
         (costs
          (unless hidden
            (alist-get 'data agents)))
         (children
          (seq-remove
           (lambda (agent) (equal id (alist-get 'id agent))) costs)))
    (string-join (list
                  (format "Context %s/%s tokens: %s%s"
                          (or (alist-get 'total_tokens measured)
                              (alist-get 'last_total_tokens session)
                              "unavailable")
                          (or (alist-get 'context_window measured)
                              (alist-get 'context_window session)
                              "unavailable")
                          (if (seq-empty-p categories)
                              "breakdown unavailable"
                            (mapconcat (lambda (row)
                                         (format "%s %s%s"
                                                 (string-replace
                                                  "_" " "
                                                  (alist-get
                                                   'kind row))
                                                 (or (alist-get
                                                      'tokens row)
                                                     "unavailable")
                                                 (if (equal
                                                      "estimated"
                                                      (alist-get
                                                       'source row))
                                                     " (estimated)"
                                                   "")))
                                       categories
                                       ", "))
                          (if (eq
                               t
                               (alist-get
                                'estimates_exceed_measured context))
                              " (estimates exceed measured usage)"
                            ""))
                  (format "Session %s: %s tokens, cost %s"
                          id
                          (if models
                              (omnigent--overview-sum
                               (mapcar
                                (lambda (model)
                                  (alist-get
                                   'total_tokens (cdr model)))
                                models))
                            "unavailable")
                          (omnigent--overview-cost
                           (unless hidden
                             (alist-get 'total_cost_usd session))))
                  (concat
                   "Sub-agents: "
                   (cond
                    ((not (vectorp costs))
                     "unavailable")
                    ((seq-empty-p children)
                     "none")
                    (t
                     (mapconcat (lambda (agent)
                                  (let ((cost
                                         (alist-get 'cost_usd agent))
                                        (estimate
                                         (alist-get
                                          'estimated_cost_usd agent)))
                                    (format "%s %s%s"
                                            (alist-get 'id agent)
                                            (omnigent--overview-cost
                                             (or cost estimate))
                                            (if (and estimate
                                                     (not cost))
                                                " (estimated)"
                                              ""))))
                                children
                                ", ")))
                   (if (eq t (alist-get 'has_more agents))
                       " (more agents omitted)"
                     ""))
                  (omnigent--overview-changes changes))
                 "\n")))

(defvar-local omnigent--overview-request 0
  "Serial number of the latest session overview request.")

(defun omnigent-session-overview ()
  "Echo current context, costs and workspace changes for this conversation.
Read the complete listing in *Messages* if the echo area is too small."
  (interactive)
  (unless omnigent-conversation-session-id
    (user-error "Open a conversation first"))
  (let ((id omnigent-conversation-session-id)
        (buffer (current-buffer))
        (serial (cl-incf omnigent--overview-request))
        (pending 4)
        results)
    (cl-labels
     ((receive
       (key status body)
       (when (and (omnigent-transport-success-p status) (listp body))
         (push (cons key body) results))
       (when (and (zerop (cl-decf pending)) (buffer-live-p buffer))
         (with-current-buffer buffer
           (when (and (equal id omnigent-conversation-session-id)
                      (= serial omnigent--overview-request))
             (message "%s"
                      (omnigent--overview-text
                       id
                       (append
                        (alist-get 'session results)
                        omnigent-conversation-header-data)
                       (alist-get 'context results)
                       (alist-get 'agents results)
                       (alist-get 'changes results))))))))
     (dolist
         (resource
          '((session
             .
             "?include_items=false&include_usage=true&include_liveness=false&refresh_state=false")
            (context . "/context-breakdown")
            (agents . "/agent_costs?limit=1000")))
       (omnigent-transport--request
        id
        "GET"
        (omnigent-transport--session-path id (cdr resource))
        (apply-partially #'receive (car resource))))
     (omnigent-workspace--changes
      id (apply-partially #'receive 'changes)))))

(defun omnigent--conversation-goal-result
    (buffer request action draft status body)
  "Apply goal response STATUS and BODY for REQUEST in BUFFER.
ACTION identifies an explicit request.  DRAFT is its composer command."
  (when (buffer-live-p buffer)
    (with-current-buffer buffer
      (when (= request omnigent--conversation-goal-request)
        (when action
          (setq omnigent--conversation-goal-pending nil))
        (unless omnigent-conversation--invalid
          (let ((goal (and (listp body) (alist-get 'goal body)))
                (available
                 (and (listp body) (alist-get 'available body))))
            (cond
             ((and (omnigent-transport-success-p status)
                   (listp body)
                   (assq 'goal body)
                   (not (eq available :json-false))
                   (if goal
                       (and (listp goal)
                            (stringp (alist-get 'objective goal))
                            (stringp (alist-get 'status goal)))
                     (and (not (equal action "Set Goal"))
                          (or action (eq available t)))))
              (unless (equal
                       (alist-get 'objective goal)
                       (alist-get
                        'objective omnigent-conversation--goal))
                (remhash "goal:" omnigent-conversation--folds))
              (setq omnigent-conversation--goal goal)
              (omnigent-conversation--render-pending-inputs)
              (when action
                (when (and draft (not buffer-read-only))
                  (omnigent--composer-clear draft))
                (if goal
                    (message "Goal (%s): %s"
                             (alist-get 'status goal)
                             (alist-get 'objective goal))
                  (message "No Codex goal"))))
             (action
              (message "%s"
                       (if (omnigent-transport-success-p status)
                           "Codex goal state is unavailable"
                         (omnigent-transport-error-message
                          action status body)))))))))))

(defun omnigent--conversation-request-goal
    (&optional action objective draft)
  "Read the session goal, or set it to OBJECTIVE.
ACTION requests explicit feedback.  Clear DRAFT on success if unchanged."
  (when (and (omnigent-conversation--goal-supported-p)
             (not omnigent--conversation-goal-pending))
    (let ((id omnigent-conversation-session-id)
          (request (cl-incf omnigent--conversation-goal-request)))
      (setq omnigent--conversation-goal-pending action)
      (condition-case err
          (omnigent-transport--request
           id
           (if objective
               "PUT"
             "GET")
           (omnigent-transport--session-path id "/codex_goal")
           (apply-partially #'omnigent--conversation-goal-result
                            (current-buffer)
                            request
                            action
                            draft)
           (when objective
             `(("objective" . ,objective) ("status" . "active")))
           (omnigent-transport--merge-headers
            (omnigent-transport--request-headers id)
            (when (and action (not objective))
              '(("X-Omnigent-Codex-Goal-Read" . "strict")))))
        (error
         (setq omnigent--conversation-goal-pending nil)
         (when action
           (signal (car err) (cdr err))))))))

(defun omnigent--conversation-claude-goal-p ()
  "Return non-nil when Claude Code handles the native goal command."
  (and (not omnigent-conversation--invalid)
       (not omnigent--conversation-side-chat-p)
       (equal
        (alist-get 'harness omnigent-conversation-header-data)
        "claude-native")))

(defun omnigent--conversation-prompt-goal (draft)
  "Prompt for a goal action for the bare /goal command in DRAFT."
  (when omnigent--conversation-goal-pending
    (user-error "A Codex goal request is pending"))
  (let* ((claude (omnigent--conversation-claude-goal-p))
         (action
          (unless claude
            (completing-read
             "Goal: "
             (if (omnigent-conversation--write-blocked-p)
                 '("Inspect")
               '("Inspect" "Set objective"))
             nil
             t
             nil
             nil
             "Inspect"))))
    (if (equal action "Inspect")
        (omnigent--conversation-request-goal "Read Goal" nil draft)
      (let ((objective
             (string-trim
              (read-string "Goal objective: "
                           (unless claude
                             (alist-get
                              'objective
                              omnigent-conversation--goal))))))
        (when (string-empty-p objective)
          (user-error "The goal objective is empty"))
        (when (omnigent-conversation--write-blocked-p)
          (user-error "This session is unavailable for writes"))
        (if claude
            (let ((omnigent--conversation-submitted-draft draft))
              (unless (omnigent-conversation-ready-p)
                (user-error "A message is being sent"))
              (omnigent--conversation-message (concat
                                               "/goal " objective)
                                              t))
          (omnigent--conversation-request-goal
           "Set Goal" objective draft))))))

(defun omnigent--conversation-goal-command (text)
  "Open Goal controls or submit the goal objective in TEXT."
  (omnigent--conversation-validate-command text)
  (if (string-empty-p (omnigent--conversation-command-arguments text))
      (omnigent--conversation-prompt-goal text)
    (when omnigent--conversation-goal-pending
      (user-error "A Codex goal request is pending"))
    (omnigent--conversation-message text t)))

(defun omnigent--conversation-command-capf ()
  "Complete slash commands at the start of the composer."
  (let ((start (marker-position omnigent-conversation--prompt-start)))
    (when (and start
               (>= (point) (1+ start)) (eq (char-after start) ?/)
               (string-match-p
                "\\`/[^[:space:]/]*\\'"
                (buffer-substring-no-properties start (point))))
      (let ((commands
             (append
              '(("/model" . "[name] Select or set the session model.")
                ("/effort"
                 .
                 "[level] Select or set the reasoning effort.")
                ("/new" . "Create a session.")
                ("/clear"
                 .
                 "Start a fresh session in the same workspace.")
                ("/compact" . "Compact the session context.")
                ("/btw" . "[question] Open a private side chat.")
                ("/side" . "[question] Open a private side chat."))
              (when (omnigent--conversation-rewind-harness-p)
                '(("/rewind"
                   .
                   "Select a prompt to edit and resend.")))
              (when (omnigent--conversation-claude-goal-p)
                '(("/goal" . "[objective] Set a Claude Code goal.")))
              (when (omnigent-conversation--goal-supported-p)
                '(("/goal"
                   .
                   "[objective] Inspect or set the Codex goal.")))
              omnigent--conversation-command-skills)))
        (list
         start (point) (delete-dups (mapcar #'car commands))
         :annotation-function
         (lambda (candidate)
           (let ((description (cdr (assoc candidate commands))))
             (when (stringp description)
               (let ((words (split-string description)))
                 (when words
                   (concat "  " (string-join words " ")))))))
         :exclusive 'no)))))

(defun omnigent--conversation-connect ()
  "Start the current conversation stream without replacing its draft."
  (let ((buffer (current-buffer))
        opening-snapshot)
    (setq omnigent-conversation--stream
          (omnigent-transport-start-session-stream
           omnigent-conversation-session-id
           (lambda (name data)
             (when (buffer-live-p buffer)
               (with-current-buffer buffer
                 (when (and (equal name "session.created")
                            (stringp
                             (alist-get 'child_session_id data)))
                   (omnigent-sessions-refresh-children
                    omnigent-conversation-session-id))
                 (let ((busy (omnigent-conversation--busy-p)))
                   (omnigent-conversation--event name data)
                   (unless (eq
                            (not busy)
                            (not (omnigent-conversation--busy-p)))
                     (omnigent-conversation--reminders-load)
                     (omnigent--conversation-request-goal))))))
           (lambda (status body)
             (when (buffer-live-p buffer)
               (with-current-buffer buffer
                 (omnigent-conversation--snapshot status body)
                 (when (omnigent-transport-success-p status)
                   (omnigent--conversation-request-goal)
                   (omnigent-conversation--journal-load))
                 (omnigent--conversation-resume-send))))
           (lambda (err) (message "Omnigent stream: %s" err))
           (lambda ()
             (when (buffer-live-p buffer)
               (with-current-buffer buffer
                 (omnigent-conversation--begin-snapshot)
                 (when opening-snapshot
                   (setq opening-snapshot nil)
                   (omnigent-sessions-refresh-children
                    omnigent-conversation-session-id)))))
           (lambda (state)
             (when (buffer-live-p buffer)
               (with-current-buffer buffer
                 (when (eq state 'connecting)
                   (setq opening-snapshot t))
                 (omnigent-conversation--connection-state state)
                 (omnigent--conversation-resume-send)
                 (omnigent-conversation--stop-skills)
                 (when (and (eq state 'connected)
                            (not omnigent--conversation-side-chat-p)
                            (not omnigent-conversation--invalid))
                   (setq omnigent-conversation--skill-timer
                         (run-at-time
                          60
                          60
                          #'omnigent--conversation-refresh-skills
                          buffer))
                   (omnigent--conversation-refresh-skills buffer)))))
           omnigent--conversation-skip-history
           (lambda ()
             (and (buffer-live-p buffer)
                  (with-current-buffer buffer
                    (omnigent-conversation--retry-p))))))
    ;; A synchronous snapshot setup failure can arrive before the handle is assigned.
    (when omnigent-conversation--invalid
      (omnigent-transport-stop-session-stream
       omnigent-conversation--stream))))

(defun omnigent--conversation-buffer (id title &optional side-chat)
  "Return the conversation buffer for session ID, creating it with TITLE.
When SIDE-CHAT is non-nil, skip skill completion discovery.
Use 'new to also skip history loading for a fresh side chat."
  (let ((buffer (omnigent-sessions-buffer id)))
    (if buffer
        (with-current-buffer buffer
          (setq default-directory (expand-file-name "~/" "/")))
      (setq buffer
            (generate-new-buffer
             (format "*omnigent: %s [%s]*"
                     (if (or (null title) (string-empty-p title))
                         "Untitled"
                       title)
                     (substring id 0 (min 9 (length id))))))
      (condition-case err
          (progn
            (with-current-buffer buffer
              (let ((omnigent-conversation--session-id id)
                    (omnigent--conversation-opening-side-chat
                     side-chat))
                (omnigent-conversation-mode)))
            (omnigent-sessions-register-buffer id buffer)
            (omnigent-sessions-refresh-children id))
        (error
         (kill-buffer buffer)
         (signal (car err) (cdr err)))))
    buffer))

;;;###autoload
(defun omnigent-conversation-open (id &optional title)
  "Open the conversation for session ID, with optional TITLE."
  (pop-to-buffer (omnigent--conversation-buffer id title)))

(defun omnigent--paste-image (bytes suffix)
  "Upload clipboard BYTES using a temporary file with SUFFIX."
  (let ((file (make-temp-file "omnigent-" nil suffix)))
    (unwind-protect
        (let ((coding-system-for-write 'no-conversion))
          (write-region bytes nil file nil 'silent)
          (omnigent-conversation-upload-file file))
      (delete-file file))))

(defun omnigent--clipboard-file (targets)
  "Return a local file advertised by clipboard TARGETS."
  (when (memq 'text/uri-list targets)
    (let* ((data (gui-get-selection 'CLIPBOARD 'text/uri-list))
           (uris
            (and data
                 (seq-remove
                  (lambda (line)
                    (string-prefix-p "#" line))
                  (split-string data "[\r\n]+" t)))))
      (when (and (car uris)
                 (string-match
                  "\\`file://\\(?:localhost\\)?\\(/.*\\)\\'"
                  (car uris)))
        (when (cdr uris)
          (user-error "Copy one file at a time"))
        (decode-coding-string
         (url-unhex-string (match-string 1 (car uris))) 'utf-8)))))

(defun omnigent--paste-attachment ()
  "Upload a clipboard file or image at the composer and return non-nil."
  (when (and (derived-mode-p 'omnigent-conversation-mode)
             omnigent-conversation--prompt-start
             (>= (point) omnigent-conversation--prompt-start))
    (let* ((targets
            (append
             (ignore-errors
               (gui-get-selection 'CLIPBOARD 'TARGETS))
             nil))
           (file (omnigent--clipboard-file targets))
           (image
            (seq-find
             (lambda (entry) (memq (car entry) targets))
             '((image/png . ".png")
               (image/jpeg . ".jpg")
               (image/webp . ".webp")
               (image/tiff . ".tiff")))))
      (cond
       (file
        (omnigent-conversation-upload-file file)
        t)
       (image
        (when-let* ((bytes (gui-get-selection 'CLIPBOARD (car image)))
                    ((not (string-empty-p bytes))))
          (omnigent--paste-image bytes (cdr image))
          t))))))

(defun omnigent-conversation-paste (&optional arg)
  "Paste an attachment in the composer or pass ARG to `yank'."
  (interactive "*P")
  (unless (and (null arg)
               select-enable-clipboard
               (omnigent--paste-attachment))
    (yank arg)))

(with-eval-after-load 'evil-commands
  (require 'omnigent-evil))

(defun omnigent-conversation-upload-file (file)
  "Upload local FILE and attach it to the current conversation draft."
  (interactive "fUpload file: ")
  (unless omnigent-conversation-session-id
    (user-error "Open a conversation first"))
  (unless (and (not (file-remote-p file)) (file-regular-p file))
    (user-error "Select a regular local file"))
  (let* ((buffer (current-buffer))
         (id omnigent-conversation-session-id)
         (name (file-name-nondirectory file))
         (mime
          (or (mailcap-file-name-to-mime-type name)
              "application/octet-stream"))
         (type
          (if (string-prefix-p "image/" mime)
              "input_image"
            "input_file"))
         (bytes
          (with-temp-buffer
            (set-buffer-multibyte nil)
            (insert-file-contents-literally file)
            (buffer-string))))
    (omnigent-transport-upload-file
     id name mime bytes
     (lambda (status body)
       (when (buffer-live-p buffer)
         (with-current-buffer buffer
           (when (equal id omnigent-conversation-session-id)
             (if-let* (((omnigent-transport-success-p status))
                       ((listp body))
                       (file-id (alist-get 'id body))
                       ((stringp file-id))
                       ((not (string-blank-p file-id))))
                 (omnigent--attachment-set
                  (append
                   (omnigent--attachment-paths)
                   (list
                    `((type . ,type)
                      (file_id . ,file-id)
                      (filename . ,name)))))
               (message "%s"
                        (omnigent-transport-error-message
                         "Upload file" status body))))))))))

;;;###autoload
(defun omnigent-attach-file-to-session ()
  "Attach the visited file or active region to a matching session composer.
Match remote files by their TRAMP prefix and path.
Use the original session and path for a downloaded workspace preview."
  (interactive)
  (unless buffer-file-name
    (user-error "This buffer does not visit a file"))
  (let* ((file-remote (file-remote-p buffer-file-name))
         (file
          (if file-remote
              buffer-file-name
            (expand-file-name buffer-file-name)))
         (region-start
          (when (use-region-p)
            (region-beginning)))
         (region-end
          (when region-start
            (region-end)))
         (range
          (when region-start
            (format ":%d-%d"
                    (line-number-at-pos region-start t)
                    (line-number-at-pos
                     (max region-start (1- region-end)) t))))
         (preview omnigent--workspace-file-source)
         resolved-file
         matches)
    (when preview
      (pcase-let ((`(,generation ,id ,path) preview))
        (unless (= generation omnigent-transport--generation)
          (user-error
           "Workspace preview belongs to a previous connection"))
        (when-let* ((session (omnigent-sessions-row id)))
          (push (cons session (concat path range)) matches))))
    (dolist (session
             (unless preview
               (omnigent-sessions-visible)))
      (let* ((id (alist-get 'id session))
             (root (alist-get 'workspace session))
             (host (alist-get 'host_id session)))
        (when (and (stringp root) (stringp host) (stringp id))
          (let ((path
                 (condition-case nil
                     (let ((directory
                            (omnigent-workspace-default-directory
                             session)))
                       (cond
                        ((string-prefix-p directory file)
                         (substring file (length directory)))
                        ((and (not file-remote)
                              (not (file-remote-p directory)))
                         (let ((resolved-directory
                                (file-name-as-directory
                                 (file-truename directory))))
                           (unless resolved-file
                             (setq resolved-file
                                   (file-truename file)))
                           (when (string-prefix-p
                                  resolved-directory resolved-file)
                             (substring resolved-file
                                        (length
                                         resolved-directory)))))))
                   (error
                    nil))))
            (when path
              (push (cons session (concat path range)) matches))))))
    (unless matches
      (user-error "No session workspace contains this file"))
    (setq matches
          (sort matches
                (lambda (a b)
                  (let ((left (alist-get 'updated_at (car a)))
                        (right (alist-get 'updated_at (car b))))
                    (if (and (numberp left) (numberp right))
                        (> left right)
                      (string>
                       (format "%s" (or left ""))
                       (format "%s" (or right ""))))))))
    (let* ((choices
            (mapcar
             (lambda (match)
               (let* ((session (car match))
                      (id (alist-get 'id session)))
                 (cons
                  (format "%s (%s) [%s]"
                          (or (alist-get 'title session) "Untitled")
                          (let ((age
                                 (omnigent--session-age
                                  (alist-get 'updated_at session))))
                            (if (and age (not (equal age "n/a")))
                                (concat age " ago")
                              "unknown"))
                          id)
                  match)))
             matches))
           (table
            (lambda (string predicate action)
              (if (eq action 'metadata)
                  '(metadata
                    (display-sort-function . identity)
                    (cycle-sort-function . identity))
                (complete-with-action
                 action choices string predicate))))
           (selected
            (cdr
             (assoc
              (completing-read "Attach to session: " table
                               nil t)
              choices)))
           (session (car selected))
           (buffer
            (omnigent--conversation-buffer
             (alist-get 'id session) (alist-get 'title session)))
           (window
            (or (get-buffer-window buffer t)
                (display-buffer buffer
                                '(display-buffer-pop-up-window)))))
      (unless (window-live-p window)
        (user-error "Could not display the session"))
      (with-current-buffer buffer
        (omnigent--attachment-set
         (delete-dups
          (append
           (omnigent--attachment-paths) (list (cdr selected)))))
        (goto-char
         (or (car (omnigent--attachment-bounds)) (point-max))))
      (select-window window)
      (set-window-point
       window
       (with-current-buffer buffer
         (point))))))

;;;###autoload
(defun omnigent-conversation-side-chat (&optional callback)
  "Open a private side chat with the current conversation's history.
Use `omnigent-side-chat-display-action' as set when called.
Optional CALLBACK receives (STATUS BODY) asynchronously.  On HTTP success,
BODY is the conversation buffer.  It may still be loading its transcript.
On failure, BODY holds the diagnostics.  Without CALLBACK, report errors
in the echo area."
  (interactive)
  (unless (derived-mode-p 'omnigent-conversation-mode)
    (user-error "No Omnigent conversation in this buffer"))
  (when (omnigent-conversation--write-blocked-p)
    (user-error "This session is unavailable for writes"))
  (message "Opening side chat...")
  (let ((action omnigent-side-chat-display-action)
        (result
         (or callback
             (lambda (status body)
               (unless (omnigent-transport-success-p status)
                 (message "%s"
                          (omnigent-transport-error-message
                           "Open side chat" status body)))))))
    (omnigent-sessions-side-chat
     omnigent-conversation-session-id
     (lambda (status session)
       (if (not (omnigent-transport-success-p status))
           (funcall result status session)
         (let* ((id (alist-get 'id session))
                (buffer
                 (condition-case err
                     (omnigent--conversation-buffer id
                                                    (alist-get
                                                     'title session)
                                                    'new)
                   (error
                    (setq status nil)
                    (format "Side chat %s: %s"
                            id
                            (error-message-string err))))))
           (when (and action (bufferp buffer))
             (pop-to-buffer buffer action))
           (funcall result status buffer)))))))

(defconst omnigent--side-chat-send-to-main-prompt
  "Please write a short summary of this side chat and send it to the main chat (session %s) with sys_session_message."
  "Request that asks a side chat agent to report to its main chat.
The %s is replaced with the main chat session ID.")

;;;###autoload
(defun omnigent-conversation-send-to-main ()
  "Ask the agent of this side chat to send a summary to the main chat.
Send a request in the side chat.  The agent writes the summary and
sends it to the source session with `sys_session_message'.  Keep the
composer draft.  Close the side chat window and select the main chat."
  (interactive)
  (unless (derived-mode-p 'omnigent-conversation-mode)
    (user-error "No Omnigent conversation in this buffer"))
  (let ((parent (omnigent-conversation--side-chat-parent-id)))
    (cond
     ((not omnigent--conversation-side-chat-p)
      (user-error "This conversation is not a side chat"))
     ((not parent)
      (user-error "The main chat of this side chat is not known yet"))
     ((omnigent-conversation--busy-p)
      (user-error "Wait for the side chat to finish its reply"))
     ((not (omnigent-conversation-ready-p))
      (user-error "This side chat cannot send messages now")))
    (omnigent--conversation-message
     (format omnigent--side-chat-send-to-main-prompt parent)
     t)
    (when-let* ((window (get-buffer-window (current-buffer))))
      (quit-window nil window))
    (omnigent-conversation-open parent)))

(defun omnigent-conversation-reconnect ()
  "Reconnect the current session and preserve its composer draft."
  (interactive)
  (unless omnigent-conversation-session-id
    (user-error "No session in this buffer"))
  (omnigent-conversation--close)
  (setq
   omnigent-conversation--stream-disconnected
   (and omnigent-conversation--invalid
        omnigent-conversation--stream-disconnected)
   omnigent-conversation--invalid nil
   omnigent-conversation--connected nil)
  (omnigent-conversation--begin-snapshot)
  (omnigent--conversation-connect))

;;;###autoload
(defun omnigent-refresh-all-connections ()
  "Reconnect session updates and all open conversations.
Refresh the session list and preserve conversation drafts."
  (interactive)
  (when omnigent-sessions-updates
    (omnigent-transport-stop-session-updates
     omnigent-sessions-updates)
    (setq omnigent-sessions-updates nil))
  (omnigent-sessions-start)
  (dolist (entry omnigent-sessions--buffers)
    (when (buffer-live-p (cdr entry))
      (with-current-buffer (cdr entry)
        (omnigent-conversation-reconnect)))))

(defvar-local omnigent-conversation--quote-edit-buffer nil
  "Quote edit buffer collecting quotes for this conversation, if any.")

(defvar-local omnigent-quote-edit--source nil
  "Conversation buffer that a quote edit buffer belongs to.")

(defun omnigent--quote-edit-text ()
  "Return the quote edit buffer text before its attachment block."
  (string-trim-right
   (buffer-substring
    (point-min) (or (car (omnigent--attachment-bounds)) (point-max)))))

(defun omnigent--editor-setup-completion (source)
  "Complete @ mentions for the session of SOURCE as the composer does.
Treat the whole buffer as the composer text."
  (setq-local omnigent-conversation-session-id
              (buffer-local-value 'omnigent-conversation-session-id source))
  (setq-local omnigent-conversation--prompt-start (point-min-marker))
  (setq-local omnigent--file-completion-cache
              (make-hash-table :test 'equal))
  (add-hook 'completion-at-point-functions #'omnigent--file-capf
            nil
            t)
  (omnigent--path-setup)
  (omnigent-conversation--setup-completion))

(defun omnigent--composer-insert-block (text)
  "Insert TEXT in the composer before attachments, after a blank line."
  (goto-char (or (car (omnigent--attachment-bounds)) (point-max)))
  (unless (= (point) omnigent-conversation--prompt-start)
    (let ((newlines
           (save-excursion
             (- (skip-chars-backward
                 "\n"
                 omnigent-conversation--prompt-start)))))
      (insert (make-string (max 0 (- 2 newlines)) ?\n))))
  (insert text))

(define-derived-mode omnigent-quote-edit-mode markdown-mode
  "Omnigent Quote"
  "Major mode for editing quoted agent replies before sending them.
\\<omnigent-quote-edit-mode-map>\\[omnigent-quote-edit-commit] sends the text from
the composer, \\[omnigent-quote-edit-side-chat] sends it in a new side
chat, and \\[omnigent-quote-edit-discard] discards it."
  (setq-local
   header-line-format
   (substitute-command-keys
    (concat
     "  \\[omnigent-quote-edit-commit] Send"
     "  \\[omnigent-quote-edit-side-chat] Send in side chat"
     "  \\[omnigent-quote-edit-discard] Discard"))))

(defun omnigent--quote-edit-append (source quote)
  "Append QUOTE to the edit buffer of SOURCE, creating it when needed.
Select the edit buffer and leave point at the end of QUOTE."
  (let ((buffer
         (if (buffer-live-p
              (buffer-local-value
               'omnigent-conversation--quote-edit-buffer source))
             (buffer-local-value
              'omnigent-conversation--quote-edit-buffer source)
           (let ((edit
                  (generate-new-buffer
                   (format "*omnigent-quote: %s*"
                           (buffer-name source)))))
             (with-current-buffer edit
               (omnigent-quote-edit-mode)
               (setq omnigent-quote-edit--source source)
               (omnigent--editor-setup-completion source))
             (with-current-buffer source
               (setq omnigent-conversation--quote-edit-buffer edit))
             edit))))
    (pop-to-buffer buffer)
    (with-current-buffer buffer
      (omnigent--composer-insert-block quote))))

(defun omnigent-conversation-quote-response (start end &optional edit)
  "Append the selected agent response text from START to END as a quote.
With a prefix argument EDIT, put the quote in a dedicated edit buffer
and select it.  Later quotes also select that buffer while it exists."
  (interactive (if (use-region-p)
                   (list
                    (region-beginning)
                    (region-end)
                    current-prefix-arg)
                 (user-error "Select text from an agent response")))
  (unless (derived-mode-p 'omnigent-conversation-mode)
    (user-error "No Omnigent conversation in this buffer"))
  (when buffer-read-only
    (user-error "This session is read-only"))
  (let* ((property 'omnigent-conversation-item-id)
         (id (get-text-property start property))
         (item (and id (gethash id omnigent-conversation--items))))
    (unless (and (< start end)
                 (<= end omnigent-conversation--prompt-start)
                 (equal (alist-get 'type item) "message")
                 (equal (alist-get 'role item) "assistant")
                 (= end
                    (next-single-property-change start property
                                                 nil
                                                 end)))
      (user-error "Select text from one agent response")))
  (let ((quote (mapconcat (lambda (line) (concat "> " line))
                          (split-string
                           (buffer-substring-no-properties start end)
                           "\n")
                          "\n")))
    (deactivate-mark)
    (if (or edit
            (buffer-live-p omnigent-conversation--quote-edit-buffer))
        (omnigent--quote-edit-append (current-buffer) quote)
      (omnigent--composer-insert-block quote))))

(defun omnigent--quote-edit-source ()
  "Return the live conversation buffer for the current quote edit buffer."
  (unless (derived-mode-p 'omnigent-quote-edit-mode)
    (user-error "Not in a quote edit buffer"))
  (if (buffer-live-p omnigent-quote-edit--source)
      omnigent-quote-edit--source
    (user-error "The conversation buffer no longer exists")))

(defun omnigent--quote-edit-finish ()
  "Kill the current quote edit buffer and restore its window."
  (let ((edit (current-buffer)))
    ;; A side chat may have taken the selected window, so quit the
    ;; window that shows the edit buffer.
    (when-let* ((window (get-buffer-window edit t)))
      (quit-window t window))
    (when (buffer-live-p edit)
      (kill-buffer edit))))

(defun omnigent-quote-edit-commit (&optional invert)
  "Send the edit buffer text from the composer of its conversation.
Append the text to any composer draft and send them together.  During a
running turn, steer or queue it as `omnigent-conversation-default-delivery'
says.  With a prefix argument INVERT, use the other mode."
  (interactive "P")
  (let ((source (omnigent--quote-edit-source))
        (text (omnigent--quote-edit-text))
        (paths (omnigent--attachment-paths)))
    (with-current-buffer source
      (when buffer-read-only
        (user-error "This session is read-only"))
      (let ((inhibit-read-only t))
        (omnigent--composer-insert-block text)
        (when paths
          (omnigent--attachment-set
           (delete-dups
            (append (omnigent--attachment-paths) paths))))))
    (omnigent--quote-edit-finish)
    (pop-to-buffer source)
    (with-current-buffer source
      (omnigent-conversation-send invert))))

(defun omnigent-quote-edit-side-chat (&optional invert)
  "Send the edit buffer text in a new side chat.
Pass the prefix argument INVERT to `omnigent-conversation-send'."
  (interactive "P")
  (let ((source (omnigent--quote-edit-source))
        (edit (current-buffer))
        (text (omnigent--quote-edit-text))
        (paths (omnigent--attachment-paths)))
    (with-current-buffer source
      (omnigent-conversation-side-chat
       (lambda (status body)
         (if (omnigent-transport-success-p status)
             (progn
               (with-current-buffer body
                 (let ((inhibit-read-only t))
                   (goto-char (point-max))
                   (insert text)
                   (when paths
                     (omnigent--attachment-set paths))))
               (when (buffer-live-p edit)
                 (with-current-buffer edit
                   (omnigent--quote-edit-finish)))
               (with-current-buffer body
                 (omnigent-conversation-send invert)))
           (message "%s"
                    (omnigent-transport-error-message
                     "Open side chat" status body))))))))

(defun omnigent-quote-edit-discard ()
  "Discard the edit buffer and its quotes."
  (interactive)
  (omnigent--quote-edit-source)
  (omnigent--quote-edit-finish))

(defun omnigent--composer-clear (text)
  "Clear TEXT from the composer if it has not changed."
  (when (equal
         text
         (buffer-substring-no-properties
          omnigent-conversation--prompt-start (point-max)))
    (delete-region omnigent-conversation--prompt-start (point-max))))

(defvar omnigent--conversation-queue-entry nil
  "Queued entry being sent, bound while the queue posts it.")

(defun omnigent--conversation-submit (text event)
  "Submit TEXT using session EVENT and the normal pending message flow."
  (let ((entry
         (copy-tree
          `((state . submitting)
            (content . ,text)
            (draft . ,omnigent--conversation-submitted-draft)
            (initial_message
             .
             ,(cdr
               (assoc "initial_message" (cdr (assoc "data" event)))))
            (pending_id . nil)
            (consumed-pending-ids . nil)
            (queue-entry . ,omnigent--conversation-queue-entry))))
        (buffer (current-buffer)))
    (setq
     omnigent-conversation--sending entry
     omnigent-conversation--pending-inputs (append omnigent-conversation--pending-inputs (list entry)))
    (omnigent-conversation--notify-input-change)
    (condition-case err
        (omnigent-transport-post-session-event
         omnigent-conversation-session-id
         event
         (apply-partially #'omnigent-conversation--sent buffer entry))
      ((error quit)
       (setq
        omnigent-conversation--sending nil
        omnigent-conversation--pending-inputs (delq entry omnigent-conversation--pending-inputs))
       (omnigent-conversation--notify-input-change)
       (signal (car err) (cdr err))))))

(defun omnigent--conversation-message
    (text &optional verbatim attachments)
  "Submit TEXT and ATTACHMENTS as a user message.
Add a tool hint for session mentions unless VERBATIM is non-nil."
  (let ((omnigent--conversation-submitted-draft
         omnigent--conversation-submitted-draft))
    (when (and (not verbatim)
               (string-match-p
                omnigent-conversation--session-mention-regexp text)
               (not
                (string-suffix-p
                 omnigent-conversation--session-mention-hint
                 (string-trim-right text))))
      (setq
       omnigent--conversation-submitted-draft (or omnigent--conversation-submitted-draft text)
       text
       (concat
        (string-trim-right text)
        "\n\n"
        omnigent-conversation--session-mention-hint)))
    (omnigent--conversation-submit
     text
     (omnigent-transport--user-message-event
      text
      (and omnigent-conversation--managed
           (not omnigent--conversation-side-chat-p)
           (not omnigent-conversation--has-user-input))
      attachments))))

(defun omnigent--conversation-skills-result
    (buffer text name args status body)
  "Dispatch TEXT with NAME and ARGS using skill catalog STATUS and BODY in BUFFER."
  (when (and (buffer-live-p buffer)
             (not
              (buffer-local-value
               'omnigent-conversation--invalid buffer)))
    (with-current-buffer buffer
      (setq omnigent-conversation--sending nil)
      (cond
       ((not (omnigent-transport-success-p status))
        (message "%s"
                 (omnigent-transport-error-message
                  "Read skills" status body)))
       ((not
         (and (vectorp (alist-get 'skills body))
              (vectorp (alist-get 'warnings body))
              (cl-every
               (lambda (skill)
                 (stringp (alist-get 'name skill)))
               (alist-get 'skills body))))
        (message "Invalid skill catalog"))
       ((> (length (alist-get 'warnings body)) 0)
        (message "Skill discovery incomplete: %s"
                 (mapconcat
                  #'identity (append (alist-get 'warnings body) nil)
                  "; ")))
       ((cl-find
         name
         (alist-get 'skills body)
         :key (lambda (skill) (alist-get 'name skill))
         :test #'equal)
        (omnigent--conversation-submit
         text
         `(("type" . "slash_command")
           ("data" .
            (("kind" . "skill")
             ("name" . ,name)
             ("arguments" . ,args))))))
       (t
        (omnigent--conversation-message text))))))

(defun omnigent--conversation-control-result
    (buffer text action status body)
  "Handle ACTION for TEXT in BUFFER with response STATUS and BODY."
  (when (and (buffer-live-p buffer)
             (not
              (buffer-local-value
               'omnigent-conversation--invalid buffer)))
    (with-current-buffer buffer
      (setq omnigent-conversation--sending nil)
      (if (and (omnigent-transport-success-p status)
               (not (eq (alist-get 'denied body) t)))
          (omnigent--composer-clear text)
        (message "%s"
                 (omnigent-transport-error-message
                  action status body))))))

(defun omnigent--conversation-control (type text)
  "Send control event TYPE for composer TEXT."
  (setq omnigent-conversation--sending t)
  (condition-case err
      (omnigent-transport-post-session-event
       omnigent-conversation-session-id `(("type" . ,type))
       (apply-partially #'omnigent--conversation-control-result
                        (current-buffer) text type))
    ((error quit)
     (setq omnigent-conversation--sending nil)
     (signal (car err) (cdr err)))))

(defun omnigent-conversation-clear ()
  "Clear the current session and follow the new session."
  (interactive)
  (when (omnigent-conversation--write-blocked-p)
    (user-error "This session is unavailable for writes"))
  (when omnigent-conversation--sending
    (user-error "A message is being sent"))
  (omnigent--conversation-control
   "clear"
   (buffer-substring-no-properties
    omnigent-conversation--prompt-start (point-max))))

(defun omnigent--conversation-reset-setting (setting)
  "Reset session SETTING to its default value."
  (funcall (if (eq setting 'model)
               #'omnigent-transport-set-session-model
             #'omnigent-transport-set-session-effort)
           omnigent-conversation-session-id nil
           (lambda (status body)
             (if (omnigent-transport-success-p status)
                 (message "%s reset requested" setting)
               (message "%s"
                        (omnigent-transport-error-message
                         "Reset setting" status body))))))

(defun omnigent--conversation-command-name (text)
  "Return the slash command name at the start of TEXT, if present."
  (when (string-match
         (rx string-start "/" (group (+ (not (any " \t\n"))))) text)
    (match-string 1 text)))

(defun omnigent--conversation-command-arguments (text)
  "Return the arguments of slash command TEXT."
  (omnigent--conversation-command-name text)
  (string-trim (substring text (match-end 0))))

(defun omnigent--conversation-validate-command
    (text &optional no-arguments)
  "Validate command TEXT, rejecting arguments when NO-ARGUMENTS is non-nil."
  (when (string-match-p "\n" text)
    (user-error "Slash command must be on one line"))
  (when (and no-arguments
             (not
              (string-empty-p
               (omnigent--conversation-command-arguments text))))
    (user-error "/%s does not accept arguments"
                (omnigent--conversation-command-name text))))

(defun omnigent--conversation-model-command (text)
  "Apply the model command in TEXT."
  (omnigent--conversation-validate-command text)
  (let ((args (omnigent--conversation-command-arguments text)))
    (omnigent--composer-clear text)
    (if (member (downcase args) '("default" "off" "reset"))
        (omnigent--conversation-reset-setting 'model)
      (omnigent-conversation-set-model
       (unless (string-empty-p args)
         args)))))

(defun omnigent--conversation-effort-command (text)
  "Apply the effort command in TEXT."
  (omnigent--conversation-validate-command text)
  (let ((args (omnigent--conversation-command-arguments text)))
    (omnigent--composer-clear text)
    (if (equal (downcase args) "default")
        (omnigent--conversation-reset-setting 'effort)
      (omnigent-conversation-set-effort
       (unless (string-empty-p args)
         args)))))

(defun omnigent--conversation-new-command (text)
  "Start session creation for command TEXT."
  (omnigent--conversation-validate-command text t)
  (omnigent--composer-clear text)
  (call-interactively #'omnigent-sessions-create))

(defun omnigent--conversation-clear-command (text)
  "Clear the session for command TEXT."
  (omnigent--conversation-validate-command text t)
  (omnigent-conversation-clear))

(defun omnigent--conversation-rewind-harness-p ()
  "Return non-nil for a Claude session that can use rewind."
  (and (not omnigent--conversation-side-chat-p)
       (member
        (alist-get 'harness omnigent-conversation-header-data)
        '("claude-sdk" "claude-native"))))

(defun omnigent--conversation-rewind-choice (item number)
  "Return the numbered completion choice for a rewindable ITEM, or nil."
  (when (and (equal (alist-get 'type item) "message")
             (equal (alist-get 'role item) "user")
             (not (eq (alist-get 'is_meta item) t))
             (stringp (alist-get 'id item)))
    (let* ((content (append (alist-get 'content item) nil))
           (text
            (mapconcat (lambda (part) (or (alist-get 'text part) ""))
                       (seq-filter
                        (lambda (part)
                          (equal (alist-get 'type part) "input_text"))
                        content)
                       " ")))
      (cons
       (format "%d. %s"
               number
               (if (string-blank-p text)
                   "(Attachments)"
                 (string-trim
                  (replace-regexp-in-string
                   "[[:space:]]+" " " text))))
       (alist-get 'id item)))))

(defun omnigent--conversation-rewind-request
    (source window id cursor choices)
  "Read a page of prompts from ID, after CURSOR, and add them to CHOICES.
SOURCE owns the request and WINDOW shows the replacement."
  (omnigent-transport--request
   id "GET"
   (omnigent-transport--session-path
    id
    (concat
     "/items?type=message&order=desc&limit=100"
     (when cursor
       (concat "&after=" (url-hexify-string cursor)))))
   (lambda (status body)
     (when (buffer-live-p source)
       (with-current-buffer source
         (let ((continued nil)
               (next (and (listp body) (alist-get 'last_id body))))
           (unwind-protect
               (cond
                ((or omnigent-conversation--invalid
                     (not
                      (equal id omnigent-conversation-session-id))))
                ((not (omnigent-transport-success-p status))
                 (message "%s"
                          (omnigent-transport-error-message
                           "Read rewind prompts" status body)))
                ((not
                  (and (listp body)
                       (vectorp (alist-get 'data body))
                       (memq
                        (alist-get 'has_more body) '(t :json-false))))
                 (message "Invalid rewind prompt page"))
                (t
                 (let ((number (length choices))
                       page)
                   (seq-doseq (item (alist-get 'data body))
                     (when-let*
                         ((choice
                           (omnigent--conversation-rewind-choice
                            item (1+ number))))
                       (push choice page)
                       (cl-incf number)))
                   (setq choices (nconc choices (nreverse page))))
                 (if (eq (alist-get 'has_more body) t)
                     (if (and (stringp next)
                              (not (string-empty-p next))
                              (not (equal next cursor)))
                         (progn
                           (omnigent--conversation-rewind-request
                            source window id next choices)
                           (setq continued t))
                       (message "Invalid rewind prompt cursor"))
                   (when choices
                     (let* ((generation
                             omnigent-transport--generation)
                            (selected
                             (condition-case nil
                                 (completing-read
                                  "Rewind to prompt: " choices
                                  nil t)
                               (quit
                                nil)))
                            (item-id (cdr (assoc selected choices))))
                       (when (and item-id
                                  (= generation
                                     omnigent-transport--generation)
                                  (buffer-live-p source)
                                  (not
                                   (buffer-local-value
                                    'omnigent-conversation--invalid
                                    source)))
                         (let
                             ((title
                               (or
                                (alist-get
                                 'title (omnigent-sessions-row id))
                                (alist-get
                                 'title
                                 omnigent-conversation--workspace-context))))
                           (omnigent-transport--request
                            id "POST"
                            (omnigent-transport--session-path
                             id "/rewind")
                            (apply-partially
                             #'omnigent--conversation-rewind-result
                             source window id title)
                            `(("item_id" . ,item-id)))
                           (setq continued t)))))
                   (unless choices
                     (message
                      "This session has no prompts to rewind to")))))
             (unless continued
               (when (buffer-live-p source)
                 (with-current-buffer source
                   (setq
                    omnigent--conversation-rewind-pending nil
                    omnigent-conversation--sending nil)))))))))))

(defun omnigent--conversation-rewind-attachments
    (id attachments done &optional result)
  "Resolve ATTACHMENTS for session ID and call DONE with the resulting blocks.
RESULT contains the blocks already resolved, in reverse order."
  (if-let* ((attachment (car attachments)))
      (let* ((filename (alist-get 'filename attachment))
             (type (alist-get 'type attachment))
             (uri
              (or (alist-get 'image_url attachment)
                  (alist-get 'file_data attachment)))
             (file-id (alist-get 'file_id attachment))
             (resume
              (lambda (uploaded)
                (if (and (stringp uploaded)
                         (stringp filename)
                         (member type '("input_image" "input_file")))
                    (push `((type . ,type)
                            (file_id . ,uploaded)
                            (filename . ,filename))
                          result)
                  (message "Could not restore rewind attachment %s"
                           filename))
                (omnigent--conversation-rewind-attachments
                 id (cdr attachments) done
                 result))))
        (if (and (not file-id) (stringp uri) (stringp filename))
            (condition-case nil
                (omnigent-transport-upload-inline-attachment
                 id filename uri
                 (lambda (status body)
                   (funcall resume
                            (and (omnigent-transport-success-p status)
                                 (alist-get 'id body)))))
              (error
               (funcall resume nil)))
          (funcall resume file-id)))
    (funcall done (nreverse result))))

(defun omnigent--conversation-rewind-open
    (source window id title target prompt attachments)
  "Open TARGET with TITLE, PROMPT and ATTACHMENTS in WINDOW and archive ID.
Close SOURCE after the archive succeeds."
  (let ((buffer (omnigent--conversation-buffer target title)))
    (push id omnigent-sessions--rewinding)
    (remhash id omnigent-sessions--child-requests)
    (omnigent-session-render)
    (with-current-buffer buffer
      (when (= omnigent-conversation--prompt-start (point-max))
        (let ((inhibit-read-only t))
          (goto-char (point-max))
          (insert prompt)
          (omnigent--attachment-set attachments))))
    (when (and (window-live-p window)
               (eq (window-buffer window) source))
      (set-window-buffer window buffer))
    (omnigent--conversation-rewind-archive-source source id title)))

(defun omnigent--conversation-rewind-archive-source (source id title)
  "Archive the tree rooted at ID, mark TITLE and discard the SOURCE draft."
  ;; The server limits user titles to 200 characters.
  (let* ((name (string-trim-right (concat "[rewined] " title)))
         (marked (substring name 0 (min 200 (length name)))))
    (omnigent-sessions--mutate-subtree
     id
     (lambda (session done)
       ;; The fork still uses the worktree.  Never request cleanup.
       (if (not (equal session id))
           (omnigent-sessions--write-archive session t done)
         (omnigent-sessions--row-write
          id `((title . ,marked) (archived . t))
          (lambda (receive)
            (omnigent-transport--request
             id
             "PATCH"
             (omnigent-transport--session-path id)
             receive
             `(("title" . ,marked) ("archived" . t))))
          (lambda (status body projects _current)
            (funcall done status body projects)))))
     (lambda (status body)
       (setq omnigent-sessions--rewinding
             (delete id omnigent-sessions--rewinding))
       (if (omnigent-transport-success-p status)
           (when (buffer-live-p source)
             (with-current-buffer source
               (let ((inhibit-read-only t))
                 (delete-region
                  omnigent-conversation--prompt-start (point-max)))
               (kill-buffer source)))
         (omnigent-session-render)
         (message "%s"
                  (omnigent-transport-error-message
                   "Archive original session tree" status body)))
       (omnigent-session-refresh))
     nil t)))

(defun omnigent--conversation-rewind-result
    (source window id title status body)
  "Use rewind response STATUS and BODY for ID to replace SOURCE in WINDOW.
The server copies TITLE to the fork."
  (when (buffer-live-p source)
    (with-current-buffer source
      (let ((target (and (listp body) (alist-get 'session_id body)))
            (prompt (and (listp body) (alist-get 'prompt body)))
            (attachments
             (and (listp body) (alist-get 'attachments body))))
        (if (and (not omnigent-conversation--invalid)
                 (omnigent-transport-success-p status)
                 (stringp target)
                 (not (string-empty-p target))
                 (not (equal id target))
                 (stringp prompt)
                 (or (null attachments) (vectorp attachments)))
            (progn
              (when (eq (alist-get 'attachments_incomplete body) t)
                (message
                 "Some rewind attachments could not be restored"))
              (omnigent--conversation-rewind-attachments
               target (append attachments nil)
               (lambda (blocks)
                 (when (buffer-live-p source)
                   (with-current-buffer source
                     (setq
                      omnigent--conversation-rewind-pending nil
                      omnigent-conversation--sending nil)
                     (unless omnigent-conversation--invalid
                       (omnigent--conversation-rewind-open
                        source
                        window
                        id
                        title
                        target
                        prompt
                        blocks)))))))
          (setq
           omnigent--conversation-rewind-pending nil
           omnigent-conversation--sending nil)
          (unless omnigent-conversation--invalid
            (message "%s"
                     (if (omnigent-transport-success-p status)
                         "Invalid rewind response"
                       (omnigent-transport-error-message
                        "Rewind" status body)))))))))

(defun omnigent--conversation-rewind-command (text)
  "Rewind to a selected Claude prompt when the server supports command TEXT."
  (omnigent--conversation-validate-command text t)
  (unless (omnigent--conversation-rewind-harness-p)
    (user-error "/rewind is available only in Claude sessions"))
  (when (omnigent-conversation--write-blocked-p)
    (user-error "This session is unavailable for writes"))
  (let ((source (current-buffer))
        (window (selected-window))
        (id omnigent-conversation-session-id))
    (setq
     omnigent--conversation-rewind-pending t
     omnigent-conversation--sending t)
    (message "Loading rewind prompts…")
    (condition-case err
        (omnigent-transport-request
         "GET" "/v1/info"
         (lambda (status body)
           (when (buffer-live-p source)
             (with-current-buffer source
               (condition-case failure
                   (if (and (not omnigent-conversation--invalid)
                            (omnigent-transport-success-p status)
                            (listp body)
                            (eq (alist-get 'session_rewind body) t))
                       (omnigent--conversation-rewind-request
                        source window id nil nil)
                     (setq
                      omnigent--conversation-rewind-pending nil
                      omnigent-conversation--sending nil)
                     (unless omnigent-conversation--invalid
                       (message
                        "%s"
                        (if (omnigent-transport-success-p status)
                            "This server does not support /rewind"
                          (omnigent-transport-error-message
                           "Check rewind support" status body)))))
                 (error
                  (setq
                   omnigent--conversation-rewind-pending nil
                   omnigent-conversation--sending nil)
                  (message "%s" (error-message-string failure))))))))
      (error
       (setq
        omnigent--conversation-rewind-pending nil
        omnigent-conversation--sending nil)
       (signal (car err) (cdr err))))))

(defun omnigent--conversation-compact-command (text)
  "Compact the session for command TEXT."
  (omnigent--conversation-validate-command text t)
  (omnigent--conversation-control "compact" text))

(defun omnigent--side-chat-send-question (question)
  "Put QUESTION in the side chat composer and send it when writable."
  (let ((inhibit-read-only t))
    (goto-char (point-max))
    (insert question))
  (letrec ((send
            (lambda ()
              (when (omnigent-conversation-ready-p)
                (remove-hook 'omnigent-conversation-change-hook send
                             t)
                (condition-case err
                    (omnigent--conversation-message question)
                  (error
                   (message "%s" (error-message-string err))))))))
    (add-hook 'omnigent-conversation-change-hook send t t)
    (funcall send)))

(defun omnigent--conversation-side-command (text)
  "Open a side chat for command TEXT and submit its optional question."
  (omnigent--conversation-validate-command text)
  (let ((source (current-buffer))
        (question (omnigent--conversation-command-arguments text)))
    (setq omnigent-conversation--sending t)
    (condition-case err
        (omnigent-conversation-side-chat
         (lambda (status body)
           (when (and (buffer-live-p source)
                      (not
                       (buffer-local-value
                        'omnigent-conversation--invalid source)))
             (with-current-buffer source
               (setq omnigent-conversation--sending nil)
               (when (omnigent-transport-success-p status)
                 (let ((inhibit-read-only t))
                   (omnigent--composer-clear text)))))
           (if (omnigent-transport-success-p status)
               (unless (string-empty-p question)
                 (with-current-buffer body
                   (omnigent--side-chat-send-question question)))
             (message "%s"
                      (omnigent-transport-error-message
                       "Open side chat" status body)))))
      ((error quit)
       (setq omnigent-conversation--sending nil)
       (signal (car err) (cdr err))))))

(defun omnigent--conversation-unsupported-command (text)
  "Report that the command in TEXT is not supported."
  (omnigent--conversation-validate-command text)
  (message "/%s is not supported"
           (omnigent--conversation-command-name text)))

(defun omnigent--conversation-skill-command (text)
  "Fetch the skill catalog before dispatching slash command TEXT."
  (let ((name (omnigent--conversation-command-name text))
        (args (omnigent--conversation-command-arguments text)))
    (setq omnigent-conversation--sending t)
    (condition-case err
        (omnigent-transport--request
         omnigent-conversation-session-id "GET"
         (concat
          "/v1/skills?session_id="
          (url-hexify-string omnigent-conversation-session-id))
         (apply-partially #'omnigent--conversation-skills-result
                          (current-buffer) text name args))
      ((error quit)
       (setq omnigent-conversation--sending nil)
       (signal (car err) (cdr err))))))

(defconst omnigent--conversation-message-handlers
  `(("model" . ,#'omnigent--conversation-model-command)
    ("effort" . ,#'omnigent--conversation-effort-command)
    ("new" . ,#'omnigent--conversation-new-command)
    ("clear" . ,#'omnigent--conversation-clear-command)
    ("rewind" . ,#'omnigent--conversation-rewind-command)
    ("compact" . ,#'omnigent--conversation-compact-command)
    ("context" . ,#'omnigent--conversation-unsupported-command)
    ("mcp" . ,#'omnigent--conversation-unsupported-command)
    ("permissions" . ,#'omnigent--conversation-unsupported-command)
    ("btw" . ,#'omnigent--conversation-side-command)
    ("side" . ,#'omnigent--conversation-side-command)
    ("help" . ,#'omnigent--conversation-unsupported-command)
    (goal . ,#'omnigent--conversation-goal-command)
    (slash . ,#'omnigent--conversation-skill-command)
    (t . ,#'omnigent--conversation-message))
  "Command names and handlers for conversation input, in dispatch order.")

(defun omnigent--conversation-dispatch (text)
  "Dispatch composer TEXT to the first matching input handler."
  (let* ((name (omnigent--conversation-command-name text))
         (handler
          (cl-find-if
           (lambda (entry)
             (let ((predicate (car entry)))
               (cond
                ((stringp predicate)
                 (equal predicate name))
                ((eq predicate 'goal)
                 (and (equal name "goal")
                      (or (omnigent--conversation-claude-goal-p)
                          (omnigent-conversation--goal-supported-p))))
                ((eq predicate 'slash)
                 name)
                (t
                 (eq predicate t)))))
           omnigent--conversation-message-handlers)))
    (funcall (cdr handler) text)))

(defun omnigent--conversation-resume-send ()
  "Submit the waiting prompt once reconnection is ready."
  (when (and omnigent-conversation--reconnecting-send
             (not omnigent-conversation--invalid)
             omnigent-conversation--connected
             (not omnigent-conversation--loading))
    (let ((submit omnigent-conversation--reconnecting-send))
      (setq omnigent-conversation--reconnecting-send nil)
      (omnigent-conversation--busy-update)
      (condition-case err
          (if (omnigent-conversation--session-restricted-p)
              (message
               "This session cannot accept the prompt. The draft is still in the composer.")
            (funcall submit))
        (error
         (message "%s" (error-message-string err)))))))

(defun omnigent--conversation-send-input (text paths prompt)
  "Send composer TEXT with attachment PATHS and attachment-free PROMPT."
  (let ((omnigent--conversation-submitted-draft (and paths text)))
    (if paths
        (let* ((harness
                (alist-get
                 'harness omnigent-conversation-header-data))
               (label
                (if (and (stringp harness)
                         (string-match-p "codex" harness))
                    "Attached file"
                  "Attached"))
               (workspace-paths (seq-filter #'stringp paths))
               (attachments (seq-remove #'stringp paths))
               (message-text
                (if workspace-paths
                    (concat
                     (mapconcat (lambda (path)
                                  (format "[%s: %s]" label path))
                                workspace-paths
                                "\n")
                     "\n\n" prompt)
                  prompt)))
          (if attachments
              (omnigent--conversation-message message-text
                                              nil
                                              attachments)
            (omnigent--conversation-message message-text)))
      (omnigent--conversation-dispatch text))))

(defun omnigent--conversation-queue-p (invert)
  "Return non-nil when a send should be queued.
INVERT selects the mode other than `omnigent-conversation-default-delivery'."
  (and (omnigent-conversation--turn-running-p)
       (not
        (eq
         (eq omnigent-conversation-default-delivery 'queue)
         (and invert t)))))

(defun omnigent--conversation-queue-steer-all ()
  "Mark every queued message before the hold to be steered now."
  (let ((count 0))
    (dolist (entry omnigent-conversation--queue)
      (unless (omnigent-conversation--queue-held entry)
        (setf (alist-get 'steer entry) t)
        (setq count (1+ count))))
    (when (zerop count)
      (user-error "No queued messages can be steered"))
    (omnigent--conversation-queue-drain)))

(defun omnigent--conversation-queue-next ()
  "Return the queued entry to send now, or nil."
  (or (seq-find
       (lambda (entry)
         (and (alist-get 'steer entry)
              (not (omnigent-conversation--queue-held entry))))
       omnigent-conversation--queue)
      (let ((head (car omnigent-conversation--queue)))
        (and head
             (not omnigent-conversation--queue-paused)
             (not omnigent-conversation--queue-awaiting-turn)
             (not (omnigent-conversation--turn-running-p))
             (not (omnigent-conversation--queue-held head))
             head))))

(defun omnigent--conversation-queue-turn-started ()
  "Stop waiting for a queued message's turn once one starts."
  (when (and omnigent-conversation--queue-awaiting-turn
             (or (member
                  omnigent-conversation--status
                  '("running" "waiting"))
                 omnigent-conversation--response-id))
    (cancel-timer omnigent-conversation--queue-awaiting-turn)
    (setq omnigent-conversation--queue-awaiting-turn nil)))

(defun omnigent--conversation-queue-wait-expired (buffer)
  "Resume the queue in BUFFER when a posted message started no turn."
  (when (buffer-live-p buffer)
    (with-current-buffer buffer
      (setq omnigent-conversation--queue-awaiting-turn nil)
      (omnigent--conversation-queue-drain))))

(defvar-local omnigent--conversation-queue-draining nil
  "Non-nil while the queue posts a message.")

(defun omnigent--conversation-queue-drain ()
  "Post the next queued message when the session can take it."
  (omnigent--conversation-queue-turn-started)
  (when-let* (((not omnigent--conversation-queue-draining))
              ((not omnigent-conversation--sending))
              ((not omnigent-conversation--reconnecting-send))
              ((not (omnigent-conversation--write-blocked-p)))
              (entry (omnigent--conversation-queue-next)))
    (let ((omnigent--conversation-queue-draining t)
          (omnigent--conversation-queue-entry entry))
      (setq omnigent-conversation--queue
            (delq entry omnigent-conversation--queue))
      (setf (alist-get 'steer entry) nil)
      (unless (omnigent-conversation--turn-running-p)
        (setq omnigent-conversation--queue-awaiting-turn
              (run-at-time
               5 nil #'omnigent--conversation-queue-wait-expired
               (current-buffer))))
      (condition-case err
          (omnigent--conversation-send-input
           (alist-get 'text entry)
           (alist-get 'paths entry)
           (alist-get 'prompt entry))
        (error
         (unless (memq entry omnigent-conversation--queue)
           (push entry omnigent-conversation--queue))
         (setq omnigent-conversation--queue-paused t)
         (message "Queued message not sent: %s"
                  (error-message-string err))))
      (omnigent-conversation--notify-input-change))))

(defun omnigent--conversation-queue-echo-help ()
  "Show the queued prompt shortcuts when point is on a queue entry."
  (when (get-text-property (point) 'omnigent-conversation-queue-entry)
    (let ((message-log-max nil))
      (message "%s" (get-text-property (point) 'help-echo)))))

(defun omnigent--conversation-queue-entry-at-point ()
  "Return the queued message at point or signal a user error."
  (or (get-text-property (point) 'omnigent-conversation-queue-entry)
      (user-error "No queued message at point")))

(defun omnigent-conversation-queue-delete ()
  "Delete the queued message at point."
  (interactive)
  (let ((entry (omnigent--conversation-queue-entry-at-point)))
    (when (eq (alist-get 'state entry) 'editing)
      (user-error "Finish editing this message first"))
    (setq omnigent-conversation--queue
          (delq entry omnigent-conversation--queue))
    (omnigent-conversation--notify-input-change)))

(defun omnigent-conversation-queue-steer ()
  "Steer the queued message at point into the running turn now."
  (interactive)
  (let ((entry (omnigent--conversation-queue-entry-at-point)))
    (when (omnigent-conversation--queue-held entry)
      (user-error
       "This message is held while a queued message is edited"))
    (setf (alist-get 'steer entry) t)
    (omnigent--conversation-queue-drain)))

(defun omnigent-conversation-queue-resume ()
  "Resume a queue paused by an interrupt or failure."
  (interactive)
  (omnigent--conversation-queue-entry-at-point)
  (setq omnigent-conversation--queue-paused nil)
  (omnigent-conversation--notify-input-change)
  (omnigent--conversation-queue-drain))

(defvar-local omnigent-queue-edit--source nil
  "Conversation buffer of the current queue edit buffer.")
(defvar-local omnigent-queue-edit--entry nil
  "Queued entry edited in the current queue edit buffer.")

(define-derived-mode omnigent-queue-edit-mode text-mode
  "Omnigent Queue"
  "Major mode for editing a queued message.
\\<omnigent-queue-edit-mode-map>\\[omnigent-queue-edit-commit] saves the edit and \\[omnigent-queue-edit-discard] discards it."
  (setq-local header-line-format
              (substitute-command-keys
               (concat
                "  \\[omnigent-queue-edit-commit] Save"
                "  \\[omnigent-queue-edit-discard] Discard"))))

(defun omnigent-conversation-queue-edit ()
  "Edit the queued message at point in a separate buffer.
The message and every message after it wait until the edit ends."
  (interactive)
  (let ((entry (omnigent--conversation-queue-entry-at-point))
        (source (current-buffer)))
    (when (seq-find
           (lambda (queued)
             (eq (alist-get 'state queued) 'editing))
           omnigent-conversation--queue)
      (user-error "Another queued message is being edited"))
    (setf (alist-get 'state entry) 'editing)
    (omnigent-conversation--notify-input-change)
    (let ((edit (generate-new-buffer "*omnigent-queued-message*")))
      (with-current-buffer edit
        (omnigent-queue-edit-mode)
        (omnigent--editor-setup-completion source)
        (insert
         (or (alist-get 'prompt entry) (alist-get 'text entry)))
        (when (alist-get 'paths entry)
          (omnigent--attachment-set (alist-get 'paths entry)))
        (goto-char (point-min))
        (setq
         omnigent-queue-edit--source source
         omnigent-queue-edit--entry entry)
        (add-hook 'kill-buffer-hook #'omnigent--queue-edit-release
                  nil
                  t))
      (pop-to-buffer edit))))

(defun omnigent--queue-edit-release ()
  "Release the hold of the queued message edited in this buffer."
  (let ((entry omnigent-queue-edit--entry)
        (source omnigent-queue-edit--source))
    (setq omnigent-queue-edit--entry nil)
    (when (and entry (buffer-live-p source))
      (with-current-buffer source
        (setf (alist-get 'state entry) 'queued)
        (omnigent-conversation--notify-input-change)
        (omnigent--conversation-queue-drain)))))

(defun omnigent--queue-edit-finish ()
  "Release the queued message and kill the edit buffer and its window."
  (let ((edit (current-buffer)))
    (omnigent--queue-edit-release)
    (when-let* ((window (get-buffer-window edit)))
      (quit-window t window))
    (when (buffer-live-p edit)
      (kill-buffer edit))))

(defun omnigent-queue-edit-commit ()
  "Save the edited text and attachments in their queued message.
Release the hold on the message."
  (interactive)
  (let* ((entry omnigent-queue-edit--entry)
         (text
          (buffer-substring-no-properties (point-min) (point-max)))
         (paths (omnigent--attachment-paths))
         (prompt
          (when paths
            (buffer-substring-no-properties
             (point-min) (car (omnigent--attachment-bounds))))))
    (when (string-blank-p text)
      (user-error "The message is empty"))
    (when entry
      (setf (alist-get 'text entry) text
            (alist-get 'paths entry) paths
            (alist-get 'prompt entry) prompt))
    (omnigent--queue-edit-finish)))

(defun omnigent-queue-edit-discard ()
  "Discard the edit and keep the queued message unchanged."
  (interactive)
  (omnigent--queue-edit-finish))

(defun omnigent--conversation-kill-query ()
  "Ask before killing a conversation with a draft or queued messages."
  (or noninteractive
      (not (derived-mode-p 'omnigent-conversation-mode))
      (not
       (or omnigent-conversation--queue
           (and omnigent-conversation--prompt-start
                (not
                 (string-blank-p
                  (buffer-substring-no-properties
                   omnigent-conversation--prompt-start
                   (point-max)))))))
      (y-or-n-p "Discard the draft and queued messages? ")))

(defun omnigent-conversation-next-prompt (count)
  "Move to the next speaker prompt, or COUNT prompts with a prefix.
A negative COUNT moves backward."
  (interactive "p")
  (let ((pos (point))
        (property 'omnigent-conversation-heading))
    (dotimes (_ (abs count))
      (if (< count 0)
          (progn
            (when (= pos (point-min))
              (user-error "No previous prompt"))
            (unless (get-text-property (1- pos) property)
              (setq pos
                    (previous-single-property-change pos property)))
            (unless pos
              (user-error "No previous prompt"))
            (setq pos
                  (previous-single-property-change pos property
                                                   nil
                                                   (point-min))))
        (when (get-text-property pos property)
          (setq pos (next-single-property-change pos property)))
        (setq pos
              (and pos (next-single-property-change pos property)))
        (unless pos
          (user-error "No next prompt"))))
    (goto-char pos)))

(defun omnigent-conversation-previous-prompt (count)
  "Move to the previous speaker prompt, or COUNT prompts with a prefix.
A negative COUNT moves forward."
  (interactive "p")
  (omnigent-conversation-next-prompt (- count)))

(defun omnigent-conversation-send (&optional invert)
  "Send the composer text after reconnecting the stream if needed.
During a running turn, steer or queue it as
`omnigent-conversation-default-delivery' says.  With a prefix argument
INVERT, use the other mode.  With a prefix argument and an empty
composer, steer every queued message that is not held."
  (interactive "P")
  (setq omnigent-conversation--queue-paused nil)
  (when (and invert
             omnigent-conversation--queue
             (string-blank-p
              (buffer-substring-no-properties
               omnigent-conversation--prompt-start (point-max))))
    (omnigent--conversation-queue-steer-all))
  (unless (and invert
               omnigent-conversation--queue
               (string-blank-p
                (buffer-substring-no-properties
                 omnigent-conversation--prompt-start (point-max))))
    (omnigent--conversation-send-composer invert)))

(defun omnigent--conversation-send-composer (invert)
  "Send or queue the composer text; INVERT the default delivery mode."
  (when (and omnigent-conversation--invalid
             (not omnigent-conversation--stream-disconnected))
    (user-error "This session is unavailable"))
  (when omnigent-conversation--reconnecting-send
    (user-error "Reconnecting to send a message"))
  (when omnigent-conversation--sending
    (user-error "A message is being sent"))
  (let* ((text
          (buffer-substring-no-properties
           omnigent-conversation--prompt-start (point-max)))
         (paths (omnigent--attachment-paths))
         (prompt
          (when paths
            (buffer-substring-no-properties
             omnigent-conversation--prompt-start
             (car (omnigent--attachment-bounds)))))
         (submit
          (apply-partially #'omnigent--conversation-send-input
                           text
                           paths
                           prompt)))
    (when (string-blank-p text)
      (user-error "The message is empty"))
    (cond
     ((omnigent--conversation-queue-p invert)
      (setq omnigent-conversation--queue
            (append
             omnigent-conversation--queue
             (list
              (list
               (cons 'state 'queued)
               (cons 'text text)
               (cons 'paths paths)
               (cons 'prompt prompt)
               (cons 'steer nil)))))
      (let ((inhibit-read-only t))
        (delete-region
         omnigent-conversation--prompt-start (point-max)))
      (omnigent-conversation--notify-input-change))
     ((and omnigent-conversation--loading
           (or omnigent-conversation--connected
               omnigent-conversation--stream))
      (setq omnigent-conversation--reconnecting-send submit)
      (omnigent-conversation--busy-update))
     (omnigent-conversation--connected
      (when (omnigent-conversation--session-restricted-p)
        (user-error "This session cannot accept prompts"))
      (funcall submit))
     (t
      (omnigent-conversation--close)
      (setq omnigent-conversation--reconnecting-send submit)
      (when omnigent-conversation--invalid
        (setq omnigent-conversation--invalid nil)
        (omnigent-conversation--begin-snapshot))
      (omnigent-conversation--busy-update)
      (condition-case err
          (omnigent--conversation-connect)
        ((error quit)
         (omnigent-conversation--connection-state 'disconnected)
         (signal (car err) (cdr err))))))))

(defun omnigent--conversation-select-setting (setting)
  "Fetch choices for SETTING and prompt in the current conversation."
  (let ((buffer (current-buffer))
        (generation omnigent-transport--generation))
    (message "Reading %s choices..." setting)
    (omnigent-transport-get-session
     omnigent-conversation-session-id
     (lambda (status body)
       (when (and (buffer-live-p buffer)
                  (= generation omnigent-transport--generation))
         (if (not (omnigent-transport-success-p status))
             (message "%s"
                      (omnigent-transport-error-message
                       "Read session settings" status body))
           (let ((choices
                  (condition-case err
                      (omnigent-conversation--setting-choices
                       setting body)
                    (error
                     (message "%s" (error-message-string err))
                     'invalid))))
             (cond
              ((eq choices 'invalid)
               nil)
              ((not choices)
               (message
                "No %s choices are available; refresh the session and try again"
                setting))
              (t
               (with-current-buffer buffer
                 (let ((choice
                        (condition-case nil
                            (completing-read (if (eq setting 'model)
                                                 "Model: "
                                               "Effort: ")
                                             choices
                                             nil t)
                          (quit
                           nil))))
                   (when choice
                     (unless (= generation
                                omnigent-transport--generation)
                       (user-error "Server changed during selection"))
                     (if (eq setting 'model)
                         (omnigent-conversation-set-model choice)
                       (omnigent-conversation-set-effort
                        choice))))))))))))))

(defun omnigent-conversation-set-model (&optional model)
  "Change the current session's MODEL asynchronously.
When MODEL is nil, fetch the session catalog and prompt with completion."
  (interactive)
  (unless (derived-mode-p 'omnigent-conversation-mode)
    (user-error "This is not an Omnigent conversation"))
  (when (omnigent-conversation--write-blocked-p)
    (user-error "This session is unavailable for writes"))
  (when (and model (string-blank-p model))
    (user-error "The model is empty"))
  (if (null model)
      (omnigent--conversation-select-setting 'model)
    (omnigent-transport-set-session-model
     omnigent-conversation-session-id model
     (lambda (status body)
       (if (omnigent-transport-success-p status)
           (message "Model change requested: %s" model)
         (message "%s"
                  (omnigent-transport-error-message
                   "Change model" status body)))))))

(defvar-local omnigent--effort-request-generation 0
  "Generation of the latest effort change request.")

(defun omnigent-conversation-set-effort (&optional effort)
  "Change the current session's reasoning EFFORT asynchronously.
When EFFORT is nil, prompt with the current model's supported levels."
  (interactive)
  (unless (derived-mode-p 'omnigent-conversation-mode)
    (user-error "This is not an Omnigent conversation"))
  (when (omnigent-conversation--write-blocked-p)
    (user-error "This session is unavailable for writes"))
  (when (and effort (string-blank-p effort))
    (user-error "The effort is empty"))
  (if (null effort)
      (omnigent--conversation-select-setting 'effort)
    (let ((buffer (current-buffer))
          (generation (cl-incf omnigent--effort-request-generation))
          (server-generation omnigent-transport--generation)
          (session-id omnigent-conversation-session-id))
      (omnigent-transport-set-session-effort
       session-id effort
       (lambda (status body)
         (if (not (omnigent-transport-success-p status))
             (message "%s"
                      (omnigent-transport-error-message
                       "Change effort" status body))
           (when (and (buffer-live-p buffer)
                      (= server-generation
                         omnigent-transport--generation))
             (with-current-buffer buffer
               (when (= generation
                        omnigent--effort-request-generation)
                 (let ((previous
                        (alist-get
                         'reasoning_effort
                         omnigent-conversation-header-data)))
                   (omnigent-transport-get-session
                    session-id
                    (lambda (fetch-status session)
                      (when (and (buffer-live-p buffer)
                                 (= server-generation
                                    omnigent-transport--generation))
                        (with-current-buffer buffer
                          (when
                              (and
                               (= generation
                                  omnigent--effort-request-generation)
                               (equal
                                previous
                                (alist-get
                                 'reasoning_effort
                                 omnigent-conversation-header-data)))
                            (if (omnigent-transport-success-p
                                 fetch-status)
                                (progn
                                  (setf
                                   (alist-get
                                    'reasoning_effort
                                    omnigent-conversation-header-data)
                                   (alist-get
                                    'reasoning_effort session))
                                  (run-hooks
                                   'omnigent-conversation-change-hook))
                              (message
                               "%s"
                               (omnigent-transport-error-message
                                "Read session settings"
                                fetch-status
                                session))))))))))))))))))

;; TODO: Get available permission and approval modes from the server
(defconst omnigent--conversation-permission-modes
  '(("claude-native"
     "permission_mode"
     "default"
     "acceptEdits"
     "plan"
     "auto")
    ("codex-native"
     "approval_mode"
     "ask-for-approval"
     "approve-for-me"
     "full-access"
     "read-only")
    ("devin-native"
     "permission_mode"
     "normal"
     "accept-edits"
     "smart"
     "dangerous"))
  "Session update field and live permission modes for each supported harness.")

(defun omnigent-conversation-set-permission (&optional mode)
  "Change the current session's permission MODE asynchronously.
When MODE is nil, prompt with the modes for the current agent."
  (interactive)
  (unless (derived-mode-p 'omnigent-conversation-mode)
    (user-error "This is not an Omnigent conversation"))
  (when (omnigent-conversation--write-blocked-p)
    (user-error "This session is unavailable for writes"))
  (let* ((harness
          (alist-get 'harness omnigent-conversation-header-data))
         (entry
          (assoc harness omnigent--conversation-permission-modes))
         (field (cadr entry))
         (choices (cddr entry))
         (generation omnigent-transport--generation))
    (unless choices
      (user-error
       "This agent does not support permission mode changes"))
    (unless mode
      (setq mode (completing-read "Permission mode: " choices nil t)))
    (unless (member mode choices)
      (user-error "Unsupported permission mode: %s" mode))
    (unless (= generation omnigent-transport--generation)
      (user-error "Server changed during selection"))
    (omnigent-transport-set-session-permission
     omnigent-conversation-session-id field mode
     (lambda (status body)
       (if (omnigent-transport-success-p status)
           (message "Permission change requested: %s" mode)
         (message "%s"
                  (omnigent-transport-error-message
                   "Change permission mode" status body)))))))

(defun omnigent-conversation-watch-cancel ()
  "Ask the agent to cancel the watcher at point after confirmation."
  (interactive)
  (let ((id (get-text-property (point) 'omnigent-watch-id)))
    (unless id
      (user-error "No watcher at point"))
    (when (y-or-n-p
           (format "Ask the agent to cancel %s in a new message? "
                   id))
      (unless (and (omnigent-conversation-ready-p)
                   (assoc id omnigent-conversation--watchers))
        (user-error "Watcher or session unavailable"))
      (omnigent--conversation-message
       (format
        "Call sys_watch_cancel with watch_id %s. Cancel only this watcher."
        id)
       t))))

(defun omnigent-conversation-interrupt ()
  "Interrupt the current session asynchronously."
  (interactive)
  (when (omnigent-conversation--write-blocked-p)
    (user-error "This session is unavailable for writes"))
  (omnigent-transport-post-session-event
   omnigent-conversation-session-id
   '(("type" . "interrupt"))
   #'omnigent-conversation--interrupted))

(defun omnigent--refresh-pr-links (id)
  "Replace any older list request for session ID after a PR change."
  (remhash id omnigent-session--pull-requests-pending)
  (omnigent-session--refresh-pull-requests id))

(defun omnigent--change-pr-link (id url attach)
  "Link URL to session ID when ATTACH is non-nil, otherwise unlink it."
  (omnigent-transport--request
   id
   (if attach
       "POST"
     "DELETE")
   (omnigent-transport--session-path
    id
    (if attach
        "/resources/github/prs"
      (concat "/pull-requests?url=" (url-hexify-string url))))
   (lambda (status body)
     (unless (omnigent-transport-success-p status)
       (message "%s. Refreshing links"
                (omnigent-transport-error-message
                 "Change PR link" status body)))
     (omnigent--refresh-pr-links id))
   (when attach
     `((url . ,url) (action . "attach")))))

(defun omnigent-session-link-pr ()
  "Link a PR by URL or workspace branch to the session at point."
  (interactive)
  (unless (eq (car (omnigent-session--row-key)) 'session)
    (user-error "No session at point"))
  (let* ((id (omnigent-session--session-id-at-point))
         (generation omnigent-transport--generation)
         (input (string-trim (read-string "PR URL or branch: "))))
    (when (string-empty-p input)
      (user-error "Enter a PR URL or branch"))
    (unless (= generation omnigent-transport--generation)
      (user-error "Server changed"))
    (if (string-match-p "^https?://" input)
        (omnigent--change-pr-link id input t)
      (omnigent-transport--request
       id
       "POST"
       (omnigent-workspace--rpc-path id "ListBranchPullRequests")
       (lambda (status body)
         (if (not (omnigent-transport-success-p status))
             (message "%s"
                      (omnigent-transport-error-message
                       "Find PRs" status body))
           (let ((urls
                  (mapcar
                   (lambda (pr) (alist-get 'url pr))
                   (alist-get 'data (alist-get 'payload body)))))
             (if (null urls)
                 (message "No PRs for %s" input)
               (let ((url
                      (completing-read (format
                                        "Link PR from %s to %s: "
                                        input id)
                                       urls
                                       nil t)))
                 (when (and (member url urls)
                            (= generation
                               omnigent-transport--generation))
                   (omnigent--change-pr-link id url t)))))))
       `((branch . ,input))))))

(defun omnigent-session-unlink-pr ()
  "Remove the PR link at point without closing the PR."
  (interactive)
  (let ((resource
         (get-text-property
          (line-beginning-position) 'omnigent-session-resource))
        (generation omnigent-transport--generation))
    (unless resource
      (user-error "No PR at point"))
    (when (and (y-or-n-p
                (format "Unlink %s from this session? "
                        (cdr resource)))
               (= generation omnigent-transport--generation))
      (omnigent--change-pr-link (car resource) (cdr resource) nil))))

(defun omnigent--pr-changes (url methods info)
  "Return changes allowed for URL by workspace METHODS and PR INFO."
  (let ((pr (alist-get 'pr info)))
    (when (and (equal url (alist-get 'url pr))
               (equal (alist-get 'provider info) "github")
               (not (eq (alist-get 'owner_only_changes info) t)))
      (pcase (upcase (or (alist-get 'state pr) ""))
        ("CLOSED"
         (when (seq-contains-p methods "SetPullRequestState")
           '(:reopen)))
        ("OPEN"
         (delq
          nil
          (list
           (and (seq-contains-p methods "SetPullRequestState") :close)
           (when (seq-contains-p methods "SetPullRequestDraft")
             (pcase (alist-get 'is_draft pr)
               ('t :ready)
               (:json-false :draft))))))))))

(defun omnigent--pr-read (row method callback)
  "Read workspace METHOD for PR ROW and pass its payload or nil to CALLBACK."
  (omnigent-transport--request
   (car row) "POST" (omnigent-workspace--rpc-path (car row) method)
   (lambda (status body)
     (funcall callback
              (and (omnigent-transport-success-p status)
                   (listp body)
                   (alist-get 'payload body))))
   `((prUrl . ,(cdr row)))))

(defun omnigent--pr-write (row method fields)
  "Send METHOD with FIELDS for PR ROW once and read back its state."
  (omnigent-transport--request
   (car row) "POST" (omnigent-workspace--rpc-path (car row) method)
   (lambda (status body)
     (unless (omnigent-transport-success-p status)
       (message "%s. Checking PR state"
                (omnigent-transport-error-message
                 method status body)))
     (when (member
            method '("EnqueuePullRequest" "DequeuePullRequest"))
       (omnigent--pr-read
        row "GetMergeQueue"
        (lambda (queue)
          (message "Merge queue for %s: %s"
                   (cdr row)
                   (pcase (alist-get 'queued queue)
                     ('t "queued")
                     (:json-false "not queued")
                     (_ "unknown"))))))
     (omnigent--pr-read
      row "GetPullRequest"
      (lambda (info)
        (unless info
          (message "Could not verify PR state for %s" (cdr row)))
        (omnigent--refresh-pr-links (car row)))))
   (cons (cons 'prUrl (cdr row)) fields)))

(defun omnigent--pr-change (row action generation)
  "Confirm ACTION on PR ROW before sending it on server GENERATION."
  (when (and (y-or-n-p
              (format "%s %s? "
                      (pcase action
                        (:close "Close")
                        (:reopen "Reopen")
                        (:draft "Convert to draft")
                        (:ready "Mark ready for review"))
                      (cdr row)))
             (= generation omnigent-transport--generation))
    (if (memq action '(:close :reopen))
        (omnigent--pr-write
         row "SetPullRequestState"
         `((state
            .
            ,(if (eq action :close)
                 "closed"
               "open"))))
      (omnigent--pr-write
       row "SetPullRequestDraft"
       `((draft
          .
          ,(if (eq action :draft)
               t
             :json-false)))))))

(defun omnigent--pr-check-action (row action callback)
  "Call CALLBACK with the supported route for ACTION on PR ROW, or nil."
  (omnigent-transport--request
   (car row)
   "POST"
   (omnigent-workspace--rpc-path (car row) "GetCapabilities")
   (lambda (status body)
     (let ((methods
            (and (omnigent-transport-success-p status)
                 (listp body)
                 (alist-get 'capabilities body))))
       (if (not (seq-contains-p methods "GetPullRequest"))
           (funcall callback nil)
         (omnigent--pr-read
          row "GetPullRequest"
          (lambda (info)
            (if (memq action '(:merge :dequeue :enqueue))
                (omnigent--pr-check-merge
                 row action methods info callback)
              (funcall callback
                       (and (memq
                             action
                             (omnigent--pr-changes
                              (cdr row) methods info))
                            action))))))))
   (make-hash-table :test 'equal)))

(transient-define-prefix
 omnigent--row-menu () "Choose an action for the current row."
 [:class
  transient-columns
  ["Actions"
   :class transient-column
   :if (lambda () (car (transient-scope)))
   :setup-children
   (lambda (_)
     (transient-parse-suffixes
      'omnigent--row-menu (car (transient-scope))))]
  ["PR lifecycle"
   :class transient-column
   :if (lambda () (cdr (transient-scope)))
   :setup-children
   (lambda (_)
     (transient-parse-suffixes
      'omnigent--row-menu (cdr (transient-scope))))]])

(defun omnigent--choose-row-action (row generation actions)
  "Choose from ACTIONS for ROW and server GENERATION."
  (unless actions
    (user-error "No actions for this row"))
  (let* ((buffer (current-buffer))
         (used nil)
         (keys
          (mapcar
           (lambda (entry)
             (let ((key
                    (pcase (cdr entry)
                      ((or 'omnigent-session-rename-project
                           'omnigent-rename-session)
                       ?r)
                      ((or 'omnigent-session-delete-project
                           'omnigent-session-delete-at-point)
                       ?k)
                      ((or 'omnigent-workspace-diff
                           'omnigent-session-pull-request-diff)
                       ?d)
                      ('omnigent-session-link-pr ?l)
                      ('omnigent-session-move-session ?m)
                      ('omnigent-session-move-to-host ?h)
                      ('omnigent-session-archive-at-point ?a)
                      ('omnigent-automation-from-session ?o)
                      ((or 'omnigent-session-pr-commit-diff
                           'omnigent-workspace-commit-diff)
                       ?D)
                      ('omnigent-session-unlink-pr ?u)
                      ('omnigent-session-pr-compare ?s)
                      ((or :merge :enqueue) ?m)
                      (:dequeue ?M)
                      (:close ?c)
                      (:reopen ?r)
                      (:draft ?t)
                      (:ready ?R))))
               (when (and key (not (memq key used)))
                 (push key used)
                 key)))
           actions))
         (index 0)
         ;; Reserve q for quitting and keep custom keys prefix-free.
         (letters
          (seq-remove
           (lambda (letter) (memq letter used))
           "abcdefghijklmnoprstuvwxyz"))
         (width 1))
    (while (> (cl-count nil keys) (expt (length letters) width))
      (cl-incf width))
    (let (commands
          changes)
      (dolist (entry actions)
        (let ((label (car entry))
              (command (cdr entry))
              (key (pop keys))
              (number index)
              fallback)
          (unless key
            (cl-incf index)
            (dotimes (_ width)
              (push
               (nth (% number (length letters)) letters) fallback)
              (setq number (/ number (length letters)))))
          (let
              ((suffix
                (list
                 (if key
                     (char-to-string key)
                   (mapconcat #'char-to-string fallback " "))
                 label
                 (lambda ()
                   "Run the selected action if the row is still current."
                   (interactive)
                   (unless (and (eq buffer (current-buffer))
                                (= generation
                                   omnigent-transport--generation)
                                (equal
                                 row (omnigent-session--row-key)))
                     (user-error "The selected row changed"))
                   (if (not (keywordp command))
                       (call-interactively command)
                     (omnigent--pr-check-action
                      row command
                      (lambda (route &optional head)
                        (when (and (buffer-live-p buffer)
                                   (= generation
                                      omnigent-transport--generation))
                          (with-current-buffer buffer
                            (when (equal
                                   row (omnigent-session--row-key))
                              (cond
                               ((not route)
                                (message
                                 "%s is unavailable for this PR"
                                 label))
                               (head
                                (omnigent--pr-merge
                                 row route head generation))
                               (t
                                (omnigent--pr-change
                                 row route generation)))))))))))))
            (if (keywordp command)
                (push suffix changes)
              (push suffix commands)))))
      (transient-setup
       'omnigent--row-menu nil nil
       :scope
       (cons (nreverse commands) (nreverse changes))))))

(defun omnigent--pr-merge-route (url head methods queue)
  "Select a supported merge action for URL and HEAD from METHODS and QUEUE."
  (when (and (stringp head)
             (not (string-empty-p head))
             (equal head (alist-get 'head_sha queue))
             (equal url (alist-get 'pr_url queue)))
    (pcase (cons (alist-get 'enabled queue) (alist-get 'queued queue))
      (`(t . t)
       (and (seq-contains-p methods "DequeuePullRequest") :dequeue))
      (`(t . :json-false)
       (and (seq-contains-p methods "EnqueuePullRequest") :enqueue))
      (`(:json-false . :json-false)
       (and (seq-contains-p methods "GetMergeOptions")
            (seq-contains-p methods "MergePullRequest")
            :merge)))))

(defun omnigent--pr-merge (row action head generation)
  "Confirm merge or queue ACTION for ROW at HEAD on server GENERATION."
  (let ((url (cdr row)))
    (if (eq action :merge)
        (omnigent--pr-read
         row "GetMergeOptions"
         (lambda (options)
           (let ((methods
                  (seq-filter
                   (lambda (method)
                     (member method '("merge" "squash" "rebase")))
                   (alist-get 'methods options))))
             (if (null methods)
                 (message "No merge methods available for %s" url)
               (let ((method
                      (completing-read "Merge method: " methods
                                       nil
                                       t)))
                 (when (and (member method methods)
                            (yes-or-no-p
                             (format "Merge %s at %s with %s? "
                                     url head method))
                            (= generation
                               omnigent-transport--generation))
                   (omnigent--pr-write
                    row "MergePullRequest"
                    `((mergeMethod . ,method)
                      (expectedHeadOid . ,head)))))))))
      (let ((enqueue (eq action :enqueue)))
        (when (and (yes-or-no-p
                    (format
                     (if enqueue
                         "Add %s at %s to the merge queue? "
                       "Remove %s at %s from the merge queue? ")
                     url head))
                   (= generation omnigent-transport--generation))
          (omnigent--pr-write
           row
           (if enqueue
               "EnqueuePullRequest"
             "DequeuePullRequest")
           (when enqueue
             `((expectedHeadOid . ,head)))))))))

(defun omnigent--pr-check-merge (row action methods info callback)
  "Check ACTION for ROW using METHODS and INFO, then pass the route to CALLBACK."
  (let* ((pr (alist-get 'pr info))
         (head (alist-get 'head_sha pr)))
    (if (not
         (and (equal (alist-get 'provider info) "github")
              (not (eq (alist-get 'owner_only_changes info) t))
              (eq
               (alist-get 'merging (alist-get 'capabilities info)) t)
              (equal (cdr row) (alist-get 'url pr))
              (equal (upcase (or (alist-get 'state pr) "")) "OPEN")
              (eq (alist-get 'is_draft pr) :json-false)
              (seq-contains-p methods "GetMergeQueue")))
        (funcall callback nil)
      (omnigent--pr-read
       row "GetMergeQueue"
       (lambda (queue)
         (let ((route
                (omnigent--pr-merge-route
                 (cdr row) head methods queue)))
           (funcall callback
                    (and (or (eq route action)
                             (and (eq action :merge)
                                  (eq route :enqueue)))
                         route)
                    head)))))))

(defun omnigent-session-pr-commit-diff ()
  "Show a selected commit from the PR at point."
  (interactive)
  (omnigent-session-pull-request-diff '(4)))

(defun omnigent-session-pr-compare ()
  "Compare a selected commit with the PR head at point."
  (interactive)
  (omnigent-session-pull-request-diff '(16)))

(defun omnigent-session-action-at-point ()
  "Choose an action for this conversation or the session list row at point."
  (interactive)
  (let* ((row (omnigent-session--row-key))
         (generation omnigent-transport--generation)
         (actions
          (pcase (car row)
            ('session omnigent-session-actions)
            ('project
             (and (stringp (cdr row))
                  omnigent-session-project-actions))
            ('nil nil)
            (_ omnigent-session-pr-actions))))
    (omnigent--choose-row-action row generation actions)))

(defun omnigent-session-open-at-point ()
  "Open the navigation button, session or linked PR at point."
  (interactive)
  (let* ((start (line-beginning-position))
         (command (get-text-property start 'omnigent-navigation))
         (resource
          (get-text-property start 'omnigent-session-resource)))
    (cond
     (command
      (call-interactively command))
     (resource
      (browse-url (cdr resource)))
     (t
      (let* ((id (omnigent-session--session-id-at-point))
             (session (and id (omnigent-sessions-row id))))
        (unless session
          (user-error "No session at point"))
        (let ((side-chat (alist-get 'omnigent-side-chat session)))
          (omnigent--open id
                          (or (alist-get 'title session)
                              (and side-chat "Side chat"))
                          side-chat)))))))

(defun omnigent-session--search-complete ()
  "Show completions for the session search input."
  (interactive)
  (completion-in-region
   (minibuffer-prompt-end) (point-max) minibuffer-completion-table
   minibuffer-completion-predicate))

;;;###autoload
(defun omnigent-session-search ()
  "Search loaded session titles and open the selected session.
Show the project and parent in completion annotations."
  (interactive)
  (let ((generation omnigent-transport--generation)
        (rows (make-hash-table :test 'equal))
        (choices (make-hash-table :test 'equal))
        (sessions (omnigent-sessions-visible)))
    (maphash
     (lambda (_ children)
       (setq sessions (append sessions children)))
     omnigent-sessions--children)
    (dolist (row sessions)
      (let ((id (alist-get 'id row)))
        (unless (gethash id rows)
          (puthash id row rows)
          (when (omnigent-sessions--archive-visible-p row)
            (let* ((title (or (alist-get 'title row) id))
                   (label title)
                   (number 1))
              (while (gethash label choices)
                (setq label
                      (format "%s [%d]" title (cl-incf number))))
              (puthash label row choices))))))
    (when (zerop (hash-table-count choices))
      (user-error "No loaded sessions to search"))
    (let* ((annotate
            (lambda (label)
              (let* ((row (gethash label choices))
                     (parent-id (alist-get 'parent_session_id row))
                     (parent (gethash parent-id rows))
                     (project-id
                      (or (alist-get 'project_id row)
                          (alist-get 'project_id parent)))
                     (project
                      (seq-find
                       (lambda (item)
                         (equal project-id (alist-get 'id item)))
                       (or omnigent-sessions--project-catalog
                           omnigent-sessions-projects)))
                     (context
                      (delq
                       nil
                       (list
                        (or (alist-get 'name project) project-id)
                        (or (alist-get 'title parent) parent-id)))))
                (when context
                  (concat "  " (string-join context " › "))))))
           (choice
            (minibuffer-with-setup-hook
                (lambda ()
                  (setq-local completion-styles '(substring basic))
                  (when (eq omnigent-completion-frontend 'corfu)
                    (require 'omnigent-corfu)
                    (omnigent-corfu-setup)
                    (use-local-map
                     (make-composed-keymap omnigent-session-search-map
                                           (current-local-map)))))
              (completing-read "Search loaded sessions: "
                               (lambda (input predicate action)
                                 (if (eq action 'metadata)
                                     `(metadata
                                       (category . omnigent-session)
                                       (annotation-function
                                        . ,annotate))
                                   (complete-with-action
                                    action choices input predicate)))
                               nil t)))
           (row (gethash choice choices)))
      (unless (= generation omnigent-transport--generation)
        (user-error "Server changed during selection"))
      (when row
        (omnigent--open (alist-get 'id row)
                        (alist-get 'title row))))))

(defun omnigent-session--project-heading ()
  "Return the position of the project heading for the current line."
  (save-excursion
    (beginning-of-line)
    (when (omnigent-session--session-id-at-point)
      (while (and (not (bobp))
                  (not (omnigent-session--project-at-point)))
        (forward-line -1)))
    (when (omnigent-session--project-at-point)
      (point))))

(defun omnigent-session-toggle-tree ()
  "Fold or unfold the project or session branch at point."
  (interactive)
  (let ((project (omnigent-session--project-at-point))
        (id (omnigent-session--session-id-at-point)))
    (cond
     (project
      (setq omnigent-session--folded-projects
            (if (member project omnigent-session--folded-projects)
                (delete project omnigent-session--folded-projects)
              (cons project omnigent-session--folded-projects)))
      (omnigent-session-render))
     (id
      (let ((branch (omnigent-session--session-branch-p id))
            (side-chat
             (alist-get
              'omnigent-side-chat (omnigent-sessions-row id))))
        (cond
         ((and branch (member id omnigent-session--expanded-sessions))
          (setq omnigent-session--expanded-sessions
                (delete id omnigent-session--expanded-sessions)))
         (t
          (when (or branch
                    (and omnigent-sessions-updates (not side-chat)))
            (cl-pushnew
             id
             omnigent-session--expanded-sessions
             :test #'equal))
          (when (and omnigent-sessions-updates (not side-chat))
            (omnigent-sessions--refresh-side-chats id))))
        (when branch
          (omnigent-session-render)))))))

(defalias
  'omnigent-session-toggle-project #'omnigent-session-toggle-tree)

(defun omnigent--read-project (prompt projects &optional unassign)
  "Read a project from PROJECTS with PROMPT.
When UNASSIGN is non-nil, offer to remove the project assignment."
  (let* ((generation omnigent-transport--generation)
         (choices
          (mapcar
           (lambda (row) (cons (alist-get 'name row) row)) projects))
         (choices
          (if unassign
              (cons '("[Unassigned]" . unassigned) choices)
            choices))
         (choice (completing-read prompt choices nil t)))
    (when (= generation omnigent-transport--generation)
      (cdr (assoc choice choices)))))

(defun omnigent-session-find-project ()
  "Find a server project and load its sessions in the session list."
  (interactive)
  (unless (derived-mode-p 'omnigent-session-mode)
    (user-error "Open the Omnigent session list first"))
  (let ((buffer (current-buffer)))
    (omnigent-sessions-read-projects
     (lambda (projects)
       (when (buffer-live-p buffer)
         (when-let* ((project
                      (omnigent--read-project
                       "Find project: " projects))
                     (id (alist-get 'id project)))
           (with-current-buffer buffer
             (setq omnigent-session--folded-projects
                   (delete id omnigent-session--folded-projects))
             (omnigent-sessions-show-project project)
             (omnigent-sessions-fetch-project
              id
              (or
               (car (gethash id omnigent-sessions--project-lists))
               (max 1 (min 1000 omnigent-transport-session-limit))))
             (omnigent-session-render)
             (goto-char (point-min))
             (while (and (not (eobp))
                         (not
                          (equal
                           id (omnigent-session--project-at-point))))
               (forward-line 1)))))))))

(defvar-local omnigent-session--undo-history nil
  "Undo actions for moves and archive changes in this session list.")

(defvar-local omnigent-session--redo-history nil
  "Redo actions for moves and archive changes in this session list.")

(defvar-local omnigent-session--undo-generation nil
  "Server generation for this session list's undo and redo history.")

(defvar-local omnigent-session--action-pending nil
  "Non-nil while a move, archive change, undo, or redo is pending.")

(defun omnigent-session--check-action ()
  "Reset undo state after a server change and check for a pending action."
  (unless (eql
           omnigent-session--undo-generation
           omnigent-transport--generation)
    (setq
     omnigent-session--undo-generation omnigent-transport--generation
     omnigent-session--undo-history nil
     omnigent-session--redo-history nil
     omnigent-session--action-pending nil))
  (when omnigent-session--action-pending
    (user-error "Wait for the current session change to finish")))

(defun omnigent-session--run-action
    (action request &optional direction)
  "Run REQUEST for ACTION and process its result in the session list.
For a new change, a successful REQUEST supplies an undo and redo pair.
When DIRECTION is undo or redo, move the entry between history lists."
  (omnigent-session--check-action)
  (let ((buffer (current-buffer))
        (generation omnigent-transport--generation)
        dispatched)
    (setq omnigent-session--action-pending t)
    (unwind-protect
        (progn
          (funcall
           request
           (lambda (status body)
             (when (and (buffer-live-p buffer)
                        (= generation omnigent-transport--generation))
               (with-current-buffer buffer
                 (setq omnigent-session--action-pending nil)
                 (if (omnigent-transport-success-p status)
                     (pcase direction
                       ('undo
                        (push (pop
                               omnigent-session--undo-history)
                              omnigent-session--redo-history)
                        (message
                         "Session change undone. Press C-r to redo"))
                       ('redo
                        (push (pop
                               omnigent-session--redo-history)
                              omnigent-session--undo-history)
                        (message
                         "Session change redone. Press u to undo"))
                       (_
                        (when body
                          (push body omnigent-session--undo-history)
                          (setq omnigent-session--redo-history nil)
                          (message "%s complete. Press u to undo"
                                   action))))
                   (message "%s"
                            (omnigent-transport-error-message
                             action status body)))))))
          (setq dispatched t))
      (unless dispatched
        (when (buffer-live-p buffer)
          (with-current-buffer buffer
            (setq omnigent-session--action-pending nil)))))))

(defun omnigent-session-undo-action ()
  "Undo the latest move or archive change in this session list."
  (interactive)
  (unless (derived-mode-p 'omnigent-session-mode)
    (user-error "Open the Omnigent session list first"))
  (omnigent-session--check-action)
  (unless omnigent-session--undo-history
    (user-error "No session change to undo"))
  (omnigent-session--run-action
   "Undo session change" (caar omnigent-session--undo-history)
   'undo))

(defun omnigent-session-redo-action ()
  "Redo the latest undone move or archive change in this session list."
  (interactive)
  (unless (derived-mode-p 'omnigent-session-mode)
    (user-error "Open the Omnigent session list first"))
  (omnigent-session--check-action)
  (unless omnigent-session--redo-history
    (user-error "No session change to redo"))
  (omnigent-session--run-action
   "Redo session change" (cdar omnigent-session--redo-history)
   'redo))

(defun omnigent-session-move-session ()
  "Move the session at point to a server project."
  (interactive)
  (omnigent-session--check-action)
  (let ((id (omnigent-session--session-id-at-point))
        (buffer (current-buffer)))
    (unless id
      (user-error "No session at point"))
    (omnigent-sessions-read-projects
     (lambda (projects)
       (when-let* (((buffer-live-p buffer))
                   (destination
                    (omnigent--read-project
                     "Move session to: " projects
                     t))
                   ((buffer-live-p buffer)))
         (with-current-buffer buffer
           (let ((project
                  (if (eq destination 'unassigned)
                      ""
                    (alist-get 'id destination))))
             (omnigent-session--run-action
              "Move session"
              (lambda (done)
                (omnigent-transport-get-session
                 id
                 (lambda (status body)
                   (let ((previous
                          (and (listp body)
                               (alist-get 'project_id body))))
                     (cond
                      ((not (omnigent-transport-success-p status))
                       (funcall done status body))
                      ((not
                        (and (listp body)
                             (equal id (alist-get 'id body))
                             (or (null previous) (stringp previous))))
                       (funcall done nil "Invalid session project"))
                      ((equal project (or previous ""))
                       (funcall done status nil))
                      (t
                       (omnigent-sessions-move
                        id project
                        (lambda (status body)
                          (funcall done
                                   status
                                   (if (omnigent-transport-success-p
                                        status)
                                       (cons
                                        (apply-partially
                                         #'omnigent-sessions-move
                                         id (or previous ""))
                                        (apply-partially
                                         #'omnigent-sessions-move
                                         id project))
                                     body))))))))))))))))))

(define-derived-mode omnigent-session-mode special-mode
  "Omnigent Sessions"
  "Major mode for the Omnigent session list."
  (setq default-directory (expand-file-name "~/" "/"))
  (setq-local truncate-lines t))

;;;###autoload
(defun omnigent-session-list ()
  "Show or hide the Omnigent session list in a left side window."
  (interactive)
  (let ((buffer (get-buffer-create "*omnigent-sessions*")))
    (with-current-buffer buffer
      (unless (derived-mode-p 'omnigent-session-mode)
        (omnigent-session-mode)))
    (omnigent-session-render)
    (if-let* ((window (get-buffer-window buffer)))
        (delete-window window)
      (display-buffer-in-side-window
       buffer
       (append
        '((side . left) (slot . -1))
        (when omnigent-side-window-width
          `((window-width . ,omnigent-side-window-width)))))
      (omnigent-session--refresh-resources))))

(defun omnigent-session--adjust-project-limit (amount)
  "Change the fetch limit for the project at point by AMOUNT."
  (let* ((heading (omnigent-session--project-heading))
         (key
          (and heading
               (get-text-property
                heading 'omnigent-session-project))))
    (unless key
      (user-error "No project at point"))
    (unless (or (eq key 'unassigned)
                (cl-find
                 key
                 omnigent-sessions-projects
                 :key (lambda (row) (alist-get 'id row))
                 :test #'equal))
      (user-error "Project is unavailable"))
    (let* ((current
            (or (car
                 (gethash key omnigent-sessions--project-lists))
                (cl-count
                 key
                 (omnigent-sessions-visible)
                 :key #'omnigent-sessions-project-key
                 :test #'equal)))
           (limit (max 0 (min 1000 (+ current amount)))))
      (unless (= current limit)
        (omnigent-sessions-fetch-project key limit))
      (message "Project session limit: %d" limit))))

(defun omnigent-session-increase-session-limit (amount)
  "Increase the current project's fetch limit by AMOUNT."
  (interactive "p")
  (omnigent-session--adjust-project-limit amount))

(defun omnigent-session-decrease-session-limit (amount)
  "Decrease the current project's fetch limit by AMOUNT."
  (interactive "p")
  (omnigent-session--adjust-project-limit (- amount)))

(defun omnigent--read-archived-session ()
  "Read an archived session using server matches in one completion session.
Start with the most recent archived sessions; typed input searches the server."
  (let ((generation omnigent-transport--generation)
        (choices (make-hash-table :test 'equal))
        labels
        query
        timer
        revision
        choice)
    (cl-labels
     ((receive
       (buffer rows)
       (with-current-buffer buffer
         (seq-doseq (row rows)
           (let* ((snippet (alist-get 'search_snippet row))
                  (label
                   (format "%s [%s]%s"
                           (or (alist-get 'title row) "Untitled")
                           (alist-get 'id row)
                           (if (stringp snippet)
                               (concat
                                "  "
                                (string-clean-whitespace snippet))
                             ""))))
             (puthash label row choices)
             (push label labels)))
         (omnigent--path-minibuffer-refresh nil)))
      (update
       ()
       (let ((input
              (string-trim (minibuffer-contents-no-properties))))
         (unless (equal input query)
           (when timer
             (cancel-timer timer))
           (clrhash choices)
           (setq
            labels nil
            query input
            revision (list input))
           (let ((buffer (current-buffer))
                 (token revision))
             (setq timer
                   (run-at-time
                    (if (string-empty-p input)
                        0
                      0.3)
                    nil #'omnigent-sessions-search-archived
                    input
                    (lambda ()
                      (and
                       (eq token revision)
                       (buffer-live-p buffer)
                       (= generation omnigent-transport--generation)))
                    (lambda (rows) (receive buffer rows)))))))))
     (unwind-protect
         (setq choice
               (minibuffer-with-setup-hook (lambda ()
                                             (omnigent--path-setup)
                                             (add-hook
                                              'post-command-hook
                                              #'update
                                              nil
                                              t)
                                             (update))
                 (completing-read
                  "Archived title or message: "
                  (lambda (string pred action)
                    (omnigent--path-candidates
                     (reverse labels) string pred action))
                  nil t)))
       (setq revision nil)
       (when timer
         (cancel-timer timer))))
    (unless (= generation omnigent-transport--generation)
      (user-error "Server changed during archive search"))
    (gethash choice choices)))

;;;###autoload
(defun omnigent-session-search-archived ()
  "Pick a recent archived session or search archived titles and messages.
Confirm recovery, then open the chat."
  (interactive)
  (when-let* ((row (omnigent--read-archived-session))
              (id (alist-get 'id row)))
    (let ((title (or (alist-get 'title row) id))
          (generation omnigent-transport--generation))
      (when (and (y-or-n-p (format "Unarchive and open %s? " title))
                 (= generation omnigent-transport--generation))
        (omnigent-sessions--write-archive
         id nil
         (lambda (status body _projects)
           (if (omnigent-transport-success-p status)
               (progn
                 (omnigent-session-refresh)
                 (omnigent--open id title))
             (message "%s"
                      (omnigent-transport-error-message
                       "Unarchive session" status body)))))))))

(defun omnigent--github-repository-url (url)
  "Return the HTTPS GitHub repository URL for URL, or nil."
  (when
      (string-match
       "\\`\\(?:https://\\|ssh://git@\\|git@\\)github\\.com[:/]\\([[:alnum:]_.-]+/[[:alnum:]_.-]+\\)/?\\'"
       url)
    (concat
     "https://github.com/"
     (string-remove-suffix ".git" (match-string 1 url)))))

(defun omnigent--read-project-repository (repos)
  "Choose from recent server REPOS and project repositories or enter a URL."
  (let* ((recent
          (mapcar
           (lambda (repo) (alist-get 'full_name repo))
           (seq-take repos 20)))
         (projects
          (seq-keep
           (lambda (project)
             (when-let* ((config (alist-get 'config project))
                         (url
                          (alist-get
                           'url (alist-get 'repository config)))
                         ((stringp url))
                         (github
                          (omnigent--github-repository-url url)))
               (string-remove-prefix "https://github.com/" github)))
           omnigent-sessions-projects))
         (repositories
          (cl-remove-duplicates
           (append recent projects)
           :key #'downcase
           :test #'equal
           :from-end t))
         (table
          (lambda (string predicate action)
            (if (eq action 'metadata)
                '(metadata
                  (display-sort-function . identity)
                  (cycle-sort-function . identity))
              (complete-with-action
               action repositories string predicate))))
         (input
          (string-trim
           (completing-read "GitHub repository or URL: " table))))
    (or (when (member input repositories)
          (concat "https://github.com/" input))
        (omnigent--github-repository-url input)
        (user-error "No GitHub repository URL found for %s" input))))

(defun omnigent-session-create-project (&optional no-repository)
  "Create a server project with a GitHub repository.
With a prefix argument NO-REPOSITORY, create a project without a repository."
  (interactive "P")
  (let ((generation omnigent-transport--generation))
    (cl-labels
     ((create
       (repository)
       (let ((name (string-trim (read-string "New project name: "))))
         (when (string-empty-p name)
           (user-error "Project name is empty"))
         (unless (= generation omnigent-transport--generation)
           (user-error "Server changed during project creation"))
         (omnigent-sessions-create-project name repository))))
     (if no-repository
         (create nil)
       (omnigent-transport-request
        "GET" "/v1/connections/github/repos"
        (lambda (status catalog)
          (when (= generation omnigent-transport--generation)
            (create
             (omnigent--read-project-repository
              (when (and (omnigent-transport-success-p status)
                         (eq (alist-get 'connected catalog) t))
                (alist-get 'repos catalog)))))))))))

(defun omnigent-session-rename-project ()
  "Rename the project heading at point in the session buffer."
  (interactive)
  (unless (derived-mode-p 'omnigent-session-mode)
    (user-error "Use this command in the session buffer"))
  (let* ((id (omnigent-session--project-at-point))
         (project
          (cl-find
           id
           omnigent-sessions-projects
           :key (lambda (row) (alist-get 'id row))
           :test #'equal))
         (generation omnigent-transport--generation))
    (unless (and (stringp id) project)
      (user-error "No server project at point"))
    (let* ((name (alist-get 'name project))
           (new-name
            (string-trim (read-string "Project name: " name))))
      (when (string-empty-p new-name)
        (user-error "Project name is empty"))
      (unless (= generation omnigent-transport--generation)
        (user-error "Server changed during project rename"))
      (unless (equal name new-name)
        (omnigent-transport-request
         "PATCH" (concat "/v1/projects/" (url-hexify-string id))
         (lambda (status body)
           (if (omnigent-transport-success-p status)
               (progn
                 (setf (alist-get 'name project) new-name)
                 (omnigent-sessions-invalidate-projects)
                 (run-hooks 'omnigent-sessions-change-hook))
             (omnigent-sessions--error "Rename project" status body)))
         `(("name" . ,new-name)))))))

(defun omnigent-session-rename-at-point ()
  "Rename the project or session at point in the session buffer."
  (interactive)
  (unless (derived-mode-p 'omnigent-session-mode)
    (user-error "Use this command in the session buffer"))
  (call-interactively
   (if (omnigent-session--project-at-point)
       #'omnigent-session-rename-project
     #'omnigent-rename-session)))

(defun omnigent-session-delete-project ()
  "Delete the project heading at point after confirmation."
  (interactive)
  (let ((id (omnigent-session--project-at-point))
        (generation omnigent-transport--generation))
    (unless (stringp id)
      (user-error "No server project at point"))
    (let ((name
           (alist-get
            'name
            (cl-find
             id
             omnigent-sessions-projects
             :key (lambda (row) (alist-get 'id row))
             :test #'equal))))
      (when
          (y-or-n-p
           (format
            "Archive and unassign all sessions, then delete project %s? "
            (or name id)))
        (unless (= generation omnigent-transport--generation)
          (user-error "Server changed during project deletion"))
        (omnigent-sessions-delete-project id)))))

(defun omnigent-session-delete-at-point ()
  "Delete the project or session at point."
  (interactive)
  (call-interactively
   (if (omnigent-session--project-at-point)
       #'omnigent-session-delete-project
     #'omnigent-delete)))

(defun omnigent-session-archive-at-point ()
  "Toggle archive on the session at point."
  (interactive)
  (when (omnigent-session--project-at-point)
    (user-error "The server does not support archiving projects"))
  (omnigent-archive))

(defun omnigent-archive ()
  "Toggle the selected session's archived state without deleting its history."
  (interactive)
  (pcase-let* ((`(,id . ,title) (omnigent--action-target t))
               (warning (omnigent--cleanup-warning id))
               (buffer (current-buffer))
               (session (omnigent-sessions-row id))
               (next-id
                (when (and (derived-mode-p 'omnigent-session-mode)
                           (not (eq (alist-get 'archived session) t)))
                  (save-excursion
                    (while (get-text-property
                            (line-beginning-position)
                            'omnigent-session-resource)
                      (forward-line -1))
                    (forward-line 1)
                    (or (get-text-property
                         (point) 'omnigent-session-id)
                        (progn
                          (forward-line -2)
                          (get-text-property
                           (point) 'omnigent-session-id)))))))
    (when (or (null warning)
              (eq (alist-get 'archived session) t)
              (y-or-n-p
               (concat
                warning (format "Archive session %s? " title))))
      (if (derived-mode-p 'omnigent-session-mode)
          (omnigent-session--run-action
           "Toggle archive"
           (lambda (done)
             (omnigent-sessions-toggle-archive
              id
              (lambda (status body)
                (when (and next-id
                           (omnigent-transport-success-p status)
                           (buffer-live-p buffer))
                  (with-current-buffer buffer
                    (when (equal
                           id (omnigent-session--session-id-at-point))
                      (goto-char (point-min))
                      (while
                          (and
                           (not (eobp))
                           (not
                            (equal
                             next-id
                             (omnigent-session--session-id-at-point))))
                        (forward-line 1))
                      (when (eobp)
                        (goto-char (point-min))))))
                (funcall done
                         status
                         (if (omnigent-transport-success-p status)
                             (cons
                              (apply-partially
                               #'omnigent-sessions-restore-archive
                               body)
                              (apply-partially
                               #'omnigent-sessions-restore-archive
                               (mapcar
                                (lambda (entry)
                                  (cons
                                   (car entry)
                                   (if (eq (cdr entry) t)
                                       :json-false t)))
                                body)))
                           body)))
              t)))
        (omnigent-sessions-toggle-archive
         id
         (lambda (status body)
           (omnigent--action-result
            "Toggle archive" title status body)))))))

(defun omnigent-rename-session ()
  "Change the title of the current session or the session at point."
  (interactive)
  (pcase-let* ((`(,id . ,title) (omnigent--action-target))
               (new-title (read-string "Session title: " title)))
    (unless (equal title new-title)
      (omnigent-sessions-rename
       id new-title
       (lambda (status body)
         (omnigent--action-result "Rename" title status body))))))

(defun omnigent-generate-session-title ()
  "Generate a title for the current session or the session at point.
Use a private side chat on the source runner to read the conversation."
  (interactive)
  (pcase-let ((`(,id . ,title) (omnigent--action-target)))
    (message "Generating title...")
    (omnigent-side-chat-ask
     id
     "Write a session title based on the recent conversation before this request. Make the title as short as possible. Return only the title on one line, without quotes or markup. Do not use tools."
     (apply-partially #'omnigent--apply-generated-session-title
                      id title))))

(defun omnigent--apply-generated-session-title (id title status body)
  "Apply BODY to session ID, currently TITLE, if STATUS indicates success."
  (let ((new-title
         (and (omnigent-transport-success-p status)
              (string-trim body))))
    (cond
     ((not new-title)
      (omnigent--action-result
       "Generate title for" title status body))
     ((or (string-empty-p new-title)
          (string-match-p "[[:cntrl:]]" new-title))
      (omnigent--action-result
       "Generate title for"
       title
       nil
       "The side chat did not return a single-line title"))
     (t
      (omnigent-sessions-rename
       id new-title
       (lambda (patch-status patch-body)
         (when (and (omnigent-transport-success-p patch-status)
                    (equal (current-message) "Generating title..."))
           (message nil))
         (omnigent--action-result
          "Rename" title patch-status patch-body)))))))

(defun omnigent-side-chat-ask (id question callback &optional on-send)
  "Ask QUESTION in a private fork of ID without opening a buffer.
Call CALLBACK with (STATUS BODY).  On success BODY is the final assistant
message text.  On failure BODY contains diagnostics.  Call ON-SEND, if
non-nil, immediately before posting the question."
  (omnigent-sessions-side-chat
   id
   (lambda (status body)
     (if (omnigent-transport-success-p status)
         (omnigent--side-chat-ask
          (alist-get 'id body) question callback on-send)
       (funcall callback status body)))))

(defun omnigent--side-chat-ask (child question callback on-send)
  "Post QUESTION to private fork CHILD and report its answer to CALLBACK.
Call ON-SEND, if non-nil, when the fork is ready to submit the question."
  (let (stream
        timer
        connected
        snapshot
        sandbox-stage
        sent
        response-id
        answer
        finished)
    (cl-labels
     ((finish
       (status body) "Close the stream and report the result once."
       (unless finished
         (setq finished t)
         (when timer
           (cancel-timer timer))
         (when stream
           (omnigent-transport-stop-session-stream stream))
         (funcall callback status body)))
      (send
       () "Send the question once the fork can accept a message."
       (when (and (not sent)
                  (not finished)
                  (omnigent-transport--session-write-ready-p
                   connected snapshot nil
                   (and sandbox-stage
                        (not (equal sandbox-stage "ready")))))
         (setq sent t)
         (condition-case err
             (progn
               (when on-send
                 (funcall on-send))
               (omnigent-transport-post-session-event
                child
                (omnigent-transport--user-message-event question)
                (lambda (status body)
                  (unless (omnigent-transport-success-p status)
                    (finish status body)))))
           (error
            (finish nil (error-message-string err))))))
      (event
       (name data)
       "Track sandbox readiness and collect the matching assistant answer."
       (when (and (equal name "session.sandbox_status")
                  (stringp (alist-get 'stage data)))
         (setq sandbox-stage (alist-get 'stage data))
         (send))
       (when (and sent (not finished))
         (let* ((status (alist-get 'status data))
                (response (alist-get 'response data))
                (event-id
                 (or (alist-get 'response_id data)
                     (alist-get 'id response)))
                (item
                 (omnigent-transport--output-item
                  (alist-get 'item data))))
           (cond
            ((or (and (equal name "session.status")
                      (equal status "running"))
                 (and (not response-id)
                      (member
                       name
                       '("response.created" "response.in_progress"))))
             (let ((id
                    (omnigent-transport--starting-response-id data)))
               (when (and id (not (equal id response-id)))
                 (setq
                  response-id id
                  answer nil))))
            ((and (equal name "response.output_item.done")
                  response-id
                  (equal
                   response-id
                   (or (alist-get 'response_id item)
                       event-id
                       response-id))
                  (equal (alist-get 'type item) "message")
                  (equal (alist-get 'role item) "assistant"))
             (setq answer (omnigent-conversation--text item)))
            ((and response-id (equal event-id response-id))
             (cond
              ((or (and (equal name "session.status")
                        (equal status "idle"))
                   (and (equal name "response.completed")
                        (not
                         (seq-empty-p (alist-get 'output response)))))
               (if (and answer (not (string-blank-p answer)))
                   (finish 200 answer)
                 (finish
                  nil "The side chat did not return an answer")))
              ((or (and (equal name "session.status")
                        (equal status "failed"))
                   (member
                    name
                    '("response.failed"
                      "response.incomplete"
                      "response.cancelled")))
               (finish
                nil
                (or (alist-get 'error data)
                    "The side chat turn failed"))))))))))
     (condition-case err
         (progn
           (setq stream
                 (omnigent-transport-start-session-stream
                  child #'event
                  (lambda (status body)
                    (cond
                     ((not (omnigent-transport-success-p status))
                      (finish status body))
                     ((equal (alist-get 'permission_level body) 1)
                      (finish nil "The side chat is read-only"))
                     (t
                      (let ((stage
                             (alist-get
                              'stage
                              (alist-get 'sandbox_status body))))
                        (setq
                         snapshot t
                         sandbox-stage (or sandbox-stage stage))
                        (send)))))
                  (lambda (error) (finish nil error)) nil
                  (lambda (state)
                    (pcase state
                      ('connected
                       (setq connected t)
                       (send))
                      ('disconnected
                       (finish nil "The side chat disconnected"))))
                  t))
           (if finished
               (omnigent-transport-stop-session-stream stream)
             (setq timer
                   (run-at-time 120 nil #'finish
                                nil
                                "The side chat timed out"))))
       (error
        (finish nil (error-message-string err)))))))

(defun omnigent-delete ()
  "Delete the selected session and its descendants after confirmation."
  (interactive)
  (pcase-let* ((`(,id . ,title) (omnigent--action-target t))
               (warning (omnigent--cleanup-warning id)))
    (when
        (y-or-n-p
         (concat
          warning
          (format
           (concat
            "Permanently delete session %s, all child sessions, "
            "and their managed worktrees and local Git branches? "
            "You may lose uncommitted changes and unmerged commits. ")
           title)))
      (omnigent-sessions-delete
       id
       (apply-partially #'omnigent--action-result "Delete" title)))))

(defun omnigent-session-diff-at-point (commit)
  "Show the workspace or PR diff at point.
Use one prefix argument COMMIT to view one commit.
On a PR row, use a double prefix to compare a selected base commit to
the PR head."
  (interactive "P")
  (cond
   ((get-text-property
     (line-beginning-position) 'omnigent-session-resource)
    (omnigent-session-pull-request-diff commit))
   (commit
    (omnigent-workspace-commit-diff))
   (t
    (omnigent-workspace-diff))))

(defun omnigent-session-pull-request-diff (&optional commit)
  "Show the linked PR diff at point.
With prefix COMMIT, show a selected commit.  With a double prefix,
compare a selected commit to the PR head."
  (interactive "P")
  (omnigent-diff--pull-request commit))

(defun omnigent-diff-add-comment (&optional begin end)
  "Comment on lines from BEGIN to END, or save the draft.
Interactively, comment on the active region or the line at point.
Append workspace comments directly to the session chat draft."
  (interactive (unless omnigent-diff--editor
                 (if (use-region-p)
                     (list (region-beginning) (region-end))
                   (list
                    (line-beginning-position) (line-end-position)))))
  (if omnigent-diff--editor
      (omnigent-diff--submit-comment)
    (pcase-let* ((`(,file . ,anchor) (omnigent-diff--range begin end))
                 (source (current-buffer)))
      (if (null omnigent-diff--revision)
          (let* ((label
                  (omnigent-diff--label
                   `((path . ,file) (anchor_metadata . ,anchor))))
                 (body
                  (string-trim
                   (read-string (format "Comment on %s: " label)))))
            (when (string-empty-p body)
              (user-error "The comment is empty"))
            (with-current-buffer (omnigent-conversation-open
                                  omnigent--workspace-id)
              (goto-char
               (or (car (omnigent--attachment-bounds)) (point-max)))
              (unless (or (bolp)
                          (= (point)
                             omnigent-conversation--prompt-start))
                (insert "\n"))
              (insert label ": " body "\n")))
        (omnigent-diff--review-supported
         (lambda ()
           (when (buffer-live-p source)
             (with-current-buffer source
               (unless omnigent-diff--editor
                 (omnigent-diff--edit-comment file anchor))))))))))

(defun omnigent-diff-edit-comment ()
  "Edit the saved PR review comment at point."
  (interactive)
  (let* ((overlay (omnigent-diff--comment-at-point))
         (comment (overlay-get overlay 'review-comment)))
    (omnigent-diff--review-supported
     (lambda ()
       (when-let* ((source (overlay-buffer overlay)))
         (with-current-buffer source
           (unless (or omnigent-diff--editor
                       (overlay-get overlay 'pending))
             (omnigent-diff--edit-comment
              (alist-get 'path comment)
              (alist-get 'anchor_metadata comment))
             (overlay-put omnigent-diff--editor 'original overlay)
             (with-current-buffer (overlay-get
                                   omnigent-diff--editor 'draft)
               (insert (alist-get 'body comment))))))))))

(defun omnigent-diff-delete-comment ()
  "Delete the saved PR review comment at point after confirmation."
  (interactive)
  (let ((overlay (omnigent-diff--comment-at-point)))
    (when (yes-or-no-p
           (format "Delete comment %S? "
                   (alist-get
                    'body (overlay-get overlay 'review-comment))))
      (omnigent-diff--change-comment
       overlay nil
       (lambda (_result error)
         (message "%s" (or error "Deleted PR comment")))))))

(defun omnigent-diff-cancel-comment ()
  "Discard the current review draft."
  (interactive)
  (unless omnigent-diff--editor
    (user-error "There is no PR comment draft"))
  (when (overlay-get omnigent-diff--editor 'pending)
    (user-error "The comment is being saved"))
  (omnigent-diff--close-editor))

(defun omnigent-diff-attach-comments ()
  "Attach all saved PR comments to this session's chat draft."
  (interactive)
  (unless omnigent-diff--revision
    (user-error "Open the full PR diff to attach comments"))
  (let ((id omnigent--workspace-id)
        (url (car omnigent-diff--revision)))
    (omnigent-diff--review-supported
     (lambda ()
       (omnigent-diff--list-comments
        id url
        (lambda (comments)
          (if (null comments)
              (message "There are no saved PR comments")
            (with-current-buffer (omnigent-conversation-open id)
              (omnigent--composer-attach-review id comments)))))))))

(defun omnigent--composer-attach-review (id comments)
  "Insert review COMMENTS for ID in the current draft before file attachments."
  (goto-char (or (car (omnigent--attachment-bounds)) (point-max)))
  (when (string-blank-p
         (buffer-substring-no-properties
          omnigent-conversation--prompt-start (point)))
    (insert "Please address these local review comments:\n"))
  (dolist (comment comments)
    (let* ((review comment)
           (snapshot (omnigent-diff--snapshot comment))
           (draft
            (buffer-substring-no-properties
             omnigent-conversation--prompt-start (point)))
           (start (point)))
      (unless (string-search snapshot draft)
        (unless (bolp)
          (insert "\n"))
        (unless (= (point) omnigent-conversation--prompt-start)
          (insert "\n"))
        (setq start (point))
        (insert snapshot)
        (make-text-button start (point)
                          'action
                          (lambda (_button)
                            (omnigent-diff--visit id review))
                          'follow-link
                          t
                          'help-echo
                          (alist-get 'body comment)
                          'display
                          (concat
                           (omnigent-diff--label comment)
                           "\n"
                           (string-trim (alist-get 'body comment)))
                          'rear-nonsticky
                          t)
        (insert "\n")))))

(defun omnigent-workspace--session-at-point ()
  "Return the conversation's session ID or the session ID at point."
  (or (if (derived-mode-p 'omnigent-conversation-mode)
          omnigent-conversation-session-id
        (omnigent-session--session-id-at-point))
      (user-error "No session at point")))

(defun omnigent--workspace-search-result (sink status body)
  "Show matches or report an error from STATUS and BODY using SINK."
  (let* ((matches (and (listp body) (alist-get 'matches body)))
         (warning (and (listp body) (alist-get 'warning body))))
    (cond
     ((not (omnigent-transport-success-p status))
      (message "%s"
               (omnigent-transport-error-message
                "Search workspace" status body)))
     ((and (listp body) (alist-get 'error body))
      (message "%s"
               (omnigent-transport-error-message
                "Search workspace" nil body)))
     ((not (vectorp matches))
      (message "Search workspace: invalid search response"))
     (t
      (let (candidates)
        (seq-doseq (match matches)
          (when (listp match)
            (let ((path (alist-get 'path match))
                  (line (alist-get 'line match))
                  (text (alist-get 'text match)))
              (when (and (stringp path)
                         (integerp line)
                         (> line 0)
                         (stringp text))
                (push (propertize (format "%s:%d: %s" path line text)
                                  'omnigent-match
                                  (cons path line))
                      candidates)))))
        (when candidates
          (funcall sink (nreverse candidates)))
        (cond
         ((and (stringp warning) (not (string-empty-p warning)))
          (message "Search workspace: %s" warning))
         ((eq (alist-get 'truncated body) t)
          (message
           "Search workspace: partial results. Refine the query."))
         ((not candidates)
          (message "Search workspace: no matches"))))))))

(defun omnigent--workspace-search-source (session-id sink)
  "Return a Consult source that sends SESSION-ID search results to SINK."
  (let ((generation omnigent-transport--generation)
        (revision 0)
        query
        timer)
    (lambda (action)
      (pcase action
        ((pred stringp)
         (unless (equal action query)
           (setq query action)
           (cl-incf revision)
           (when timer
             (cancel-timer timer))
           (funcall sink 'flush)
           (setq timer
                 (when (and (not (string-blank-p action))
                            (<= (length action) 4096))
                   (let ((request-revision revision))
                     (run-at-time
                      0.25 nil
                      (lambda ()
                        (when (= generation
                                 omnigent-transport--generation)
                          (omnigent-workspace-search
                           session-id action
                           (lambda (status body)
                             (when (and
                                    (= revision request-revision)
                                    (=
                                     generation
                                     omnigent-transport--generation))
                               (omnigent--workspace-search-result
                                sink status body))))))))))
           (when (> (length action) 4096)
             (message
              "Search workspace: query exceeds 4096 characters"))))
        ((or 'cancel 'destroy)
         (cl-incf revision)
         (setq query nil)
         (when timer
           (cancel-timer timer))
         (setq timer nil)
         (funcall sink action))
        (_ (funcall sink action))))))

;;;###autoload
(defun omnigent-workspace-search-content (&optional session-id)
  "Search file contents in SESSION-ID and open a match in an editable copy.
Use the current conversation or session row when SESSION-ID is nil.
Consult updates the candidates as the server returns matches for the input."
  (interactive)
  (unless (require 'consult nil t)
    (user-error "Install Consult to search workspace contents"))
  (let* ((id (or session-id (omnigent-workspace--session-at-point)))
         (generation omnigent-transport--generation)
         (consult-async-split-style 'none)
         (choice
          (consult--read
           (lambda (sink) (omnigent--workspace-search-source id sink))
           :prompt "Workspace text: "
           :require-match t
           :sort nil
           :lookup #'consult--lookup-member))
         (match
          (and choice (get-text-property 0 'omnigent-match choice))))
    (unless (= generation omnigent-transport--generation)
      (user-error "Server changed during workspace search"))
    (when match
      (omnigent--workspace-open-file id (car match) (cdr match)))))

(defun omnigent--path-minibuffer-refresh (_status)
  "Refresh the active file picker after a response."
  (when (eq
         (active-minibuffer-window)
         (get-buffer-window (current-buffer)))
    (cond
     ((and (bound-and-true-p vertico--input)
           (fboundp 'vertico--exhibit))
      (setq vertico--input nil)
      (vertico--exhibit))
     ((get-buffer-window "*Completions*")
      (minibuffer-completion-help)))))

(defun omnigent--choose-path (id paths)
  "Prompt for a file in ID with initial PATHS and update matches as input changes."
  (let* ((generation omnigent-transport--generation)
         (choice
          (minibuffer-with-setup-hook
              (lambda ()
                (omnigent--path-setup)
                (setq
                 omnigent--path-query (cons generation "")
                 omnigent--path-results paths)
                (add-hook 'post-command-hook
                          (lambda ()
                            (omnigent--path-update
                             id
                             (minibuffer-contents-no-properties)
                             #'omnigent--path-minibuffer-refresh))
                          nil t)
                (add-hook 'minibuffer-exit-hook
                          (lambda ()
                            (setq omnigent--path-revision nil)
                            (when omnigent--path-timer
                              (cancel-timer omnigent--path-timer)))
                          nil t))
            (completing-read
             "Workspace file: "
             (lambda (string pred action)
               (omnigent--path-candidates
                omnigent--path-results string pred action))
             nil t))))
    (unless (= generation omnigent-transport--generation)
      (user-error "Server changed during workspace search"))
    (unless (string-empty-p choice)
      (omnigent--workspace-open-file id choice))))

;;;###autoload
(defun omnigent-workspace-find-file (&optional session-id)
  "Browse SESSION-ID's workspace and open an editable copy of a file.
With no SESSION-ID, use the conversation, session row, or preview at point.
Type a fuzzy query or a directory prefix and query.
Browse one directory at a time on older hosts."
  (interactive)
  (let ((preview omnigent--workspace-file-source))
    (when (and (not session-id)
               preview
               (/= (car preview) omnigent-transport--generation))
      (user-error
       "Workspace preview belongs to a previous connection"))
    (let ((id
           (or session-id
               (nth 1 preview)
               (omnigent-workspace--session-at-point)))
          (source (current-buffer)))
      (message "Finding workspace files…")
      (omnigent--file-search
       id ""
       (lambda (status body)
         (when (buffer-live-p source)
           (with-current-buffer source
             (cond
              ((eq status 'unsupported)
               (omnigent--workspace-read-filename id ""))
              ((omnigent-transport-success-p status)
               (omnigent--choose-path id body))
              (t
               (message "%s"
                        (omnigent-transport-error-message
                         "Find files" status body)))))))))))

(defun omnigent--workspace-read-filename (session-id directory)
  "Prompt for a file in DIRECTORY of SESSION-ID after retrieving its entries."
  (let ((source (current-buffer))
        (generation omnigent-transport--generation))
    (message "Loading workspace directory /%s…" directory)
    (omnigent-workspace-list-directory
     session-id directory
     (lambda (status entries)
       (when (and (buffer-live-p source)
                  (= generation omnigent-transport--generation))
         (if (not (omnigent-transport-success-p status))
             (message "%s"
                      (omnigent-transport-error-message
                       (format "List workspace directory /%s"
                               directory)
                       status entries))
           (with-current-buffer source
             (omnigent--workspace-choose-file
              session-id directory entries))))))))

(defun omnigent--workspace-choose-file (session-id directory entries)
  "Select a file or directory from ENTRIES in DIRECTORY of SESSION-ID."
  (let* ((generation omnigent-transport--generation)
         (prefix
          (if (string-empty-p directory)
              ""
            (file-name-as-directory directory)))
         (names
          (mapcar
           (lambda (entry)
             (let ((name (alist-get 'name entry)))
               (if (equal (alist-get 'type entry) "directory")
                   (file-name-as-directory name)
                 name)))
           entries))
         (choice
          (condition-case nil
              (completing-read
               (format "Workspace file /%s: " prefix)
               (if (string-empty-p prefix)
                   names
                 (cons "../" names)))
            (quit
             ""))))
    (cond
     ((string-empty-p choice)
      nil)
     ((/= generation omnigent-transport--generation)
      (message "Server changed during workspace file selection"))
     ((and (equal choice "../") (not (string-empty-p prefix)))
      (omnigent--workspace-read-filename
       session-id
       (directory-file-name (or (file-name-directory directory) ""))))
     (t
      (omnigent-workspace--check-path choice)
      (let ((path (concat prefix choice)))
        (if (directory-name-p choice)
            (omnigent--workspace-read-filename
             session-id (directory-file-name path))
          (omnigent--workspace-open-file session-id path)))))))

(defun omnigent--workspace-review-repository (id callback)
  "Call CALLBACK with a nested worktree path or nil for session ID."
  (let* ((row
          (or (omnigent-sessions-row id)
              (and (equal id omnigent-conversation-session-id)
                   omnigent-conversation--workspace-context)))
         (host (alist-get 'host_id row))
         (root (alist-get 'workspace row))
         (source (current-buffer))
         (generation omnigent-transport--generation))
    (if (not (and host (stringp root) (string-prefix-p "/" root)))
        (funcall callback nil)
      (omnigent-transport-request
       "GET" (omnigent--create-worktrees-path host root)
       (lambda (status body)
         (when (and (buffer-live-p source)
                    (= generation omnigent-transport--generation))
           (let ((prefix (file-name-as-directory root))
                 paths)
             (when (omnigent-transport-success-p status)
               (mapc
                (lambda (entry)
                  (when-let* ((path (alist-get 'path entry))
                              ((string-prefix-p prefix path))
                              (relative
                               (substring path (length prefix)))
                              ((omnigent-workspace--repository-p
                                relative)))
                    (push relative paths)))
                (alist-get 'data body)))
             (condition-case nil
                 (let ((choice
                        (when paths
                          (completing-read
                           "Repository: " (cons "." (nreverse paths))
                           nil t nil nil "."))))
                   (when (and (buffer-live-p source)
                              (= generation
                                 omnigent-transport--generation))
                     (with-current-buffer source
                       (funcall callback
                                (unless (equal choice ".")
                                  choice)))))
               (quit
                nil)))))))))

(defun omnigent-workspace-diff ()
  "Show the workspace patch for the current session."
  (interactive)
  (omnigent-workspace-show-diff
   (omnigent-workspace--session-at-point)))

(defun omnigent-workspace-commit-diff (&optional choose-base)
  "Select a branch commit in the session's workspace and show its diff.
List the commits beyond the default branch, then fetch the commit's
patch from the host without a local checkout.
With prefix CHOOSE-BASE, select a base commit or accept the parent."
  (interactive "P")
  (let ((id (omnigent-workspace--session-at-point)))
    (omnigent--workspace-review-repository
     id
     (lambda (repository)
       (omnigent-diff--workspace-commit id choose-base repository)))))

(defun omnigent-workspace-show-diff (id)
  "Fetch and display the workspace diff for session ID."
  (interactive (list (omnigent-workspace--session-at-point)))
  (omnigent--workspace-review-repository
   id (lambda (repository) (omnigent-diff--workspace id repository))))

(defun omnigent--workflow-start ()
  "Return the start of the workflow name being completed."
  (when (and (assoc "/workflow" omnigent--conversation-command-skills)
             (markerp omnigent-conversation--prompt-start))
    (let ((start
           (marker-position omnigent-conversation--prompt-start)))
      (when (and start
                 (>= (point) (+ start 10))
                 (equal
                  "/workflow "
                  (buffer-substring-no-properties start (+ start 10)))
                 (not (eq (char-after (+ start 10)) ?\")))
        (+ start 10)))))

(defun omnigent--workflow-capf ()
  "Complete a saved workflow name in the composer."
  (when-let* ((start (omnigent--workflow-start))
              ((equal
                (car omnigent-workflow--cache)
                (omnigent-workflow--account)))
              (items (cdr omnigent-workflow--cache)))
    (let ((choices
           (mapcar
            (lambda (item)
              (let ((name (alist-get 'name item)))
                (cons
                 (if (omnigent-workflow--viewer-p item)
                     (format "%s (%s, %s)"
                             name
                             (alist-get 'owner_display_name item)
                             (alist-get 'id item))
                   name)
                 item)))
            items)))
      (list
       start (point) (mapcar #'car choices)
       :company-prefix-length t
       :annotation-function
       (lambda (name)
         (concat
          "  "
          (string-join (split-string
                        (or (alist-get
                             'description
                             (cdr (assoc name choices)))
                            ""))
                       " ")))
       :exit-function
       (lambda (name status)
         (when-let* ((item (cdr (assoc name choices)))
                     ((memq status '(finished sole exact)))
                     ((equal
                       name
                       (buffer-substring-no-properties
                        start (point)))))
           (delete-region start (point))
           (insert (prin1-to-string (alist-get 'name item)))
           (when (omnigent-workflow--viewer-p item)
             (insert (format " (ID %s)" (alist-get 'id item))))
           (insert " ")))
       :exclusive 'no))))

(defun omnigent--workflow-trigger ()
  "Fetch saved names once when the user types the skill separator."
  (when (and (eq last-command-event ?\s)
             (equal (point) (omnigent--workflow-start))
             (not omnigent-workflow--busy))
    (omnigent-workflow--load
     (lambda (items)
       (when (and items
                  (eq
                   (current-buffer) (window-buffer (selected-window)))
                  (equal (point) (omnigent--workflow-start)))
         (if (and (bound-and-true-p corfu-mode)
                  (fboundp 'corfu--auto-complete-deferred))
             (corfu--auto-complete-deferred)
           (completion-help-at-point)))))))

(define-derived-mode omnigent-workflow-list-mode tabulated-list-mode
  "Omnigent Workflows"
  "List owned and shared workflows.  Press ? for actions."
  (setq tabulated-list-format
        [("Name" 32 t)
         ("Steps" 7 t)
         ("Role" 8 t)
         ("Owner" 20 t)
         ("Updated" 17 t)])
  (tabulated-list-init-header))

(define-derived-mode omnigent-workflow-detail-mode special-mode
  "Omnigent Workflow"
  "Inspect workflow steps and previous runs."
  (setq-local outline-regexp "^[▼▶] ")
  (setq-local outline-level (lambda () 1))
  (outline-minor-mode 1)
  (setq omnigent-workflow--highlight
        (make-overlay (point-min) (point-min)))
  (overlay-put
   omnigent-workflow--highlight 'face 'omnigent-session-current)
  (add-hook 'post-command-hook #'omnigent-workflow--highlight nil t)
  (add-hook
   'kill-buffer-query-functions #'omnigent-workflow--discard-p
   nil t))

(defun omnigent-workflow-toggle ()
  "Fold or unfold the section containing point."
  (interactive)
  (outline-back-to-heading)
  (save-excursion (outline-toggle-children))
  (with-silent-modifications
    (subst-char-in-region
     (point) (1+ (point)) (char-after)
     (if (invisible-p (line-end-position)) ?▶ ?▼))))

(define-derived-mode omnigent-edit-mode markdown-mode "Omnigent Draft"
  "Parent mode for automation, workflow and memory drafts.")

(defun omnigent-editor-save ()
  "Save the current draft."
  (interactive nil omnigent-edit-mode)
  (call-interactively omnigent-editor--save))

(defun omnigent-editor-cancel ()
  "Close the current draft without saving."
  (interactive nil omnigent-edit-mode)
  (call-interactively omnigent-editor--cancel))

(defun omnigent-editor-settings ()
  "Open settings for the current draft."
  (interactive nil omnigent-edit-mode)
  (call-interactively omnigent-editor--settings))

(define-derived-mode omnigent-workflow-edit-mode omnigent-edit-mode
  "Omnigent Workflow Draft"
  "Edit the introduction or a single step."
  (omnigent-editor-setup
   "workflow"
   #'omnigent-workflow--summary-text
   (lambda () omnigent-workflow--busy)
   #'omnigent-workflow-save
   #'omnigent-workflow-cancel
   #'omnigent-workflow-settings
   (lambda () (omnigent-workflow--viewer-p omnigent-workflow--source))))

;;;###autoload
(defun omnigent-workflows ()
  "Browse owned and shared workflows on the current server."
  (interactive)
  (let ((owner (omnigent-workflow--account)))
    (pop-to-buffer
     (get-buffer-create
      (format "*Omnigent Workflows: %s*" omnigent-server-url)))
    (unless (equal owner omnigent-workflow--owner)
      (omnigent-workflow-list-mode)
      (let ((inhibit-read-only t))
        (erase-buffer))
      (setq omnigent-workflow--owner owner))
    (omnigent-workflow-refresh)))

(defun omnigent-workflow-refresh ()
  "Refresh the current workflow or list."
  (interactive)
  (if omnigent-workflow--item
      (if (alist-get 'id omnigent-workflow--item)
          (omnigent-workflow--selected #'omnigent-workflow--render)
        (user-error "Save the introduction before refreshing"))
    (omnigent-workflow--load #'omnigent-workflow--rows)))

(defun omnigent-workflow-view ()
  "Inspect the selected workflow."
  (interactive)
  (omnigent-workflow--selected #'omnigent-workflow--show))

(defun omnigent-workflow-create ()
  "Open an empty workflow locally."
  (interactive)
  (omnigent-workflow--show '((steps . []))))

(defun omnigent-workflow-edit ()
  "Open the section at point, or follow a previous run."
  (interactive)
  (unless (derived-mode-p 'omnigent-workflow-detail-mode)
    (user-error "Open a workflow first"))
  (if (eq (omnigent-workflow--section) 'runs)
      (push-button)
    (omnigent-workflow--draft)))

(defun omnigent-workflow-add-step ()
  "Append a step or insert one after the current step."
  (interactive)
  (omnigent-workflow--draft 'after))

(defun omnigent-workflow-add-before ()
  "Insert a step before the current step."
  (interactive)
  (omnigent-workflow--draft 'before))

(defun omnigent-workflow-remove-step ()
  "Remove the selected step and its dependency references after confirmation."
  (interactive)
  (let* ((id (omnigent-workflow--section))
         (steps
          (append
           (copy-tree (alist-get 'steps omnigent-workflow--item)
                      t)
           nil))
         (step
          (cl-find
           id
           steps
           :key (lambda (s) (alist-get 'id s))
           :test #'equal)))
    (unless (and step (omnigent-workflow--owned-p))
      (user-error "Select a step you own"))
    (when (yes-or-no-p
           (format "Remove step %s? " (alist-get 'name step)))
      (setq steps (delq step steps))
      (dolist (other steps)
        (setf (alist-get 'depends_on other)
              (vconcat
               (remove
                id (append (alist-get 'depends_on other) nil)))))
      (omnigent-workflow--save
       (list (cons 'steps (vconcat steps))) 'intro))))

(defun omnigent-workflow-save ()
  "Save the current section and return to the workflow."
  (interactive)
  (omnigent-workflow--check-editor)
  (let ((text
         (buffer-substring-no-properties (point-min) (point-max))))
    (if omnigent-workflow--step
        (progn
          (setf (alist-get 'goal omnigent-workflow--step) text)
          (omnigent-workflow--save
           (list (cons 'steps (vconcat omnigent-workflow--steps)))
           (alist-get 'id omnigent-workflow--step)))
      (when (string-blank-p text)
        (user-error
         "Cannot save workflow: the server requires a nonempty description"))
      (unless omnigent-workflow--name
        (setq omnigent-workflow--name
              (read-string "Workflow name: ")))
      (when (string-blank-p omnigent-workflow--name)
        (user-error "Set a workflow name with C-c C-o"))
      (omnigent-workflow--save
       (list
        (cons 'name omnigent-workflow--name) (cons 'description text))
       'intro))))

(defun omnigent-workflow-cancel ()
  "Close the section without saving."
  (interactive)
  (unless omnigent-workflow--detail
    (user-error "No workflow draft"))
  (when omnigent-workflow--busy
    (user-error "Save in progress"))
  (omnigent-workflow--close))

(defun omnigent-workflow--check-editor ()
  "Require an editable workflow section."
  (unless (and omnigent-workflow--detail
               (not
                (omnigent-workflow--viewer-p
                 omnigent-workflow--source)))
    (user-error "Open a workflow section you own"))
  (barf-if-buffer-read-only))

(transient-define-prefix
 omnigent-workflow-settings
 ()
 "Edit the current workflow section."
 ["Settings"
  ("n" omnigent-workflow-name
   :description
   (lambda ()
     (format "Name (%s)"
             (if omnigent-workflow--step
                 (alist-get 'name omnigent-workflow--step)
               (or omnigent-workflow--name "Untitled")))))
  ("p" omnigent-workflow-step-position
   :if (lambda () omnigent-workflow--step)
   :description
   (lambda ()
     (format "Position (%d)"
             (1+ (cl-position
                  omnigent-workflow--step
                  omnigent-workflow--steps)))))
  ("d" omnigent-workflow-step-dependencies
   :if (lambda () omnigent-workflow--step)
   :description
   (lambda ()
     (format "Depends on (%s)"
             (string-join (append
                           (alist-get
                            'depends_on omnigent-workflow--step)
                           nil)
                          ", "))))
  ("C-c C-c" "Save" omnigent-workflow-save)
  ("C-c C-k" "Cancel" omnigent-workflow-cancel)]
 (interactive)
 (omnigent-workflow--check-editor)
 (transient-setup 'omnigent-workflow-settings))

(defun omnigent-workflow--changed ()
  "Refresh the summary and reopen settings after a change."
  (omnigent-editor-changed)
  (omnigent-workflow-settings))

(defun omnigent-workflow-name ()
  "Change the workflow or step name in the current draft."
  (interactive)
  (omnigent-workflow--check-editor)
  (if omnigent-workflow--step
      (setf (alist-get 'name omnigent-workflow--step)
            (read-string "Step name: "
                         (alist-get 'name omnigent-workflow--step)))
    (setq omnigent-workflow--name
          (read-string "Workflow name: " omnigent-workflow--name)))
  (omnigent-workflow--changed))

(defun omnigent-workflow--editable-step-p ()
  "Return non-nil on an owned workflow step."
  (and (stringp (omnigent-workflow--section))
       (omnigent-workflow--owned-p)))

(defun omnigent-workflow-move-step ()
  "Stage a new position for the current step."
  (interactive)
  (unless (omnigent-workflow--editable-step-p)
    (user-error "Select a step you own"))
  (omnigent-workflow--draft)
  (omnigent-workflow-step-position))

(defun omnigent-workflow-step-position ()
  "Move the draft step without changing its ID."
  (interactive)
  (omnigent-workflow--check-editor)
  (unless omnigent-workflow--step
    (user-error "Open a step draft"))
  (let ((position (read-number "New position (first is 1): ")))
    (unless (and (integerp position)
                 (<= 1 position (length omnigent-workflow--steps)))
      (user-error "Invalid step position"))
    (let ((others
           (delq omnigent-workflow--step omnigent-workflow--steps)))
      (setq omnigent-workflow--steps
            (append
             (seq-take others (1- position))
             (list omnigent-workflow--step)
             (nthcdr (1- position) others)))))
  (omnigent-workflow--changed))

(defun omnigent-workflow-step-dependencies ()
  "Choose dependencies for the draft step."
  (interactive)
  (omnigent-workflow--check-editor)
  (unless omnigent-workflow--step
    (user-error "Open a step draft"))
  (let ((ids
         (mapcar
          (lambda (step) (alist-get 'id step))
          omnigent-workflow--steps)))
    (setf (alist-get 'depends_on omnigent-workflow--step)
          (vconcat
           (completing-read-multiple
            "Depends on (IDs): "
            (remove (alist-get 'id omnigent-workflow--step) ids)
            nil
            t
            (string-join
             (append
              (alist-get 'depends_on omnigent-workflow--step) nil)
             ",")))))
  (omnigent-workflow--changed))

(defun omnigent-workflow-clone ()
  "Copy the definition under a new name."
  (interactive)
  (let ((name (read-string "New workflow name: ")))
    (omnigent-workflow--selected
     (lambda (item)
       (omnigent-workflow--request
        "POST" ""
        (lambda (_)
          (omnigent-workflow--refresh-list
           (or omnigent-workflow--list (current-buffer))))
        (list
         (cons 'name name)
         (assq 'description item)
         (assq 'steps item)))))))

(defun omnigent-workflow-delete ()
  "Delete a workflow after confirmation."
  (interactive)
  (unless (omnigent-workflow--owned-p)
    (user-error "Select a workflow you own"))
  (let* ((id (omnigent-workflow--id))
         (name
          (if omnigent-workflow--item
              (alist-get 'name omnigent-workflow--item)
            (aref (tabulated-list-get-entry) 0)))
         (list-buffer (or omnigent-workflow--list (current-buffer))))
    (when (yes-or-no-p (format "Delete workflow %s? " name))
      (omnigent-workflow--request
       "DELETE" (concat "/" id)
       (lambda (_)
         (when-let* ((detail
                      (get-buffer
                       (format "*Workflow %s: %s*"
                               omnigent-server-url
                               id))))
           (kill-buffer detail))
         (omnigent-workflow--refresh-list list-buffer))))))

(defun omnigent-workflow-run ()
  "Start the selected saved workflow in a new session."
  (interactive)
  (let ((instructions (read-string "Additional instructions: ")))
    (omnigent-workflow--selected
     (lambda (item)
       (if (length= (alist-get 'steps item) 0)
           (message "Add a step before running this workflow")
         (let ((fields (omnigent--create-default-fields)))
           (setf (alist-get 'routing fields) nil)
           (setq
            omnigent--create-draft
            (cons
             omnigent-transport--generation
             (append
              (omnigent-workflow--run-fields
               item instructions)
              fields))
            omnigent--create-draft-agent-overrides
            (cons
             omnigent--create-draft omnigent-session-agent-overrides))
           (omnigent--create-open-menu)))))))

(defun omnigent-workflow-share ()
  "Grant a user or group access to view, run and clone this workflow."
  (interactive)
  (let* ((path (omnigent-workflow--permissions-path))
         (name (alist-get 'name (omnigent-workflow--current)))
         (recipient (string-trim (read-string "User or group ID: "))))
    (when (string-empty-p recipient)
      (user-error "Enter a user or group ID"))
    (when (yes-or-no-p
           (format "Allow %s to view, run and clone %s? "
                   recipient
                   name))
      (omnigent-workflow--request
       "PUT" path
       (lambda (grant)
         (message "Shared %s with %s"
                  name
                  (alist-get 'user_id grant)))
       `((user_id . ,recipient) (level . 1))))))

(defun omnigent-workflow-permissions ()
  "Show current user and group grants for this workflow."
  (interactive)
  (let ((path (omnigent-workflow--permissions-path))
        (name (alist-get 'name (omnigent-workflow--current))))
    (omnigent-workflow--pages
     path
     (lambda (grants)
       (with-help-window "*Omnigent Workflow Access*"
         (princ (format "Access to %s\n\n" name))
         (if grants
             (dolist (grant grants)
               (princ
                (format "%s  %s\n"
                        (alist-get 'user_id grant)
                        (or (alist-get 'display_name grant) ""))))
           (princ "No grants.\n")))))))

(defun omnigent-workflow-revoke ()
  "Revoke a selected user or group grant."
  (interactive)
  (let ((path (omnigent-workflow--permissions-path))
        (name (alist-get 'name (omnigent-workflow--current))))
    (omnigent-workflow--pages
     path
     (lambda (grants)
       (if (not grants)
           (message "No grants for %s" name)
         (let* ((ids
                 (mapcar
                  (lambda (grant) (alist-get 'user_id grant)) grants))
                (id
                 (completing-read "Revoke access for: " ids nil t)))
           (when (and (member id ids)
                      (yes-or-no-p
                       (format "Revoke access to %s for %s? "
                               name id)))
             (omnigent-workflow--request
              "DELETE" (concat path "/" (url-hexify-string id))
              (lambda (_)
                (message "Revoked access to %s for %s"
                         name id))))))))))

(transient-define-prefix
 omnigent-workflow-menu () "Manage saved workflows."
 ["Workflows"
  ("c" "Create" omnigent-workflow-create)
  ("C" "Clone" omnigent-workflow-clone :if omnigent-workflow--current)
  ("d"
   "Delete"
   omnigent-workflow-delete
   :if omnigent-workflow--owned-p)
  ("s"
   "Share"
   omnigent-workflow-share
   :if omnigent-workflow--shareable-p)
  ("p"
   "View access"
   omnigent-workflow-permissions
   :if omnigent-workflow--shareable-p)
  ("u"
   "Revoke access"
   omnigent-workflow-revoke
   :if omnigent-workflow--shareable-p)
  ("r"
   "Run in new session"
   omnigent-workflow-run
   :if omnigent-workflow--current)])

(transient-define-prefix
 omnigent-workflow-section-menu
 ()
 "Act on the workflow section at point."
 ["Section" ("e"
   "Open section"
   omnigent-workflow-edit
   :if (lambda () (not (eq (omnigent-workflow--section) 'runs))))
  ("a" omnigent-workflow-add-step
   :if omnigent-workflow--owned-p
   :description
   (lambda ()
     (if (stringp (omnigent-workflow--section))
         "Add step after"
       "Add step")))
  ("b"
   "Add step before"
   omnigent-workflow-add-before
   :if omnigent-workflow--editable-step-p)
  ("m"
   "Move step"
   omnigent-workflow-move-step
   :if omnigent-workflow--editable-step-p)
  ("d"
   "Remove step"
   omnigent-workflow-remove-step
   :if omnigent-workflow--editable-step-p)
  ("r"
   "Run in new session"
   omnigent-workflow-run
   :if (lambda () (alist-get 'id omnigent-workflow--item)))])

(define-derived-mode omnigent-memory-list-mode tabulated-list-mode
  "Omnigent Memory"
  "Browse personal memory.  Press ? for actions."
  (setq tabulated-list-format
        [("Path" 35 t) ("Description" 48 t) ("Updated" 17 t)])
  (tabulated-list-init-header))

(define-derived-mode omnigent-memory-detail-mode omnigent-edit-mode
  "Omnigent Memory"
  "Edit a personal memory: settings above, Markdown content below."
  (omnigent-editor-setup
   "memory"
   #'omnigent-memory--summary-text
   (lambda () omnigent-memory--busy)
   #'omnigent-memory-save
   #'omnigent-memory-cancel
   #'omnigent-memory-settings))

;;;###autoload
(defun omnigent-memory ()
  "List personal memories on the current server."
  (interactive)
  (let* ((project
          (cond
           ((derived-mode-p 'omnigent-conversation-mode)
            (omnigent-sessions-project-key
             omnigent-conversation-header-data))
           ((derived-mode-p 'omnigent-session-mode)
            (or (omnigent-session--project-at-point)
                (omnigent-sessions-project-key
                 (omnigent-sessions-row
                  (omnigent-session--session-id-at-point)))))))
         (url
          (and project (omnigent--project-repository-url project))))
    (pop-to-buffer
     (get-buffer-create
      (format "*Omnigent Memory: %s*" omnigent-server-url)))
    (unless (derived-mode-p 'omnigent-memory-list-mode)
      (omnigent-memory-list-mode)
      (setq omnigent-memory--server omnigent-server-url))
    (setq omnigent-memory--repository
          (and url
               (string-remove-suffix
                ".git" (car (last (split-string url "[/:]" t))))))
    (omnigent-memory-refresh)))

(defun omnigent-memory-refresh ()
  "Reload all notes and the agent access setting."
  (interactive)
  (omnigent-memory--request
   "GET" "/v1/info"
   (lambda (info)
     (setq omnigent-memory--search
           (eq t (alist-get 'memory_search info)))
     (if (eq t (alist-get 'memory info))
         (omnigent-memory--request
          "GET" omnigent-memory--settings
          (lambda (body)
            (omnigent-memory--preference body)
            (omnigent-memory--page)))
       (setq
        mode-line-process " Memory unavailable"
        omnigent-memory--entries nil
        omnigent-memory--enabled nil
        tabulated-list-entries nil)
       (tabulated-list-print)
       (message "Memory unavailable on this server")))))

(defun omnigent-memory-toggle ()
  "Toggle agent access to personal memories."
  (interactive)
  (unless omnigent-memory--enabled
    (user-error "Refresh memory first"))
  (omnigent-memory--request
   "PUT" omnigent-memory--settings #'omnigent-memory--preference
   `((enabled
      .
      ,(if (eq t omnigent-memory--enabled)
           :json-false t)))))

(defun omnigent-memory-search (query)
  "Find memories matching QUERY."
  (interactive "sSearch memories: ")
  (omnigent-memory--request
   "POST" "/v1/memory/search"
   (lambda (body)
     (omnigent-memory--render
      (mapcar
       (lambda (hit) (alist-get 'entry hit)) (alist-get 'hits body))
      t))
   `((query . ,query))))

(defun omnigent-memory-view ()
  "Open the selected note in a memory details buffer."
  (interactive)
  (omnigent-memory--request
   "GET"
   (omnigent-memory--entry-url
    (omnigent-memory--at-point))
   #'omnigent-memory--open))

(defun omnigent-memory-edit-description ()
  "Change the selected description without editing its Markdown body."
  (interactive)
  (let* ((path (omnigent-memory--at-point))
         (old (aref (cadr (assoc path tabulated-list-entries)) 1))
         (description (read-string "Description: " old)))
    (unless (equal old description)
      (omnigent-memory--request
       "GET" (omnigent-memory--entry-url path)
       (lambda (entry)
         (if (not (equal old (or (alist-get 'description entry) "")))
             (message "Description changed. Refresh before editing")
           (omnigent-memory--request
            "PUT"
            "/v1/memory/entry"
            (lambda (_) (omnigent-memory-refresh))
            `((path . ,path)
              (content . ,(alist-get 'content entry))
              (description . ,description)))))))))

(defun omnigent-memory-create ()
  "Open an empty memory details buffer."
  (interactive)
  (unless (and omnigent-memory--enabled
               (equal omnigent-memory--server omnigent-server-url))
    (user-error "Open memory on the current server"))
  (omnigent-memory--open nil))

(defun omnigent-memory-delete ()
  "Confirm and delete the selected note."
  (interactive)
  (let ((path (omnigent-memory--at-point)))
    (when (yes-or-no-p (format "Delete memory %s? " path))
      (omnigent-memory--request
       "DELETE"
       (omnigent-memory--entry-url path)
       (lambda (_) (omnigent-memory-refresh))))))

(defun omnigent-memory--check-detail ()
  "Require a writable memory details buffer."
  (unless (derived-mode-p 'omnigent-memory-detail-mode)
    (user-error "No memory draft"))
  (barf-if-buffer-read-only))

(defun omnigent-memory--read-path ()
  "Read a memory path, offering known prefixes."
  (omnigent-memory--check-path
   (completing-read "Memory path: " (omnigent-memory--prefixes)
                    nil nil omnigent-memory--path)))

(defun omnigent-memory-path ()
  "Change the path of the current memory draft."
  (interactive)
  (omnigent-memory--check-detail)
  (setq omnigent-memory--path (omnigent-memory--read-path))
  (omnigent-editor-changed)
  (omnigent-memory-settings))

(defun omnigent-memory-description ()
  "Change the description of the current memory draft."
  (interactive)
  (omnigent-memory--check-detail)
  (setq omnigent-memory--description
        (read-string "Description: " omnigent-memory--description))
  (omnigent-editor-changed)
  (omnigent-memory-settings))

(defun omnigent-memory--write (data old)
  "Write DATA, then delete OLD when it names another path."
  (omnigent-memory--request
   "PUT" "/v1/memory/entry"
   (lambda (_)
     (if (and old (not (equal old (alist-get 'path data))))
         (omnigent-memory--request
          "DELETE"
          (omnigent-memory--entry-url old)
          (lambda (_) (omnigent-memory--finish)))
       (omnigent-memory--finish)))
   data))

(defun omnigent-memory--claim (data old)
  "Write DATA after checking that its new path is free; OLD is moved."
  (let ((path (alist-get 'path data)))
    (if (equal path old)
        (omnigent-memory--write data old)
      (omnigent-memory--request
       "GET" (omnigent-memory--entry-url path)
       (lambda (current)
         (if current
             (message "Memory %s already exists. Draft kept" path)
           (omnigent-memory--write data old)))
       nil t))))

(defun omnigent-memory-save ()
  "Save this draft if the server copy has not changed.
Saving a note under a new path moves it after confirmation."
  (interactive)
  (omnigent-memory--check-detail)
  (when omnigent-memory--busy
    (user-error "Save in progress"))
  (unless omnigent-memory--path
    (setq omnigent-memory--path (omnigent-memory--read-path))
    (omnigent-editor-describe))
  (let* ((original omnigent-memory--original)
         (old (alist-get 'path original))
         (path omnigent-memory--path)
         (data
          `((path . ,path)
            (description . ,omnigent-memory--description)
            (content
             .
             ,(buffer-substring-no-properties
               (point-min) (point-max))))))
    (when (or (not old)
              (equal old path)
              (yes-or-no-p
               (format "Move memory %s to %s? " old path)))
      (if original
          (omnigent-memory--request
           "GET" (omnigent-memory--entry-url old)
           (lambda (current)
             (if (not (equal current original))
                 (message "Memory changed on server. Draft kept")
               (omnigent-memory--claim data old)))
           nil t)
        (omnigent-memory--claim data nil)))))

(defun omnigent-memory-cancel ()
  "Close this memory draft, confirming before discarding changes."
  (interactive)
  (unless (derived-mode-p 'omnigent-memory-detail-mode)
    (user-error "No memory draft"))
  (when omnigent-memory--busy
    (user-error "Save in progress"))
  (kill-buffer))

(transient-define-prefix
 omnigent-memory-settings
 ()
 "Edit the current memory draft."
 ["Settings"
  ("p" omnigent-memory-path
   :description
   (lambda ()
     (format "Path (%s)" (or omnigent-memory--path "unset"))))
  ("d" omnigent-memory-description
   :description
   (lambda ()
     (format "Description (%s)"
             (or omnigent-memory--description ""))))
  ("C-c C-c" "Save" omnigent-memory-save)
  ("C-c C-k" "Cancel" omnigent-memory-cancel)]
 (interactive)
 (omnigent-memory--check-detail)
 (transient-setup 'omnigent-memory-settings))

(transient-define-prefix
 omnigent-memory-menu () "Manage personal memories."
 [["Entry"
   ("RET" "Open" omnigent-memory-view)
   ("d" "Edit description" omnigent-memory-edit-description)
   ("c" "Create" omnigent-memory-create)
   ("k" "Delete" omnigent-memory-delete)]
  ["Browse" ("s"
    "Search"
    omnigent-memory-search
    :if (lambda () omnigent-memory--search))
   ("g" "Refresh" omnigent-memory-refresh)]
  ["Settings" ("t" omnigent-memory-toggle
    :if (lambda () omnigent-memory--enabled)
    :description
    (lambda ()
      (if (eq t omnigent-memory--enabled)
          "Agent memory (on)"
        "Agent memory (off)")))]])

(define-derived-mode omnigent-automation-list-mode tabulated-list-mode
  "Automations"
  "Browse scheduled prompts on the connected server."
  (setq
   omnigent-automations--histories (make-hash-table :test (quote equal))
   tabulated-list-printer (function omnigent-automations--printer)
   tabulated-list-format
   [("Name" 30 t)
    ("Trigger" 23 t)
    ("Next run" 17 t)
    ("Last run" 18 t)]
   tabulated-list-padding 1)
  (tabulated-list-init-header)
  (hl-line-mode 1)
  (add-hook 'post-command-hook #'omnigent-automations--announce nil t)
  ;; The standard revert redraws before the asynchronous reply arrives.
  (setq-local revert-buffer-function
              (lambda (&rest _) (omnigent-automations--refresh))))

(transient-define-prefix
 omnigent-automation-menu () "Manage automations."
 [["Automation"
   ("c" "Create" omnigent-automation-create)
   ("e" "Edit" omnigent-automation-edit)
   ("t" "Pause or resume" omnigent-automation-toggle)
   ("r" "Run now" omnigent-automation-run)
   ("k" "Delete" omnigent-automation-delete)]
  ["Browse" ("i"
    "Run details"
    omnigent-automation-run-details)
   ("g" "Refresh" revert-buffer)]])

;;;###autoload
(defun omnigent-automations ()
  "List automations on the current server."
  (interactive)
  (pop-to-buffer
   (get-buffer-create
    (format "*Omnigent Automations: %s*" omnigent-server-url)))
  (unless (derived-mode-p 'omnigent-automation-list-mode)
    (omnigent-automation-list-mode)
    (setq omnigent-automations--server omnigent-server-url))
  (omnigent-automations--refresh))


(defun omnigent-automation--change
    (action method &optional data suffix)
  "Perform ACTION on the selected automation with METHOD, DATA and SUFFIX."
  (let* ((task (omnigent-automations--at-point))
         (path
          (concat
           omnigent-automations--path
           "/"
           (url-hexify-string (alist-get 'id task))
           suffix)))
    (omnigent-automations--request
     method path
     (lambda (status body)
       (if (omnigent-transport-success-p status)
           (progn
             (omnigent-automations--refresh)
             (when (= status 202)
               (message "Run accepted. Press g to refresh")))
         (message "%s"
                  (omnigent-transport-error-message
                   action status body))))
     data)))

(defun omnigent-automation-run ()
  "Request one run of the saved automation at point."
  (interactive)
  (omnigent-automation--change "Run automation" "POST" nil "/run"))

(defun omnigent-automation-toggle ()
  "Pause or resume the automation at point."
  (interactive)
  (let ((state
         (pcase (alist-get 'state (omnigent-automations--at-point))
           ("paused" "active")
           ("active" "paused")
           (_
            (user-error
             "Only active or paused automations can be toggled")))))
    (omnigent-automation--change "Change automation state" "PATCH"
                                 `((state . ,state)))))

(defun omnigent-automation-delete ()
  "Confirm deletion of the automation at point."
  (interactive)
  (let ((task (omnigent-automations--at-point)))
    (when (yes-or-no-p
           (format "Delete automation %s? " (alist-get 'name task)))
      (omnigent-automation--change "Delete automation" "DELETE"))))


(defun omnigent-automation-fold ()
  "Expand a task or collapse its history and return to the parent."
  (interactive)
  (let* ((key (tabulated-list-get-id))
         (id
          (if (consp key)
              (car key)
            key)))
    (unless id
      (user-error "No automation here"))
    (if (omnigent-automations--history id)
        (progn
          (while (and (not (bobp))
                      (not (equal id (tabulated-list-get-id))))
            (forward-line -1))
          (remhash id omnigent-automations--histories)
          (omnigent-automations--print))
      (omnigent-automations--runs id))))

(defun omnigent-automation-run-details ()
  "Show diagnostics for the selected run, even before a session starts."
  (interactive)
  (let* ((run (omnigent-automations--run))
         (parent (car (tabulated-list-get-id)))
         (task
          (seq-find
           (lambda (item)
             (equal parent (alist-get 'id item)))
           omnigent-automations--tasks)))
    (with-help-window "*Omnigent Run*"
      (princ
       (format "%s\n\nStatus: %s\n"
               (alist-get 'name task)
               (alist-get 'status run)))
      (when-let* ((config (alist-get 'trigger_config task)))
        (princ
         (concat
          "Current trigger settings\n"
          (omnigent-automations--event-summary config)
          "Open the conversation for delivered event details.\n")))
      (when (equal "continue" (alist-get 'session_mode task))
        (princ
         "Success means prompt delivery. The agent may still be working.\n"))
      (dolist (field '(scheduled_at fired_at finished_at))
        (princ
         (format "%s: %s\n"
                 field
                 (omnigent-automations--time (alist-get field run)))))
      (dolist (field '(error_code error_detail))
        (when-let* ((value (alist-get field run)))
          (princ (format "\n%s\n" value)))))))

(defun omnigent-automation-open ()
  "Expand a task, fetch older runs, or visit the selected run."
  (interactive)
  (omnigent-automations--check-server)
  (let ((key (tabulated-list-get-id)))
    (cond
     ((not (consp key))
      (omnigent-automation-fold))
     ((null (cdr key))
      (let ((history (omnigent-automations--history (car key))))
        (when (and (plist-get history :cursor)
                   (not (plist-get history :message)))
          (omnigent-automations--runs (car key) t))))
     ((alist-get 'conversation_id (omnigent-automations--run))
      (omnigent--open
       (alist-get 'conversation_id (omnigent-automations--run))))
     (t
      (omnigent-automation-run-details)))))

(define-derived-mode omnigent-automation-edit-mode omnigent-edit-mode
  "Automation"
  "Write automation instructions and edit draft settings."
  (setq-local omnigent-automations--server omnigent-server-url)
  (omnigent-editor-setup
   "automation"
   #'omnigent-automations--summary-text
   (lambda () omnigent-automations--saving)
   #'omnigent-automation-save
   #'omnigent-automation-cancel
   #'omnigent-automation-settings))

(defun omnigent-automation--edit (draft info &optional original)
  "Open DRAFT with server INFO and optional ORIGINAL record."
  (let ((origin
         (when (derived-mode-p 'omnigent-automation-list-mode)
           (current-buffer))))
    (pop-to-buffer (generate-new-buffer "*Omnigent Automation*"))
    (omnigent-automation-edit-mode)
    (setq
     omnigent-automations--list-buffer origin
     omnigent-automations--info info
     omnigent-automations--draft (copy-tree draft)
     omnigent-automations--original original)
    (when (omnigent-automations--config)
      (setq omnigent-automations--draft
            (assq-delete-all 'rrule omnigent-automations--draft)))
    (when (and (not original)
               (eq 'event (car (omnigent-automations--types))))
      (push (cons
             'trigger_config '((provider . "omnigent") (events . [])))
            omnigent-automations--draft))
    (when original
      (insert (alist-get 'prompt original))
      (goto-char (point-min))
      (setq buffer-undo-list nil))
    (omnigent-editor-describe)
    (set-buffer-modified-p nil)))

(defun omnigent-automation-create ()
  "Compose a new scheduled prompt."
  (interactive)
  (omnigent-automations--check-server)
  (unless (eq
           t
           (alist-get
            'automations_enabled omnigent-automations--info))
    (user-error "Automations unavailable on this server"))
  (omnigent-automation--edit
   (list (cons 'timezone "UTC")) omnigent-automations--info))

(defun omnigent-automation--resume-menu ()
  "Return to the draft settings after editing a field."
  (when (eq (current-buffer) (window-buffer (selected-window)))
    (omnigent-automation-settings)))

(defun omnigent-automation-name ()
  "Set the name of this automation."
  (interactive)
  (condition-case nil
      (omnigent-automations--set
       'name
       (read-string "Automation name: "
                    (alist-get 'name omnigent-automations--draft)))
    (quit
     nil))
  (omnigent-automation--resume-menu))

(defun omnigent-automation-schedule ()
  "Choose a recurrence or enter an RRULE."
  (interactive)
  (condition-case nil
      (let ((frequency
             (completing-read "Repeat: "
                              '("Daily" "Weekdays" "Hourly" "RRULE")
                              nil t)))
        (omnigent-automations--set
         'rrule
         (pcase frequency
           ("RRULE"
            (read-string "RRULE: "
                         (alist-get
                          'rrule omnigent-automations--draft)))
           ("Hourly" "FREQ=HOURLY")
           (_
            (omnigent-automations--rule
             frequency (read-string "Time (HH:MM): " "09:00"))))))
    (quit
     nil))
  (omnigent-automation--resume-menu))

(defun omnigent-automation-zone ()
  "Set the schedule's IANA time zone."
  (interactive)
  (condition-case nil
      (omnigent-automations--set
       'timezone
       (read-string
        "Time zone: "
        (alist-get 'timezone omnigent-automations--draft)))
    (quit
     nil))
  (omnigent-automation--resume-menu))

(defun omnigent-automation-agent ()
  "Choose an agent for scheduled runs."
  (interactive)
  (let ((buffer (current-buffer)))
    (omnigent-sessions--read-agent
     omnigent-transport--generation
     (lambda (agent)
       (when (buffer-live-p buffer)
         (with-current-buffer buffer
           (when agent
             (unless (equal
                      (alist-get
                       'agent_id omnigent-automations--draft)
                      (alist-get 'id agent))
               (dolist (key
                        '(model_override
                          reasoning_effort permission_mode))
                 (omnigent-automations--set key nil)))
             (setq omnigent-automations--agent-name
                   (alist-get 'name agent))
             (omnigent-automations--set
              'agent_id (alist-get 'id agent)))
           (omnigent-automation--resume-menu))))
     nil nil t)))

(defun omnigent-automation-done ()
  "Return to the prompt without saving."
  (interactive))

(defun omnigent-automation-trigger ()
  "Cycle the trigger without discarding either draft."
  (interactive)
  (when (cdr (omnigent-automations--types))
    (let ((current (omnigent-automations--config)))
      (omnigent-automations--set
       'trigger_config
       (unless current
         (or omnigent-automations--inactive-trigger
             '((provider . "omnigent") (events . [])))))
      (setq omnigent-automations--inactive-trigger current)))
  (omnigent-automation--resume-menu))

(defun omnigent-automation--filter (key value)
  "Set event filter KEY to VALUE or remove it when empty."
  (let ((config (copy-tree (omnigent-automations--config))))
    (unless config
      (user-error "Select Event with T first"))
    (when-let* ((alias
                 (pcase key
                   ('agent_ids 'agent_id)
                   ('project_ids 'project_id))))
      (setq config (assq-delete-all alias config)))
    (setf (alist-get key config nil 'remove) value)
    (omnigent-automations--set 'trigger_config config)))

(defun omnigent-automation--select (key label choices)
  "Read filter KEY under LABEL using display names and IDs from CHOICES."
  (let* ((config (omnigent-automations--config))
         (single (eq key 'created_by_session_id))
         (old (alist-get key config))
         (ids
          (if single
              (and old (list old))
            (append old nil)))
         (alias
          (pcase key
            ('agent_ids 'agent_id)
            ('project_ids 'project_id))))
    (when (and alias (alist-get alias config))
      (cl-pushnew (alist-get alias config) ids :test #'equal))
    (dolist (id ids)
      (unless (rassoc id choices)
        (push (cons id id) choices)))
    (let* ((initial
            (mapconcat (lambda (id) (car (rassoc id choices))) ids
                       ","))
           (answers
            (if single
                (list
                 (completing-read (concat
                                   label " (empty for any): ")
                                  choices
                                  nil t initial))
              (completing-read-multiple (concat
                                         label
                                         " (separate with commas"
                                         (pcase key
                                           ('events "")
                                           ('muted_session_ids
                                            ", empty for none")
                                           (_ ", empty for all"))
                                         "): ")
                                        choices
                                        nil t initial)))
           (selected
            (delq
             nil
             (mapcar
              (lambda (name) (cdr (assoc name choices))) answers))))
      (dolist (id selected)
        (unless (eq key 'events)
          (setf (alist-get id omnigent-automations--source-names
                           nil
                           nil
                           #'equal)
                (car (rassoc id choices)))))
      (omnigent-automation--filter
       key
       (cond
        (single
         (car selected))
        ((or selected (eq key 'events))
         (vconcat selected)))))))

(defun omnigent-automation--sources
    (key label path &optional previous cursor)
  "Load KEY and LABEL from PATH, adding rows after CURSOR to PREVIOUS."
  (omnigent-automations--request
   "GET"
   (if cursor
       (concat path "?after=" (url-hexify-string cursor))
     path)
   (lambda (status body)
     (if (not (omnigent-transport-success-p status))
         (message "%s"
                  (omnigent-transport-error-message
                   label status body))
       (let ((rows (append previous (alist-get 'data body) nil)))
         (if (and (eq t (alist-get 'has_more body))
                  (alist-get 'last_id body)
                  (not (equal cursor (alist-get 'last_id body))))
             (omnigent-automation--sources key label path
                                           rows
                                           (alist-get 'last_id body))
           (when (and (omnigent-automations--config)
                      (not omnigent-automations--saving))
             (condition-case nil
                 (omnigent-automation--select
                  key label
                  (mapcar
                   (lambda (row)
                     (let ((id (alist-get 'id row)))
                       (cons
                        (format "%s [%s]"
                                (replace-regexp-in-string
                                 "[,\n]" " "
                                 (or (alist-get 'name row)
                                     (alist-get 'title row)
                                     id))
                                id)
                        id)))
                   rows))
               (quit
                nil))
             (omnigent-automation--resume-menu))))))))

(defun omnigent-automation--labels (text)
  "Parse comma-separated label pairs in TEXT."
  (let (labels)
    (dolist (item (split-string text "," t "[[:space:]]+"))
      (unless (string-match "\\`\\([^=]+\\)=\\(.*\\)\\'" item)
        (user-error
         "Enter each label as key=value. Separate labels with commas"))
      (setf (alist-get (intern (match-string 1 item)) labels)
            (match-string 2 item)))
    labels))

(defun omnigent-automation-events ()
  "Select events that start the automation."
  (interactive)
  (condition-case nil
      (omnigent-automation--select
       'events "Events" omnigent-automations--events)
    (quit
     nil))
  (omnigent-automation--resume-menu))

(defun omnigent-automation-schedule-or-sessions ()
  "Edit the schedule or select source sessions for an event."
  (interactive)
  (if (omnigent-automations--config)
      (omnigent-automation--sources
       'session_ids "From sessions" "/v1/sessions")
    (omnigent-automation-schedule)))

(defun omnigent-automation-projects ()
  "Select projects whose activity can trigger a run."
  (interactive)
  (omnigent-automation--sources
   'project_ids "From projects" "/v1/projects"))

(defun omnigent-automation-agents ()
  "Select agents whose sessions can trigger a run."
  (interactive)
  (omnigent-automation--sources
   'agent_ids "From agents" "/v1/agents"))

(defun omnigent-automation-creator ()
  "Select the ancestor of the sessions to monitor."
  (interactive)
  (omnigent-automation--sources
   'created_by_session_id "Created by" "/v1/sessions"))

(defun omnigent-automation-mutes ()
  "Mute routine events from selected sessions."
  (interactive)
  (omnigent-automation--sources
   'muted_session_ids
   "Mute sessions except input.requested, turn.failed and ticket.ask"
   "/v1/sessions"))

(defun omnigent-automation-labels ()
  "Require matching labels on the source session or ticket."
  (interactive)
  (omnigent-automation--filter
   'labels
   (omnigent-automation--labels
    (read-string "Labels (key=value, separate with commas): "
                 (omnigent-automations--event-text
                  (omnigent-automations--config) 'labels))))
  (omnigent-automation--resume-menu))

(defun omnigent-automation-title ()
  "Require text in the title of the source session or ticket."
  (interactive)
  (let ((text
         (read-string "Title contains: "
                      (alist-get
                       'title_contains
                       (omnigent-automations--config)))))
    (omnigent-automation--filter
     'title_contains
     (unless (string-blank-p text)
       text)))
  (omnigent-automation--resume-menu))

(defun omnigent-automation-own ()
  "Toggle inclusion of sessions started by this automation."
  (interactive)
  (omnigent-automation--filter
   'include_own_sessions
   (if (eq
        t
        (alist-get
         'include_own_sessions (omnigent-automations--config)))
       :json-false t))
  (omnigent-automation--resume-menu))

(defun omnigent-automation-host ()
  "Pick a connected execution host."
  (interactive)
  (let ((buffer (current-buffer)))
    (omnigent-sessions--read-host
     (lambda (id)
       (when (buffer-live-p buffer)
         (with-current-buffer buffer
           (when (and id
                      (not
                       (equal
                        id
                        (alist-get
                         'host_id omnigent-automations--draft))))
             (omnigent-automations--set 'host_id id)
             (omnigent-automations--set 'workspace nil))
           (omnigent-automation--resume-menu)))))))

(defun omnigent-automation-branch ()
  "Set the base branch for the managed repository."
  (interactive)
  (omnigent-automation--field 'base_branch "Base branch"))

(defun omnigent-automation--label (name key &optional fallback)
  "Format NAME and the current value of KEY or FALLBACK."
  (let ((value
         (or (alist-get key omnigent-automations--draft) fallback)))
    (if value
        (format "%s (%s)"
                name
                (truncate-string-to-width value 23 nil nil "…"))
      name)))

(defun omnigent-automation--event-label (name key)
  "Format NAME with its current event filter KEY."
  (let ((value
         (omnigent-automations--event-text
          (omnigent-automations--config) key)))
    (if (string-empty-p value)
        name
      (format "%s (%s)"
              name
              (truncate-string-to-width value 23 nil nil "…")))))

(transient-define-prefix
 omnigent-automation-settings () "Edit the local automation draft."
 [:class
  transient-columns
  ["Automation"
   :class transient-column
   ("n"
    omnigent-automation-name
    :description (lambda () (omnigent-automation--label "Name" 'name)))
   ("T" omnigent-automation-trigger
    :description
    (lambda ()
      (if (omnigent-automations--config)
          "Trigger (Event)"
        "Trigger (Schedule)"))
    :inapt-if (lambda () (not (cdr (omnigent-automations--types)))))
   ("S" omnigent-automation-session
    :if omnigent-automations--session-choice-p
    :description
    (lambda ()
      (omnigent-automation--label "Session" 'session_mode "new")))
   ("a" omnigent-automation-agent
    :inapt-if omnigent-automations--bound-p
    :description
    (lambda ()
      (concat
       "Agent "
       (or omnigent-automations--agent-name
           (alist-get 'agent_id omnigent-automations--draft)
           ""))))
   "Execution"
   ("t" omnigent-automation-target
    :if-not omnigent-automations--bound-p
    :description
    (lambda ()
      (if (omnigent-automations--managed-p)
          "Host type (Managed sandbox)"
        "Host type (External)")))
   ("h" omnigent-automation-host
    :if-not
    (lambda ()
      (or (omnigent-automations--bound-p)
          (omnigent-automations--managed-p)))
    :description (lambda () (omnigent-automation--label "Host" 'host_id)))
   ("w" omnigent-automation-workspace
    :if-not
    (lambda ()
      (or (omnigent-automations--bound-p)
          (omnigent-automations--managed-p)))
    :description (lambda () (omnigent-automation--label "Workspace" 'workspace)))
   ("r" omnigent-automation-workspace
    :if-not
    (lambda ()
      (or (omnigent-automations--bound-p)
          (not (omnigent-automations--managed-p))))
    :description (lambda () (omnigent-automation--label "Repository" 'workspace)))
   ("b" omnigent-automation-branch
    :if-not
    (lambda ()
      (or (omnigent-automations--bound-p)
          (not (omnigent-automations--managed-p))))
    :description
    (lambda ()
      (omnigent-automation--label "Base branch" 'base_branch)))
   ("m"
    omnigent-automation-model
    :if-not omnigent-automations--bound-p
    :description (lambda () (omnigent-automation--label "Model" 'model_override)))
   ("e" omnigent-automation-effort
    :if-not omnigent-automations--bound-p
    :description
    (lambda ()
      (omnigent-automation--label "Effort" 'reasoning_effort)))
   ("p" omnigent-automation-permission
    :if-not omnigent-automations--bound-p
    :description
    (lambda ()
      (omnigent-automation--label "Permission" 'permission_mode)))
   "Finish" ("RET" "Back to prompt" omnigent-automation-done)]
  ["Schedule"
   :class transient-column
   :if (lambda () (not (omnigent-automations--config)))
   ("s"
    omnigent-automation-schedule-or-sessions
    :description (lambda () (omnigent-automation--label "Schedule" 'rrule)))
   ("z"
    omnigent-automation-zone
    :description (lambda () (omnigent-automation--label "Time zone" 'timezone)))]
  [:class
   transient-column
   :if
   (lambda ()
     (and (memq 'schedule (omnigent-automations--types))
          (omnigent-automations--config)))
   :description (lambda () (propertize "Schedule" 'face 'shadow))
   :setup-children
   (lambda (_)
     (mapcar
      (lambda (text) (propertize text 'face 'shadow))
      '("s Schedule" "z Time zone")))]
  ["Event"
   :class transient-column
   :if (lambda () (omnigent-automations--config))
   ("E"
    omnigent-automation-events
    :description (lambda () (omnigent-automation--event-label "Events" 'events)))
   ("P" omnigent-automation-projects
    :description
    (lambda ()
      (omnigent-automation--event-label
       "From projects" 'project_ids)))
   ("A" omnigent-automation-agents
    :description
    (lambda ()
      (omnigent-automation--event-label "From agents" 'agent_ids)))
   ("s" omnigent-automation-schedule-or-sessions
    :description
    (lambda ()
      (omnigent-automation--event-label
       "From sessions" 'session_ids)))
   ("C" omnigent-automation-creator
    :description
    (lambda ()
      (omnigent-automation--event-label
       "Created by" 'created_by_session_id)))
   ("L"
    omnigent-automation-labels
    :description (lambda () (omnigent-automation--event-label "Labels" 'labels)))
   ("f" omnigent-automation-title
    :description
    (lambda ()
      (omnigent-automation--event-label
       "Title contains" 'title_contains)))
   ("M" omnigent-automation-mutes
    :description
    (lambda ()
      (omnigent-automation--event-label
       "Muted sessions" 'muted_session_ids)))
   ("O" omnigent-automation-own
    :description
    (lambda ()
      (omnigent-automation--event-label
       "Include own" 'include_own_sessions)))]
  [:class
   transient-column
   :if
   (lambda ()
     (and (memq 'event (omnigent-automations--types))
          (not (omnigent-automations--config))))
   :description (lambda () (propertize "Event" 'face 'shadow))
   :setup-children
   (lambda (_)
     (mapcar
      (lambda (text) (propertize text 'face 'shadow))
      '("E Events"
        "P From projects"
        "A From agents"
        "s From sessions"
        "C Created by"
        "L Labels"
        "f Title contains"
        "M Muted sessions"
        "O Include own")))]]
 (interactive)
 (unless (derived-mode-p 'omnigent-automation-edit-mode)
   (user-error "Open an automation draft"))
 (omnigent-automations--check-server)
 (when omnigent-automations--saving
   (user-error "Saving automation"))
 (transient-setup 'omnigent-automation-settings))

(defun omnigent-automation-save ()
  "Submit the current draft and close the editor on success."
  (interactive)
  (omnigent-automations--check-server)
  (when omnigent-automations--saving
    (user-error "Saving automation"))
  (unless (derived-mode-p 'omnigent-automation-edit-mode)
    (user-error "Open an automation draft"))
  (let ((data (omnigent-automations--payload))
        (id (alist-get 'id omnigent-automations--original)))
    (unless data
      (user-error "No automation changes to save"))
    (setq
     omnigent-automations--saving t
     buffer-read-only t)
    (omnigent-automations--request
     (if id
         "PATCH"
       "POST")
     (if id
         (concat
          omnigent-automations--path "/" (url-hexify-string id))
       omnigent-automations--path)
     #'omnigent-automations--saved data)))

(defun omnigent-automation-cancel ()
  "Discard the current automation draft after confirmation."
  (interactive)
  (unless (derived-mode-p 'omnigent-automation-edit-mode)
    (user-error "Open an automation draft"))
  (kill-buffer (current-buffer)))

(defun omnigent-automation-target ()
  "Cycle host types while retaining each location in the editor."
  (interactive)
  (let ((saved omnigent-automations--inactive-location))
    (setq omnigent-automations--inactive-location nil)
    (dolist (key '(host_id workspace base_branch))
      (push (cons key (alist-get key omnigent-automations--draft))
            omnigent-automations--inactive-location)
      (omnigent-automations--set key (alist-get key saved)))
    (omnigent-automations--set
     'execution_target
     (if (omnigent-automations--managed-p)
         "connected_host"
       "managed_sandbox")))
  (omnigent-automation--resume-menu))

(defun omnigent-automation-workspace ()
  "Select a remote workspace or a managed repository."
  (interactive)
  (if (equal
       "managed_sandbox"
       (alist-get 'execution_target omnigent-automations--draft))
      (omnigent-automation--field 'workspace "Repository URL")
    (let ((buffer (current-buffer)))
      (omnigent-sessions--read-workspace
       (lambda (location)
         (when (buffer-live-p buffer)
           (with-current-buffer buffer
             (when location
               (omnigent-automations--set 'host_id (car location))
               (omnigent-automations--set 'workspace (cdr location)))
             (omnigent-automation--resume-menu))))
       omnigent-automations--draft
       (alist-get 'host_id omnigent-automations--draft)))))

(defun omnigent-automation--field (key label &optional choices)
  "Read KEY using LABEL and optional CHOICES, with blank for the default."
  (condition-case nil
      (let* ((prompt (concat label " (blank for default): "))
             (initial (alist-get key omnigent-automations--draft))
             (answer
              (if choices
                  (completing-read prompt choices nil nil initial)
                (read-string prompt initial))))
        (omnigent-automations--set
         key
         (unless (string-blank-p answer)
           answer)))
    (quit
     nil))
  (omnigent-automation--resume-menu))

(defun omnigent-automation-model ()
  "Set a model override for new sessions."
  (interactive)
  (omnigent-automation--field 'model_override "Model ID"))

(defun omnigent-automation-effort ()
  "Choose reasoning effort for new sessions."
  (interactive)
  (omnigent-automation--field 'reasoning_effort "Reasoning effort"
                              '("none"
                                "minimal"
                                "low"
                                "medium"
                                "high"
                                "xhigh"
                                "max"
                                "ultra")))

(defun omnigent-automation-permission ()
  "Choose a harness permission override validated by the server."
  (interactive)
  (omnigent-automation--field 'permission_mode "Permission mode"
                              '("default"
                                "ask-for-approval"
                                "auto"
                                "read-only"
                                "approve-for-me"
                                "acceptEdits")))

;;;###autoload
(defun omnigent-automation-from-session ()
  "Start a draft that copies the selected conversation when saved."
  (interactive)
  (let ((id
         (cond
          ((derived-mode-p 'omnigent-conversation-mode)
           omnigent-conversation-session-id)
          ((derived-mode-p 'omnigent-session-mode)
           (omnigent-session--session-id-at-point)))))
    (unless id
      (user-error "Choose a session"))
    (omnigent-transport-request
     "GET" "/v1/info"
     (lambda (status info)
       (cond
        ((not (omnigent-transport-success-p status))
         (message "%s"
                  (omnigent-transport-error-message
                   "Read server info" status info)))
        ((not
          (and (listp info)
               (eq t (alist-get 'automations_enabled info))))
         (message "Automations unavailable on this server"))
        ((not (eq t (alist-get 'scheduled_task_source_sessions info)))
         (message "This server cannot copy sessions for automations"))
        (t
         (omnigent-transport-get-session
          id
          (lambda (code session)
            (cond
             ((not
               (and (omnigent-transport-success-p code)
                    (listp session)
                    (alist-get 'agent_id session)))
              (message "%s"
                       (omnigent-transport-error-message
                        "Load source session" code session)))
             ((or (alist-get 'parent_session_id session)
                  (member
                   (alist-get 'viewer_role session)
                   '("viewer" "editor"))
                  (eq
                   t
                   (alist-get
                    'omnigent.side_chat (alist-get 'labels session))))
              (message "Choose a top-level session you own"))
             (t
              (omnigent-automation--edit
               `((source_session_id . ,id)
                 (session_mode . "new")
                 (name . ,(or (alist-get 'title session) "Review"))
                 (agent_id . ,(alist-get 'agent_id session))
                 (timezone . "UTC"))
               info)))))))))))

(defun omnigent-automation-session ()
  "Select fresh sessions, a new continuing session or an existing session."
  (interactive)
  (let ((mode
         (condition-case nil
             (completing-read "Session mode: "
                              '("New each run"
                                "Continue from first run"
                                "Continue existing")
                              nil t)
           (quit
            nil))))
    (if (equal mode "Continue existing")
        (omnigent-automations--request
         "GET"
         "/v1/sessions?limit=1000&sort_by=updated_at&order=desc&visibility=mine"
         (lambda (status body)
           (if (not
                (and (omnigent-transport-success-p status)
                     (listp body)
                     (vectorp (alist-get 'data body))))
               (message "%s"
                        (omnigent-transport-error-message
                         "Load sessions" status body))
             (let* ((options
                     (omnigent-automations--session-options
                      (alist-get 'data body)))
                    (session
                     (and options
                          (condition-case nil
                              (cdr
                               (assoc
                                (completing-read
                                 "Continue session: " options
                                 nil t)
                                options))
                            (quit
                             nil)))))
               (unless options
                 (message "No eligible sessions"))
               (when session
                 (setq omnigent-automations--agent-name nil)
                 (omnigent-automations--set 'session_mode "continue")
                 (omnigent-automations--set
                  'session_id (alist-get 'id session))
                 (omnigent-automations--set
                  'agent_id (alist-get 'agent_id session))
                 (omnigent-automations--set
                  'execution_target "connected_host")
                 (dolist (key
                          '(model_override
                            reasoning_effort
                            permission_mode
                            base_branch))
                   (omnigent-automations--set key nil))
                 (dolist (key '(host_id workspace))
                   (omnigent-automations--set
                    key (alist-get key session))))
               (omnigent-automation--resume-menu)))))
      (when mode
        (omnigent-automations--set 'session_id nil)
        (omnigent-automations--set
         'session_mode
         (if (equal mode "New each run")
             "new"
           "continue")))
      (omnigent-automation--resume-menu))))

(defun omnigent-automation-edit ()
  "Resume an existing draft or load the selected automation for editing."
  (interactive)
  (omnigent-automations--check-server)
  (let* ((id (alist-get 'id (omnigent-automations--at-point)))
         (existing (omnigent-automations--existing id)))
    (if existing
        (pop-to-buffer existing)
      (omnigent-automations--request
       "GET"
       (concat omnigent-automations--path "/" (url-hexify-string id))
       (lambda (status task)
         (cond
          ((not
            (and (omnigent-transport-success-p status)
                 (listp task)
                 (equal id (alist-get 'id task))))
           (message "%s"
                    (omnigent-transport-error-message
                     "Load automation" status task)))
          ((not (omnigent-automations--editable-p task))
           (message
            "Cannot edit generated workflow or trigger instructions"))
          ((omnigent-automations--existing id)
           (pop-to-buffer (omnigent-automations--existing id)))
          (t
           (omnigent-automation--edit
            (seq-filter
             (lambda (field)
               (memq (car field) omnigent-automations--draft-fields))
             task)
            omnigent-automations--info
            task))))))))

(provide 'omnigent)
;;; omnigent.el ends here
