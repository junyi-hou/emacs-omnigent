;;; omnigent-integration-workspace-review-test.el --- Workspace review -*- lexical-binding: t; -*-

(require 'ert)
(require 'omnigent)
(require 'omnigent-integration-fixture)
(require 'omnigent-integration-steps)

(ert-deftest omnigent-integration-workspace-compare ()
  "Select a workspace head, inspect available bases and cancel the comparison."
  (omnigent-integration-with-run
   run
   (let* ((omnigent-server-url
           (omnigent-integration-run-server-url run))
          (omnigent-auth-token-function nil)
          (omnigent-open-session-list-on-connect t)
          (default-directory
           (file-name-as-directory
            (make-temp-file
             (expand-file-name "review-"
                               (omnigent-integration-run-root run))
             t)))
          cancelled)
     (dolist (args
              '(("init" "-b" "main")
                ("config" "user.name" "Test")
                ("config" "user.email" "test@example.org")
                ("commit" "--allow-empty" "-m" "Start")
                ("update-ref" "refs/remotes/origin/main" "HEAD")
                ("symbolic-ref"
                 "refs/remotes/origin/HEAD"
                 "refs/remotes/origin/main")
                ("checkout" "-b" "topic")
                ("commit" "--allow-empty" "-m" "Earlier")
                ("commit" "--allow-empty" "-m" "Latest")))
       (should (zerop (apply #'process-file "git" nil nil nil args))))
     (save-window-excursion
       (unwind-protect
           (progn
             (omnigent-connect omnigent-server-url)
             (let ((id
                    (omnigent-integration--mock-session
                     run "Compare" nil default-directory)))
               (with-current-buffer
                   (omnigent-integration--open-session-row id)
                 (goto-char (point-max))
                 (insert "Start review")
                 (omnigent-integration-press "C-c C-c")
                 (omnigent-integration--wait
                  (lambda ()
                    (omnigent-integration--message-position
                     "OMNIGENT_INTEGRATION_RESPONSE")))
                 (omnigent-integration-answering
                  (list
                   (cons
                    "Workspace commit"
                    (lambda (_ choices)
                      (should
                       (string-suffix-p " Latest" (caar choices)))
                      (caar choices)))
                   (cons
                    "Compare against"
                    (lambda (_ choices)
                      (should (assoc "Parent" choices))
                      (should
                       (seq-some
                        (lambda (entry)
                          (string-suffix-p " Earlier" (car entry)))
                        choices))
                      (setq cancelled t)
                      (signal 'quit nil))))
                  (omnigent-integration-run-command
                   #'omnigent-workspace-commit-diff '(4))
                  (omnigent-integration--wait
                   (lambda () cancelled))))))
         (omnigent-disconnect))))))

;;; omnigent-integration-workspace-review-test.el ends here
