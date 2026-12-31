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
(defvar-local omnigent-editor--save nil
  "Command that saves this draft.")
(defvar-local omnigent-editor--cancel nil
  "Command that closes this draft.")
(defvar-local omnigent-editor--settings nil
  "Command that opens settings for this draft.")
(defvar-local omnigent-editor--viewer-p nil
  "Optional function that returns non-nil for a read-only viewer.")

(defun omnigent-editor-setup (noun describe busy save cancel settings &optional viewer-p)
  "Give the current buffer the shared draft layout.
NOUN names the draft in prompts.  DESCRIBE returns the settings summary.
BUSY returns non-nil while a save is in progress.  SAVE, CANCEL and
SETTINGS are the editor commands.  When VIEWER-P returns non-nil,
show only the Close binding."
  (setq
   omnigent-editor--noun noun
   omnigent-editor--describe describe
   omnigent-editor--busy busy
   omnigent-editor--save save
   omnigent-editor--cancel cancel
   omnigent-editor--settings settings
   omnigent-editor--viewer-p viewer-p
   omnigent-editor--summary
   (make-overlay (point-min) (point-max) nil nil t))
  (setq-local header-line-format
              '(:eval
                (substitute-command-keys
                 (if (and omnigent-editor--viewer-p
                          (funcall omnigent-editor--viewer-p))
                     "  \\[omnigent-editor-cancel] Close"
                   (concat "  \\[omnigent-editor-save] Save"
                           "  \\[omnigent-editor-cancel] Cancel"
                           "  \\[omnigent-editor-settings] Settings")))))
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
