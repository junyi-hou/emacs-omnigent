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

(defun omnigent-integration-workflow-save (detail)
  "Save the section and wait for DETAIL to finish loading."
  (let ((draft (current-buffer)))
    (omnigent-integration-press "C-c C-c")
    (ert-info
     ("Saving closes the draft and restores the workflow")
     (omnigent-integration--wait
      (lambda ()
        (and (not (buffer-live-p draft))
             (eq (window-buffer (selected-window)) detail))))))
  (omnigent-integration-workflow-ready detail))

(defun omnigent-integration-workflow-create (name description)
  "Create an empty workflow and save NAME and DESCRIPTION from its introduction."
  (let ((list-buffer (current-buffer)))
    (omnigent-integration-answering
     '((omnigent-workflow-menu "c")) (omnigent-integration-press "?"))
    (let ((detail (current-buffer)))
      (ert-info
       ("Create opens an empty workflow")
       (should (derived-mode-p 'omnigent-workflow-detail-mode))
       (should (string-match-p "Introduction" (buffer-string))))
      (omnigent-integration-press "RET")
      (ert-info
       ("A missing description leaves the editor open")
       (should-error
        (omnigent-integration-press "C-c C-c")
        :type 'user-error)
       (should (derived-mode-p 'omnigent-workflow-edit-mode)))
      (insert description)
      (omnigent-integration-answering
       `((omnigent-workflow-settings "n") ("Workflow name" . ,name))
       (omnigent-integration-press "C-c C-o"))
      (omnigent-integration-workflow-save detail)
      (omnigent-integration-workflow-ready list-buffer)
      (goto-char (point-min))
      detail)))

(ert-deftest omnigent-integration-workflow-manage ()
  "Read hints, rebind the shared save command, cancel, correct a blank introduction, save a step, check its highlight, fold and unfold it, inspect with RET,
clone, cancel deletion and delete."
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
            '((omnigent-workflow-menu "c"))
            (omnigent-integration-press "?"))
           (omnigent-integration-press "RET")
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
           (use-local-map (copy-keymap omnigent-edit-mode-map))
           (local-unset-key (kbd "C-c C-c"))
           (local-set-key (kbd "C-c s") #'omnigent-editor-save)
           (ert-info
            ("The header follows the local save binding")
            (should
             (equal
              (format-mode-line header-line-format)
              "  C-c s Save  C-c C-k Cancel  C-c C-o Settings")))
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
           (omnigent-integration-press "q")
           (switch-to-buffer list-buffer)
           (let* ((detail
                   (omnigent-integration-workflow-create
                    "Check code" "Review changes"))
                  (path
                   (concat "/v1/workflows/" (tabulated-list-get-id))))
             (switch-to-buffer detail)
             (ert-info
              ("The description is saved")
              (should
               (equal
                "Review changes"
                (alist-get
                 'description
                 (omnigent-integration--get-json path)))))
             (omnigent-integration-answering
              '((omnigent-workflow-section-menu "a"))
              (omnigent-integration-press "?"))
             (ert-info
              ("Add opens a Markdown step draft")
              (should (derived-mode-p 'omnigent-workflow-edit-mode)))
             (insert "Check the diff")
             (omnigent-integration-answering
              '((omnigent-workflow-settings "n" "d")
                ("Step name" . "Check")
                ("Depends on" . nil))
              (omnigent-integration-press "C-c C-o"))
             (ert-info
              ("Step settings stay local until the draft is saved")
              (should-not
               (length>
                (alist-get
                 'steps (omnigent-integration--get-json path))
                0)))
             (omnigent-integration-workflow-save detail)
             (let ((step
                    (car
                     (alist-get
                      'steps (omnigent-integration--get-json path)))))
               (ert-info
                ("Saving writes the step name and instructions together")
                (should (equal "step-1" (alist-get 'id step)))
                (should (equal "Check" (alist-get 'name step)))
                (should
                 (equal "Check the diff" (alist-get 'goal step)))))
             (ert-info
              ("Saving highlights the saved step like the current session")
              (should (looking-at-p "▼ Check"))
              (should
               (eq (get-char-property (point) 'face)
                   'omnigent-session-current)))
             (omnigent-integration-press "TAB")
             (ert-info
              ("The folded step points right")
              (should (looking-at-p "▶ Check")))
             (omnigent-integration-press "TAB")
             (ert-info
              ("The expanded step points down")
              (should (looking-at-p "▼ Check")))
             (omnigent-integration-press "RET")
             (ert-info
              ("The step editor shows the saved instructions")
              (should (equal "Check the diff" (buffer-string))))
             (omnigent-integration-press "C-c C-k")
             (ert-info
              ("Cancel restores the detail buffer")
              (should (eq (current-buffer) detail)))
             (omnigent-integration-press "q")
             (ert-info
              ("Quit kills the detail buffer")
              (should-not (buffer-live-p detail)))
             (omnigent-integration-workflow-ready list-buffer)
             (omnigent-integration-answering
              '((omnigent-workflow-menu "C")
                ("New workflow name" . "Copy code"))
              (omnigent-integration-press "?"))
             (omnigent-integration-workflow-ready list-buffer)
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
              '((omnigent-workflow-menu "d")
                ("Delete workflow" . nil))
              (omnigent-integration-press "?"))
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
                '((omnigent-workflow-menu "d")
                  ("Delete workflow" . t))
                (omnigent-integration-press "?"))
               (omnigent-integration-workflow-ready list-buffer))
             (ert-info
              ("The server list is empty after both deletions")
              (should-not
               (alist-get
                'data
                (omnigent-integration--get-json
                 "/v1/workflows")))))))))))

(ert-deftest omnigent-integration-workflow-run ()
  "Complete a workflow in chat, then run it from the list menu in a new session."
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
          '((omnigent-workflow-menu "r")
            ("Additional instructions" . "Check code")
            (omnigent--create-menu "RET"))
          (omnigent-integration-press "?")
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
          '((omnigent-workflow-menu "d") ("Delete workflow" . t))
          (omnigent-integration-press "?"))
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
  "Use the menu to cancel sharing, grant access, read as a viewer, clone and revoke."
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
           (let ((detail
                  (omnigent-integration-workflow-create
                   "Shared review" "Review the patch")))
             (switch-to-buffer detail)
             (omnigent-integration-press "q")
             (switch-to-buffer list-buffer))
           (let* ((id (tabulated-list-get-id))
                  (path (concat "/v1/workflows/" id "/permissions")))
             (ert-info
              ("The author owns the new workflow")
              (should
               (equal "Owner" (aref (tabulated-list-get-entry) 2))))
             (omnigent-integration-answering
              '((omnigent-workflow-menu "s")
                ("User or group ID" . "viewer@example.com")
                ("Allow viewer@example.com" . nil))
              (omnigent-integration-press "?"))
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
             (omnigent-integration-answering
              '((omnigent-workflow-menu "p"))
              (omnigent-integration-press "?"))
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
                (should
                 (eq
                  (key-binding (kbd "RET"))
                  #'omnigent-workflow-view)))
               (omnigent-integration-press "RET")
               (omnigent-integration-workflow-ready list-buffer)
               (let ((detail
                      (get-buffer
                       (format "*Workflow %s: %s*"
                               omnigent-server-url
                               id))))
                 (omnigent-integration-workflow-ready detail)
                 (omnigent-integration-press "RET")
                 (ert-info
                  ("Viewers can read the introduction but cannot save it")
                  (should buffer-read-only)
                  (should (equal "Review the patch" (buffer-string)))
                  (should-error
                   (omnigent-integration-press "C-c C-c")
                   :type 'user-error))
                 (omnigent-integration-press "C-c C-k")
                 (omnigent-integration-press "q")
                 (switch-to-buffer list-buffer))
               (omnigent-integration-answering
                '((omnigent-workflow-menu "C")
                  ("New workflow name" . "Shared review"))
                (omnigent-integration-press "?"))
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
              '((omnigent-workflow-menu "u")
                ("Revoke access for" . "viewer@example.com")
                ("Revoke access to" . t))
              (omnigent-integration-press "?")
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
