;;; omnigent-integration-move-test.el --- Move a conversation -*- lexical-binding: t; -*-

(require 'ert)
(require 'omnigent)
(require 'omnigent-integration-fixture)

(ert-deftest omnigent-integration-move-workspace ()
  "Change the runner workspace and keep the same conversation and unsent draft."
  (omnigent-integration-with-run
   run
   (let ((omnigent-server-url
          (omnigent-integration-run-server-url run))
         (omnigent-auth-token-function nil)
         (omnigent-open-session-list-on-connect t)
         (destination
          (expand-file-name "destination"
                            (omnigent-integration-run-root run))))
     (make-directory destination)
     (save-window-excursion
       (unwind-protect
           (progn
             (omnigent-connect omnigent-server-url)
             (let* ((id
                     (omnigent-integration--mock-session
                      run "Move workspace"))
                    (buffer
                     (omnigent-integration--open-session-row id)))
               (with-current-buffer buffer
                 (goto-char (point-max))
                 (insert "Keep this draft")
                 (cl-letf (((symbol-function 'omnigent--move-menu)
                            #'ignore)
                           ((symbol-function 'yes-or-no-p)
                            (lambda (&rest _) t)))
                   (let ((omnigent--move-draft nil))
                     (omnigent-session-move-to-host)
                     (omnigent-integration--wait
                      (lambda () omnigent--move-draft))
                     (setf
                      (alist-get 'host omnigent--move-draft) omnigent-conversation-host-id
                      (alist-get 'directory omnigent--move-draft) destination)
                     (omnigent--move-submit)
                     (omnigent-integration--wait
                      (lambda ()
                        (and (omnigent-conversation-ready-p)
                             (file-equal-p
                              (alist-get
                               'workspace
                               omnigent-conversation-header-data)
                              destination))))))
                 (should (equal id omnigent-conversation-session-id))
                 (goto-char (point-max))
                 (should (search-backward "Keep this draft" nil t)))))
         (omnigent-disconnect))))))

;;; omnigent-integration-move-test.el ends here
