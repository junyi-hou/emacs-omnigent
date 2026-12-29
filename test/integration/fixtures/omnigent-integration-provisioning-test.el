;;; omnigent-integration-provisioning-test.el --- Check managed provisioning -*- lexical-binding: t; -*-

;;; Code:

(require 'ert)
(require 'omnigent)
(require 'omnigent-integration-fixture)
(require 'omnigent-integration-steps)

(defun omnigent-integration--managed-server-command
    (omnigent root port)
  "Start the upstream local managed launcher beside OMNIGENT in ROOT on PORT."
  (let ((url (format "http://127.0.0.1:%d" port)))
    (list
     (expand-file-name "python" (file-name-directory omnigent))
     "-m"
     "tests.e2e_ui.start_session._managed_replica_server"
     "a"
     "--root"
     root
     "--port"
     (number-to-string port)
     "--replica-a"
     url
     "--replica-b"
     url)))

(defun omnigent-integration--sandbox-display ()
  "Return the sandbox status block text in the current conversation, or nil.
Compare block IDs with `equal', since each render makes a new ID string."
  (save-excursion
    (goto-char omnigent-conversation--pending-start)
    (when-let* ((match
                 (text-property-search-forward
                  'omnigent-conversation-block
                  "sandbox:" t))
                ((<= (prop-match-end match)
                     omnigent-conversation--composer-label)))
      (string-trim
       (buffer-substring-no-properties
        (prop-match-beginning match) (prop-match-end match))))))

(defun omnigent-integration--sandbox-spinner ()
  "Return the spinner frame before the sandbox status block, or nil."
  (when-let* ((overlay
               (alist-get
                "sandbox:" omnigent-conversation--status-overlays
                nil nil #'equal)))
    (overlay-get overlay 'line-prefix)))

(ert-deftest omnigent-integration-managed-provisioning ()
  "Get a managed reply, read a workspace file, and reuse the provisioned host."
  (let ((omnigent-integration--server-command
         #'omnigent-integration--managed-server-command)
        (omnigent-integration--server-environment
         '("OMNIGENT_LOCAL_SINGLE_USER=1"
           "OMNIGENT_SKIP_ONBOARD=1"
           "OMNIGENT_FEATURES=-automations_v2")))
    (omnigent-integration-with-run
     run
     (let ((omnigent-server-url
            (omnigent-integration-run-server-url run))
           (omnigent-auth-token-function nil)
           (omnigent-open-session-list-on-connect nil)
           (omnigent-session-default-host-type "managed")
           (omnigent-session-default-sandbox
            '((sandbox_provider . "modal")))
           (omnigent-session-default-agent "codex-native-ui")
           (omnigent-session-agent-overrides
            '(("codex-native-ui"
               .
               ((model_override . "mock-model")))))
           (omnigent--create-draft nil)
           (prompt "Managed session queued prompt")
           (reply "The managed sandbox received its first prompt.")
           (draft "Managed session draft")
           id
           requested-host
           buffer)
       (omnigent-integration-mock-reply
        run prompt
        `(((text . ,reply) (stream . t))) [])
       (save-window-excursion
         (unwind-protect
             (progn
               (omnigent-connect omnigent-server-url)
               (omnigent-integration-run-command
                #'omnigent-sessions-create)
               (setq
                buffer
                (ert-info
                 ("Creating a managed session opens its conversation")
                 (omnigent-integration--wait
                  (lambda ()
                    (let ((selected
                           (window-buffer (selected-window))))
                      (with-current-buffer selected
                        (and (derived-mode-p
                              'omnigent-conversation-mode)
                             selected)))))))
               (setq id
                     (buffer-local-value
                      'omnigent-conversation-session-id buffer))
               (with-current-buffer buffer
                 (let
                     ((first
                       (ert-info
                        ("The conversation shows the initial provisioning status")
                        (omnigent-integration--wait
                         (lambda ()
                           (let
                               ((display
                                 (omnigent-integration--sandbox-display)))
                             (and display
                                  (string-match-p
                                   "Provisioning sandbox" display)
                                  display)))))))
                   (ert-info
                    ("The sandbox status block animates while provisioning progresses")
                    (let ((frame
                           (omnigent-integration--sandbox-spinner)))
                      (omnigent-integration--wait
                       (lambda ()
                         (let
                             ((current
                               (omnigent-integration--sandbox-spinner)))
                           (or
                            (not
                             (equal
                              (omnigent-integration--sandbox-display)
                              first))
                            (and current
                                 (not (equal current frame)))))))))))
               (kill-buffer buffer)
               (omnigent-conversation-open id)
               (setq buffer (omnigent-sessions-buffer id))
               (with-current-buffer buffer
                 (ert-info
                  ("The composer becomes ready while provisioning continues")
                  (omnigent-integration--wait
                   (lambda ()
                     (and (omnigent-conversation-ready-p)
                          (string-match-p
                           "Provisioning sandbox"
                           (or (omnigent-integration--sandbox-display)
                               ""))))))
                 (goto-char (point-max))
                 (insert prompt)
                 (omnigent-integration-press "C-c C-c")
                 (ert-info
                  ("The prompt appears as a steering message during provisioning")
                  (omnigent-integration--wait
                   (lambda ()
                     (and (omnigent-conversation-ready-p)
                          (omnigent-integration--message-position
                           (concat "[steering] > " prompt))))))
                 (let ((session
                        (omnigent-integration--get-json
                         (omnigent-transport--session-path id))))
                   (ert-info
                    ("The server reports the provisioning stage")
                    (should
                     (equal
                      (alist-get
                       'stage (alist-get 'sandbox_status session))
                      "provisioning")))
                   (setq requested-host
                         (alist-get
                          'omnigent.sandbox.requested_host_id
                          (alist-get 'labels session)))
                   (ert-info
                    ("The server records the requested host and prompt before assigning a host")
                    (should (stringp requested-host))
                    (should (eq (alist-get 'host_id session) :null))
                    (should
                     (equal
                      (mapcar
                       (lambda (item)
                         (alist-get
                          'text (car (alist-get 'content item))))
                       (alist-get 'pending_inputs session))
                      (list prompt)))))
                 (goto-char (point-max))
                 (insert draft)
                 (omnigent-integration--post-json
                  (concat
                   omnigent-server-url "/__test/provision/release")
                  '())
                 (ert-info
                  ("Provisioning clears the status and enables editing")
                  (omnigent-integration--wait
                   (lambda ()
                     (and
                      (not buffer-read-only)
                      (not (omnigent-integration--sandbox-display))))
                   30))
                 (ert-info
                  ("Wait for the reply to the prompt sent during provisioning")
                  (omnigent-integration--wait
                   (lambda ()
                     (and
                      (omnigent-integration--message-position reply)
                      (not
                       (omnigent-integration--message-position
                        (concat "[steering] > " prompt)))))))
                 (ert-info
                  ("The draft survives the end of provisioning")
                  (should
                   (string-suffix-p
                    (concat "> " draft) (buffer-string)))))
               (let* ((source
                       (omnigent-integration--get-json
                        (omnigent-transport--session-path id)))
                      (host (alist-get 'host_id source))
                      (workspace (alist-get 'workspace source))
                      created
                      (omnigent-sessions-open-hook
                       (cons
                        (lambda (row)
                          (setq created (alist-get 'id row)))
                        omnigent-sessions-open-hook)))
                 (ert-info
                  ("The session uses the requested host and has a workspace")
                  (should (equal host requested-host))
                  (should (stringp workspace)))
                 ;; Provisioning can finish before the host answers filesystem
                 ;; requests.  Wait before submitting another session.
                 (let ((path
                        (omnigent-sessions--filesystem-path
                         host workspace)))
                   (ert-info
                    ("The provisioned host answers workspace requests")
                    (omnigent-integration--wait
                     (lambda ()
                       (ignore-errors
                         (omnigent-integration--get-json path))))))
                 (let* ((path "managed-workspace.txt")
                        (contents "Managed workspace file contents\n")
                        (omnigent-host-address-function
                         (lambda (_context) (error "No SSH mapping")))
                        listing
                        preview)
                   (with-temp-file (expand-file-name path workspace)
                     (insert contents))
                   (omnigent-workspace-list-directory
                    id ""
                    (lambda (status body)
                      (setq listing (cons status body))))
                   (ert-info
                    ("The workspace listing includes the expected file")
                    (omnigent-integration--wait (lambda () listing))
                    (should
                     (omnigent-transport-success-p (car listing)))
                    (should
                     (seq-find
                      (lambda (entry)
                        (equal (alist-get 'name entry) path))
                      (cdr listing))))
                   (unwind-protect
                       (with-current-buffer buffer
                         (omnigent-integration-answering
                          ;; Hosts without file search browse one
                          ;; directory per prompt: "Workspace file /DIR/: ".
                          `(("\\`Workspace file\\(?: /\\([^:]*\\)\\)?: "
                             .
                             ,(lambda (prompt table)
                                (let
                                    ((choice
                                      (if (string-match
                                           "\\`Workspace file /\\([^:]*\\): "
                                           prompt)
                                          (let
                                              ((rest
                                                (string-remove-prefix
                                                 (match-string 1
                                                               prompt)
                                                 path)))
                                            (if (string-match
                                                 "\\`[^/]*/" rest)
                                                (match-string 0 rest)
                                              rest))
                                        path)))
                                  (ert-info
                                   ("The file picker offers the requested path component")
                                   (should
                                    (member
                                     choice
                                     (all-completions "" table))))
                                  choice))))
                          (omnigent-integration-run-command
                           #'omnigent-workspace-find-file)
                          (ert-info
                           ("Selecting the file opens a workspace preview")
                           (omnigent-integration--wait
                            (lambda ()
                              (seq-find
                               (lambda (candidate)
                                 (buffer-local-value
                                  'omnigent--workspace-file-source
                                  candidate))
                               (buffer-list))))))
                         (setq
                          preview
                          (ert-info
                           ("The preview belongs to the selected workspace file")
                           (omnigent-integration--wait
                            (lambda ()
                              (seq-find
                               (lambda (candidate)
                                 (equal
                                  (buffer-local-value
                                   'omnigent--workspace-file-source
                                   candidate)
                                  (list
                                   omnigent-transport--generation
                                   id
                                   path)))
                               (buffer-list))))))
                         (with-current-buffer preview
                           (ert-info
                            ("The editable local copy shows the remote file contents")
                            (should-not buffer-read-only)
                            (should-not
                             (file-remote-p buffer-file-name))
                            (should
                             (equal (buffer-string) contents)))))
                     (when (buffer-live-p preview)
                       (kill-buffer preview))))
                 (omnigent-session-list)
                 (with-current-buffer "*omnigent-sessions*"
                   (goto-char
                    (ert-info
                     ("The provisioned session appears in the session list")
                     (omnigent-integration--wait
                      (lambda
                        ()
                        (omnigent-integration--session-row id)))))
                   ;; External creation reuses the selected row's host.
                   (let ((omnigent-session-default-host-type
                          "external"))
                     (omnigent-sessions-create)))
                 (ert-info
                  ("The second session opens in the provisioned workspace")
                  (omnigent-integration--wait (lambda () created)))
                 (let ((session
                        (omnigent-integration--get-json
                         (omnigent-transport--session-path created))))
                   (ert-info
                    ("The second session reuses the host and workspace with a new runner")
                    (should (equal (alist-get 'host_id session) host))
                    (should
                     (file-equal-p
                      (alist-get 'workspace session) workspace))
                    (should (stringp (alist-get 'runner_id session)))
                    (should-not
                     (equal
                      (alist-get 'runner_id session)
                      (alist-get 'runner_id source)))))))
           (when (buffer-live-p buffer)
             (kill-buffer buffer))
           (ignore-errors
             (omnigent-integration--post-json
              (concat omnigent-server-url "/__test/host/stop") '()))
           (omnigent-disconnect)))))))

;;; omnigent-integration-provisioning-test.el ends here
