;;; omnigent-integration-workspace-review-test.el --- Workspace review -*- lexical-binding: t; -*-

(require 'ert)
(require 'omnigent)
(require 'omnigent-integration-fixture)
(require 'omnigent-integration-steps)

(ert-deftest omnigent-integration-workspace-compare ()
  "Review color-coded nested working changes and choose a head and base in that worktree.
Where the host keeps snapshots, reopen the commit picker until it lists
the uncommitted snapshot first.  The macOS fixture keeps the host's data
under /tmp, where the host refuses to keep snapshots, so there the picker
lists only commits.
Choose the second commit in the numbered stack.
Cancel the comparison at the base prompt."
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
          (workspace default-directory)
          ;; See the docstring for why macOS hosts keep no snapshots.
          (snapshots (not (eq system-type 'darwin)))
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
                ("worktree" "add" "-b" "nested" "nested")
                ("-C"
                 "nested"
                 "commit"
                 "--allow-empty"
                 "-m"
                 "Latest")))
       (should (zerop (apply #'process-file "git" nil nil nil args))))
     (with-temp-file (expand-file-name "nested/example.txt" workspace)
       (insert "Nested change\n"))
     (save-window-excursion
       (unwind-protect
           (progn
             (omnigent-connect omnigent-server-url)
             (let ((id
                    (omnigent-integration--mock-session
                     run "Compare" nil workspace)))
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
                  '(("Repository" . "nested"))
                  (omnigent-integration-run-command
                   #'omnigent-workspace-diff)
                  (let ((diff
                         (omnigent-integration--wait
                          (lambda ()
                            (get-buffer
                             (format
                              "*omnigent-diff: %s:nested/workspace*"
                              id))))))
                    (with-current-buffer diff
                      (ert-info ("The workspace diff highlights additions")
                        (should (assq 'diff-added face-remapping-alist)))
                      (should
                       (string-match-p
                        "nested/example.txt" (buffer-string)))
                      (should
                       (string-match-p
                        "Nested change" (buffer-string))))
                    (kill-buffer diff)))
                 (when snapshots
                   (ert-info
                    (
                     "Reopening the commit picker lists uncommitted changes \
once the host finishes its snapshot")
                    (omnigent-integration--wait
                     (lambda ()
                       (let (first)
                         (omnigent-integration-answering
                          (list
                           (cons "Repository" "nested")
                           (cons
                            "Workspace commit"
                            (lambda (_ choices)
                              (setq first
                                    (car
                                     (all-completions "" choices)))
                              (signal 'quit nil))))
                          (omnigent-integration-run-command
                           #'omnigent-workspace-commit-diff '(4))
                          (omnigent-integration--wait
                           (lambda () first)))
                         (string-suffix-p
                          " Uncommitted changes" first))))))
                 (omnigent-integration-answering
                  (list
                   (cons "Repository" "nested")
                   (cons
                    "Workspace commit"
                    (lambda (_ choices)
                      (let* ((labels (all-completions "" choices))
                             (stack
                              (if snapshots
                                  (cdr labels)
                                labels)))
                        (should
                         (eq
                          snapshots
                          (string-suffix-p
                           " Uncommitted changes" (car labels))))
                        (should
                         (string-match-p
                          (rx
                           bos
                           "[0] "
                           (= 7 xdigit)
                           " Earlier"
                           eos)
                          (car stack)))
                        (should
                         (string-match-p
                          (rx
                           bos
                           "[1] "
                           (= 7 xdigit)
                           " Latest"
                           eos)
                          (cadr stack)))
                        (cadr stack))))
                   (cons
                    "Compare against"
                    (lambda (_ choices)
                      (let ((labels (all-completions "" choices)))
                        (should (equal (car labels) "Parent"))
                        (should
                         (string-match-p
                          (rx
                           bos
                           "[0] "
                           (= 7 xdigit)
                           " Earlier"
                           eos)
                          (cadr labels))))
                      (setq cancelled t)
                      (signal 'quit nil))))
                  (omnigent-integration-run-command
                   #'omnigent-workspace-commit-diff '(4))
                  (omnigent-integration--wait
                   (lambda () cancelled))))))
         (omnigent-disconnect))))))

;;; omnigent-integration-workspace-review-test.el ends here
