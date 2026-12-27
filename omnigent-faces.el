;;; omnigent-faces.el --- Omnigent faces -*- lexical-binding: t; -*-

;;; Commentary:
;; Face definitions shared by Omnigent modules.

;;; Code:

(require 'omnigent-options)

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
