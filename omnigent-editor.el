;;; omnigent-editor.el --- Shared layout for settings-and-Markdown editors -*- lexical-binding: t; -*-

;;; Commentary:
;; Automations, workflow sections and memory notes share one layout:
;; a settings summary above editable Markdown, a header with the save,
;; cancel and settings bindings, and a confirmation before unsaved
;; changes are discarded.  Each editor mode calls `omnigent-editor-setup'
;; from its body and supplies the summary text.

;;; Code:

(defconst omnigent-editor-rule
  "──────────────────────────────────────────────────\n"
  "Line that separates the settings summary from the draft text.")

(defvar-local omnigent-editor--summary nil
  "Overlay that shows the settings summary above the draft text.")
(defvar-local omnigent-editor--noun nil
  "Name of the thing being drafted, used in prompts.")
(defvar-local omnigent-editor--describe nil
  "Function that returns the settings summary text.")
(defvar-local omnigent-editor--busy nil
  "Function that returns non-nil while the draft is being saved.")
(defvar-local omnigent-editor--header nil
  "Function that returns the header key template.")

(defun omnigent-editor-keys (save cancel &optional settings)
  "Return a header key template for SAVE, CANCEL and SETTINGS commands.
A nil SAVE leaves the draft with only a Close binding for CANCEL."
  (concat
   (when save
     (format "  \\[%s] Save" save))
   (format "  \\[%s] %s" cancel (if save "Cancel" "Close"))
   (when (and save settings)
     (format "  \\[%s] Settings" settings))))

(defun omnigent-editor-setup (noun describe busy header)
  "Give the current buffer the shared draft layout.
NOUN names the draft in prompts.  DESCRIBE returns the settings summary
text.  BUSY returns non-nil while a save is in progress.  HEADER returns
a key template, such as one from `omnigent-editor-keys'."
  (setq
   omnigent-editor--noun noun
   omnigent-editor--describe describe
   omnigent-editor--busy busy
   omnigent-editor--header header
   omnigent-editor--summary
   (make-overlay (point-min) (point-max) nil nil t))
  (setq-local header-line-format
              '(:eval
                (substitute-command-keys
                 (funcall omnigent-editor--header))))
  (add-hook 'kill-buffer-query-functions #'omnigent-editor--discard-p
            nil t))

(defun omnigent-editor-summary ()
  "Return the settings summary shown above the draft text."
  (overlay-get omnigent-editor--summary 'before-string))

(defun omnigent-editor-describe ()
  "Redraw the settings summary above the draft text."
  (overlay-put
   omnigent-editor--summary 'before-string
   (propertize (concat (funcall omnigent-editor--describe)
                       omnigent-editor-rule)
               'face 'shadow)))

(defun omnigent-editor-changed ()
  "Mark the draft modified and redraw its settings summary."
  (set-buffer-modified-p t)
  (omnigent-editor-describe))

(defun omnigent-editor--discard-p ()
  "Confirm before discarding unsaved draft changes."
  (cond
   ((funcall omnigent-editor--busy)
    (message "Saving %s" omnigent-editor--noun)
    nil)
   ((buffer-modified-p)
    (yes-or-no-p (format "Discard %s changes? " omnigent-editor--noun)))
   (t
    t)))

(provide 'omnigent-editor)
;;; omnigent-editor.el ends here
