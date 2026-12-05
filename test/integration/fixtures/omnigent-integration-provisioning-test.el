;;; omnigent-integration-provisioning-test.el --- Check managed provisioning -*- lexical-binding: t; -*-

;;; Code:

(require 'ert)
(require 'omnigent)
(require 'omnigent-integration-fixture)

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
  "Return the displayed sandbox status in the current conversation."
  (when (overlayp omnigent-conversation--sandbox-overlay)
    (overlay-get
     omnigent-conversation--sandbox-overlay 'before-string)))

(ert-deftest omnigent-integration-managed-provisioning ()
  "Get a reply to the first managed message and reuse the provisioned host."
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
           (omnigent-auth-method 'none)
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
       (omnigent-integration--post-json
        (concat
         (omnigent-integration-run-mock-url run) "/mock/configure")
        `((match . ,prompt)
          (responses . [((text . ,reply) (stream . t))])))
       (save-window-excursion
         (unwind-protect
             (progn
               (omnigent-connect omnigent-server-url)
               (funcall #'omnigent-sessions-create)
               (setq buffer
                     (omnigent-integration--wait
                      (lambda ()
                        (let ((selected
                               (window-buffer (selected-window))))
                          (with-current-buffer selected
                            (and (derived-mode-p
                                  'omnigent-conversation-mode)
                                 selected))))))
               (setq id
                     (buffer-local-value
                      'omnigent-conversation-session-id buffer))
               (with-current-buffer buffer
                 (let
                     ((first
                       (omnigent-integration--wait
                        (lambda ()
                          (let
                              ((display
                                (omnigent-integration--sandbox-display)))
                            (and display
                                 (string-match-p
                                  "Provisioning sandbox" display)
                                 display))))))
                   (omnigent-integration--wait
                    (lambda ()
                      (let ((display
                             (omnigent-integration--sandbox-display)))
                        (and display (not (equal display first))))))))
               (kill-buffer buffer)
               (omnigent-conversation-open id)
               (setq buffer (omnigent-sessions-buffer id))
               (with-current-buffer buffer
                 (omnigent-integration--wait
                  (lambda ()
                    (and (omnigent-conversation-ready-p)
                         (string-match-p
                          "Provisioning sandbox"
                          (or (omnigent-integration--sandbox-display)
                              "")))))
                 (goto-char (point-max))
                 (insert prompt)
                 (funcall #'omnigent-conversation-send)
                 (omnigent-integration--wait
                  (lambda ()
                    (and (omnigent-conversation-ready-p)
                         (omnigent-integration--message-position
                          (concat "[queued] > " prompt)))))
                 (let ((session
                        (omnigent-integration--get-json
                         (omnigent-transport--session-path id))))
                   (should
                    (equal
                     (alist-get
                      'stage (alist-get 'sandbox_status session))
                     "provisioning"))
                   (setq requested-host
                         (alist-get
                          'omnigent.sandbox.requested_host_id
                          (alist-get 'labels session)))
                   (should (stringp requested-host))
                   (should (eq (alist-get 'host_id session) :null))
                   (should
                    (equal
                     (mapcar
                      (lambda (item)
                        (alist-get
                         'text (car (alist-get 'content item))))
                      (alist-get 'pending_inputs session))
                     (list prompt))))
                 (goto-char (point-max))
                 (insert draft)
                 (omnigent-integration--post-json
                  (concat
                   omnigent-server-url "/__test/provision/release")
                  '())
                 (omnigent-integration--wait
                  (lambda ()
                    (and
                     (not buffer-read-only)
                     (not (omnigent-integration--sandbox-display))))
                  30)
                 (ert-info
                  ("Wait for the reply to the prompt sent during provisioning")
                  (omnigent-integration--wait
                   (lambda ()
                     (and
                      (omnigent-integration--message-position reply)
                      (not
                       (omnigent-integration--message-position
                        (concat "[queued] > " prompt)))))))
                 (should
                  (string-suffix-p
                   (concat "> " draft) (buffer-string))))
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
                 (should (equal host requested-host))
                 (should (stringp workspace))
                 ;; Provisioning can finish before the host answers filesystem
                 ;; requests.  Wait before submitting another session.
                 (let ((path
                        (omnigent-sessions--filesystem-path
                         host workspace)))
                   (omnigent-integration--wait
                    (lambda ()
                      (ignore-errors
                        (omnigent-integration--get-json path)))))
                 (omnigent-session-list)
                 (with-current-buffer "*omnigent-sessions*"
                   (goto-char
                    (omnigent-integration--wait
                     (lambda ()
                       (omnigent-integration--session-row id))))
                   (let ((omnigent-session-default-host-type
                          "external"))
                     (cl-letf (((symbol-function
                                 'omnigent--create-menu)
                                #'ignore))
                       (omnigent-sessions-create '(4))
                       (omnigent-integration--wait
                        (lambda ()
                          (equal
                           (alist-get
                            'workspace (cdr omnigent--create-draft))
                           workspace))))
                     (omnigent--create-submit)))
                 (omnigent-integration--wait (lambda () created))
                 (let ((session
                        (omnigent-integration--get-json
                         (omnigent-transport--session-path created))))
                   (should (equal (alist-get 'host_id session) host))
                   (should
                    (file-equal-p
                     (alist-get 'workspace session) workspace))
                   (should (stringp (alist-get 'runner_id session)))
                   (should-not
                    (equal
                     (alist-get 'runner_id session)
                     (alist-get 'runner_id source))))))
           (when (buffer-live-p buffer)
             (kill-buffer buffer))
           (ignore-errors
             (omnigent-integration--post-json
              (concat omnigent-server-url "/__test/host/stop") '()))
           (omnigent-disconnect)))))))

;;; omnigent-integration-provisioning-test.el ends here
