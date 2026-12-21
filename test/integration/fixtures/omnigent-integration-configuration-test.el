;;; omnigent-integration-configuration-test.el --- Check Omnigent client configuration -*- lexical-binding: t; -*-

;;; Code:

(require 'ert)
(require 'omnigent)
(require 'omnigent-integration-fixture)
(require 'omnigent-integration-steps)

(defun omnigent-integration--check-session-list-option (run)
  "Check when the session list opens on the server for RUN."
  (let ((omnigent-server-url omnigent-server-url)
        (omnigent-auth-token-function nil)
        (omnigent-open-session-list-on-connect nil))
    (save-window-excursion
      (unwind-protect
          (dolist (auto-open '(nil t))
            (setq omnigent-open-session-list-on-connect auto-open)
            (omnigent-connect
             (omnigent-integration-run-server-url run))
            (if auto-open
                (ert-info
                 ("Connecting opens the session list when enabled")
                 (should
                  (window-live-p
                   (get-buffer-window "*omnigent-sessions*"))))
              (ert-info
               ("Connecting leaves the session list hidden when disabled")
               (should-not (get-buffer-window "*omnigent-sessions*")))
              (omnigent-integration-run-command
               #'omnigent-session-list)
              (ert-info
               ("The session list command opens the hidden list")
               (should
                (window-live-p
                 (get-buffer-window "*omnigent-sessions*")))))
            (ert-info
             ("Session updates connect regardless of the list display option")
             (omnigent-integration--wait
              (lambda ()
                (omnigent-session-updates-connected
                 omnigent-sessions-updates))))
            (omnigent-disconnect))
        (when omnigent-sessions-updates
          (omnigent-disconnect))))))

(defun omnigent-integration--check-agent-options (run)
  "Check that the server for RUN stores defaults and selected overrides."
  (let* ((omnigent-server-url
          (omnigent-integration-run-server-url run))
         (omnigent-auth-token-function nil)
         (omnigent-session-default-workspace
          (omnigent-integration-run-root run))
         (omnigent--create-draft nil)
         (agents
          (alist-get
           'data (omnigent-integration--get-json "/v1/agents")))
         (default-agent
          (seq-find
           (lambda (agent)
             (equal (alist-get 'name agent) "codex-native-ui"))
           agents))
         (selected-agent
          (seq-find
           (lambda (agent)
             (equal (alist-get 'name agent) "claude-native-ui"))
           agents))
         (omnigent-session-default-agent
          (alist-get 'id default-agent))
         (selected-name (alist-get 'name selected-agent))
         (omnigent-session-agent-overrides
          `((,(alist-get 'name default-agent)
             .
             ((model_override . "mock-model")
              (reasoning_effort . "low")))
            (,selected-name
             .
             ((model_override . "mock-model-alt")
              (reasoning_effort . "high")))))
         created
         (omnigent-sessions-open-hook
          (list
           (lambda (session)
             (setq created (alist-get 'id session))))))
    (ert-info
     ("Both the default and alternate agents are available")
     (should default-agent)
     (should selected-agent))
    (let ((omnigent-session-default-host
           (omnigent-integration--start-host run)))
      (unwind-protect
          (with-temp-buffer
            (dolist (select-agent '(nil t))
              (setq created nil)
              (if select-agent
                  (omnigent-integration-answering
                   `((omnigent--create-menu "a" "RET")
                     ("\\`Agent: " .
                      ,(lambda (_prompt choices)
                         (ert-info
                          ("The agent menu offers the alternate agent")
                          (should (assoc selected-name choices)))
                         selected-name)))
                   (omnigent-integration-run-command
                    #'omnigent-sessions-create '(4))
                   (ert-info
                    ("Creating a session with the selected agent succeeds")
                    (omnigent-integration--wait (lambda () created))))
                (omnigent-integration-run-command
                 #'omnigent-sessions-create))
              (let
                  ((session
                    (omnigent-integration--get-json
                     (omnigent-transport--session-path
                      (ert-info
                       ("The new session has an ID for the server lookup")
                       (omnigent-integration--wait
                        (lambda () created)))))))
                (ert-info
                 ("The session uses the configured host and workspace")
                 (should
                  (equal
                   (alist-get 'host_id session)
                   omnigent-session-default-host))
                 (should
                  (file-equal-p
                   (alist-get 'workspace session)
                   omnigent-session-default-workspace)))
                (ert-info
                 ("The server stores the chosen agent, model and reasoning effort")
                 (should
                  (equal
                   (alist-get 'agent_id session)
                   (alist-get
                    'id
                    (if select-agent
                        selected-agent
                      default-agent))))
                 (should
                  (equal
                   (alist-get 'model_override session)
                   (if select-agent
                       "mock-model-alt"
                     "mock-model")))
                 (should
                  (equal
                   (alist-get 'reasoning_effort session)
                   (if select-agent
                       "high"
                     "low")))))))
        (omnigent-disconnect)))))

(ert-deftest omnigent-integration-configuration ()
  "Check session list and session creation options on one server."
  (omnigent-integration-with-run
   run
   (omnigent-integration--check-session-list-option run)
   (omnigent-integration--check-agent-options run)))

;;; omnigent-integration-configuration-test.el ends here
