;;; omnigent-evil.el --- Optional Evil support -*- lexical-binding: t; -*-

;;; Commentary:
;; Keep Evil edits within the composer and handle clipboard attachments.

;;; Code:

(defun omnigent-conversation--evil-change (change beg end &rest args)
  "Run Evil CHANGE from BEG to END with ARGS inside the composer bounds."
  (if (and (derived-mode-p 'omnigent-conversation-mode)
           omnigent-conversation--prompt-start
           (<= omnigent-conversation--prompt-start beg))
      (save-restriction
        (narrow-to-region
         omnigent-conversation--prompt-start (point-max))
        (apply change beg end args))
    (apply change beg end args)))

(defun omnigent-evil--paste (paste count &optional register handler)
  "Handle clipboard attachments or call PASTE with COUNT, REGISTER and HANDLER."
  (unless (and (or (eq register ?+)
                   (and (null register) select-enable-clipboard))
               (not handler) (omnigent--paste-attachment))
    (funcall paste count register handler)))

(advice-add 'evil-change :around #'omnigent-conversation--evil-change)
(advice-add 'evil-paste-before :around #'omnigent-evil--paste)
(advice-add 'evil-paste-after :around #'omnigent-evil--paste)

(provide 'omnigent-evil)
;;; omnigent-evil.el ends here
