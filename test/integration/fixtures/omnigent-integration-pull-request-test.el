;;; omnigent-integration-pull-request-test.el --- Link and unlink session pull requests -*- lexical-binding: t; -*-

;;; Code:

(require 'ert)
(require 'omnigent)
(require 'omnigent-integration-fixture)
(require 'omnigent-integration-steps)

(ert-deftest omnigent-integration-pull-request-linking ()
  "Show, open, and unlink PRs and keep links separate across sessions."
  (omnigent-integration-with-run
   run
   (let ((omnigent-server-url
          (omnigent-integration-run-server-url run))
         (omnigent-auth-token-function nil)
         (omnigent-open-session-list-on-connect t)
         (omnigent-side-window-width 45)
         (omnigent-session-default-host-type "external")
         (omnigent-session-default-host nil)
         (omnigent-session-default-workspace nil)
         (omnigent--create-draft nil)
         created)
     (save-window-excursion
       (unwind-protect
           (progn
             (omnigent-integration--stub-gh run)
             (omnigent-connect omnigent-server-url)
             (let* ((source
                     (omnigent-integration--mock-session
                      run "Source PR"))
                    (session
                     (omnigent-integration--get-json
                      (omnigent-transport--session-path source)))
                    (omnigent-session-default-agent
                     (alist-get 'agent_id session))
                    (omnigent-session-agent-overrides
                     '(("codex-native-ui" .
                        ((model_override . "mock-model")
                         (title . "Same workspace")))))
                    (omnigent-sessions-open-hook
                     (list
                      (lambda (row)
                        (setq created (alist-get 'id row))))))
               (omnigent-integration--report-pull-requests source 42)
               (should
                (equal
                 (omnigent-integration--pull-request-numbers source)
                 '(42)))
               (with-current-buffer "*omnigent-sessions*"
                 (omnigent-integration--expand-pr-branch source 42)
                 (goto-char
                  (omnigent-integration--wait
                   (lambda ()
                     (omnigent-integration--pull-request-row
                      source 42))
                   65))
                 (let (opened-url)
                   (cl-letf (((symbol-function 'browse-url)
                              (lambda (url &rest _)
                                (setq opened-url url))))
                     (omnigent-session-open-at-point))
                   (should
                    (equal
                     opened-url (omnigent-integration--pr-url 42))))
                 (goto-char
                  (omnigent-integration--session-row source))
                 (omnigent-sessions-create))
               (omnigent-integration--wait (lambda () created))
               (should
                (equal
                 (alist-get 'workspace session)
                 (alist-get
                  'workspace
                  (omnigent-integration--get-json
                   (omnigent-transport--session-path created)))))
               (omnigent-integration--report-pull-requests created
                                                           42
                                                           43)
               (omnigent-integration--wait
                (lambda ()
                  (equal
                   (omnigent-integration--pull-request-numbers
                    created)
                   '(43))))
               (omnigent-integration--report-pull-requests created 42)
               (should
                (equal
                 (omnigent-integration--pull-request-numbers created)
                 '(43)))
               (with-current-buffer "*omnigent-sessions*"
                 (omnigent-integration--expand-pr-branch created 43)
                 (omnigent-integration--wait
                  (lambda ()
                    (omnigent-session--refresh-resources t)
                    (omnigent-integration--pull-request-row
                     created 43)))
                 (should-not
                  (omnigent-integration--pull-request-row created 42))
                 (let ((omnigent-session-pr-actions
                        '(("Unlink PR" . omnigent-session-unlink-pr))))
                   (omnigent-integration-pr-action
                    created 43 "Unlink PR" '(("\\`Unlink " . t))))
                 (goto-char
                  (omnigent-integration--pull-request-row source 42))
                 (omnigent-integration--wait
                  (lambda ()
                    (omnigent-session--refresh-resources t)
                    (not
                     (omnigent-integration--pull-request-row
                      created 43))))
                 (should
                  (equal
                   (line-beginning-position)
                   (omnigent-integration--pull-request-row
                    source 42))))
               (omnigent-integration--report-pull-requests created 43)
               (should-not
                (omnigent-integration--pull-request-numbers created))
               (omnigent-integration-row-action
                created "Link PR"
                `(("\\`PR URL or branch: "
                   . ,(omnigent-integration--pr-url 42))))
               (omnigent-integration--wait
                (lambda ()
                  (equal
                   (omnigent-integration--pull-request-numbers
                    created)
                   '(42))))
               (with-current-buffer "*omnigent-sessions*"
                 (omnigent-session--refresh-resources t)
                 (goto-char
                  (omnigent-integration--wait
                   (lambda ()
                     (when-let*
                         ((row
                           (omnigent-integration--pull-request-row
                            created 42)))
                       (save-excursion
                         (goto-char row)
                         (when
                             (looking-at-p
                              " *PR #42 \\[draft · checks passed\\]")
                           row))))))
                 (omnigent-session-pull-request-diff))
               (let ((diff
                      (omnigent-integration--wait
                       (lambda ()
                         (get-buffer
                          (format
                           "*omnigent-diff: %s:%s*"
                           created
                           (omnigent-integration--pr-url 42)))))))
                 (unwind-protect
                     (with-current-buffer diff
                       (should (search-forward "+after" nil t)))
                   (kill-buffer diff)))
               (cl-letf (((symbol-function 'completing-read)
                          (lambda (_prompt
                                   choices _predicate require-match)
                            (should require-match)
                            (should
                             (equal
                              (mapcar #'car choices)
                              '("bbbbbbb Fixture commit")))
                            (caar choices))))
                 (with-current-buffer "*omnigent-sessions*"
                   (let ((current-prefix-arg '(4)))
                     (call-interactively #'omnigent-session-diff-at-point)))
                 (let ((diff
                        (omnigent-integration--wait
                         (lambda ()
                           (get-buffer
                            (format
                             "*omnigent-diff: %s:%s/commits/%s*"
                             created
                             (omnigent-integration--pr-url 42)
                             (make-string 40 ?b)))))))
                   (unwind-protect
                       (with-current-buffer diff
                         (should (search-forward "+commit" nil t)))
                     (kill-buffer diff))))
               (should
                (equal
                 (omnigent-integration--pull-request-numbers source)
                 '(42)))))
         (omnigent-disconnect))))))

;;; omnigent-integration-pull-request-test.el ends here
