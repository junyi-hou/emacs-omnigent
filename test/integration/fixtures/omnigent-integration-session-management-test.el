;;; omnigent-integration-session-management-test.el --- Manage sessions and projects -*- lexical-binding: t; -*-

;;; Code:

(require 'ert)
(require 'omnigent)
(require 'omnigent-integration-fixture)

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
              session))))))

(defun omnigent-integration--restore-archive (id query)
  "Find ID by message QUERY, restore it, and return to the session tree."
  (let (match)
    (omnigent-sessions-search-archived
     query #'always
     (lambda (rows)
       (setq match
             (seq-find
              (lambda (row) (equal id (alist-get 'id row))) rows))))
    (omnigent-integration--wait (lambda () match))
    (cl-letf (((symbol-function 'omnigent--read-archived-session)
               (lambda () match))
              ((symbol-function 'y-or-n-p) #'always))
      (omnigent-session-search-archived))
    (omnigent-integration--wait
     (lambda ()
       (when-let* ((buffer (omnigent-sessions-buffer id)))
         (and (get-buffer-window buffer)
              (with-current-buffer buffer
                (omnigent-conversation-ready-p))))))
    (select-window (get-buffer-window "*omnigent-sessions*"))
    (omnigent-integration--wait
     (lambda () (omnigent-integration--session-row id)))))


(defun omnigent-integration--management-get-status (path)
  "Return the HTTP status for a GET of PATH."
  (let (result)
    (omnigent-transport-request
     "GET" path
     (lambda (status _body) (setq result status)))
    (omnigent-integration--wait (lambda () result))))

(ert-deftest omnigent-integration-session-management ()
  "Create, organize, archive, restore, and delete sessions and projects."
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
       (omnigent-integration--post-json
        (concat
         (omnigent-integration-run-mock-url run) "/mock/configure")
        `((match . ,(car exchange))
          (required_tools . ["exec_command"])
          (responses . [((text . ,(cdr exchange)) (stream . t))]))))
     (save-window-excursion
       (unwind-protect
           (progn
             (omnigent-connect omnigent-server-url)
             (with-current-buffer (omnigent-integration--wait
                                   (lambda ()
                                     (and (get-buffer-window
                                           "*omnigent-sessions*")
                                          (get-buffer
                                           "*omnigent-sessions*"))))
               (cl-letf (((symbol-function 'read-string)
                          (lambda (&rest _) project)))
                 (omnigent-session-create-project '(4)))
               (goto-char
                (omnigent-integration--wait
                 (lambda ()
                   (omnigent-integration--project-heading project))))
               (let* ((project-id
                       (get-text-property
                        (point) 'omnigent-session-project))
                      (id
                       (cl-letf (((symbol-function 'completing-read)
                                  (lambda (prompt &rest _)
                                    (should
                                     (string-prefix-p
                                      "Workspace on " prompt))
                                    (omnigent-integration-run-root
                                     run))))
                         (omnigent-integration--mock-session
                          run title)))
                      (session
                       (omnigent-integration--session-fields
                        id `((project_id . ,project-id))))
                      (workspace (alist-get 'workspace session))
                      (path (omnigent-transport--session-path id)))
                 (omnigent-integration--wait
                  (lambda () (omnigent-integration--session-row id)))
                 (goto-char
                  (omnigent-integration--project-heading project))
                 (cl-letf (((symbol-function 'read-string)
                            (lambda (&rest _) renamed-project)))
                   (funcall #'omnigent-session-rename-at-point))
                 (omnigent-integration--wait
                  (lambda ()
                    (omnigent-integration--project-heading
                     renamed-project)))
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
                     (should
                      (= 200
                         (omnigent-integration--wait
                          (lambda () status))))
                     (should
                      (omnigent-integration--wait
                       (lambda ()
                         (omnigent-integration--project-heading name))
                       5))))
                 (let (selected)
                   (cl-letf (((symbol-function 'completing-read)
                              (lambda (_ choices &rest _)
                                (should
                                 (assoc renamed-project choices))
                                (setq selected renamed-project))))
                     (funcall #'omnigent-session-find-project)
                     (omnigent-integration--wait
                      (lambda ()
                        (and selected
                             (equal
                              (point)
                              (omnigent-integration--project-heading
                               renamed-project)))))))
                 (funcall #'omnigent-session-toggle-tree)
                 (should-not (omnigent-integration--session-row id))
                 (funcall #'omnigent-session-toggle-tree)
                 (should (omnigent-integration--session-row id))
                 (funcall #'omnigent-session-decrease-session-limit
                          1000)
                 (omnigent-integration--wait
                  (lambda ()
                    (not (omnigent-integration--session-row id))))
                 (funcall #'omnigent-session-increase-session-limit 1)
                 (ert-info
                  ((format "Selecting session %s in %s"
                           id
                           (buffer-name)))
                  (goto-char
                   (omnigent-integration--wait
                    (lambda
                      ()
                      (omnigent-integration--session-row id)))))
                 (funcall #'omnigent-session-increase-session-limit
                          20)
                 (cl-letf (((symbol-function 'read-string)
                            (lambda (&rest _) renamed-title)))
                   (funcall #'omnigent-session-rename-at-point))
                 (omnigent-integration--session-fields
                  id `((title . ,renamed-title)))
                 (omnigent-integration--wait
                  (lambda ()
                    (and
                     (equal
                      (point) (omnigent-integration--session-row id))
                     (looking-at-p
                      (concat " *" (regexp-quote renamed-title))))))
                 (cl-letf (((symbol-function 'completing-read)
                            (lambda (_ choices &rest _)
                              (should (assoc "[Unassigned]" choices))
                              "[Unassigned]")))
                   (funcall #'omnigent-session-move-session)
                   (omnigent-integration--session-fields
                    id
                    `((project_id . :null) (workspace . ,workspace))))
                 (funcall #'omnigent-session-undo-action)
                 (omnigent-integration--session-fields
                  id `((project_id . ,project-id)))
                 (funcall #'omnigent-session-redo-action)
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
                 (cl-letf (((symbol-function 'completing-read)
                            (lambda (_ choices &rest _)
                              (should (assoc renamed-project choices))
                              renamed-project)))
                   (funcall #'omnigent-session-move-session)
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
                 (funcall #'omnigent-session-archive-at-point)
                 (omnigent-integration--session-fields
                  id '((archived . t)))
                 (omnigent-integration--wait
                  (lambda ()
                    (not (omnigent-integration--session-row id))))
                 (funcall #'omnigent-session-undo-action)
                 (omnigent-integration--session-fields
                  id '((archived . :false)))
                 (funcall #'omnigent-session-redo-action)
                 (omnigent-integration--session-fields
                  id '((archived . t)))
                 (funcall #'omnigent-session-undo-action)
                 (omnigent-integration--session-fields
                  id '((archived . :false)))
                 (omnigent-integration--wait
                  (lambda () (omnigent-integration--session-row id)))
                 (let ((conversation
                        (omnigent-integration--open-session-row id)))
                   (with-current-buffer conversation
                     (goto-char (point-max))
                     (insert prompt)
                     (funcall #'omnigent-conversation-send)
                     (omnigent-integration--wait
                      (lambda ()
                        (and
                         (equal omnigent-conversation--status "idle")
                         (omnigent-integration--message-position
                          reply))))
                     (funcall #'omnigent-generate-session-title))
                   (omnigent-integration--session-fields
                    id `((title . ,generated-title)))
                   (with-current-buffer conversation
                     (funcall #'omnigent-conversation-archive))
                   (omnigent-integration--session-fields
                    id '((archived . t)))
                   (omnigent-integration--wait
                    (lambda () (not (buffer-live-p conversation)))))
                 (select-window
                  (get-buffer-window "*omnigent-sessions*"))
                 (omnigent-integration--restore-archive id prompt)
                 (omnigent-integration--session-fields
                  id '((archived . :false)))
                 (goto-char
                  (omnigent-integration--project-heading
                   renamed-project))
                 (cl-letf (((symbol-function 'y-or-n-p)
                            (lambda (&rest _) t)))
                   (funcall #'omnigent-session-delete-at-point))
                 (omnigent-integration--wait
                  (lambda ()
                    (not
                     (omnigent-integration--project-heading
                      renamed-project))))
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
                 (cl-letf (((symbol-function 'y-or-n-p)
                            (lambda (&rest _) t)))
                   (funcall #'omnigent-session-delete-at-point))
                 (omnigent-integration--wait
                  (lambda ()
                    (not (omnigent-integration--session-row id))))
                 (should
                  (= 404
                     (omnigent-integration--management-get-status
                      path)))
                 (should
                  (= 404
                     (omnigent-integration--management-get-status
                      (concat "/v1/projects/" project-id))))
                 ;; Create from a file and delete from its conversation.
                 (let* ((file
                         (expand-file-name "management.txt"
                                           workspace))
                        (omnigent-session-use-random-worktree t)
                        (omnigent-session-default-host
                         (alist-get 'host_id session))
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
                     (setq
                      buffer-file-name file
                      default-directory
                      (concat
                       "~/"
                       (file-relative-name (file-name-directory file)
                                           (expand-file-name "~/"))))
                     (let ((omnigent-sessions-open-hook
                            (list
                             (lambda
                               (row)
                               (setq created (alist-get 'id row))))))
                       (funcall #'omnigent-sessions-create-from-file)
                       (omnigent-integration--wait
                        (lambda () created))))
                   (omnigent-integration--session-fields
                    created
                    `((workspace . ,workspace) (project_id . :null)))
                   (with-current-buffer
                       (omnigent-integration--open-session-row
                        created)
                     (cl-letf (((symbol-function 'y-or-n-p)
                                (lambda (&rest _) t)))
                       (funcall #'omnigent-delete)))
                   (omnigent-integration--wait
                    (lambda ()
                      (not
                       (omnigent-integration--session-row created))))
                   (should
                    (= 404
                       (omnigent-integration--management-get-status
                        (omnigent-transport--session-path
                         created))))))))
         (omnigent-disconnect))))))

;;; omnigent-integration-session-management-test.el ends here
