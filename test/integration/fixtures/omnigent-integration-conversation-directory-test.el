;;; omnigent-integration-conversation-directory-test.el --- Check workspace access from a conversation -*- lexical-binding: t; -*-

;;; Code:

(require 'ert)
(require 'omnigent)
(require 'omnigent-integration-fixture)
(require 'omnigent-integration-steps)

(ert-deftest omnigent-integration-conversation-directory ()
  "Find a workspace file, attach its preview and reopen it without SSH."
  (omnigent-integration-with-run
   run
   (let* ((omnigent-server-url
           (omnigent-integration-run-server-url run))
          (omnigent-auth-token-function nil)
          (omnigent-open-session-list-on-connect t)
          (omnigent-host-address-function
           (lambda (_context) (error "No SSH mapping")))
          (workspace
           (expand-file-name "workspace"
                             (omnigent-integration-run-root run)))
          (path "notes/workspace note.txt")
          (file (expand-file-name path workspace))
          (updated "Updated workspace contents\n")
          file-buffer)
     (make-directory (file-name-directory file) t)
     (with-temp-file file
       (insert "Original workspace contents\n"))
     (save-window-excursion
       (unwind-protect
           (progn
             (omnigent-connect omnigent-server-url)
             (let ((id
                    (omnigent-integration--mock-session
                     run "Conversation directory" nil workspace)))
               (with-current-buffer
                   (omnigent-integration--open-session-row id)
                 (ert-info
                  ("The conversation uses the local home directory")
                  (should
                   (file-equal-p
                    default-directory (expand-file-name "~/"))))
                 (omnigent-integration-send
                  id "Start the attachment fixture")
                 (ert-info
                  ("The session runner is ready to find files")
                  (omnigent-integration--wait
                   (lambda ()
                     (omnigent-integration--message-position
                      "OMNIGENT_INTEGRATION_RESPONSE"))))
                 (omnigent-integration-answering
                  `(("^Workspace file: " .
                     ,(lambda (_prompt table)
                        (ert-info
                         ("The picker offers the workspace note")
                         (should
                          (member path (all-completions "" table))))
                        path)))
                  (omnigent-integration-run-command
                   #'omnigent-workspace-find-file)
                  (setq file-buffer
                        (ert-info
                         ("The preview shows the original note")
                         (omnigent-integration--wait
                          (lambda ()
                            (seq-find
                             (lambda (b)
                               (equal
                                (buffer-local-value
                                 'omnigent--workspace-file-source b)
                                (list
                                 omnigent-transport--generation
                                 id
                                 path)))
                             (buffer-list)))))))
                 (with-current-buffer file-buffer
                   (ert-info
                    ("The preview contains the original text")
                    (should
                     (equal
                      (buffer-string)
                      "Original workspace contents\n")))
                   (omnigent-integration-answering
                    `(("^Attach to session: " .
                       ,(lambda (_prompt table)
                          (ert-info
                           ("The preview can be attached to its source session")
                           (should
                            (seq-find
                             (lambda (label)
                               (string-suffix-p
                                (format "[%s]" id) label))
                             (all-completions "" table)))))))
                    (omnigent-integration-run-command
                     #'omnigent-attach-file-to-session)))
                 (kill-buffer file-buffer)
                 (set-buffer (omnigent-sessions-buffer id))
                 (with-temp-file file
                   (insert updated))
                 (goto-char (point-max))
                 (ert-info
                  ("The composer shows a clickable attachment")
                  (should (search-backward path nil t))
                  (should (button-at (point))))
                 (omnigent-integration-run-command #'push-button))
               (setq
                file-buffer
                (ert-info
                 ("Opening the workspace file displays its preview")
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
               (with-current-buffer file-buffer
                 (ert-info
                  ("The read-only preview shows updated contents in a separate local file")
                  (should buffer-read-only)
                  (should-not (file-remote-p buffer-file-name))
                  (should-not (equal buffer-file-name file))
                  (should (equal (buffer-string) updated))))))
         (when (buffer-live-p file-buffer)
           (kill-buffer file-buffer))
         (omnigent-disconnect))))))

;;; omnigent-integration-conversation-directory-test.el ends here
