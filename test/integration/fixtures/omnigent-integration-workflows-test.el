;;; omnigent-integration-workflows-test.el --- Workflow journeys -*- lexical-binding: t; -*-
(require 'ert)
(require 'omnigent)
(require 'omnigent-integration-fixture)
(require 'omnigent-integration-steps)

(defun omnigent-integration-workflow-ready (buffer)
  "Wait for workflow requests in BUFFER and select it."
  (ert-info
   ("The workflow request completes")
   (omnigent-integration--wait
    (lambda ()
      (not (buffer-local-value 'omnigent-workflow--busy buffer)))))
  (switch-to-buffer buffer))

(defun omnigent-integration-workflow-save (list-buffer)
  "Save the draft and return to LIST-BUFFER."
  (let ((draft (current-buffer)))
    (ert-info
     ("The workflow header shows save and cancel")
     (should
      (equal (format-mode-line header-line-format)
             "  C-c C-c Save  C-c C-k Cancel")))
    (omnigent-integration-press "C-c C-c")
    (ert-info
     ("Saving closes the draft")
     (omnigent-integration--wait
      (lambda () (not (buffer-live-p draft))))))
  (omnigent-integration-workflow-ready list-buffer)
  (goto-char (point-min)))

(ert-deftest omnigent-integration-workflow-manage ()
  "Read hints, rebind save, cancel, save, add a step, inspect, clone and delete."
  (let ((omnigent-integration--server-environment
         '("OMNIGENT_FEATURES=workflows")))
    (omnigent-integration-with-run
     run
     (let ((omnigent-server-url
            (omnigent-integration-run-server-url run))
           (omnigent-auth-token-function nil))
       (save-window-excursion
         (omnigent-integration-run-command #'omnigent-workflows)
         (let ((list-buffer (current-buffer)))
           (omnigent-integration-workflow-ready list-buffer)
           (omnigent-integration-answering
            '((omnigent-workflow-menu "c")
              ("Workflow name" . "Check code"))
            (omnigent-integration-press "?"))
           (ert-info
            ("The empty draft explains how to add and order steps")
            (should (zerop (buffer-size)))
            (should
             (seq-some
              (lambda (overlay)
                (let ((hint (overlay-get overlay 'before-string)))
                  (and hint
                       (string-search "Add step" hint)
                       (string-search "Dependencies" hint))))
              (overlays-in (point-min) (point-max)))))
           (use-local-map (copy-keymap (current-local-map)))
           (local-unset-key (kbd "C-c C-c"))
           (local-set-key (kbd "C-c s") #'omnigent-workflow-save)
           (ert-info
            ("The header follows the local save binding")
            (should
             (equal (format-mode-line header-line-format)
                    "  C-c s Save  C-c C-k Cancel")))
           (insert "Discard this")
           (let ((draft (current-buffer)))
             (omnigent-integration-answering
              '(("Discard workflow" . nil))
              (omnigent-integration-press "C-c C-k"))
             (ert-info
              ("Declining keeps the draft intact")
              (should (equal (buffer-string) "Discard this")))
             (omnigent-integration-answering
              '(("Discard workflow" . t))
              (omnigent-integration-press "C-c C-k"))
             (ert-info
              ("Confirming closes the draft")
              (should-not (buffer-live-p draft))))
           (switch-to-buffer list-buffer)
           (omnigent-integration-answering
            '((omnigent-workflow-menu "c")
              ("Workflow name" . "Check code"))
            (omnigent-integration-press "?"))
           (insert "Review changes")
           (omnigent-integration-workflow-save list-buffer)
           (let ((path
                  (concat "/v1/workflows/" (tabulated-list-get-id))))
             (ert-info
              ("The description is saved")
              (should
               (equal
                "Review changes"
                (alist-get
                 'description
                 (omnigent-integration--get-json path)))))
             (omnigent-integration-answering
              '(("Edit workflow" . "Add step")
                ("New step ID" . "check")
                ("Step name" . "Check"))
              (omnigent-integration-press "e")
              (ert-info
               ("Adding a step opens a Markdown draft")
               (omnigent-integration--wait
                (lambda ()
                  (with-current-buffer (window-buffer
                                        (selected-window))
                    (derived-mode-p 'omnigent-workflow-edit-mode))))))
             (switch-to-buffer (window-buffer (selected-window)))
             (insert "Check the diff")
             (omnigent-integration-workflow-save list-buffer)
             (ert-info
              ("The workflow includes the saved step")
              (let ((step
                     (car
                      (alist-get
                       'steps (omnigent-integration--get-json path)))))
                (should (equal "check" (alist-get 'id step)))
                (should (equal "Check the diff" (alist-get 'goal step)))))
             (omnigent-integration-press "RET")
             (omnigent-integration-workflow-ready list-buffer)
             (let ((detail
                    (get-buffer
                     (format
                      "*Workflow %s: %s*"
                      omnigent-server-url (tabulated-list-get-id)))))
               (omnigent-integration-workflow-ready detail)
               (ert-info
                ("The detail view shows the goal")
                (should
                 (string-match-p "Check the diff" (buffer-string))))
               (omnigent-integration-answering
                '(("New workflow name" . "Copy code"))
                (omnigent-integration-press "C"))
               (omnigent-integration-workflow-ready detail)
               (omnigent-integration-workflow-ready list-buffer))
             (ert-info
              ("Cloning creates a second workflow")
              (should
               (= 2
                  (length
                   (alist-get
                    'data
                    (omnigent-integration--get-json
                     "/v1/workflows"))))))
             (goto-char (point-min))
             (omnigent-integration-answering
              '(("Delete workflow" . nil))
              (omnigent-integration-press "d"))
             (ert-info
              ("Declining deletion preserves both workflows")
              (should
               (= 2
                  (length
                   (alist-get
                    'data
                    (omnigent-integration--get-json
                     "/v1/workflows"))))))
             (dotimes (_ 2)
               (goto-char (point-min))
               (omnigent-integration-answering
                '(("Delete workflow" . t))
                (omnigent-integration-press "d"))
               (omnigent-integration-workflow-ready list-buffer))
             (ert-info
              ("The server list is empty after both deletions")
              (should-not
               (alist-get
                'data
                (omnigent-integration--get-json
                 "/v1/workflows")))))))))))

(ert-deftest omnigent-integration-workflow-run ()
  "Complete a workflow in chat, then run it from the list in a new session."
  (let ((omnigent-integration--server-environment
         '("OMNIGENT_FEATURES=workflows")))
    (omnigent-integration-with-session
     (run id "Source")
     (let* ((session
             (omnigent-integration--get-json
              (concat "/v1/sessions/" id)))
            (omnigent-session-default-host
             (alist-get 'host_id session))
            (omnigent-session-default-workspace
             (omnigent-integration-run-root run))
            (omnigent-session-default-agent
             (alist-get 'agent_id session))
            (omnigent-session-agent-overrides
             '(("codex-native-ui"
                .
                ((model_override . "mock-model")))))
            created
            (omnigent-sessions-open-hook
             (cons
              (lambda (row) (setq created (alist-get 'id row)))
              omnigent-sessions-open-hook)))
       (omnigent-integration--post-json
        (concat omnigent-server-url "/v1/workflows")
        '((name . "Run check")
          (description . "Run one check")
          (steps
           .
           [((id . "check")
             (name . "Check")
             (goal . "Check code"))])))
       (omnigent-integration-run-command #'omnigent-workflows)
       (omnigent-integration-workflow-ready (current-buffer))
       (goto-char (point-min))
       (let ((path
              (concat
               "/v1/workflows/" (tabulated-list-get-id) "/runs"))
             (list-buffer (current-buffer)))
         (with-current-buffer (omnigent-integration-compose
                               id "/workflow Run ch")
           (ert-info
            ("The current session offers workflow completion")
            (omnigent-integration--wait
             (lambda ()
               (assoc
                "/workflow" omnigent--conversation-command-skills))))
           (omnigent-integration-run-command #'completion-at-point)
           (ert-info
            ("Completion quotes the name and keeps the draft in its conversation")
            (should (equal id omnigent-conversation-session-id))
            (should
             (string-suffix-p
              "/workflow \"Run check\" " (buffer-string)))))
         (switch-to-buffer list-buffer)
         (omnigent-integration-mock-reply
          run
          "Run the saved workflow"
          '(((text . "Workflow started") (stream . t)))
          [])
         (omnigent-integration-answering
          '(("Additional instructions" . "Check code")
            (omnigent--create-menu "RET"))
          (omnigent-integration-press "r")
          (ert-info
           ("Running opens a new session")
           (omnigent-integration--wait (lambda () created))
           (should-not (equal id created))))
         (ert-info
          ("The new session receives the skill invocation")
          (with-current-buffer (omnigent-sessions-buffer created)
            (omnigent-integration--wait
             (lambda ()
               (omnigent-integration--message-position
                "Workflow started")))))
         (ert-info
          ("The server links the new session to the workflow")
          (should
           (equal
            created
            (alist-get
             'session_id
             (car
              (alist-get
               'data (omnigent-integration--get-json path)))))))
         (switch-to-buffer list-buffer)
         (omnigent-integration-answering
          '(("Delete workflow" . t)) (omnigent-integration-press "d"))
         (omnigent-integration-workflow-ready list-buffer))))))

(defun omnigent-integration-workflow-data (path key)
  "Read KEY from PATH using the current fixture account."
  (let (response)
    (omnigent-transport-request
     "GET" path
     (lambda (status body) (setq response (cons status body))))
    (ert-info
     ((format "The current account can read %s" path))
     (omnigent-integration--wait (lambda () response))
     (should (= (car response) 200)))
    (alist-get key (cdr response))))

(ert-deftest omnigent-integration-workflow-sharing ()
  "Cancel sharing, grant and inspect access, clone as a viewer, then revoke."
  (let ((omnigent-integration--server-environment
         '("OMNIGENT_FEATURES=workflows")))
    (omnigent-integration-with-run
     run
     (let ((omnigent-server-url
            (omnigent-integration-run-server-url run))
           (omnigent-auth-token-function nil)
           (omnigent-extra-headers
            '(("X-Forwarded-Email" . "owner@example.com"))))
       (save-window-excursion
         (omnigent-integration-run-command #'omnigent-workflows)
         (let ((list-buffer (current-buffer)))
           (omnigent-integration-workflow-ready list-buffer)
           (omnigent-integration-answering
            '(("Workflow name" . "Shared review"))
            (omnigent-integration-press "c"))
           (insert "Review the patch")
           (omnigent-integration-workflow-save list-buffer)
           (let* ((id (tabulated-list-get-id))
                  (path (concat "/v1/workflows/" id "/permissions")))
             (ert-info
              ("The author owns the new workflow")
              (should
               (equal "Owner" (aref (tabulated-list-get-entry) 2))))
             (omnigent-integration-answering
              '(("User or group ID" . "viewer@example.com")
                ("Allow viewer@example.com" . nil))
              (omnigent-integration-press "s"))
             (ert-info
              ("Cancelling grants no access")
              (should
               (length=
                (omnigent-integration-workflow-data path 'permissions)
                0)))
             (omnigent-integration-answering
              '((omnigent-workflow-menu "s")
                ("User or group ID" . "viewer@example.com")
                ("Allow viewer@example.com" . t))
              (omnigent-integration-press "?"))
             (omnigent-integration-workflow-ready list-buffer)
             (ert-info
              ("The server grants read access to the confirmed viewer")
              (let ((grant
                     (aref
                      (omnigent-integration-workflow-data
                       path 'permissions)
                      0)))
                (should
                 (equal
                  (alist-get 'user_id grant) "viewer@example.com"))
                (should (= (alist-get 'level grant) 1))))
             (omnigent-integration-press "p")
             (omnigent-integration-workflow-ready list-buffer)
             (ert-info
              ("The access list shows the viewer")
              (with-current-buffer "*Omnigent Workflow Access*"
                (should
                 (string-match-p
                  "viewer@example.com" (buffer-string)))))
             (let ((omnigent-extra-headers
                    '(("X-Forwarded-Email" . "viewer@example.com"))))
               (omnigent-integration-run-command #'omnigent-workflows)
               (omnigent-integration-workflow-ready list-buffer)
               (goto-char (point-min))
               (ert-info
                ("The shared workflow is read-only for its viewer")
                (should (equal id (tabulated-list-get-id)))
                (should
                 (equal "Viewer" (aref (tabulated-list-get-entry) 2)))
                (should-error
                 (omnigent-integration-press "e")
                 :type 'user-error))
               (omnigent-integration-answering
                '(("New workflow name" . "Shared review"))
                (omnigent-integration-press "C"))
               (omnigent-integration-workflow-ready list-buffer)
               (ert-info
                ("The viewer owns a separate copy with the same name")
                (should (= 2 (length tabulated-list-entries)))
                (should
                 (equal
                  "Shared review"
                  (alist-get
                   'name
                   (aref
                    (omnigent-integration-workflow-data
                     "/v1/workflows" 'data)
                    0))))))
             (omnigent-integration-run-command #'omnigent-workflows)
             (omnigent-integration-workflow-ready list-buffer)
             (goto-char (point-min))
             (omnigent-integration-answering
              '(("Revoke access for" . "viewer@example.com")
                ("Revoke access to" . t))
              (omnigent-integration-press "u")
              (omnigent-integration-workflow-ready list-buffer))
             (ert-info
              ("Revocation removes the grant")
              (should
               (length=
                (omnigent-integration-workflow-data path 'permissions)
                0)))
             (let ((omnigent-extra-headers
                    '(("X-Forwarded-Email" . "viewer@example.com"))))
               (omnigent-integration-run-command #'omnigent-workflows)
               (omnigent-integration-workflow-ready list-buffer)
               (ert-info
                ("The viewer keeps only the clone")
                (should (= 1 (length tabulated-list-entries)))
                (should-not
                 (equal id (caar tabulated-list-entries))))))))))))
