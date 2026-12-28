;;; omnigent-faces.el --- Omnigent faces -*- lexical-binding: t; -*-

;;; Commentary:
;; Face definitions shared by Omnigent modules.

;;; Code:

(require 'omnigent-options)

;;; Status indicators

(defconst omnigent-indicator-running "\uf252"
  "Indicator for an in-progress entry in a list or transcript.")

(defconst omnigent-indicator-success "\uf14a"
  "Indicator for a successful result.")

(defconst omnigent-indicator-error "\uf2d3"
  "Indicator for a failed result.")

(defconst omnigent-indicator-warning "!"
  "Indicator for a request that needs attention.")

(defconst omnigent-indicator-new "•"
  "Indicator for unread activity.")

(define-fringe-bitmap
  'omnigent-session-exclamation
  [#x18 #x18 #x18 #x18 #x18 #x00 #x18 #x18]
  nil
  8
  'center)

(define-fringe-bitmap 'omnigent-session-dot [#x18 #x3c #x3c #x18]
  nil
  8
  'center)

(defconst omnigent--busy-frames ["|" "/" "-" "\\"]
  "Frames for the conversation and session list spinners.")

(defconst omnigent--busy-interval 0.15
  "Seconds between frames of a busy spinner.")

(defvar-local omnigent--busy-timer nil
  "Timer for all animated indicators in this buffer.")

(defvar-local omnigent--busy-frame 0
  "Current spinner frame index in this buffer.")

(defun omnigent-spinner-frame ()
  "Return the current spinner glyph without a face or spacing."
  (aref omnigent--busy-frames omnigent--busy-frame))

(defun omnigent--spinner-tick (buffer render)
  "Advance the spinner in BUFFER and call RENDER with its glyph."
  (when (buffer-live-p buffer)
    (with-current-buffer buffer
      (setq omnigent--busy-frame
            (mod
             (1+ omnigent--busy-frame)
             (length omnigent--busy-frames)))
      (funcall render (omnigent-spinner-frame)))))

(defun omnigent-spinner-stop ()
  "Stop this buffer's spinner and reset its frame."
  (when omnigent--busy-timer
    (cancel-timer omnigent--busy-timer)
    (setq
     omnigent--busy-timer nil
     omnigent--busy-frame 0)))

(defun omnigent-spinner-start (render)
  "Call RENDER with each spinner glyph in the current buffer.
Reuse the buffer's timer when refreshing the same indicators."
  (unless omnigent--busy-timer
    (add-hook 'kill-buffer-hook #'omnigent-spinner-stop nil t)
    (add-hook 'change-major-mode-hook #'omnigent-spinner-stop nil t)
    (setq omnigent--busy-timer
          (run-at-time omnigent--busy-interval
                       omnigent--busy-interval
                       #'omnigent--spinner-tick
                       (current-buffer)
                       render)))
  (funcall render (omnigent-spinner-frame)))

;;; Shared status faces

(defface omnigent-status-running
  '((t :inherit font-lock-keyword-face))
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

(defface omnigent-status-inactive '((t :inherit shadow))
  "Face for inactive items."
  :group 'omnigent)

;;; Session and pull request faces

(defface omnigent-session-unread '((t :inherit success))
  "Face for unread sessions."
  :group 'omnigent)

(defface omnigent-session-failed
  '((t :inherit omnigent-status-failed))
  "Face for failed sessions."
  :group 'omnigent)

(defface omnigent-session-idle '((t :inherit default))
  "Face for idle sessions."
  :group 'omnigent)

(defface omnigent-session-archived
  '((t :inherit omnigent-status-inactive))
  "Face for archived sessions."
  :group 'omnigent)

(defface omnigent-pr-resolved '((t :inherit shadow :strike-through t))
  "Face for merged and closed pull requests."
  :group 'omnigent)

(defface omnigent-session-attention
  '((t :inherit omnigent-status-attention))
  "Face for pending requests on project headings and session rows."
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

(defface omnigent-conversation-error
  '((t :inherit omnigent-status-failed))
  "Face for errors and interruption markers."
  :group 'omnigent)

(defface omnigent-conversation-elicitation
  '((t :inherit omnigent-status-attention :weight bold))
  "Face for temporary request headings."
  :group 'omnigent)

;;; Automation faces

(defface omnigent-automation-running
  '((t :inherit omnigent-status-running))
  "Active automation runs."
  :group 'omnigent)

(defface omnigent-automation-succeeded
  '((t :inherit omnigent-status-succeeded))
  "Successful automation runs."
  :group 'omnigent)

(defface omnigent-automation-failed
  '((t :inherit omnigent-status-failed))
  "Failed automation runs."
  :group 'omnigent)

(defface omnigent-automation-inactive
  '((t :inherit omnigent-status-inactive))
  "Inactive automations and skipped runs."
  :group 'omnigent)

(provide 'omnigent-faces)
;;; omnigent-faces.el ends here
