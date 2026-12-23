;;; omnigent-integration-settings-test.el --- Change conversation settings -*- lexical-binding: t; -*-

;;; Code:

(require 'ert)
(require 'omnigent)
(require 'omnigent-integration-fixture)
(require 'omnigent-integration-steps)

(defun omnigent-integration--wait-for-setting (id field value header)
  "Wait for session ID to report FIELD as VALUE and display HEADER."
  (let ((path (omnigent-transport--session-path id)))
    (ert-info
     ((format "The header and server agree on %s" field))
     (omnigent-integration--wait
      (lambda ()
        (and
         (string-prefix-p header omnigent-conversation-header-text)
         (equal
          (alist-get field (omnigent-integration--get-json path))
          value)))))))

(defun omnigent-integration--send-slash (command)
  "Submit slash COMMAND from the conversation composer."
  (goto-char (point-max))
  (insert command)
  (omnigent-integration-press "C-c C-c"))

(defun omnigent-integration--check-informational-commands ()
  "Check that informational commands leave their text in the composer."
  (dolist (command '("/context" "/mcp" "/permissions" "/help"))
    (ert-info
     ((format "%s stays in the composer after invocation" command))
     (omnigent-integration--send-slash command)
     (should (string-suffix-p (concat "> " command) (buffer-string))))
    (delete-region (- (point-max) (length command)) (point-max))))

(ert-deftest omnigent-integration-change-conversation-settings ()
  "Change the model, effort and permissions and check the first header row.
Check /context, /mcp, /permissions and /help in the composer."
  (omnigent-integration-with-run
   run
   (let ((omnigent-server-url
          (omnigent-integration-run-server-url run))
         (omnigent-auth-token-function nil)
         (omnigent-open-session-list-on-connect t))
     (omnigent-integration-mock-reply
      run
      "Load the model catalog"
      '(((text . "The session is ready.") (stream . t))))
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
                 (ert-info
                  ("The conversation shows its header and allows editing")
                  (omnigent-integration--wait
                   (lambda ()
                     (and header-line-format
                          (not buffer-read-only)))))
                 (ert-info
                  ("The header draws its rows as an image")
                  (should
                   (imagep
                    (get-text-property 0 'display
                                       (cadr header-line-format)))))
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
                   (ert-info
                    ("The header displays the host name")
                    (should (stringp name))
                    (omnigent-integration--wait
                     (lambda ()
                       (string-search
                        (format " [%s]" name)
                        omnigent-conversation-header-text)))))
                 ;; Codex reports its model catalog after the runner starts.
                 (goto-char (point-max))
                 (insert "Load the model catalog")
                 (omnigent-integration-press "C-c C-c")
                 (ert-info
                  ("The session receives the initial reply and becomes idle")
                  (omnigent-integration--wait
                   (lambda ()
                     (and (equal omnigent-conversation--status "idle")
                          (omnigent-integration--message-position
                           "The session is ready.")))))
                 ;; The server fills the model catalog in the background.
                 (ert-info
                  ("The server offers a second model")
                  (omnigent-integration--wait
                   (lambda ()
                     (cadr
                      (alist-get
                       'model_options
                       (omnigent-integration--get-json
                        (omnigent-transport--session-path id)))))))
                 (omnigent-integration-answering
                  `(("\\`Model: \\'" .
                     ,(lambda (_prompt choices)
                        (setq alternate-model (cadr choices))
                        (setq model (car choices))))
                    ("\\`Effort: \\'" .
                     ,(lambda (_prompt choices)
                        (ert-info
                         ("The effort picker offers high reasoning effort")
                         (should (member "high" choices)))
                        "high")))
                  (omnigent-integration-press "C-c C-m")
                  (omnigent-integration--wait-for-setting
                   id 'model_override
                   (ert-info
                    ("The model picker returns a selection")
                    (omnigent-integration--wait (lambda () model)))
                   (format "%s [" model))
                  (omnigent-integration-press "C-c C-e")
                  (omnigent-integration--wait-for-setting
                   id
                   'reasoning_effort
                   "high"
                   (format "%s [high] | " model)))
                 (omnigent-integration--send-slash "/effort low")
                 (omnigent-integration--wait-for-setting
                  id
                  'reasoning_effort
                  "low"
                  (format "%s [low] | " model))
                 (ert-info
                  ("An alternate model is available for /model")
                  (should alternate-model))
                 (omnigent-integration--send-slash
                  (concat "/model " alternate-model))
                 (omnigent-integration--wait-for-setting
                  id
                  'model_override
                  alternate-model
                  (format "%s [" alternate-model))
                 (ert-info
                  ("/model clears the composer")
                  (should (string-suffix-p "> " (buffer-string))))
                 (let ((mode
                        (if (equal
                             (alist-get
                              'access_mode
                              omnigent-conversation-header-data)
                             "ask-for-approval")
                            "approve-for-me"
                          "ask-for-approval")))
                   (omnigent-conversation-set-permission mode)
                   (ert-info
                    ("The header and server show the selected permission mode")
                    (omnigent-integration--wait
                     (lambda ()
                       (and
                        (string-search
                         (format " | %s | " mode)
                         (car
                          (split-string
                           omnigent-conversation-header-text
                           "\n")))
                        (equal
                         (alist-get
                          'omnigent.codex_native.approval_mode
                          (alist-get
                           'labels
                           (omnigent-integration--get-json
                            (omnigent-transport--session-path id))))
                         mode))))))
                 (omnigent-integration--check-informational-commands))))
         (omnigent-disconnect))))))

;;; omnigent-integration-settings-test.el ends here
