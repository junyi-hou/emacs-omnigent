;;; omnigent-faces.el --- Omnigent faces -*- lexical-binding: t; -*-

;;; Commentary:
;; Face definitions shared by Omnigent modules.

;;; Code:

(require 'cl-lib)
(require 'seq)
(require 'hl-line)
(require 'omnigent-options)

;;; Status indicators

(defconst omnigent-indicator-running '("⣼" "⣹" "⢻" "⠿" "⡟" "⣏" "⣧" "⣶")
  "Frames for work in progress.")

(defconst omnigent-indicator-success "✓"
  "Indicator for a successful result.")

(defconst omnigent-indicator-error "x"
  "Indicator for a failed result.")

(defconst omnigent-indicator-warning "!"
  "Indicator for a request that needs attention.")

(defconst omnigent-indicator-new "●"
  "Indicator for unread activity.")

(defconst omnigent-indicator-pending "○"
  "Indicator for a pending step.")

(defvar-local omnigent--indicators nil
  "Overlays with animated indicators in this buffer.")

(defvar-local omnigent--indicator-timer nil
  "Shared timer for this buffer's animated indicators.")

(defvar-local omnigent--indicator-frame 0
  "Frame number shared by this buffer's indicators.")

(defun omnigent--indicator-stop ()
  "Stop the current buffer's indicator timer."
  (when omnigent--indicator-timer
    (cancel-timer omnigent--indicator-timer)
    (setq
     omnigent--indicator-timer nil
     omnigent--indicator-frame 0)))

(defun omnigent-indicators-refresh ()
  "Discard removed indicators and stop the timer when none remain."
  (setq omnigent--indicators
        (seq-filter #'overlay-buffer omnigent--indicators))
  (unless omnigent--indicators
    (omnigent--indicator-stop)))

(defun omnigent--indicator-render (overlay)
  "Display the current frame of the indicator on OVERLAY."
  (pcase-let ((`(,property ,frames ,face ,suffix)
               (overlay-get overlay 'omnigent-indicator)))
    (overlay-put
     overlay property
     (propertize (concat
                  (nth
                   (mod
                    omnigent--indicator-frame (length frames))
                   frames)
                  suffix)
                 'face face))))

(defun omnigent--indicator-tick (buffer)
  "Advance all animated indicators in BUFFER by one frame."
  (when (buffer-live-p buffer)
    (with-current-buffer buffer
      (omnigent-indicators-refresh)
      (when omnigent--indicators
        (cl-incf omnigent--indicator-frame)
        (mapc #'omnigent--indicator-render omnigent--indicators)))))

(defun omnigent-indicator-put
    (overlay property indicator face &optional suffix)
  "Set OVERLAY's PROPERTY to INDICATOR in FACE with optional SUFFIX.
A string is static, a list of strings animates, and nil clears the display."
  (if (consp indicator)
      (progn
        (overlay-put
         overlay
         'omnigent-indicator
         (list property indicator face suffix))
        (cl-pushnew overlay omnigent--indicators)
        (unless omnigent--indicator-timer
          (add-hook 'kill-buffer-hook #'omnigent--indicator-stop
                    nil
                    t)
          (add-hook 'change-major-mode-hook #'omnigent--indicator-stop
                    nil
                    t)
          (setq omnigent--indicator-timer
                (run-at-time 0.15 0.15 #'omnigent--indicator-tick
                             (current-buffer))))
        (omnigent--indicator-render overlay))
    (setq omnigent--indicators (delq overlay omnigent--indicators))
    (overlay-put overlay 'omnigent-indicator nil)
    (overlay-put
     overlay property
     (and indicator
          (propertize (concat indicator suffix) 'face face)))
    (unless omnigent--indicators
      (omnigent--indicator-stop))))

(defun omnigent-indicator-insert (indicator face)
  "Insert INDICATOR in FACE and animate it if it is a list of frames."
  (let ((start (point)))
    (insert
     (propertize (if (consp indicator)
                     (car indicator)
                   indicator)
                 'face face))
    (when (consp indicator)
      (let ((overlay (make-overlay start (point) nil t)))
        (overlay-put overlay 'evaporate t)
        (omnigent-indicator-put overlay 'display indicator face)
        overlay))))

;;; Shared status faces

(defface omnigent-status-running
  '((t :inherit font-lock-function-name-face))
  "Face for work in progress."
  :group 'omnigent)

(defface omnigent-status-succeeded '((t :inherit success))
  "Face for successful results."
  :group 'omnigent)

(defface omnigent-status-failed '((t :inherit error))
  "Face for failures."
  :group 'omnigent)

(defface omnigent-status-attention '((t :inherit warning))
  "Face for requests for user action."
  :group 'omnigent)

(defface omnigent-default '((t :inherit default))
  "Face for normal content."
  :group 'omnigent)

(defface omnigent-shadow '((t :inherit shadow))
  "Face for secondary content."
  :group 'omnigent)

(defface omnigent-status-unread '((t :inherit success))
  "Face for unread activity."
  :group 'omnigent)

;;; Session and pull request faces

(defface omnigent-resolved
  '((t :inherit omnigent-shadow :strike-through t))
  "Face for merged and closed pull requests."
  :group 'omnigent)

(defface omnigent-session-current
  '((t :inherit hl-line :extend t))
  "Face for the session row of the selected conversation."
  :group 'omnigent)

(defface omnigent-session-project
  '((t :inherit font-lock-keyword-face :weight normal))
  "Face for project headings."
  :group 'omnigent)

;;; Conversation faces

(defface omnigent-conversation-user
  '((t :inherit font-lock-constant-face :weight bold))
  "Face for user message labels."
  :group 'omnigent)

(defface omnigent-conversation-agent
  '((t :inherit highlight :weight bold))
  "Face for agent message labels."
  :group 'omnigent)

(defface omnigent-conversation-prompt
  '((t :inherit comint-highlight-prompt))
  "Face for conversation prompts and message labels."
  :group 'omnigent)

(defface omnigent-conversation-attachment
  '((t :inherit link :underline nil :weight bold))
  "Face for the attachment block in the composer."
  :group 'omnigent)

(defface omnigent-conversation-fold-marker
  '((t :inherit font-lock-builtin-face :underline nil))
  "Face for fold buttons without underlining."
  :group 'omnigent)

(defface omnigent-conversation-reasoning '((t :inherit shadow))
  "Face for reasoning blocks."
  :group 'omnigent)

(provide 'omnigent-faces)
;;; omnigent-faces.el ends here
