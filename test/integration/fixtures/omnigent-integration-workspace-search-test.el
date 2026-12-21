;;; omnigent-integration-workspace-search-test.el --- Check workspace search -*- lexical-binding: t; -*-

(require 'ert)
(require 'omnigent)
(require 'omnigent-integration-fixture)
(require 'omnigent-integration-steps)

(ert-deftest omnigent-integration-workspace-search ()
  "Search a session workspace and open a match at its line without SSH."
  (omnigent-integration-with-run
   run
   (let* ((omnigent-server-url
           (omnigent-integration-run-server-url run))
          (omnigent-auth-token-function nil)
          (omnigent-open-session-list-on-connect t)
          (omnigent-host-address-function
           (lambda (_context) (error "No SSH mapping")))
          (workspace
           (make-temp-file (expand-file-name
                            "search-"
                            (omnigent-integration-run-root run))
                           t))
          (path "src/search sample.txt")
          (file (expand-file-name path workspace))
          preview)
     (make-directory (file-name-directory file))
     (with-temp-file file
       (insert
        "First line\nA search needle & literal text\nLast line\n"))
     (save-window-excursion
       (unwind-protect
           (progn
             (omnigent-connect omnigent-server-url)
             (let* ((id
                     (omnigent-integration--mock-session
                      run "Workspace search" nil workspace))
                    result)
               ;; Search requires a session runner. Start it with a turn.
               (with-current-buffer
                   (omnigent-integration--open-session-row id)
                 (goto-char (point-max))
                 (insert "Start the workspace search fixture")
                 (omnigent-integration-press "C-c C-c")
                 (ert-info
                  ("The workspace session receives its initial reply")
                  (omnigent-integration--wait
                   (lambda ()
                     (omnigent-integration--message-position
                      "OMNIGENT_INTEGRATION_RESPONSE")))))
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
               (setq result nil)
               (omnigent-workspace-search
                id "needle & literal"
                (lambda (status body)
                  (setq result (cons status body))))
               (ert-info
                ("Literal content search returns a response")
                (omnigent-integration--wait (lambda () result)))
               (ert-info
                ((format "Content search response: %S" result))
                (should (omnigent-transport-success-p (car result))))
               (let ((matches (alist-get 'matches (cdr result))))
                 (ert-info
                  ("Content search finds exactly one match")
                  (should (= (length matches) 1)))
                 (let ((match (aref matches 0)))
                   (ert-info
                    ("The match identifies the expected file, line and literal text")
                    (should (equal (alist-get 'path match) path))
                    (should (= (alist-get 'line match) 2))
                    (should
                     (equal
                      (alist-get 'text match)
                      "A search needle & literal text")))
                   (omnigent--workspace-open-file
                    id
                    (alist-get 'path match)
                    (alist-get 'line match))))
               (setq
                preview
                (ert-info
                 ("Opening the result displays its workspace file")
                 (omnigent-integration--wait
                  (lambda ()
                    (seq-find
                     (lambda (buffer)
                       (equal
                        (buffer-local-value
                         'omnigent--workspace-file-source buffer)
                        (list
                         omnigent-transport--generation id path)))
                     (buffer-list))))))
               (with-current-buffer preview
                 (ert-info
                  ("The local read-only preview opens at the matching line")
                  (should buffer-read-only)
                  (should-not (file-remote-p buffer-file-name))
                  (should (= (line-number-at-pos) 2))))))
         (when (buffer-live-p preview)
           (kill-buffer preview))
         (omnigent-disconnect))))))

;;; omnigent-integration-workspace-search-test.el ends here
