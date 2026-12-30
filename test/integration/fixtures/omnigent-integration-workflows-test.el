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
    (omnigent-integration-press "C-x C-s")
    (ert-info
     ("Saving closes the draft")
     (omnigent-integration--wait
      (lambda () (not (buffer-live-p draft))))))
  (omnigent-integration-workflow-ready list-buffer)
  (goto-char (point-min)))

(ert-deftest omnigent-integration-workflow-manage ()
  "Create a draft, add a step, inspect, clone, cancel deletion and delete."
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
              (should
               (equal
                "check"
                (alist-get
                 'id
                 (car
                  (alist-get
                   'steps (omnigent-integration--get-json path)))))))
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
