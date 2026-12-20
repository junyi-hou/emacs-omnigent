;;; omnigent-integration-settings-test.el --- Change conversation settings -*- lexical-binding: t; -*-

;;; Code:

(require 'ert)
(require 'omnigent)
(require 'omnigent-integration-fixture)
(require 'omnigent-integration-steps)

(defun omnigent-integration--wait-for-setting (id field value header)
  "Wait for session ID to report FIELD as VALUE and display HEADER."
  (let ((path (omnigent-transport--session-path id)))
    (omnigent-integration--wait
     (lambda ()
       (and (string-search header header-line-format)
            (equal
             (alist-get field (omnigent-integration--get-json path))
             value))))))

(defun omnigent-integration--send-slash (command)
  "Submit slash COMMAND from the conversation composer."
  (goto-char (point-max))
  (insert command)
  (omnigent-integration-press "C-c C-c"))

(defun omnigent-integration--log-clear-failure (window events)
  "Log the state after /clear did not open a new session in WINDOW.
EVENTS lists the session events of the source conversation as
\(TIME NAME DATA)."
  (message "/clear failure: window live %S showing %S"
           (window-live-p window)
           (and (window-live-p window)
                (buffer-name (window-buffer window))))
  (dolist (event (seq-remove
                  (lambda (event)
                    (equal (nth 1 event) "session.heartbeat"))
                  events))
    (message "/clear failure: event %.3f %s %S"
             (nth 0 event) (nth 1 event) (nth 2 event)))
  (dolist (buffer (buffer-list))
    (with-current-buffer buffer
      (when (derived-mode-p 'omnigent-conversation-mode)
        (message
         "/clear failure: %s id %s ready %S loading %S connected %S invalid %S status %S"
         (buffer-name) omnigent-conversation-session-id
         (omnigent-conversation-ready-p)
         omnigent-conversation--loading
         omnigent-conversation--connected
         omnigent-conversation--invalid
         omnigent-conversation--status)))))

(defun omnigent-integration--check-other-slash-commands (id)
  "Check the remaining built-in slash commands from session ID."
  (dolist (command '("/context" "/mcp" "/permissions" "/help"))
    (omnigent-integration--send-slash command)
    (should (string-suffix-p (concat "> " command) (buffer-string)))
    (delete-region (- (point-max) (length command)) (point-max)))
  (let ((omnigent-side-chat-display-action
         '(display-buffer-in-side-window (side . right))))
    (dolist (command '("/side" "/btw"))
      (save-window-excursion
        (omnigent-integration--send-slash command)
        (omnigent-integration--wait
         (lambda ()
           (and (string-suffix-p "> " (buffer-string))
                (seq-some
                 (lambda (window)
                   (with-current-buffer (window-buffer window)
                     (and (derived-mode-p 'omnigent-conversation-mode)
                          (not
                           (equal
                            id omnigent-conversation-session-id))
                          (eq
                           (window-parameter window 'window-side)
                           'right))))
                 (window-list))))))))
  (let* ((source
          (omnigent-integration--get-json
           (omnigent-transport--session-path id)))
         (omnigent-session-default-agent (alist-get 'agent_id source))
         created
         (omnigent-sessions-open-hook
          (list (lambda (session) (setq created session)))))
    (omnigent-integration--send-slash "/new")
    (omnigent-integration--wait (lambda () created))
    (should-not (equal id (alist-get 'id created)))
    (should
     (equal
      (alist-get 'workspace source) (alist-get 'workspace created)))
    (should (string-suffix-p "> " (buffer-string))))
  (omnigent-integration--send-slash "/compact")
  (omnigent-integration--wait
   (lambda () (string-suffix-p "> " (buffer-string))))
  (let ((window (get-buffer-window (current-buffer)))
        (events nil))
    ;; /clear fails now and then on macOS; record what the client saw.
    (add-hook 'omnigent-conversation-event-hook
              (lambda (name data)
                (when (string-prefix-p "session." name)
                  (push (list (float-time) name data) events)))
              nil t)
    (omnigent-integration--send-slash "/clear")
    (let ((replacement
           (condition-case err
               (omnigent-integration--wait
                (lambda ()
                  (with-current-buffer (window-buffer window)
                    (and (derived-mode-p 'omnigent-conversation-mode)
                         (not (equal id omnigent-conversation-session-id))
                         (omnigent-conversation-ready-p)
                         (current-buffer)))))
             (ert-test-failed
              (omnigent-integration--log-clear-failure
               window (nreverse events))
              (signal (car err) (cdr err))))))
      (with-current-buffer replacement
        (should (string-suffix-p "> " (buffer-string)))
        (should-not
         (omnigent-integration--message-position
          "The session is ready."))))))

(ert-deftest omnigent-integration-change-conversation-settings ()
  "Change session settings with Emacs commands and exercise slash commands."
  (omnigent-integration-with-run
   run
   (let ((omnigent-server-url
          (omnigent-integration-run-server-url run))
         (omnigent-auth-token-function nil)
         (omnigent-open-session-list-on-connect t))
     (omnigent-integration--post-json
      (concat
       (omnigent-integration-run-mock-url run) "/mock/configure")
      '((match . "Load the model catalog")
        (required_tools . ["exec_command"])
        (responses
         . [((text . "The session is ready.") (stream . t))])))
     (save-window-excursion
       (unwind-protect
           (progn
             (omnigent-connect omnigent-server-url)
             (let* ((id
                     (omnigent-integration--mock-session
                      run "Conversation settings"))
                    (buffer
                     (omnigent-integration--open-session-row id))
                    model
                    alternate-model)
               (with-current-buffer buffer
                 (omnigent-integration--wait
                  (lambda ()
                    (and header-line-format (not buffer-read-only))))
                 (let* ((hosts
                         (alist-get
                          'hosts
                          (omnigent-integration--get-json
                           "/v1/hosts")))
                        (host
                         (seq-find
                          (lambda (row)
                            (equal
                             (alist-get 'host_id row)
                             omnigent-conversation-host-id))
                          hosts))
                        (name (alist-get 'name host)))
                   (should (stringp name))
                   (omnigent-integration--wait
                    (lambda ()
                      (string-search
                       (format " [%s] | " name) header-line-format))))
                 ;; Codex reports its model catalog after the runner starts.
                 (goto-char (point-max))
                 (insert "Load the model catalog")
                 (omnigent-integration-press "C-c C-c")
                 (omnigent-integration--wait
                  (lambda ()
                    (and (equal omnigent-conversation--status "idle")
                         (omnigent-integration--message-position
                          "The session is ready."))))
                 ;; The server fills the model catalog in the background.
                 (omnigent-integration--wait
                  (lambda ()
                    (cadr
                     (alist-get
                      'model_options
                      (omnigent-integration--get-json
                       (omnigent-transport--session-path id))))))
                 (omnigent-integration-answering
                     `(("\\`Model: \\'" .
                        ,(lambda (_prompt choices)
                           (setq alternate-model (cadr choices))
                           (setq model (car choices))))
                       ("\\`Effort: \\'" .
                        ,(lambda (_prompt choices)
                           (should (member "high" choices))
                           "high")))
                   (omnigent-integration-press "C-c C-m")
                   (omnigent-integration--wait-for-setting
                    id
                    'model_override
                    (omnigent-integration--wait (lambda () model))
                    (format " | %s | " model))
                   (omnigent-integration-press "C-c C-e")
                   (omnigent-integration--wait-for-setting
                    id
                    'reasoning_effort
                    "high"
                    (format " | %s | high | " model)))
                 (omnigent-integration--send-slash "/effort low")
                 (omnigent-integration--wait-for-setting
                  id
                  'reasoning_effort
                  "low"
                  (format " | %s | low | " model))
                 (should alternate-model)
                 (omnigent-integration--send-slash
                  (concat "/model " alternate-model))
                 (omnigent-integration--wait-for-setting
                  id
                  'model_override
                  alternate-model
                  (format " | %s | " alternate-model))
                 (should (string-suffix-p "> " (buffer-string)))
                 (let ((mode
                        (if (equal
                             (alist-get
                              'approval_mode
                              omnigent-conversation-header-data)
                             "ask-for-approval")
                            "approve-for-me"
                          "ask-for-approval")))
                   (omnigent-conversation-set-permission mode)
                   (omnigent-integration--wait
                    (lambda ()
                      (and
                       (string-search
                        (format " | %s | " mode) header-line-format)
                       (equal
                        (alist-get
                         'omnigent.codex_native.approval_mode
                         (alist-get
                          'labels
                          (omnigent-integration--get-json
                           (omnigent-transport--session-path id))))
                        mode)))))
                 (omnigent-integration--check-other-slash-commands
                  id))))
         (omnigent-disconnect))))))

;;; omnigent-integration-settings-test.el ends here
