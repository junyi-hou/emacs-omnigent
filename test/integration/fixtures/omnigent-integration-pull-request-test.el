;;; omnigent-integration-pull-request-test.el --- Manage and review session pull requests -*- lexical-binding: t; -*-

;;; Code:

(require 'ert)
(require 'omnigent)
(require 'omnigent-integration-fixture)
(require 'omnigent-integration-steps)

(ert-deftest omnigent-integration-pull-request-linking ()
  "Show, open, and unlink PRs and check links, draft checks and color-coded diffs.
Select a numbered PR commit to see its diff."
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
                 (save-excursion
                   (search-forward "draft" (line-end-position))
                   (should
                    (eq
                     (get-text-property (1- (point)) 'face)
                     'omnigent-shadow))
                   (search-forward "passed" (line-end-position))
                   (should
                    (eq
                     (get-text-property (1- (point)) 'face)
                     'omnigent-status-succeeded)))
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
                        (should (assq 'diff-added face-remapping-alist))
                        (should (search-forward "+after" nil t))))
                   (kill-buffer diff)))
               (omnigent-integration-answering
                `(("^PR commit: " .
                   ,(lambda (_prompt choices)
                      (ert-info
                       ("The commit picker shows the abbreviated SHA and subject")
                       (should
                        (equal
                         (all-completions "" choices)
                         '("[0] bbbbbbb Fixture commit"))))
                      (car (all-completions "" choices)))))
                (with-current-buffer "*omnigent-sessions*"
                  (omnigent-integration-run-command
                   #'omnigent-session-diff-at-point '(4)))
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
1. Select a line in the PR diff, write a Markdown comment, and save it.
2. Edit the saved comment.
3. Start a second comment on the line at point and discard it.
4. Attach all saved comments to the chat draft without a prompt.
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
                        (omnigent-integration-press "C-c a")
                        (with-current-buffer
                            (omnigent-integration--review-draft)
                          (should (derived-mode-p 'markdown-mode))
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
                          (should (derived-mode-p 'markdown-mode))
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
                        ("Start a second comment on the line at point and discard it")
                        (omnigent-integration--wait
                         (lambda ()
                           (not
                            (get-buffer "*Omnigent review draft*"))))
                        (goto-char (point-min))
                        (search-forward "+after")
                        (deactivate-mark)
                        (omnigent-integration-press "C-c a")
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
                        ("Attach all saved comments to the chat draft without a prompt")
                        (omnigent-integration-press "C-c C-c")
                        (with-current-buffer conversation
                          (omnigent-integration--wait
                           (lambda ()
                             (omnigent-integration--message-position
                              "Rename this value to result")))
                          (should
                           (omnigent-integration--message-position
                            "Please address these local review comments:"))))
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

(defun omnigent-integration--pr-payload (id number method)
  "Read METHOD for PR NUMBER from the workspace of session ID."
  (let (response)
    (omnigent-transport--request
     id
     "POST"
     (omnigent-workspace--rpc-path id method)
     (lambda (status body) (setq response (cons status body)))
     `((prUrl . ,(omnigent-integration--pr-url number))))
    (ert-info
     ((format "%s returns PR %s" method number))
     (omnigent-integration--wait (lambda () response))
     (should (omnigent-transport-success-p (car response))))
    (alist-get 'payload (cdr response))))

(defun omnigent-integration--check-pr-state (id number expected)
  "Check PR NUMBER in session ID against EXPECTED in the API and sidebar."
  (ert-info
   ((format "The API reports PR %s as %s" number expected))
   (omnigent-integration--wait
    (lambda ()
      (let ((pr
             (alist-get
              'pr
              (omnigent-integration--pr-payload
               id number "GetPullRequest"))))
        (and (equal
              (alist-get 'state pr)
              (if (equal expected "draft")
                  "OPEN"
                (upcase expected)))
             (eq
              (alist-get 'is_draft pr)
              (if (equal expected "draft")
                  t
                :json-false)))))))
  (ert-info
   ((format "The sidebar shows PR #%s [%s]" number expected))
   (with-current-buffer "*omnigent-sessions*"
     (omnigent-integration--wait
      (lambda ()
        (save-excursion
          (when-let* ((pos
                       (omnigent-integration--pull-request-row
                        id number)))
            (goto-char pos)
            (search-forward (format "PR #%s [%s" number expected)
                            (line-end-position)
                            t))))))))

(ert-deftest omnigent-integration-pull-request-state ()
  "Try Reopen on an open PR, cancel Close, close, reopen, draft and mark ready."
  (omnigent-integration-with-pr
   (id 44)
   (let ((start
          (with-current-buffer (messages-buffer)
            (copy-marker (point-max)))))
     (omnigent-integration-pr-action id 44 "Reopen")
     (omnigent-integration--expect-pr-message
      start "Reopen is unavailable for this PR")
     (omnigent-integration--check-pr-state id 44 "open"))
   (dolist (step
            '(("Close" nil "open")
              ("Close" t "closed")
              ("Reopen" t "open")
              ("Convert to draft" t "draft")
              ("Mark ready for review" t "open")))
     (pcase-let ((`(,label ,confirm ,expected) step))
       (ert-info
        ((format "%s with confirmation %s" label confirm))
        (omnigent-integration-pr-action
         id 44 label (list (cons (concat "^" label " ") confirm)))
        (omnigent-integration--check-pr-state id 44 expected))))))

(defun omnigent-integration--squash-pr (id number confirm)
  "Select squash for PR NUMBER in ID and answer CONFIRM for the original head."
  (omnigent-integration-pr-action
   id number "Merge"
   `(("^Merge method: " . "squash")
     (,(regexp-quote
        (format
         "Merge %s at %s with squash? "
         (omnigent-integration--pr-url number) (make-string 40 ?b)))
      . ,confirm))))

(ert-deftest omnigent-integration-pull-request-merge ()
  "Select squash, cancel the merge, then confirm it at the displayed head."
  (omnigent-integration-with-pr
   (id 45)
   (omnigent-integration--squash-pr id 45 nil)
   (omnigent-integration--check-pr-state id 45 "open")
   (omnigent-integration--squash-pr id 45 t)
   (omnigent-integration--check-pr-state id 45 "merged")))

(defun omnigent-integration--expect-pr-message (start text)
  "Wait for TEXT in a new client message after marker START."
  (ert-info
   ((format "The client reports %s" text))
   (omnigent-integration--wait
    (lambda ()
      (with-current-buffer (messages-buffer)
        (save-excursion
          (goto-char start)
          (search-forward text nil t)))))))

(ert-deftest omnigent-integration-pull-request-queue ()
  "Choose Merge to queue a PR, then remove it."
  (omnigent-integration-with-pr
   (id 46)
   (dolist (add '(t nil))
     (let ((start
            (with-current-buffer (messages-buffer)
              (copy-marker (point-max))))
           (label
            (if add
                "Merge"
              "Remove from merge queue")))
       (ert-info
        (label)
        (omnigent-integration-pr-action
         id 46 label
         (list
          (cons
           (if add
               "^Add "
             "^Remove ")
           t)))
        (omnigent-integration--expect-pr-message
         start
         (format "Merge queue for %s: %s"
                 (omnigent-integration--pr-url 46)
                 (if add
                     "queued"
                   "not queued")))
        (should
         (eq
          (alist-get
           'queued
           (omnigent-integration--pr-payload id 46 "GetMergeQueue"))
          (if add
              t
            :json-false)))
        (omnigent-integration--check-pr-state id 46 "open"))))))

(ert-deftest omnigent-integration-pull-request-stale-head ()
  "Confirm a squash merge and see the rejection after the branch moves."
  (omnigent-integration-with-pr
   (id 47)
   (let ((start
          (with-current-buffer (messages-buffer)
            (copy-marker (point-max)))))
     (omnigent-integration--squash-pr id 47 t)
     (omnigent-integration--expect-pr-message
      start "Review the new commits")
     (omnigent-integration--check-pr-state id 47 "open")
     (ert-info
      ("The open PR now points to a different commit")
      (should
       (equal
        (alist-get
         'head_sha
         (alist-get
          'pr
          (omnigent-integration--pr-payload id 47 "GetPullRequest")))
        (make-string 40 ?c)))))))

(ert-deftest omnigent-integration-pull-request-permission ()
  "Confirm a squash merge and see GitHub deny the account permission."
  (omnigent-integration-with-pr
   (id 48)
   (let ((start
          (with-current-buffer (messages-buffer)
            (copy-marker (point-max)))))
     (omnigent-integration--squash-pr id 48 t)
     (omnigent-integration--expect-pr-message
      start "cannot merge this pull request")
     (omnigent-integration--check-pr-state id 48 "open"))))

;;; omnigent-integration-pull-request-test.el ends here
