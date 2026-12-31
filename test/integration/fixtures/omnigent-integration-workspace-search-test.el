;;; omnigent-integration-workspace-search-test.el --- Check workspace search -*- lexical-binding: t; -*-

(require 'ert)
(require 'omnigent)
(require 'omnigent-integration-fixture)
(require 'omnigent-integration-steps)

(defun omnigent-integration-workspace-search--start (run id)
  "Start the runner of session ID in RUN with one mock turn.
Search and saves need a session runner.  Each session gets its own mock
reply, because the mock model answers each configured reply once."
  (let ((prompt (format "Start the workspace search fixture %s" id)))
    (omnigent-integration-mock-reply
     run prompt '(((text . "OMNIGENT_INTEGRATION_RESPONSE")))))
  (with-current-buffer (omnigent-integration--open-session-row id)
    (goto-char (point-max))
    (insert (format "Start the workspace search fixture %s" id))
    (omnigent-integration-press "C-c C-c")
    (ert-info
     ("The workspace session receives its initial reply")
     (omnigent-integration--wait
      (lambda ()
        (omnigent-integration--message-position
         "OMNIGENT_INTEGRATION_RESPONSE"))))))

(defun omnigent-integration-workspace-search--open (id path query)
  "Search session ID for QUERY and open its match in PATH.
Return the buffer of the workspace copy."
  (with-current-buffer (omnigent-sessions-buffer id)
    (omnigent-integration-search
     #'omnigent-workspace-search-content
     "Workspace text: "
     query
     (regexp-quote (concat path ":2: "))))
  (ert-info
   ((format "Opening the %S result displays its workspace file"
            query))
   (omnigent-integration--wait
    (lambda ()
      (seq-find
       (lambda (buffer)
         (equal
          (buffer-local-value 'omnigent--workspace-file-source buffer)
          (list omnigent-transport--generation id path)))
       (buffer-list))))))

(defun omnigent-integration-workspace-search--save ()
  "Save the current workspace copy with \\`C-x C-s' and wait for the upload."
  (omnigent-integration-press "C-x C-s")
  (ert-info
   ("The save upload finishes")
   (omnigent-integration--wait
    (lambda () (null omnigent--workspace-file-uploading)))))

(defun omnigent-integration-workspace-search--contents (file)
  "Return the contents of FILE on the execution host."
  (with-temp-buffer
    (insert-file-contents file)
    (buffer-string)))

(ert-deftest omnigent-integration-workspace-search ()
  "Search a workspace, open a match, edit it and save it to its session.
Journeys: find files by fuzzy path, search contents and open a match at
its line without SSH, save the edited copy to the session workspace,
merge independent edits, resolve a conflict, and save to the right
session when two sessions hold the same path."
  (omnigent-integration-with-run
   run
   (let* ((omnigent-server-url
           (omnigent-integration-run-server-url run))
          (omnigent-auth-token-function nil)
          (omnigent-open-session-list-on-connect t)
          (omnigent-host-address-function
           (lambda (_context) (error "No SSH mapping")))
          (workspaces
           (mapcar
            (lambda (_)
              (make-temp-file
               (expand-file-name "search-"
                                 (omnigent-integration-run-root run))
               t))
            '(1 2)))
          (path "src/search sample.txt")
          (files
           (mapcar
            (lambda (root) (expand-file-name path root)) workspaces))
          (other-text "Other first\nOther needle text\n")
          previews)
     (make-directory (file-name-directory (car files)))
     (make-directory (file-name-directory (cadr files)))
     (with-temp-file (car files)
       (insert
        "First line\nA search needle & literal text\nLast line\n"))
     (with-temp-file (cadr files)
       (insert other-text))
     (save-window-excursion
       (unwind-protect
           (progn
             (omnigent-connect omnigent-server-url)
             (let* ((id
                     (omnigent-integration--mock-session
                      run "Workspace search" nil (car workspaces)))
                    (other
                     (omnigent-integration--mock-session
                      run
                      "Workspace search twin"
                      nil
                      (cadr workspaces)))
                    result
                    preview)
               (omnigent-integration-workspace-search--start run id)
               (dolist (query '("" "srchsmp" "src/srchsmp"))
                 (setq result nil)
                 (omnigent--file-search
                  id query
                  (lambda (status body)
                    (setq result (cons status body))))
                 (ert-info
                  ((format "File search returns a response for %S"
                           query))
                  (omnigent-integration--wait (lambda () result)))
                 (ert-info
                  ((format "SearchFiles for %S: %S" query result))
                  (should
                   (omnigent-transport-success-p (car result)))
                  (should (member path (cdr result)))))
               (setq preview
                     (omnigent-integration-workspace-search--open
                      id path "needle & literal"))
               (push preview previews)
               (with-current-buffer preview
                 (ert-info
                  ("The local editable copy opens at the matching line")
                  (should-not buffer-read-only)
                  (should-not (file-remote-p buffer-file-name))
                  (should (= (line-number-at-pos) 2)))
                 (goto-char (point-max))
                 (insert "Saved from Emacs\n")
                 (omnigent-integration-workspace-search--save)
                 (ert-info
                  ("C-x C-s writes the edit to the session workspace")
                  (should-not (buffer-modified-p))
                  (should
                   (equal
                    (omnigent-integration-workspace-search--contents
                     (car files))
                    (buffer-string))))
                 (ert-info
                  ("The other session's file at the same path is unchanged")
                  (should
                   (equal
                    (omnigent-integration-workspace-search--contents
                     (cadr files))
                    other-text)))
                 (with-temp-file (car files)
                   (insert
                    "Agent first line\nA search needle & literal text\nLast line\nSaved from Emacs\n"))
                 (goto-char (point-max))
                 (insert "Local last line\n")
                 (omnigent-integration-workspace-search--save)
                 (should-not (buffer-modified-p))
                 (should
                  (string-prefix-p
                   "Agent first line\n" (buffer-string)))
                 (should
                  (string-suffix-p
                   "Local last line\n" (buffer-string)))
                 (should
                  (equal
                   (buffer-string)
                   (omnigent-integration-workspace-search--contents
                    (car files))))
                 (with-temp-file (car files)
                   (insert "Changed by the agent\n"))
                 (erase-buffer)
                 (insert "Conflicting edit\n")
                 (should-error
                  (omnigent-integration-press "C-x C-s")
                  :type 'user-error)
                 (should (buffer-modified-p))
                 (should (bound-and-true-p smerge-mode))
                 (should (looking-at "<<<<<<< Local"))
                 (should-error
                  (omnigent-integration-press "C-x C-s")
                  :type 'user-error)
                 (should
                  (string-suffix-p
                   "Local last line\n"
                   (omnigent-integration-workspace-search--contents
                    buffer-file-name)))
                 (should
                  (equal
                   (omnigent-integration-workspace-search--contents
                    (car files))
                   "Changed by the agent\n"))
                 (omnigent-integration-run-command
                  #'smerge-keep-upper)
                 (should (equal (buffer-string) "Conflicting edit\n"))
                 (omnigent-integration-workspace-search--save)
                 (should-not (buffer-modified-p))
                 (should
                  (equal
                   (omnigent-integration-workspace-search--contents
                    (car files))
                   "Conflicting edit\n")))
               (omnigent-integration-workspace-search--start
                run other)
               (setq preview
                     (omnigent-integration-workspace-search--open
                      other path "other needle"))
               (push preview previews)
               (with-current-buffer preview
                 (ert-info
                  ("The second session opens its own bytes at the path")
                  (should (equal (buffer-string) other-text)))
                 (goto-char (point-max))
                 (insert "Twin edit\n")
                 (omnigent-integration-workspace-search--save)
                 (ert-info
                  ("The save lands only in the second session's workspace")
                  (should-not (buffer-modified-p))
                  (should
                   (equal
                    (omnigent-integration-workspace-search--contents
                     (cadr files))
                    (concat other-text "Twin edit\n")))
                  (should
                   (equal
                    (omnigent-integration-workspace-search--contents
                     (car files))
                    "Conflicting edit\n"))))))
         (dolist (preview previews)
           (when (buffer-live-p preview)
             (with-current-buffer preview
               (set-buffer-modified-p nil))
             (kill-buffer preview)))
         (omnigent-disconnect))))))

;;; omnigent-integration-workspace-search-test.el ends here
