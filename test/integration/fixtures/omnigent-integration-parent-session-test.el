;;; omnigent-integration-parent-session-test.el --- Create a child session -*- lexical-binding: t; -*-

;;; Code:

(require 'ert)
(require 'omnigent)
(require 'omnigent-integration-fixture)

(ert-deftest omnigent-integration-parent-session ()
  "Exclude archived parents and create a child on the selected runner."
  (omnigent-integration-with-run
   run
   (let ((omnigent-server-url
          (omnigent-integration-run-server-url run))
         (omnigent-auth-token-function nil)
         (omnigent-open-session-list-on-connect nil)
         (omnigent--create-draft nil)
         (omnigent--create-draft-agent-overrides nil)
         (omnigent-transport--archived-view t))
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
                    (archived-id
                     (omnigent-integration--mock-session
                      run "Archived"))
                    (choice (format "Parent [%s]" id))
                    (archived-choice
                     (format "Archived [%s]" archived-id))
                    (omnigent-session-default-agent
                     (alist-get 'agent_id parent))
                    (omnigent-session-default-host-type "managed")
                    archive-status
                    child
                    (omnigent-sessions-open-hook
                     (list (lambda (session) (setq child session)))))
               (omnigent-transport-set-session-archived
                archived-id
                t
                (lambda (status _) (setq archive-status status)))
               (omnigent-integration--wait (lambda () archive-status))
               (should (omnigent-transport-success-p archive-status))
               (cl-letf (((symbol-function 'omnigent--create-menu)
                          #'ignore)
                         ((symbol-function 'completing-read)
                          (lambda (_prompt table &rest _args)
                            (let ((choices
                                   (all-completions "" table)))
                              (should (member choice choices))
                              (should-not
                               (member archived-choice choices)))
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
