;;; omnigent-integration-parent-session-test.el --- Create a child session -*- lexical-binding: t; -*-

;;; Code:

(require 'ert)
(require 'omnigent)
(require 'omnigent-integration-fixture)

(ert-deftest omnigent-integration-parent-session ()
  "Create a child session on the runner of the selected parent."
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
                    (choice (format "Parent [%s]" id))
                    (omnigent-session-default-agent
                     (alist-get 'agent_id parent))
                    (omnigent-session-default-host-type "managed")
                    child
                    (omnigent-sessions-open-hook
                     (list (lambda (session) (setq child session)))))
               (cl-letf (((symbol-function 'omnigent--create-menu)
                          #'ignore)
                         ((symbol-function 'completing-read)
                          (lambda (_prompt table &rest _args)
                            (should
                             (member
                              choice (all-completions "" table)))
                            choice)))
                 (omnigent-sessions-create '(4))
                 (omnigent--create-parent)
                 (omnigent-integration--wait
                  (lambda ()
                    (equal
                     (alist-get
                      'parent_session_id (cdr omnigent--create-draft))
                     id)))
                 (omnigent--create-submit)
                 (omnigent-integration--wait (lambda () child)))
               (should
                (equal (alist-get 'parent_session_id child) id))
               (should (stringp (alist-get 'runner_id parent)))
               (should
                (equal
                 (alist-get 'runner_id child)
                 (alist-get 'runner_id parent)))))
         (omnigent-disconnect))))))

;;; omnigent-integration-parent-session-test.el ends here
