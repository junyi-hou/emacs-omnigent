;;; omnigent-options.el --- Omnigent user options -*- lexical-binding: t; -*-

;;; Commentary:
;; User options shared by Omnigent modules.

;;; Code:

(require 'url-parse)

(defgroup omnigent nil
  "Interact with Omnigent servers."
  :group 'applications)

(defcustom omnigent-automation-trigger-types 'all
  "Trigger columns to show when composing an automation.
Use all or select at least one type.  A saved trigger remains editable."
  :type '(choice (const all) (set (const schedule) (const event)))
  :group 'omnigent)

(defgroup omnigent-transport nil
  "Transport settings for Omnigent."
  :group 'applications)

(defgroup omnigent-session-creation nil
  "Defaults shared by quick session creation and the creation menu."
  :group 'omnigent)

(defcustom omnigent-completion-frontend nil
  "Completion frontend used in conversation buffers.
When set to `corfu', enable Corfu in conversations and session search."
  :type '(choice (const :tag "None" nil) (const corfu))
  :group 'omnigent)

(defcustom omnigent-workspace-search-delay 0.5
  "Seconds to wait after input changes before requesting workspace filenames."
  :type 'number
  :group 'omnigent)

(defcustom omnigent-session-default-host-type "external"
  "Execution host type for new sessions."
  :type '(choice (const "external") (const "managed"))
  :group 'omnigent-session-creation)

(defcustom omnigent-session-default-host nil
  "Execution host ID for new external sessions.
Nil allows the current session or the host picker to supply the host."
  :type '(choice (const :tag "Use default" nil) string)
  :group 'omnigent-session-creation)

(defcustom omnigent-session-default-workspace nil
  "Absolute workspace path on the execution host for new external sessions.
Nil allows the current session or the workspace picker to supply the path."
  :type '(choice (const :tag "Use default" nil) string)
  :group 'omnigent-session-creation)

(defcustom omnigent-session-use-random-worktree nil
  "Create new external sessions in fresh worktrees in Git repositories."
  :type 'boolean
  :group 'omnigent-session-creation)

(defcustom omnigent-remove-worktree-if-archive nil
  "Remove a session's worktree when archiving it.
This requires `omnigent-session-use-random-worktree' and server support.
The server keeps the branch.  Uncommitted changes can be lost."
  :type 'boolean
  :group 'omnigent)

(defcustom omnigent-session-default-smart-routing nil
  "When t, let the server choose the agent and model for new top-level sessions.
Routed sessions use the server's review policy.  If routing is off or
unavailable, use the configured agent and its overrides."
  :type 'boolean
  :group 'omnigent-session-creation)

(defcustom omnigent-session-default-agent nil
  "Registered agent name or ID for new sessions.
Use the ID if multiple agents share the name.
Nil prompts for an agent."
  :type '(choice (const :tag "Use default" nil) string)
  :group 'omnigent-session-creation)

(defcustom omnigent-session-agent-overrides nil
  "Session fields to apply for the selected or configured agent.
Each entry is (AGENT-NAME . FIELDS).  AGENT-NAME is the registered name.
FIELDS is an alist of session field symbols and values.  For example,
((\"Codex\" . ((model_override . \"my-model\") (reasoning_effort . \"high\")))).
Use a vector for terminal_launch_args and an alist for git.
Use nil to clear a field.  The selection supplies the agent ID and takes
precedence over any agent identity fields in FIELDS."
  :type
  '(alist
    :key-type string
    :value-type (alist :key-type symbol :value-type sexp))
  :group 'omnigent-session-creation)

(defcustom omnigent-session-default-sandbox nil
  "Default fields for new managed sandboxes, as an alist.
Omit sandbox_provider to use the server default.
Omit sandbox_profile_id to prompt if the provider requires a profile.
Set sandbox_profile_revision only with sandbox_profile_id.
Set workspaces to a list of Git repository URLs.
A URL can include a #branch fragment."
  :type
  '(alist
    :key-type symbol
    :value-type sexp
    :options
    ((sandbox_provider string)
     (sandbox_profile_id string)
     (sandbox_profile_revision string)
     (workspaces (repeat string))))
  :group 'omnigent-session-creation)

(defcustom omnigent-side-chat-display-action
  '(display-buffer-in-side-window (side . right) (window-width . 0.4))
  "Display action passed to `pop-to-buffer' for a new side chat.
Nil leaves the conversation buffer undisplayed."
  :type '(choice (const :tag "Do not display" nil) sexp)
  :group 'omnigent)

(declare-function omnigent-automation-from-session "omnigent" ())

(defcustom omnigent-conversation-mode-map
  (let ((map (make-sparse-keymap)))
    (require 'text-mode)
    (set-keymap-parent map text-mode-map)
    (define-key
     map (kbd "M-p") #'omnigent-conversation-previous-prompt)
    (define-key map (kbd "M-n") #'omnigent-conversation-next-prompt)
    (define-key map (kbd "C-c C-c") #'omnigent-conversation-send)
    (define-key
     map (kbd "C-c C-o") #'omnigent-automation-from-session)
    (define-key map (kbd "C-c C-g") #'omnigent-workspace-diff)
    (define-key map (kbd "C-c C-k") #'omnigent-conversation-interrupt)
    (define-key map (kbd "C-c C-r") #'omnigent-conversation-reconnect)
    (define-key map (kbd "C-c C-f") #'omnigent-conversation-fork)
    (define-key
     map (kbd "C-c C-x") #'omnigent-session-action-at-point)
    (define-key map (kbd "C-c C-h") #'omnigent-session-move-to-host)
    (define-key map (kbd "C-c C-t") #'omnigent-generate-session-title)
    (define-key map (kbd "C-c C-m") #'omnigent-conversation-set-model)
    (define-key
     map (kbd "C-c C-e") #'omnigent-conversation-set-effort)
    (define-key
     map (kbd "C-c C-p") #'omnigent-conversation-set-permission)
    (define-key map (kbd "TAB") #'widget-forward)
    (define-key map (kbd "<backtab>") #'widget-backward)
    (define-key map (kbd "C-c C-a") #'omnigent-conversation-archive)
    (define-key map (kbd "C-c C-d") #'omnigent-delete)
    (define-key
     map (kbd "DEL") #'omnigent-conversation-delete-backward)
    (define-key
     map (kbd "C-c @ C-c") #'omnigent-conversation-close-block)
    (define-key
     map (kbd "C-c @ C-e") #'omnigent-conversation-open-block)
    (define-key map [remap yank] #'omnigent-conversation-paste)
    map)
  "Keymap for `omnigent-conversation-mode'."
  :type 'keymap
  :group 'omnigent)

(defcustom omnigent-conversation-default-delivery 'steer
  "How `omnigent-conversation-send' delivers a message during a running turn.
`steer' sends it to the server now, and the agent reads it at its next
checkpoint.  `queue' holds it in the buffer until the turn ends.  A prefix
argument to `omnigent-conversation-send' uses the other mode."
  :type
  '(choice
    (const :tag "Steer into the running turn" steer)
    (const :tag "Queue until the turn ends" queue))
  :group 'omnigent)

(defcustom omnigent-conversation-queue-map
  (let ((map (make-sparse-keymap)))
    (define-key map (kbd "e") #'omnigent-conversation-queue-edit)
    (define-key map (kbd "d") #'omnigent-conversation-queue-delete)
    (define-key map (kbd "s") #'omnigent-conversation-queue-steer)
    (define-key map (kbd "r") #'omnigent-conversation-queue-resume)
    map)
  "Keymap active while point is on a queued message."
  :type 'keymap
  :group 'omnigent)

(defcustom omnigent-queue-edit-mode-map
  (let ((map (make-sparse-keymap)))
    (require 'text-mode)
    (set-keymap-parent map text-mode-map)
    (define-key map (kbd "C-c C-c") #'omnigent-queue-edit-commit)
    (define-key map (kbd "C-c C-k") #'omnigent-queue-edit-discard)
    (define-key map (kbd "DEL") #'omnigent-conversation-delete-backward)
    map)
  "Keymap for `omnigent-queue-edit-mode'."
  :type 'keymap
  :group 'omnigent)

(defcustom omnigent-quote-edit-mode-map
  (let ((map (make-sparse-keymap)))
    (require 'markdown-mode)
    (set-keymap-parent map markdown-mode-map)
    (define-key map (kbd "C-c C-c") #'omnigent-quote-edit-commit)
    (define-key map (kbd "C-c C-s") #'omnigent-quote-edit-side-chat)
    (define-key map (kbd "C-c C-k") #'omnigent-quote-edit-discard)
    (define-key map (kbd "DEL") #'omnigent-conversation-delete-backward)
    map)
  "Keymap for `omnigent-quote-edit-mode'."
  :type 'keymap
  :group 'omnigent)

(declare-function omnigent-diff-add-comment "omnigent"
                  (&optional begin end))
(declare-function omnigent-diff-cancel-comment "omnigent" ())
(declare-function omnigent-diff-attach-comments "omnigent" ())
(declare-function omnigent-diff-edit-comment "omnigent" ())
(declare-function omnigent-diff-delete-comment "omnigent" ())

(defcustom omnigent-diff-mode-map
  (let ((map (make-sparse-keymap)))
    (define-key map (kbd "C-c a") #'omnigent-diff-add-comment)
    (define-key map (kbd "C-c C-c") #'omnigent-diff-attach-comments)
    (define-key map (kbd "C-c C-k") #'omnigent-diff-cancel-comment)
    (define-key map (kbd "C-c C-e") #'omnigent-diff-edit-comment)
    (define-key map (kbd "C-c C-d") #'omnigent-diff-delete-comment)
    map)
  "Keymap for reviewing unified patches."
  :type 'keymap
  :group 'omnigent)

(defcustom omnigent-workflow-list-mode-map
  (let ((map (make-sparse-keymap)))
    (keymap-set map "?" #'omnigent-workflow-menu)
    (keymap-set map "RET" #'omnigent-workflow-view)
    (keymap-set map "g" #'omnigent-workflow-refresh)
    map)
  "Keymap for `omnigent-workflow-list-mode'."
  :type 'keymap
  :group 'omnigent)

(defcustom omnigent-workflow-detail-mode-map
  (let ((map (make-sparse-keymap)))
    (keymap-set map "?" #'omnigent-workflow-section-menu)
    (keymap-set map "RET" #'omnigent-workflow-edit)
    (keymap-set map "g" #'omnigent-workflow-refresh)
    (keymap-set map "n" #'outline-next-visible-heading)
    (keymap-set map "p" #'outline-previous-visible-heading)
    (keymap-set map "TAB" #'omnigent-workflow-toggle)
    (keymap-set map "q" #'kill-buffer-and-window)
    map)
  "Keymap for `omnigent-workflow-detail-mode'."
  :type 'keymap
  :group 'omnigent)

(defcustom omnigent-workflow-edit-mode-map
  (let ((map (make-sparse-keymap)))
    (keymap-set map "C-c C-o" #'omnigent-workflow-settings)
    (keymap-set map "C-c C-c" #'omnigent-workflow-save)
    (keymap-set map "C-c C-k" #'omnigent-workflow-cancel)
    map)
  "Keymap for `omnigent-workflow-edit-mode'."
  :type 'keymap
  :group 'omnigent)

(defcustom omnigent-memory-list-mode-map
  (let ((map (make-sparse-keymap)))
    (keymap-set map "?" #'omnigent-memory-menu)
    (keymap-set map "RET" #'omnigent-memory-view)
    map)
  "Keymap for `omnigent-memory-list-mode'."
  :type 'keymap
  :group 'omnigent)

(defcustom omnigent-memory-detail-mode-map
  (let ((map (make-sparse-keymap)))
    (keymap-set map "C-c C-c" #'omnigent-memory-save)
    (keymap-set map "C-c C-k" #'omnigent-memory-cancel)
    (keymap-set map "C-c C-o" #'omnigent-memory-settings)
    map)
  "Keymap for `omnigent-memory-detail-mode'."
  :type 'keymap
  :group 'omnigent)

(defcustom omnigent-automation-list-mode-map
  (let ((map (make-sparse-keymap)))
    (keymap-set map "?" #'omnigent-automation-menu)
    (keymap-set map "k" #'omnigent-automation-delete)
    (keymap-set map "r" #'omnigent-automation-run)
    (keymap-set map "t" #'omnigent-automation-toggle)
    (keymap-set map "RET" #'omnigent-automation-open)
    (keymap-set map "TAB" #'omnigent-automation-fold)
    (keymap-set map "i" #'omnigent-automation-run-details)
    (keymap-set map "c" #'omnigent-automation-create)
    (keymap-set map "e" #'omnigent-automation-edit)
    map)
  "Keymap for `omnigent-automation-list-mode'."
  :type 'keymap
  :group 'omnigent)

(defcustom omnigent-automation-edit-mode-map
  (let ((map (make-sparse-keymap)))
    (keymap-set map "C-c C-o" #'omnigent-automation-settings)
    (keymap-set map "C-c C-c" #'omnigent-automation-save)
    (keymap-set map "C-c C-k" #'omnigent-automation-cancel)
    map)
  "Keymap for `omnigent-automation-edit-mode'."
  :type 'keymap
  :group 'omnigent)

(defcustom omnigent-conversation-markdown-link-map
  (let ((map (make-sparse-keymap)))
    (define-key map [follow-link] 'mouse-face)
    (define-key map [mouse-2] #'omnigent-conversation-follow-link)
    (define-key map (kbd "RET") #'omnigent-conversation-follow-link)
    map)
  "Keymap for Markdown links in rendered conversation text."
  :type 'keymap
  :group 'omnigent)

(defcustom omnigent-conversation-watch-map
  (let ((map (make-sparse-keymap)))
    (define-key
     map (kbd "C-c C-k") #'omnigent-conversation-watch-cancel)
    map)
  "Keymap active on an individual watcher row."
  :type 'keymap
  :group 'omnigent)

(defcustom omnigent-diff-draft-map
  (let ((map (make-sparse-keymap)))
    (keymap-set map "C-c C-c" #'omnigent-diff-add-comment)
    (keymap-set map "C-c C-k" #'omnigent-diff-cancel-comment)
    map)
  "Keymap for editing a review comment."
  :type 'keymap
  :group 'omnigent)

(defcustom omnigent-session-search-map
  (let ((map (make-sparse-keymap)))
    (define-key
     map
     [remap minibuffer-complete]
     #'omnigent-session--search-complete)
    map)
  "Keymap for session search with Corfu."
  :type 'keymap
  :group 'omnigent)

(defcustom omnigent-session-actions
  '(("Rename" . omnigent-rename-session)
    ("Delete" . omnigent-session-delete-at-point)
    ("View workspace diff" . omnigent-workspace-diff)
    ("View commit diff" . omnigent-workspace-commit-diff)
    ("Link PR" . omnigent-session-link-pr)
    ("Move to project" . omnigent-session-move-session)
    ("Move to host" . omnigent-session-move-to-host)
    ("Archive" . omnigent-session-archive-at-point)
    ("Create automation" . omnigent-automation-from-session))
  "Action labels and interactive commands for session rows."
  :type '(alist :key-type string :value-type function)
  :group 'omnigent)

(defcustom omnigent-session-project-actions
  '(("Rename" . omnigent-session-rename-project)
    ("Delete" . omnigent-session-delete-project))
  "Action labels and interactive commands for project headings."
  :type '(alist :key-type string :value-type function)
  :group 'omnigent)

(defcustom omnigent-session-pr-actions
  '(("View PR diff" . omnigent-session-pull-request-diff)
    ("View commit diff" . omnigent-session-pr-commit-diff)
    ("Unlink PR" . omnigent-session-unlink-pr)
    ("View stacked diff (commit to HEAD)"
     .
     omnigent-session-pr-compare)
    ("Merge" . :merge)
    ("Add to merge queue" . :enqueue)
    ("Remove from merge queue" . :dequeue)
    ("Close" . :close)
    ("Reopen" . :reopen)
    ("Convert to draft" . :draft)
    ("Mark ready for review" . :ready))
  "PR action labels paired with interactive commands or built-in changes.
The menu filters built-in changes by PR state and workspace permissions."
  :type
  '(alist
    :key-type string
    :value-type
    (choice
     (const :close)
     (const :reopen)
     (const :draft)
     (const :merge)
     (const :enqueue)
     (const :dequeue)
     (const :ready)
     function))
  :group 'omnigent)

(defcustom omnigent-session-mode-map
  (let ((map (make-sparse-keymap)))
    (set-keymap-parent map special-mode-map)
    (define-key map (kbd "n") #'next-line)
    (define-key map (kbd "p") #'previous-line)
    (define-key map (kbd "RET") #'omnigent-session-open-at-point)
    (define-key map (kbd "TAB") #'omnigent-session-toggle-tree)
    (define-key map (kbd "<tab>") #'omnigent-session-toggle-tree)
    (define-key map (kbd "x") #'omnigent-session-action-at-point)
    (define-key map (kbd "u") #'omnigent-session-undo-action)
    (define-key map (kbd "C-r") #'omnigent-session-redo-action)
    (define-key map (kbd "/") #'omnigent-session-find-project)
    (define-key map (kbd "s") #'omnigent-session-search)
    (define-key map (kbd "g") #'omnigent-session-refresh)
    (define-key
     map (kbd "+") #'omnigent-session-increase-session-limit)
    (define-key
     map (kbd "-") #'omnigent-session-decrease-session-limit)
    (define-key map (kbd "A") #'omnigent-session-search-archived)
    (define-key map (kbd "c") #'omnigent-sessions-create)
    (define-key map (kbd "C") #'omnigent-session-create-project)
    (define-key map (kbd "C-c C-n") #'omnigent-sessions-create)
    map)
  "Keymap for `omnigent-session-mode'."
  :type 'keymap
  :group 'omnigent)

(defcustom omnigent-executable "omnigent"
  "Omnigent CLI executable used to start servers and register hosts."
  :type 'file
  :group 'omnigent)

(defcustom omnigent-auto-register-host nil
  "When non-nil, register this machine as a host on remote connect.
`omnigent-connect' starts the local Omnigent CLI in the background.
The CLI uses its own sign-in state and keeps the host running after
Emacs disconnects."
  :type 'boolean
  :group 'omnigent)

(defcustom omnigent-host-address-function
  (lambda (_context)
    (url-host (url-generic-parse-url omnigent-server-url)))
  "Function that returns an address string for an Omnigent host.
It takes one alist with symbol keys and a `host_id' string.
The alist contains available session fields.  Its `host' field contains
the host record when a host listing is available on this connection.
The host record's `name' field is a display name.
The address `localhost' means the host in `omnigent-server-url'.
The default returns the host in `omnigent-server-url'.
Configure this function when a runner is on a different host."
  :type 'function
  :group 'omnigent)

(defcustom omnigent-open-session-list-on-connect t
  "When non-nil, show the session list when selecting a server."
  :type 'boolean
  :group 'omnigent)

(defcustom omnigent-side-window-width 0.25
  "Initial width of the session side window.
An integer specifies columns; a float specifies a fraction of frame width.
When nil, let Emacs choose the width."
  :type '(choice (const :tag "Emacs default" nil) integer float)
  :group 'omnigent)

(defcustom omnigent-server-url "http://127.0.0.1:6767"
  "Base URL of the Omnigent server."
  :type 'string
  :group 'omnigent-transport)

(defcustom omnigent-auth-token-function nil
  "Function that returns the bearer token for server requests.
The function takes no arguments and runs for each request.
When nil, use password login after an HTTP 401."
  :type '(choice (const :tag "None" nil) (function :tag "Token function"))
  :group 'omnigent-transport)

(defcustom omnigent-username nil
  "Username for password login.
When nil, prompt for the username."
  :type '(choice (const :tag "Prompt" nil) string)
  :group 'omnigent-transport)

(defcustom omnigent-password-function nil
  "Function that returns the password string for password login.
The function takes no arguments.  If unset or it returns nil, prompt
for the password."
  :type '(choice (const :tag "Prompt" nil) function)
  :group 'omnigent-transport)

(defcustom omnigent-extra-headers nil
  "Additional headers sent with REST, SSE, and WebSocket requests.
Each entry is (HEADER-NAME . VALUE).  VALUE is a string or a function.
The function receives the session ID, or nil for a request without one.
A nil return value omits the header.  Authentication headers take precedence."
  :type
  '(alist
    :key-type string
    :value-type
    (choice
     (function :tag
               "Header value function called with the session ID")
     (string :tag "constant header value")))
  :group 'omnigent-transport)

(defcustom omnigent-transport-session-limit 20
  "Number of sessions to fetch initially, between 1 and 1000."
  :type 'integer
  :group 'omnigent-transport)

(defcustom omnigent-transport-history-limit 5000
  "Maximum number of committed conversation items to load and keep.
This limit does not control live events buffered during recovery; see
`omnigent-conversation-recovery-event-limit'."
  :type '(integer :tag "Items")
  :group 'omnigent-transport)

(defcustom omnigent-transport-snapshot-timeout 30
  "Maximum seconds for a complete composite session snapshot."
  :type 'number
  :group 'omnigent-transport)

(defcustom omnigent-transport-connect-timeout 30
  "Maximum seconds to receive a stream frame or open a WebSocket."
  :type 'number
  :group 'omnigent-transport)

(defcustom omnigent-transport-inactivity-timeout 90
  "Seconds without stream traffic before reconnecting.
Omnigent 0.21.0 sends SSE heartbeats every 15 seconds and WebSocket
heartbeats after 30 idle seconds.  Allow additional time for proxies."
  :type 'number
  :group 'omnigent-transport)

(defcustom omnigent-conversation-peer-message-display 'collapse
  "How messages from other sessions appear in the transcript."
  :type
  '(choice
    (const :tag "Collapse by default" collapse)
    (const :tag "Show in full" show)
    (const :tag "Hide" hide))
  :group 'omnigent)

(defcustom omnigent-conversation-auto-recovery t
  "When non-nil, retry temporary session snapshot failures automatically.
When nil, use `omnigent-conversation-reconnect' to recover manually.
This option does not disable normal stream reconnection."
  :type 'boolean
  :group 'omnigent-transport)

(defcustom omnigent-conversation-recovery-event-limit 10000
  "Maximum live events buffered while a recovery snapshot loads.
One conversation item can produce many events, including text deltas.
This limit is separate from `omnigent-transport-history-limit', which
counts committed items.  Overflow invalidates the conversation."
  :type 'integer
  :group 'omnigent-transport)

(defcustom omnigent-conversation-recovery-byte-limit (* 8 1024 1024)
  "Maximum approximate serialized bytes buffered during a snapshot read."
  :type 'integer
  :group 'omnigent-transport)

(provide 'omnigent-options)
;;; omnigent-options.el ends here
