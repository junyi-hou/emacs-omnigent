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
               (ert-info
                ("The source session records PR 42")
                (should
                 (equal
                  (omnigent-integration--pull-request-numbers source)
                  '(42))))
               (with-current-buffer "*omnigent-sessions*"
                 (omnigent-integration--expand-pr-branch source 42)
                 (goto-char
                  (ert-info
                   ("Expanding the source session reveals PR 42")
                   (omnigent-integration--wait
                    (lambda ()
                      (omnigent-integration--pull-request-row
                       source 42))
                    65)))
                 (let (opened-url)
                   (cl-letf (((symbol-function 'browse-url)
                              (lambda (url &rest _)
                                (setq opened-url url))))
                     (omnigent-session-open-at-point))
                   (ert-info
                    ("Opening the PR visits the URL for PR 42")
                    (should
                     (equal
                      opened-url (omnigent-integration--pr-url 42)))))
                 (goto-char
                  (omnigent-integration--session-row source))
                 (omnigent-sessions-create))
               (ert-info
                ("The new session shares the source workspace")
                (omnigent-integration--wait (lambda () created))
                (should
                 (equal
                  (alist-get 'workspace session)
                  (alist-get
                   'workspace
                   (omnigent-integration--get-json
                    (omnigent-transport--session-path created))))))
               (omnigent-integration--report-pull-requests
                created 42 43)
               (ert-info
                ("The new session links to PR 43")
                (omnigent-integration--wait
                 (lambda ()
                   (equal
                    (omnigent-integration--pull-request-numbers
                     created)
                    '(43)))))
               (omnigent-integration--report-pull-requests created 42)
               (ert-info
                ("Only PR 43 remains linked to the new session")
                (should
                 (equal
                  (omnigent-integration--pull-request-numbers created)
                  '(43))))
               (with-current-buffer "*omnigent-sessions*"
                 (omnigent-integration--expand-pr-branch created 43)
                 (ert-info
                  ("Refreshing the new session shows PR 43")
                  (omnigent-integration--wait
                   (lambda ()
                     (omnigent-session--refresh-resources t)
                     (omnigent-integration--pull-request-row
                      created 43))))
                 (ert-info
                  ("The new session does not list PR 42")
                  (should-not
                   (omnigent-integration--pull-request-row
                    created 42)))
                 (let ((omnigent-session-pr-actions
                        '(("Unlink PR"
                           .
                           omnigent-session-unlink-pr))))
                   (omnigent-integration-pr-action
                    created 43 "Unlink PR" '(("\\`Unlink " . t))))
                 (goto-char
                  (omnigent-integration--pull-request-row source 42))
                 (ert-info
                  ("Unlinking PR 43 removes its row")
                  (omnigent-integration--wait
                   (lambda ()
                     (omnigent-session--refresh-resources t)
                     (not
                      (omnigent-integration--pull-request-row
                       created 43)))))
                 (ert-info
                  ("Point is on PR 42 in the source session")
                  (should
                   (equal
                    (line-beginning-position)
                    (omnigent-integration--pull-request-row
                     source 42)))))
               (omnigent-integration--report-pull-requests created 43)
               (ert-info
                ("The new session has no PR links on the server")
                (should-not
                 (omnigent-integration--pull-request-numbers
                  created)))
               (omnigent-integration-row-action
                created "Link PR"
                `(("\\`PR URL or branch: " .
                   ,(omnigent-integration--pr-url 42))))
               (ert-info
                ("Linking by URL associates PR 42 with the new session")
                (omnigent-integration--wait
                 (lambda ()
                   (equal
                    (omnigent-integration--pull-request-numbers
                     created)
                    '(42)))))
               (with-current-buffer "*omnigent-sessions*"
                 (omnigent-session--refresh-resources t)
                 (goto-char
                  (ert-info
                   ("The PR row shows draft status and passing checks")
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
                            row)))))))
                 (omnigent-session-pull-request-diff))
               (let ((diff
                      (ert-info
                       ("Opening PR 42 displays its diff")
                       (omnigent-integration--wait
                        (lambda ()
                          (omnigent-integration--diff-buffer
                           created
                           (omnigent-integration--pr-url 42)))))))
                 (unwind-protect
                     (with-current-buffer diff
                       (ert-info
                        ("The PR diff includes the added line")
                        (should (search-forward "+after" nil t))))
                   (kill-buffer diff)))
               (cl-letf
                   (((symbol-function 'completing-read)
                     (lambda (_prompt
                              choices _predicate require-match)
                       (ert-info
                        ("The commit picker requires a listed commit and shows its subject")
                        (should require-match)
                        (should
                         (equal
                          (mapcar #'car choices)
                          '("bbbbbbb Fixture commit"))))
                       (caar choices))))
                 (with-current-buffer "*omnigent-sessions*"
                   (let ((current-prefix-arg '(4)))
                     (call-interactively
                      #'omnigent-session-diff-at-point)))
                 (let ((diff
                        (ert-info
                         ("Selecting a commit opens its own diff")
                         (omnigent-integration--wait
                          (lambda ()
                            (omnigent-integration--diff-buffer
                             created
                             (format "%s/commits/%s"
                                     (omnigent-integration--pr-url 42)
                                     (make-string 40 ?b))))))))
                   (unwind-protect
                       (with-current-buffer diff
                         (ert-info
                          ("The commit diff includes the commit change")
                          (should (search-forward "+commit" nil t))))
                     (kill-buffer diff))))
               (ert-info
                ("The source session keeps its original PR link")
                (should
                 (equal
                  (omnigent-integration--pull-request-numbers source)
                  '(42))))))
         (omnigent-disconnect))))))

(defun omnigent-integration--review-comments (id)
  "Return the saved review comments of session ID from the server."
  (append
   (alist-get
    'comments
    (omnigent-integration--get-json
     (omnigent-transport--session-path
      id "/comments?include_pr_comments=true")))
   nil))

(defun omnigent-integration--select-added-line (text)
  "Select the added diff line TEXT with the keys a user would press."
  (goto-char (point-min))
  (ert-info
   ("The diff contains the line to review")
   (should (search-forward text nil t)))
  (beginning-of-line)
  (omnigent-integration-press "C-SPC")
  (omnigent-integration-press "C-e"))

(defun omnigent-integration--review-draft ()
  "Wait for the review draft buffer and return it."
  (ert-info
   ("Starting a review opens a draft")
   (omnigent-integration--wait
    (lambda () (get-buffer "*Omnigent review draft*")))))

(ert-deftest omnigent-integration-pull-request-review ()
  "Comment on a PR diff and send the comments to the agent.
Journeys, in order:
1. Select a line in the PR diff, write a comment, and save it.
2. Edit the saved comment.
3. Start a second comment and discard it.
4. Attach the saved comment to the chat draft.
5. Decline, then confirm, deleting the comment."
  (omnigent-integration-with-run
   run
   (let ((omnigent-server-url
          (omnigent-integration-run-server-url run))
         (omnigent-auth-token-function nil)
         (omnigent-open-session-list-on-connect t)
         (url (omnigent-integration--pr-url 42))
         (workspace
          (expand-file-name "review-workspace"
                            (omnigent-integration-run-root run))))
     ;; Keep inferred links out of the linking test's workspace.
     (make-directory workspace t)
     (save-window-excursion
       (unwind-protect
           (progn
             (omnigent-integration--stub-gh run)
             (omnigent-connect omnigent-server-url)
             (let* ((id
                     (omnigent-integration--mock-session
                      run "Review journey" nil workspace))
                    (conversation
                     (omnigent-integration--open-session-row id)))
               ;; Link the PR as the user would, so the session's host
               ;; knows it and serves its diff.
               (omnigent-integration-row-action
                id "Link PR" `(("\\`PR URL or branch: " . ,url)))
               (ert-info
                ("The review session links to PR 42")
                (omnigent-integration--wait
                 (lambda ()
                   (equal
                    (omnigent-integration--pull-request-numbers id)
                    '(42)))))
               (with-current-buffer "*omnigent-sessions*"
                 (omnigent-session--refresh-resources t))
               (let ((diff (omnigent-integration-open-pr-diff id 42))
                     comment)
                 (unwind-protect
                     (with-current-buffer diff
                       (ert-info
                        ("Select a line, write a comment, and save it")
                        (omnigent-integration--select-added-line
                         "+after")
                        (omnigent-integration-press "C-c C-c")
                        (with-current-buffer
                            (omnigent-integration--review-draft)
                          (insert "Rename this value")
                          (omnigent-integration-press "C-c C-c"))
                        (setq
                         comment
                         (car
                          (omnigent-integration--wait
                           (lambda ()
                             (omnigent-integration--review-comments
                              id)))))
                        (should
                         (equal
                          (alist-get 'body comment)
                          "Rename this value"))
                        (should
                         (equal (alist-get 'path comment) "demo.txt"))
                        (let ((anchor
                               (alist-get 'anchor_metadata comment)))
                          (should
                           (equal (alist-get 'pr_url anchor) url))
                          (should
                           (equal (alist-get 'side anchor) "RIGHT"))
                          (should (equal (alist-get 'line anchor) 1)))
                        (omnigent-integration--wait
                         (lambda ()
                           (not
                            (get-buffer "*Omnigent review draft*")))))
                       (ert-info
                        ("Edit the saved comment")
                        (goto-char (point-min))
                        (search-forward "+after")
                        (omnigent-integration-press "C-c C-e")
                        (with-current-buffer
                            (omnigent-integration--wait
                             (lambda ()
                               (when-let*
                                   ((draft
                                     (get-buffer
                                      "*Omnigent review draft*")))
                                 (with-current-buffer draft
                                   (and (equal
                                         (buffer-string)
                                         "Rename this value")
                                        draft)))))
                          (erase-buffer)
                          (insert "Rename this value to result")
                          (omnigent-integration-press "C-c C-c"))
                        (omnigent-integration--wait
                         (lambda ()
                           (equal
                            (mapcar
                             (lambda (saved) (alist-get 'body saved))
                             (omnigent-integration--review-comments
                              id))
                            '("Rename this value to result")))))
                       (ert-info
                        ("Start a second comment and discard it")
                        (omnigent-integration--wait
                         (lambda ()
                           (not
                            (get-buffer "*Omnigent review draft*"))))
                        (omnigent-integration--select-added-line
                         "+after")
                        (omnigent-integration-press "C-c C-c")
                        (let ((draft
                               (omnigent-integration--review-draft)))
                          (with-current-buffer draft
                            (insert "Not needed")
                            (omnigent-integration-press "C-c C-k"))
                          (should-not (buffer-live-p draft)))
                        (should
                         (=
                          (length
                           (omnigent-integration--review-comments id))
                          1)))
                       (ert-info
                        ("Attach the saved comment to the chat draft")
                        (omnigent-integration-answering
                         `(("\\`Attach PR comments: " .
                            ,(lambda (_prompt choices)
                               (should (= (length choices) 1))
                               (list (caar choices)))))
                         (omnigent-integration-press "C-c C-a")
                         (with-current-buffer conversation
                           (omnigent-integration--wait
                            (lambda ()
                              (omnigent-integration--message-position
                               "Rename this value to result")))
                           (should
                            (omnigent-integration--message-position
                             "Please address these local review comments:")))))
                       (ert-info
                        ("Decline, then confirm, deleting the comment")
                        (goto-char (point-min))
                        (search-forward "+after")
                        (omnigent-integration-answering
                         '(("\\`Delete comment " . nil))
                         (omnigent-integration-press "C-c C-d"))
                        (should
                         (=
                          (length
                           (omnigent-integration--review-comments id))
                          1))
                        (omnigent-integration-answering
                         '(("\\`Delete comment " . t))
                         (omnigent-integration-press "C-c C-d"))
                        (omnigent-integration--wait
                         (lambda ()
                           (null
                            (omnigent-integration--review-comments
                             id))))))
                   (kill-buffer diff)))))
         (omnigent-disconnect))))))

;;; omnigent-integration-pull-request-test.el ends here
