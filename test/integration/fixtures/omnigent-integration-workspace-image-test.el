;;; omnigent-integration-workspace-image-test.el --- Show workspace images inline -*- lexical-binding: t; -*-

;;; Code:

(require 'ert)
(require 'omnigent)
(require 'omnigent-integration-fixture)
(require 'omnigent-integration-steps)

(defconst omnigent-integration--workspace-image-png
  (base64-decode-string
   "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mP8/x8AAwMCAO+jX2cAAAAASUVORK5CYII=")
  "Bytes of a one-pixel PNG image.")

(defun omnigent-integration--rendered-image (text)
  "Return the image displayed over TEXT in the conversation, or nil.
Redisplay first, because the conversation renders Markdown when the
frame shows it."
  (redisplay t)
  (when-let* ((start (omnigent-integration--message-position text))
              (display (get-text-property start 'display)))
    (and (eq (car-safe display) 'image) display)))

(ert-deftest omnigent-integration-workspace-image ()
  "Show a workspace image inline in a reply, and open it.
Journeys, in order:
1. Ask the agent, read its reply that links a workspace image, and see
   the image inline.
2. Press RET on the image to open the file in a read-only buffer.
3. See a link to a missing image stay text."
  (omnigent-integration-with-run
   run
   (let* ((omnigent-server-url
           (omnigent-integration-run-server-url run))
          (omnigent-auth-token-function nil)
          (omnigent-open-session-list-on-connect t)
          (workspace
           (file-name-as-directory
            (expand-file-name
             "image-workspace" (omnigent-integration-run-root run))))
          (shown "![Build chart](chart.png)")
          (missing "![Old chart](missing.png)"))
     (make-directory workspace t)
     (let ((coding-system-for-write 'no-conversion))
       (write-region omnigent-integration--workspace-image-png nil
                     (expand-file-name "chart.png" workspace)
                     nil 'silent))
     (save-window-excursion
       (unwind-protect
           (progn
             (omnigent-connect omnigent-server-url)
             (let* ((id
                     (omnigent-integration--mock-session
                      run "Workspace image journey" nil workspace))
                    (buffer
                     (omnigent-integration--open-session-row id)))
               (with-current-buffer buffer
                 (omnigent-integration-mock-reply
                  run "Workspace image fixture"
                  `(((text . ,(concat "Here is the chart:\n\n" shown
                                      "\n\nThe old one is gone:\n\n"
                                      missing))
                     (stream . t))))
                 (goto-char (point-max))
                 (insert "Workspace image fixture: show the chart")
                 (omnigent-integration-press "C-c C-c")
                 (ert-info
                  ("See the workspace image inline in the reply")
                  (let ((image
                         (omnigent-integration--wait
                          (lambda ()
                            (omnigent-integration--rendered-image shown)))))
                    (should (eq (image-property image :type) 'png))
                    ;; Emacs may scale the image for the display.
                    (let ((width (car (image-size image t nil))))
                      (should (> width 0))
                      (should
                       (<= width
                           (window-body-width
                            (get-buffer-window buffer) t))))))
                 (ert-info
                  ("Keep a link to a missing image as text")
                  (omnigent-integration--wait
                   (lambda ()
                     (redisplay t)
                     (let ((start
                            (omnigent-integration--message-position
                             missing)))
                       (and start
                            (eq (gethash "missing.png"
                                         omnigent-conversation--images)
                                'failed)))))
                  (should-not
                   (omnigent-integration--rendered-image missing)))
                 (ert-info
                  ("Press RET on the image to open the file")
                  (goto-char
                   (omnigent-integration--message-position shown))
                  (omnigent-integration-press "RET")
                  (let ((preview
                         (omnigent-integration--wait
                          (lambda ()
                            (seq-find
                             (lambda (candidate)
                               (equal
                                (buffer-local-value
                                 'omnigent--workspace-file-source
                                 candidate)
                                (list omnigent-transport--generation
                                      id "chart.png")))
                             (buffer-list))))))
                    (unwind-protect
                        (with-current-buffer preview
                          (should buffer-read-only)
                          (should (derived-mode-p 'image-mode))
                          (should (eq (window-buffer (selected-window))
                                      preview)))
                      (kill-buffer preview)))))))
         (when omnigent-sessions-updates
           (omnigent-disconnect)))))))

;;; omnigent-integration-workspace-image-test.el ends here
