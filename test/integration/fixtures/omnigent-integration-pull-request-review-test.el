;;; omnigent-integration-pull-request-review-test.el --- Review a pull request diff -*- lexical-binding: t; -*-

;;; Code:

(require 'ert)
(require 'omnigent)
(require 'omnigent-integration-fixture)
(require 'omnigent-integration-steps)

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
  (should (search-forward text nil t))
  (beginning-of-line)
  (omnigent-integration-press "C-SPC")
  (omnigent-integration-press "C-e"))

(defun omnigent-integration--review-draft ()
  "Wait for the review draft buffer and return it."
  (omnigent-integration--wait
   (lambda () (get-buffer "*Omnigent review draft*"))))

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
         (url (omnigent-integration--pr-url 42)))
     (save-window-excursion
       (unwind-protect
           (progn
             (omnigent-integration--stub-gh run)
             (omnigent-connect omnigent-server-url)
             (let* ((id
                     (omnigent-integration--mock-session
                      run "Review journey"))
                    (conversation
                     (omnigent-integration--open-session-row id)))
               ;; Link the PR as the user would, so the session's host
               ;; knows it and serves its diff.
               (omnigent-integration-row-action
                id "Link PR"
                `(("\\`PR URL or branch: " . ,url)))
               (omnigent-integration--wait
                (lambda ()
                  (equal (omnigent-integration--pull-request-numbers id)
                         '(42))))
               (with-current-buffer "*omnigent-sessions*"
                 (omnigent-session--refresh-resources t))
               (let ((diff (omnigent-integration-open-pr-diff id 42))
                     comment)
                 (unwind-protect
                     (with-current-buffer diff
                       (ert-info
                        ("Select a line, write a comment, and save it")
                        (omnigent-integration--select-added-line "+after")
                        (omnigent-integration-press "C-c C-c")
                        (with-current-buffer
                            (omnigent-integration--review-draft)
                          (insert "Rename this value")
                          (omnigent-integration-press "C-c C-c"))
                        (setq comment
                              (car
                               (omnigent-integration--wait
                                (lambda ()
                                  (omnigent-integration--review-comments
                                   id)))))
                        (should
                         (equal (alist-get 'body comment)
                                "Rename this value"))
                        (should (equal (alist-get 'path comment)
                                       "demo.txt"))
                        (let ((anchor (alist-get 'anchor_metadata comment)))
                          (should (equal (alist-get 'pr_url anchor) url))
                          (should (equal (alist-get 'side anchor) "RIGHT"))
                          (should (equal (alist-get 'line anchor) 1)))
                        (omnigent-integration--wait
                         (lambda ()
                           (not (get-buffer "*Omnigent review draft*")))))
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
                                     (get-buffer "*Omnigent review draft*")))
                                 (with-current-buffer draft
                                   (and (equal (buffer-string)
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
                             (omnigent-integration--review-comments id))
                            '("Rename this value to result")))))
                       (ert-info
                        ("Start a second comment and discard it")
                        (omnigent-integration--wait
                         (lambda ()
                           (not (get-buffer "*Omnigent review draft*"))))
                        (omnigent-integration--select-added-line "+after")
                        (omnigent-integration-press "C-c C-c")
                        (let ((draft (omnigent-integration--review-draft)))
                          (with-current-buffer draft
                            (insert "Not needed")
                            (omnigent-integration-press "C-c C-k"))
                          (should-not (buffer-live-p draft)))
                        (should
                         (= (length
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
                         (= (length
                             (omnigent-integration--review-comments id))
                            1))
                        (omnigent-integration-answering
                            '(("\\`Delete comment " . t))
                          (omnigent-integration-press "C-c C-d"))
                        (omnigent-integration--wait
                         (lambda ()
                           (null
                            (omnigent-integration--review-comments id))))))
                   (kill-buffer diff)))))
         (omnigent-disconnect))))))

;;; omnigent-integration-pull-request-review-test.el ends here
