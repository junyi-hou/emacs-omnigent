;;; omnigent-integration-session-management-test.el --- Manage sessions and projects -*- lexical-binding: t; -*-

;;; Code:

(require 'ert)
(require 'omnigent)
(require 'omnigent-integration-fixture)
(require 'omnigent-integration-steps)

(defun omnigent-integration--project-heading (name)
  "Return the position of the session list heading named NAME."
  (with-current-buffer "*omnigent-sessions*"
    (save-excursion
      (goto-char (point-min))
      (while (and (not (eobp))
                  (not
                   (and (get-text-property
                         (point) 'omnigent-session-project)
                        (string-suffix-p
                         name
                         (buffer-substring-no-properties
                          (point) (line-end-position))))))
        (forward-line 1))
      (unless (eobp)
        (point)))))

(defun omnigent-integration--session-fields (id fields)
  "Wait for the client action to finish and session ID to have FIELDS."
  (ert-info
   ((format "Session %s stores the expected fields %S" id fields))
   (omnigent-integration--wait
    (lambda ()
      (unless omnigent-session--action-pending
        (let ((session
               (omnigent-integration--get-json
                (omnigent-transport--session-path id))))
          (and (seq-every-p
                (lambda (field)
                  (equal (alist-get (car field) session) (cdr field)))
                fields)
               session)))))))

(defun omnigent-integration--restore-archive (id query)
  "Find ID among recent archives, then by message QUERY, and restore it.
Decline the restoration from the recent list before typing.  Confirm it
from the search results, and return to the session tree."
  (let ((pattern (regexp-quote (format "[%s]" id))))
    (ert-info
     ("The archive picker lists the recent archive before any typing")
     (omnigent-integration-search
      #'omnigent-session-search-archived
      "Archived title or message: "
      ""
      pattern
      '(("^Unarchive and open " . nil))))
    (omnigent-integration--session-fields id '((archived . t)))
    (omnigent-integration-search
     #'omnigent-session-search-archived
     "Archived title or message: "
     query
     pattern
     '(("^Unarchive and open " . t)))
    (ert-info
     ("Restoring the session opens a ready conversation")
     (omnigent-integration--wait
      (lambda ()
        (when-let* ((buffer (omnigent-sessions-buffer id)))
          (and (get-buffer-window buffer)
               (with-current-buffer buffer
                 (omnigent-conversation-ready-p)))))))
    (select-window (get-buffer-window "*omnigent-sessions*"))
    (ert-info
     ("The restored session returns to the session tree")
     (omnigent-integration--wait
      (lambda () (omnigent-integration--session-row id))))))


(defun omnigent-integration--management-get-status (path)
  "Return the HTTP status for a GET of PATH."
  (let (result)
    (omnigent-transport-request
     "GET" path
     (lambda (status _body) (setq result status)))
    (ert-info
     ("The server returns the resource status")
     (omnigent-integration--wait (lambda () result)))))

(ert-deftest omnigent-integration-session-navigation ()
  "Open Automations and Memory from buttons in the session list."
  (omnigent-integration-with-run
   run
   (let ((omnigent-server-url
          (omnigent-integration-run-server-url run))
         (omnigent-auth-token-function nil))
     (save-window-excursion
       (omnigent-integration-run-command #'omnigent-session-list)
       (ert-info
        ("The session list opens in the sidebar")
        (should (get-buffer-window "*omnigent-sessions*")))
       (dolist (entry
                '(("◷ [Automations]" . omnigent-automation-list-mode)
                  ("◇ [Memory]" . omnigent-memory-list-mode)))
         (select-window (get-buffer-window "*omnigent-sessions*"))
         (ert-info
          ((format "RET opens %s from the sidebar" (car entry)))
          (goto-char (point-min))
          (should (search-forward (car entry) nil t))
          (beginning-of-line)
          (should
           (eq (button-get (button-at (point)) 'face) 'default))
          (omnigent-integration-press "RET")
          (should (derived-mode-p (cdr entry)))))))))

(ert-deftest omnigent-integration-session-management ()
  "Create, mute, toggle unread, organize, archive from the conversation action menu, decline and accept restoration, delete projects, decline and confirm session and worktree deletion, then create sessions from a file or the buffer directory on its matching host directly and through the creation menu."
  (omnigent-integration-with-run
   run
   (let ((omnigent-server-url
          (omnigent-integration-run-server-url run))
         (omnigent-auth-token-function nil)
         (omnigent-open-session-list-on-connect t)
         (omnigent-transport-session-limit 20)
         (omnigent--create-draft nil)
         (project "Inbox")
         (renamed-project "In progress")
         (title "Draft")
         (renamed-title "Review")
         (generated-title "Reviewed")
         (prompt "Session management title context")
         (reply "The review is ready."))
     (dolist (exchange
              (list
               (cons prompt reply)
               (cons
                "Make the title as short as possible."
                generated-title)))
       (omnigent-integration-mock-reply
        run
        (car exchange)
        `(((text . ,(cdr exchange)) (stream . t)))))
     (save-window-excursion
       (unwind-protect
           (progn
             (omnigent-connect omnigent-server-url)
             (with-current-buffer
                 (ert-info
                  ("Connecting opens the session list")
                  (omnigent-integration--wait
                   (lambda ()
                     (and (get-buffer-window "*omnigent-sessions*")
                          (get-buffer "*omnigent-sessions*")))))
               (omnigent-integration-answering
                `(("\\`New project name: " . ,project))
                (omnigent-integration-press "C" '(4)))
               (goto-char
                (ert-info
                 ("The new project appears in the session list")
                 (omnigent-integration--wait
                  (lambda ()
                    (omnigent-integration--project-heading
                     project)))))
               (let* ((project-id
                       (get-text-property
                        (point) 'omnigent-session-project))
                      (id
                       (omnigent-integration-answering
                        `(("\\`Workspace on " .
                           ,(omnigent-integration-run-root run)))
                        (omnigent-integration--mock-session
                         run title)))
                      (session
                       (omnigent-integration--session-fields
                        id `((project_id . ,project-id))))
                      (workspace (alist-get 'workspace session))
                      (path (omnigent-transport--session-path id)))
                 (ert-info
                  ("The new session appears under its project")
                  (omnigent-integration--wait
                   (lambda ()
                     (omnigent-integration--session-row id))))
                 (goto-char (omnigent-integration--session-row id))
                 (omnigent-integration-run-command
                  'omnigent-session-toggle-mute)
                 (ert-info
                  ("The server stores the mute label and the title gains [x]")
                  (omnigent-integration--wait
                   (lambda ()
                     (goto-char
                      (omnigent-integration--session-row id))
                     (and (looking-at " +\\[x\\] Draft")
                          (equal
                           (alist-get
                            'omnigent.muted
                            (alist-get
                             'labels
                             (omnigent-integration--get-json path)))
                           "1")))))
                 (omnigent-integration-run-command
                  'omnigent-session-toggle-unread)
                 (ert-info
                  ("The unread dot and mute prefix can appear together")
                  (goto-char (omnigent-integration--session-row id))
                  (should (looking-at " +\\[x\\] Draft ● ")))
                 (omnigent-integration-run-command
                  'omnigent-session-toggle-unread)
                 (ert-info
                  ("Marking the session read removes the dot")
                  (goto-char (omnigent-integration--session-row id))
                  (should-not
                   (search-forward "●" (line-end-position) t)))
                 (omnigent-integration-run-command
                  'omnigent-session-toggle-mute)
                 (ert-info
                  ("Unmuting removes the server label and prefix")
                  (omnigent-integration--wait
                   (lambda ()
                     (goto-char
                      (omnigent-integration--session-row id))
                     (and (looking-at " +Draft")
                          (not
                           (alist-get
                            'omnigent.muted
                            (alist-get
                             'labels
                             (omnigent-integration--get-json
                              path))))))))
                 (goto-char
                  (omnigent-integration--project-heading project))
                 (omnigent-integration-answering
                  `((:menu . "Rename")
                    ("\\`Project name: " . ,renamed-project))
                  (omnigent-integration-press "x"))
                 (ert-info
                  ("Renaming the project updates its heading")
                  (omnigent-integration--wait
                   (lambda ()
                     (omnigent-integration--project-heading
                      renamed-project))))
                 ;; Simulate another client. Only WebSocket or the timer
                 ;; can tell the session list about these writes.
                 (dolist (name
                          (list "External rename" renamed-project))
                   (let (status)
                     (omnigent-transport-request
                      "PATCH" (concat "/v1/projects/" project-id)
                      (lambda (code _body)
                        (setq status code))
                      `(("name" . ,name)))
                     (ert-info
                      ((format
                        "The server accepts the external rename and the list shows %s"
                        name))
                      (should
                       (= 200
                          (omnigent-integration--wait
                           (lambda () status))))
                      (should
                       (omnigent-integration--wait
                        (lambda ()
                          (omnigent-integration--project-heading
                           name))
                        5)))))
                 (let (selected)
                   (omnigent-integration-answering
                    `(("\\`Find project: " .
                       ,(lambda (_prompt choices)
                          (ert-info
                           ("The project picker offers the renamed project")
                           (should (assoc renamed-project choices)))
                          (setq selected renamed-project))))
                    (omnigent-integration-press "/")
                    (ert-info
                     ("Selecting the project moves point to its heading")
                     (omnigent-integration--wait
                      (lambda ()
                        (and selected
                             (equal
                              (point)
                              (omnigent-integration--project-heading
                               renamed-project))))))))
                 (omnigent-integration-press "TAB")
                 (ert-info
                  ("The collapsed project hides its session")
                  (should-not (omnigent-integration--session-row id)))
                 (omnigent-integration-press "TAB")
                 (ert-info
                  ("Expanding the project reveals its session")
                  (should (omnigent-integration--session-row id)))
                 (omnigent-integration-press "-" 1000)
                 (ert-info
                  ("Collapsing the project hides its session again")
                  (omnigent-integration--wait
                   (lambda ()
                     (not (omnigent-integration--session-row id)))))
                 (omnigent-integration-press "+" 1)
                 (ert-info
                  ((format "Selecting session %s in %s"
                           id
                           (buffer-name)))
                  (goto-char
                   (omnigent-integration--wait
                    (lambda
                      ()
                      (omnigent-integration--session-row id)))))
                 (omnigent-integration-press "+" 20)
                 (omnigent-integration-answering
                  `((:menu . "Rename")
                    ("\\`Session title: " . ,renamed-title))
                  (omnigent-integration-press "x"))
                 (omnigent-integration--session-fields
                  id `((title . ,renamed-title)))
                 (ert-info
                  ("Renaming the session keeps point on its updated row")
                  (omnigent-integration--wait
                   (lambda ()
                     (and
                      (equal
                       (point) (omnigent-integration--session-row id))
                      (looking-at-p
                       (concat " *" (regexp-quote renamed-title)))))))
                 (omnigent-integration-answering
                  '((:menu . "Move to project")
                    ("\\`Move session to: " .
                     (lambda (_prompt choices)
                       (ert-info
                        ("The move menu offers to remove the project assignment")
                        (should (assoc "[Unassigned]" choices)))
                       "[Unassigned]")))
                  (omnigent-integration-press "x")
                  (omnigent-integration--session-fields
                   id
                   `((project_id . :null) (workspace . ,workspace))))
                 (omnigent-integration-press "u")
                 (omnigent-integration--session-fields
                  id `((project_id . ,project-id)))
                 (omnigent-integration-press "C-r")
                 (omnigent-integration--session-fields
                  id '((project_id . :null)))
                 (ert-info
                  ((format "Selecting session %s in %s"
                           id
                           (buffer-name)))
                  (goto-char
                   (omnigent-integration--wait
                    (lambda
                      ()
                      (omnigent-integration--session-row id)))))
                 (omnigent-integration-answering
                  `((:menu . "Move to project")
                    ("\\`Move session to: " .
                     ,(lambda (_prompt choices)
                        (ert-info
                         ("The move menu offers the renamed project")
                         (should (assoc renamed-project choices)))
                        renamed-project)))
                  (omnigent-integration-press "x")
                  (omnigent-integration--session-fields
                   id `((project_id . ,project-id))))
                 (ert-info
                  ((format "Selecting session %s in %s"
                           id
                           (buffer-name)))
                  (goto-char
                   (omnigent-integration--wait
                    (lambda
                      ()
                      (omnigent-integration--session-row id)))))
                 (omnigent-integration-answering
                  '((:menu . "Archive")
                    ("Archive session .*\\? \\'" . t))
                  (omnigent-integration-press "x"))
                 (omnigent-integration--session-fields
                  id '((archived . t)))
                 (ert-info
                  ("Archiving removes the session from the tree")
                  (omnigent-integration--wait
                   (lambda ()
                     (not (omnigent-integration--session-row id)))))
                 (omnigent-integration-press "u")
                 (omnigent-integration--session-fields
                  id '((archived . :false)))
                 (omnigent-integration-press "C-r")
                 (omnigent-integration--session-fields
                  id '((archived . t)))
                 (omnigent-integration-press "u")
                 (omnigent-integration--session-fields
                  id '((archived . :false)))
                 (ert-info
                  ("Undo restores the session row after redo")
                  (omnigent-integration--wait
                   (lambda ()
                     (omnigent-integration--session-row id))))
                 (let ((conversation
                        (omnigent-integration--open-session-row id)))
                   (with-current-buffer conversation
                     (goto-char (point-max))
                     (insert prompt)
                     (omnigent-integration-press "C-c C-c")
                     (ert-info
                      ("The restored session receives a reply and becomes idle")
                      (omnigent-integration--wait
                       (lambda ()
                         (and
                          (equal omnigent-conversation--status "idle")
                          (omnigent-integration--message-position
                           reply)))))
                     (omnigent-integration-press "C-c C-t"))
                   (omnigent-integration--session-fields
                    id `((title . ,generated-title)))
                   (with-current-buffer conversation
                     (omnigent-integration-answering
                      '((:menu . "Archive")
                        ("Archive session .*\\? \\'" . t))
                      (omnigent-integration-press "C-c C-x")))
                   (omnigent-integration--session-fields
                    id '((archived . t)))
                   (ert-info
                    ("Archiving closes the conversation buffer")
                    (omnigent-integration--wait
                     (lambda () (not (buffer-live-p conversation))))))
                 (select-window
                  (get-buffer-window "*omnigent-sessions*"))
                 (omnigent-integration--restore-archive id prompt)
                 (omnigent-integration--session-fields
                  id '((archived . :false)))
                 (goto-char
                  (omnigent-integration--project-heading
                   renamed-project))
                 (omnigent-integration-answering
                  '((:menu . "Delete")
                    ("\\`Archive and unassign all sessions" . t))
                  (omnigent-integration-press "x"))
                 (ert-info
                  ("Deleting the project removes its heading")
                  (omnigent-integration--wait
                   (lambda ()
                     (not
                      (omnigent-integration--project-heading
                       renamed-project)))))
                 (omnigent-integration--session-fields
                  id '((archived . t) (project_id . :null)))
                 (omnigent-integration--restore-archive id prompt)
                 (ert-info
                  ((format "Selecting session %s in %s"
                           id
                           (buffer-name)))
                  (goto-char
                   (omnigent-integration--wait
                    (lambda
                      ()
                      (omnigent-integration--session-row id)))))
                 (omnigent-integration-answering
                  '((:menu . "Delete")
                    ("Permanently delete session .*worktrees and local Git branches.*unmerged commits"
                     .
                     nil))
                  (omnigent-integration-press "x"))
                 (ert-info
                  ("Declining deletion keeps the session in the list and on the server")
                  (should (omnigent-integration--session-row id))
                  (should
                   (= 200
                      (omnigent-integration--management-get-status
                       path))))
                 (omnigent-integration-answering
                  '((:menu . "Delete")
                    ("Permanently delete session .*worktrees and local Git branches.*unmerged commits"
                     .
                     t))
                  (omnigent-integration-press "x"))
                 (ert-info
                  ("The deleted session disappears from the list")
                  (omnigent-integration--wait
                   (lambda ()
                     (not (omnigent-integration--session-row id)))))
                 (ert-info
                  ("The server no longer finds the deleted session")
                  (should
                   (= 404
                      (omnigent-integration--management-get-status
                       path))))
                 (ert-info
                  ("The server no longer finds the deleted project")
                  (should
                   (= 404
                      (omnigent-integration--management-get-status
                       (concat "/v1/projects/" project-id)))))
                 ;; Create from a file or directory, directly and through the
                 ;; creation menu, and delete from its conversation.
                 (dolist (source '(file menu directory))
                   (let* ((prefix (and (eq source 'menu) '(4)))
                          (file
                           (expand-file-name "management.txt"
                                             workspace))
                          (omnigent-session-use-random-worktree t)
                          (omnigent-session-default-host
                           "unrelated-host")
                          (omnigent-session-default-agent
                           (alist-get 'agent_id session))
                          (omnigent-session-agent-overrides
                           '(("codex-native-ui" .
                              ((model_override . "mock-model")
                               (title . "Session from file")))))
                          created)
                     (with-temp-file file
                       (insert "Session workspace\n"))
                     (with-temp-buffer
                       (setq buffer-file-name
                             (unless (eq source 'directory)
                               file)
                             default-directory
                             (concat
                              "~/"
                              (file-relative-name
                               (file-name-directory file)
                               (expand-file-name "~/"))))
                       (let ((omnigent-sessions-open-hook
                              (list
                               (lambda (row)
                                 (setq
                                  created (alist-get 'id row))))))
                         (let (omnigent-integration--asked)
                           (omnigent-integration-answering
                            '((omnigent--create-menu "RET"))
                            (omnigent-integration-run-command
                             #'omnigent-sessions-create-from-file
                             prefix)
                            (ert-info
                             ((format
                               "Creating a session from %S with prefix %S opens the new session"
                               source prefix))
                             (omnigent-integration--wait
                              (lambda () created)))
                            (ert-info
                             ((format
                               "Prefix %S decides whether the creation menu opens"
                               prefix))
                             (should
                              (eq
                               (and prefix t)
                               (and
                                (member
                                 "Menu omnigent--create-menu key RET"
                                 omnigent-integration--asked)
                                t))))))))
                     (omnigent-integration--session-fields
                      created
                      `((workspace . ,workspace)
                        (project_id . :null)))
                     (with-current-buffer
                         (omnigent-integration--open-session-row
                          created)
                       (omnigent-integration-answering
                        '(("Permanently delete session .*worktrees and local Git branches.*unmerged commits"
                           .
                           t))
                        (omnigent-integration-press "C-c C-d")))
                     (ert-info
                      ("Permanent deletion removes the session from the list and server")
                      (omnigent-integration--wait
                       (lambda ()
                         (not
                          (omnigent-integration--session-row
                           created))))
                      (should
                       (= 404
                          (omnigent-integration--management-get-status
                           (omnigent-transport--session-path
                            created))))))))))
         (omnigent-disconnect))))))

(ert-deftest
    omnigent-integration-session-management-fork-from-response
    ()
  "Fork through the first response and open the truncated conversation."
  (omnigent-integration-with-run
   run
   (let* ((omnigent-server-url
           (omnigent-integration-run-server-url run))
          (omnigent-auth-token-function nil)
          (omnigent-open-session-list-on-connect t)
          (first-prompt "Fork fixture keep this turn")
          (first-reply "This reply belongs in the fork.")
          (second-prompt "Fork fixture leave this turn behind")
          (second-reply "This reply stays in the source."))
     (omnigent-integration-mock-reply
      run
      "Fork fixture"
      `(((text . ,first-reply)) ((text . ,second-reply))))
     (save-window-excursion
       (unwind-protect
           (progn
             (omnigent-connect omnigent-server-url)
             (let* ((source
                     (omnigent-integration--mock-session
                      run "Fork journey"))
                    (source-buffer
                     (omnigent-integration--open-session-row source)))
               (with-current-buffer source-buffer
                 (dolist (turn
                          (list
                           (cons first-prompt first-reply)
                           (cons second-prompt second-reply)))
                   (goto-char (point-max))
                   (insert (car turn))
                   (omnigent-integration-press "C-c C-c")
                   (ert-info
                    ((format "The source turn finishes with reply %S"
                             (cdr turn)))
                    (omnigent-integration--wait
                     (lambda ()
                       (and (omnigent-integration--message-position
                             (cdr turn))
                            (eq
                             (omnigent-integration--session-row-face
                              source)
                             'omnigent-default))))))
                 (let* ((items
                         (alist-get
                          'data
                          (omnigent-integration--get-json
                           (format
                            "/v1/sessions/%s/items?type=message"
                            source))))
                        (first-answer
                         (seq-find
                          (lambda (item)
                            (and (equal
                                  (alist-get 'role item) "assistant")
                                 (string-search
                                  first-reply (json-encode item))))
                          items))
                        (response-id
                         (alist-get 'response_id first-answer)))
                   (ert-info
                    ("The first response has an ID for the fork")
                    (should (stringp response-id)))
                   (omnigent-integration-answering
                    `((omnigent--create-menu "H" "RET")
                      ("\\`Fork through response: " .
                       ,(lambda (_prompt choices)
                          (ert-info
                           ("The fork picker offers the selected response")
                           (should (member response-id choices)))
                          response-id)))
                    (omnigent-integration-press "C-c C-f" '(4))
                    (ert-info
                     ("Forking opens a different conversation")
                     (omnigent-integration--wait
                      (lambda ()
                        (with-current-buffer (window-buffer
                                              (selected-window))
                          (and (derived-mode-p
                                'omnigent-conversation-mode)
                               (not
                                (equal
                                 omnigent-conversation-session-id
                                 source)))))
                      40)))))
               (let
                   ((fork
                     (ert-info
                      ("The fork becomes ready in the selected window")
                      (omnigent-integration--wait
                       (lambda ()
                         (with-current-buffer (window-buffer
                                               (selected-window))
                           (and
                            (derived-mode-p
                             'omnigent-conversation-mode)
                            (not
                             (equal
                              omnigent-conversation-session-id
                              source))
                            (not buffer-read-only)
                            (omnigent-integration--message-position
                             first-reply)
                            omnigent-conversation-session-id)))
                       40))))
                 (ert-info
                  ("The fork appears in the session list")
                  (should
                   (omnigent-integration--wait
                    (lambda
                      ()
                      (omnigent-integration--session-row fork)))))
                 (ert-info
                  ("The original session stays in the list")
                  (should (omnigent-integration--session-row source)))
                 (with-current-buffer (omnigent-sessions-buffer fork)
                   (let ((prompt
                          (omnigent-integration--message-position
                           first-prompt))
                         (reply
                          (omnigent-integration--message-position
                           first-reply)))
                     (ert-info
                      ("The fork shows the first prompt before its single reply")
                      (should (< prompt reply))
                      (should
                       (= 1
                          (how-many (regexp-quote first-reply)
                                    (point-min)
                                    (point-max))))))
                   (ert-info
                    ("The fork excludes the later turn")
                    (should-not
                     (omnigent-integration--message-position
                      second-prompt))
                    (should-not
                     (omnigent-integration--message-position
                      second-reply))))
                 (with-current-buffer source-buffer
                   (ert-info
                    ("The original conversation still includes the second reply")
                    (should
                     (omnigent-integration--message-position
                      second-reply)))))))
         (omnigent-disconnect))))))

(ert-deftest omnigent-integration-session-management-move-workspace ()
  "Change the runner workspace and keep the same conversation and unsent draft."
  (omnigent-integration-with-run
   run
   (let ((omnigent-server-url
          (omnigent-integration-run-server-url run))
         (omnigent-auth-token-function nil)
         (omnigent-open-session-list-on-connect t)
         (destination
          (expand-file-name "destination"
                            (omnigent-integration-run-root run))))
     (make-directory destination)
     (save-window-excursion
       (unwind-protect
           (progn
             (omnigent-connect omnigent-server-url)
             (let* ((id
                     (omnigent-integration--mock-session
                      run "Move workspace"))
                    (buffer
                     (omnigent-integration--open-session-row id)))
               (with-current-buffer buffer
                 (goto-char (point-max))
                 (insert "Keep this draft")
                 (omnigent-integration-answering
                  `((omnigent--move-menu "w" "RET")
                    ("\\`Workspace on " . ,destination)
                    ("\\`\\(?:Move\\|Reconnect\\) to " . t))
                  (omnigent-integration-press "C-c C-h")
                  (ert-info
                   ("The moved conversation is ready in the destination workspace")
                   (omnigent-integration--wait
                    (lambda ()
                      (and
                       (omnigent-conversation-ready-p)
                       (file-equal-p
                        (alist-get
                         'workspace omnigent-conversation-header-data)
                        destination))))))
                 (ert-info
                  ("Moving preserves the session ID")
                  (should
                   (equal id omnigent-conversation-session-id)))
                 (goto-char (point-max))
                 (ert-info
                  ("The moved conversation retains the unsent draft")
                  (should
                   (search-backward "Keep this draft" nil t))))))
         (omnigent-disconnect))))))

(ert-deftest omnigent-integration-session-management-parent-session ()
  "Exclude archived parents and create a child on the selected runner."
  (omnigent-integration-with-run
   run
   (let ((omnigent-server-url
          (omnigent-integration-run-server-url run))
         (omnigent-auth-token-function nil)
         (omnigent-open-session-list-on-connect nil)
         (omnigent--create-draft nil)
         (omnigent--create-draft-agent-overrides nil))
     (save-window-excursion
       (unwind-protect
           (progn
             (omnigent-connect omnigent-server-url)
             (let* ((id
                     (omnigent-integration--mock-session
                      run "Parent"))
                    (parent
                     (omnigent-integration--get-json
                      (omnigent-transport--session-path id)))
                    (archived-id
                     (omnigent-integration--mock-session
                      run "Archived"))
                    (choice (format "Parent [%s]" id))
                    (archived-choice
                     (format "Archived [%s]" archived-id))
                    (omnigent-session-default-agent
                     (alist-get 'agent_id parent))
                    (omnigent-session-default-host-type "managed")
                    archive-status
                    child
                    (omnigent-sessions-open-hook
                     (list (lambda (session) (setq child session)))))
               (omnigent-transport-set-session-archived
                archived-id
                t
                (lambda (status _) (setq archive-status status)))
               (ert-info
                ("The server archives the session to exclude from parent selection")
                (omnigent-integration--wait
                 (lambda () archive-status))
                (should
                 (omnigent-transport-success-p archive-status)))
               (omnigent-integration-answering
                `((omnigent--create-menu "p" "RET")
                  ("\\`Parent session: " .
                   ,(lambda (_prompt table)
                      (let ((choices (all-completions "" table)))
                        (ert-info
                         ("The parent picker offers the active session and omits the archived one")
                         (should (member choice choices))
                         (should-not
                          (member archived-choice choices))))
                      choice)))
                (omnigent-integration-run-command
                 #'omnigent-sessions-create '(4))
                (ert-info
                 ("The new child session opens")
                 (omnigent-integration--wait (lambda () child))))
               (ert-info
                ("The child references the selected parent and shares its runner")
                (should
                 (equal (alist-get 'parent_session_id child) id))
                (should (stringp (alist-get 'runner_id parent)))
                (should
                 (equal
                  (alist-get 'runner_id child)
                  (alist-get 'runner_id parent))))))
         (omnigent-disconnect))))))

;;; omnigent-integration-session-management-test.el ends here
