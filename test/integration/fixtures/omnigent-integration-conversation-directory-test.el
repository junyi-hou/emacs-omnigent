;;; omnigent-integration-conversation-directory-test.el --- Check workspace access from a conversation -*- lexical-binding: t; -*-

;;; Code:

(require 'ert)
(require 'omnigent)
(require 'omnigent-integration-fixture)

(ert-deftest omnigent-integration-conversation-directory ()
  "Open a workspace attachment through the session API without an SSH mapping."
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
                 (with-temp-file file
                   (insert updated))
                 (let ((inhibit-read-only t))
                   (goto-char (point-max))
                   (omnigent--attachment-open
                    (insert-text-button path))))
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
