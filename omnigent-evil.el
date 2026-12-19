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

(declare-function evil-set-initial-state "evil-core")
(declare-function evil-define-key* "evil-core")

;; Start quote edits ready for typing.  In normal state, keep the
;; conversation scrollable from the quote edit posframe and provide the
;; usual Evil keys to finish the edit.
(evil-set-initial-state 'omnigent-quote-edit-mode 'insert)
(evil-define-key* 'normal omnigent-quote-edit-mode-map
  (kbd "C-f") #'omnigent-quote-edit-scroll-up
  (kbd "C-b") #'omnigent-quote-edit-scroll-down
  (kbd "C-e") #'omnigent-quote-edit-scroll-line-up
  (kbd "C-y") #'omnigent-quote-edit-scroll-line-down
  (kbd "C-d") #'omnigent-quote-edit-scroll-half-up
  "ZZ" #'omnigent-quote-edit-commit
  "ZQ" #'omnigent-quote-edit-discard)

(defvar evil-want-C-u-scroll)
(when evil-want-C-u-scroll
  (evil-define-key* 'normal omnigent-quote-edit-mode-map
    (kbd "C-u") #'omnigent-quote-edit-scroll-half-down))

(provide 'omnigent-evil)
;;; omnigent-evil.el ends here
