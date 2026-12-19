# Omnigent for Emacs

[Omnigent](https://github.com/omnigent-ai/omnigent) for Emacs gives you an
Emacs-native way to communicate with coding agents and review their work.
You need an Omnigent server and an execution host. Agents keep running on
the host when you disconnect Emacs.

## Project scope

Use Emacs to give an agent instructions, answer questions, inspect changes,
and send feedback. The client also supports the connections, sessions, and
projects you need for this work.

The client is remote-first. You can browse workspace files and review diffs
through the Omnigent API without a local checkout or a TRAMP connection.
This keeps routine operations from blocking Emacs on remote file access.
You can still [use existing TRAMP buffers](#tramp-performance).

Features outside these workflows are unsupported. Examples include sharing
sessions with other users, managing a separate inbox, and controlling a
remote browser or terminal.

Pull request features support GitHub only. Other code hosts, such as GitLab,
are unsupported for now.

## Features

### Sessions and Projects

- Browse live session status in a project tree. Expand child sessions and see which
  sessions need attention.
- Find, create, rename, and delete projects. Move sessions between projects, rename,
  toggle archive, or delete them. Undo or redo moves and archive changes from the
  session list.
- Create a session with your defaults or review its settings in a Transient menu. Start
  a local session from a file buffer using its Emacs project or current directory.

### Conversations

- Follow streamed replies in separate buffers. Read Markdown, follow links, and
  expand tool output and reasoning. See the session status and context usage in
  the header.
- Use slash commands and include workspace file references with `@`.
  Upload local files and images to a conversation draft.
- Answer agent questions and approval requests.
- Open a private side chat with `/btw` or `/side`. Call the Emacs Lisp API
  `omnigent-side-chat-ask` for a one-shot answer without opening a buffer.

### Workspace diffs and pull requests

- Open a combined workspace diff from the session list or a conversation.
  View one branch commit from the workspace without a local checkout.
  Syntax highlighting and dimmed inactive hunks help you read the changes.
- Open a linked pull request (PR) in your browser or review it in Emacs.
  View individual commits or compare a commit with the PR head.
- Save comments on selected lines in the full PR diff. Attach selected
  comments to a chat draft for the agent.
- Use the PR action menu to change the PR status, merge the PR, or manage
  its place in the merge queue when the repository permits these actions.

### Server connections

- Start or reuse a local server and execution host, or connect to an existing
  local or remote server. Agents keep running when Emacs disconnects.
- Sign in with a username and password or supply a personal access token.
  Remote password login requires HTTPS. You can connect without credentials
  if the server permits it. Configure extra request headers when needed.
- Reconnect streams automatically and recover conversation state after temporary
  failures. Use the manual reconnect command when needed.

### Current limitations

- **Permissions and MCP.** Inline approvals work. Changing the agent's
  permission mode and managing MCP connections are unavailable.
- **History and recovery.** Conversations load a bounded history. There is no
  command to fetch older items on demand. A failed send can leave its outcome
  unknown, so the client does not automatically retry it.
- **Composer.** The composer has no built-in dictation.
- **Workspace diffs.** Diffs require Git. A missing baseline can produce an
  incomplete or misleading diff.

## Installation

Use graphical Emacs 29.1 or later (CI runs only on Emacs 30.2 and
31.1). Emacs in a terminal frame is unsupported. The package requires
`websocket`, `markdown-mode`, `transient`, and `posframe`. The package
manager installs these dependencies. In addition to the Emacs
dependencies, we need `curl` for session streams and `diff` to display
workspace patches.

Optional Emacs integration:

- **Corfu** is the only supported autocomplete frontend for conversation
  buffers. To opt in, install Corfu 2.7 or later and set
  `omnigent-completion-frontend` to `corfu`.

Choose one of these configurations for your Emacs initialization file.

With Elpaca:

```elisp
(use-package omnigent
  :ensure (:host github :repo "junyi-hou/omnigent-emacs"))
```

With straight.el:

```elisp
(use-package omnigent
  :straight (:host github :repo "junyi-hou/omnigent-emacs"))
```

With `use-package-vc` (Emacs 30 or later):

```elisp
(use-package omnigent
  :vc (:url "https://github.com/junyi-hou/omnigent-emacs"))
```

For local execution, install and configure the
[Omnigent CLI](https://github.com/omnigent-ai/omnigent#readme) and your chosen agent.
The CLI must be available to Emacs as `omnigent`, or through
`omnigent-executable`. An existing remote server does not require a local CLI.

1. Run `M-x omnigent-start-server` to start or reuse a local server and host.
   Alternatively, run `M-x omnigent-connect` to select an existing server.
2. Press `c` in the session buffer to create a session.
3. Type in the conversation composer. Press `C-c C-c` to send the message.

For development setup and tests, see [AGENTS.md](AGENTS.md#tests) and the
[integration testing guide](docs/integration-testing.md).

## User Commands and Options

Use the key bindings below in the session list or conversation buffer, or
run commands by name with `M-x`. To change settings, open the
`omnigent` or `omnigent-transport` group with `M-x customize-group`.

Run `M-x omnigent-workspace-find-file` from a conversation, session row,
or workspace preview to browse the session's files. Select a directory to
list its contents, or enter a file path relative to the directory shown.

With Consult installed, run `M-x omnigent-workspace-search-content` from a
conversation or session row. Type text to search the workspace on the server.
The minibuffer updates with matching paths and lines. Select a match to open
a read-only copy at that line. The runner needs workspace access and ripgrep.

### Session Buffer

Run `omnigent-session-list` to show or hide the session list.

The session list starts with the active sessions you own. Omnigent
subscribes to live updates for known sessions and refreshes the list
periodically.

| Key | Command | Action |
|---|---|---|
| `x` | `omnigent-session-action-at-point` | Open the Transient menu for the current row. |
| `RET` | `omnigent-session-open-at-point` | Open the session or the linked PR at point. |
| `C-c C-g` | `omnigent-workspace-diff` | Open the workspace diff for the session at point. |
| `TAB` | `omnigent-session-toggle-tree` | Expand or collapse a tree. Expand a session to look for saved side chats. |
| `g` | `omnigent-session-refresh` | Refresh sessions and linked PRs. |
| `c`, `C-c C-n` | `omnigent-sessions-create` | Create a session. |
| `C` | `omnigent-session-create-project` | Create a project. |
| `u` | `omnigent-session-undo-action` | Undo a move or archive change. |
| `C-r` | `omnigent-session-redo-action` | Redo a move or archive change. |
| `/` | `omnigent-session-find-project` | Find a project. |
| `s` | `omnigent-session-search` | Search loaded session titles. Press `TAB` for project and parent context. |
| `+`, `-` | `omnigent-session-increase-session-limit`, `omnigent-session-decrease-session-limit` | Change the number of sessions shown in the group at point. |
| `A` | `omnigent-session-search-archived` | Search archived titles and messages. Confirm to unarchive and open a match. |
| `d` | `omnigent-session-diff-at-point` | Open the workspace or PR diff at point. |

Customize `omnigent-session-actions`, `omnigent-session-project-actions`, and
`omnigent-session-pr-actions` to change the actions for each row type. Each
entry pairs a label with an interactive command that runs at point.

On a session row, press `x` and select Link PR. Enter a PR URL or a branch
name. For a branch, select a PR from the results. To remove a link, press
`x` on its PR row and select Unlink PR. The PR stays open.

On a PR row, press `x` to open the action menu. Use `d` for the PR diff,
`D` for a commit diff, `s` to compare a commit with the PR head, or `u` to
unlink the PR. The menu also shows the changes that the Omnigent workspace
supports for the current PR state and permissions.

| Key | PR action |
|---|---|
| `m` | Merge when the queue is disabled, or add the PR to the queue when it is enabled. |
| `M` | Remove the PR from the merge queue. |
| `c` | Close the PR. |
| `r` | Reopen the PR. |
| `t` | Convert the PR to a draft. |
| `R` | Mark the PR ready for review. |

If the queue status is unknown, the menu omits both queue and merge
actions. For a direct merge, select a method that the repository allows.
Check the PR URL and the head commit before you confirm a merge or queue
change. The client reads the PR again after a write and never retries
automatically.

Use `omnigent-session-rename-at-point` to rename a session or project. Use
`omnigent-generate-session-title` to generate a title from recent messages.
Run `omnigent-sessions-create-from-file` from a file buffer to create a session
in its project root or current directory. For a remote file, select a runner
whose address resolves to the file's TRAMP prefix.

Session creation uses the defaults below and prompts for missing required
settings. Use `C-u M-x omnigent-sessions-create` to review settings in a Transient
menu. These defaults belong to the `omnigent-session-creation` Customize group.

In the creation menu, press `p` to choose a parent session. The picker shows active
sessions in order of most recent update. Choose **None** to create a standalone
session. A child uses its parent's runner. Press `P` to choose a project.

| Option | Description |
|---|---|
| `omnigent-session-default-host-type` | Choose `external` or `managed` execution. |
| `omnigent-session-default-host` | Select an external execution host by ID. |
| `omnigent-session-default-workspace` | Set an absolute path on the external host. |
| `omnigent-session-use-random-worktree` | Start external Git sessions in fresh worktrees. |
| `omnigent-session-default-agent` | Select an agent by registered name or ID. |
| `omnigent-session-agent-overrides` | Apply fields for the configured or selected agent. |
| `omnigent-session-default-sandbox` | Set defaults for managed sandboxes. |

The host type defaults to `external`. Press `t` in the menu to toggle the
draft host type. With no agent default, creation prompts for an agent. Move
model, effort, title, launch arguments, and worktree settings to
`omnigent-session-agent-overrides`. Use the registered agent name as the key.

```elisp
(setq omnigent-session-agent-overrides
      '(("Codex" . ((model_override . "my-model")
                    (reasoning_effort . "high")
                    (title . "My session")
                    (terminal_launch_args . ["--flag" "value"])
                    (git (branch_name . "feature")
                         (base_branch . "main"))))))
```

Press `g` in the external creation menu to choose the current checkout,
a different checkout, or a new worktree. The menu shows the checkout path
or the branch name for a new worktree.
See [session creation](docs/session-tree.md#session-creation) for more details.

| Display option | Default | Description |
|---|---|---|
| `omnigent-open-session-list-on-connect` | `t` | Open the list after connecting. |
| `omnigent-transport-session-limit` | `20` | Set the initial fetch size, from 1 to 1000. |
| `omnigent-side-window-width` | `0.25` | Set session sidebar width as a frame fraction or column count. |
| `omnigent-session-mode-map` | See bindings above. | Customize session bindings. |

### Workspace and pull request diffs

Press `d` on a session row to open its workspace diff. You can also press
`C-c C-g` on a session row or in its conversation. Press `C-u d` on a
session row, or `D` in its `x` menu, to select a branch commit and view
its diff. The picker lists the commits beyond the default branch and
shows the first line of each commit message body. On a linked PR row,
press `RET` to open the PR in your browser or `d` to view the full PR diff
in Emacs. Press `C-u d` on a PR row to select a commit by short SHA and
subject and view its diff. Press `C-u C-u d` to select a base commit and
compare it to the pinned PR head. The picker labels commits that head
related PRs when the server supplies this information.

In a workspace diff, select lines on one side of a hunk and press
`C-c C-c`. Type a comment and press `RET` to add it to the session’s
chat draft. Send the draft when you finish the review.

To write review comments, use a server that supports PR comments. Open
the full PR diff and select lines on one side of a single hunk.

| Key | Review action |
|---|---|
| `C-c C-c` | Start a comment on the selected lines. Press again in the editor to save it. |
| `C-c C-k` | Discard the current draft. |
| `C-c C-e` | Edit the saved comment at point. |
| `C-c C-d` | Delete the saved comment at point after confirmation. |
| `C-c C-a` | Choose saved comments to attach to the session's chat draft. |

From Emacs Lisp, call `(omnigent-workspace-show-diff ID)` with a session ID.

Omnigent uses your local home directory in session list, conversation, and
diff buffers. Omnigent reads its settings from your Emacs
configuration. Diff commands that find or edit files use paths relative to
your home directory.  Omnigent's workspace links still open files from the
session workspace.

| Option | Default | Description |
|---|---|---|
| `omnigent-host-address-function` | Server hostname lookup. | Resolve a runner address from a session or host alist for file access. |

See [workspace changes](docs/workspace-changes.md) for details on Git baselines
and remote workspaces.

### Conversation buffer

Type after `> ` in the composer. `RET` inserts a newline. Activate tool and
reasoning headings to expand or collapse their bodies. Agent requests appear as
inline forms; secret fields use a masked minibuffer prompt.

| Key | Command | Action |
|---|---|---|
| `C-c C-c` | `omnigent-conversation-send` | Send prompt to the agent. |
| `C-c C-g` | `omnigent-workspace-diff` | Open the workspace diff. |
| `C-c C-k` | `omnigent-conversation-interrupt` | Interrupt the session. |
| `C-c C-r` | `omnigent-conversation-reconnect` | Reload and reconnect the conversation. |
| `C-c C-f` | `omnigent-conversation-fork` | Fork the conversation. |
| `C-c C-h` | `omnigent-session-move-to-host` | Move or reconnect the session. Files stay on the source host. |
| `C-c C-t` | `omnigent-generate-session-title` | Generate a session title. |
| `C-c C-m` | `omnigent-conversation-set-model` | Select a model. |
| `C-c C-e` | `omnigent-conversation-set-effort` | Select reasoning effort. |
| `C-c C-p` | `omnigent-conversation-set-permission` | Select a permission mode. |
| `C-c C-a` | `omnigent-conversation-archive` | Archive the session. |
| `C-c C-d` | `omnigent-delete` | Delete the session. |
| `C-c @ C-c` | `omnigent-conversation-close-block` | Collapse the tool or reasoning block at point. |
| `C-c @ C-e` | `omnigent-conversation-open-block` | Expand the tool or reasoning block at point. |
| `TAB`, `S-TAB` | `widget-forward`, `widget-backward` | Move between form fields and actions. |

Press `RET` on a session row to open its conversation.
Run `omnigent-attach-file-to-session` from a file buffer to add a reference
to the file or active region to a matching session's composer. For a remote
file, open it under the workspace path with the runner's TRAMP prefix. Emacs
matches those paths without resolving remote symlinks.

Side chats use the current history and require a connected runner. Run
`omnigent-conversation-side-chat` to open one from the current conversation.

| Emacs Lisp API | Result |
|---|---|
| `(omnigent-conversation-side-chat &optional CALLBACK)` | Open a side chat. On success, the callback receives the status and conversation buffer. |
| `(omnigent-side-chat-ask ID QUESTION CALLBACK &optional ON-SEND)` | Ask a question in a private fork without opening a buffer. On success, the callback receives the status and final assistant message. |

See the [side-chat API](docs/conversation-buffer.md#side-chat).

Session skills also support slash-command completion and invocation.
Changing model permissions is not implemented. The `/permissions` command is
unsupported. `/context`, `/mcp`, and `/help` are also unsupported.

Corfu is the only supported autocomplete frontend for conversation buffers.
To enable this integration, install Corfu and set `omnigent-completion-frontend`
to `corfu`. The integration is off by default.

| Option | Default | Description |
|---|---|---|
| `omnigent-completion-frontend` | `nil` | Set to `corfu` to enable Corfu in conversations and session search. |
| `omnigent-side-chat-display-action` | Right side window, 40% width. | Choose where side chats open; `nil` leaves them undisplayed. |
| `omnigent-conversation-mode-map` | See bindings above. | Customize conversation bindings. |
| `omnigent-transport-history-limit` | `5000` | Limit committed conversation items loaded and retained. |
| `omnigent-conversation-auto-recovery` | `t` | Retry temporary snapshot failures. |
| `omnigent-conversation-recovery-event-limit` | `10000` | Limit live events buffered during recovery. |
| `omnigent-conversation-recovery-byte-limit` | `8388608` | Limit approximate serialized bytes during recovery. |

Disabling automatic recovery does not disable normal stream reconnection. The
client supports at most 500 open conversation buffers. See [conversation buffers](docs/conversation-buffer.md).

### Server commands and options

| Command | Action |
|---|---|
| `omnigent-start-server` | Start or reuse a local server and execution host, then connect. |
| `omnigent-connect` | Select an existing local or remote server. |
| `omnigent-refresh-all-connections` | Reconnect live session updates and all open conversations. Preserve conversation drafts. |
| `omnigent-disconnect` | Close client connections and server-specific buffers. |

Set `omnigent-auth-token-function` to supply a bearer token, such as a
personal access token. If the option is unset, Emacs prompts for your
username and password when the server requires authentication. Emacs keeps
the login token in memory and reuses it for that server. Remote password
login requires HTTPS.

Disconnecting discards unsent drafts but leaves agents running. Selecting a
server also closes existing conversation buffers.

| Option | Default | Description |
|---|---|---|
| `omnigent-executable` | `"omnigent"` | Select the local CLI executable. |
| `omnigent-auto-register-host` | `nil` | Register this machine as an execution host on remote connect. |
| `omnigent-server-url` | `"http://127.0.0.1:6767"` | Set the server URL. |
| `omnigent-auth-token-function` | `nil` | Supply a function that returns the personal access token for each request. |
| `omnigent-extra-headers` | `nil` | Add headers to REST, SSE, and WebSocket requests. |
| `omnigent-transport-snapshot-timeout` | `30` | Limit snapshot loading time in seconds. |
| `omnigent-transport-connect-timeout` | `30` | Limit stream or WebSocket connection time in seconds. |
| `omnigent-transport-inactivity-timeout` | `90` | Reconnect after this many seconds without stream traffic. |

Header values can be strings or functions. A header function receives a session
ID, or `nil` for a request without one. Authentication headers take precedence.
See [authentication](docs/auth-flow.md) and [transport](docs/transport.md).

With `omnigent-auto-register-host` enabled, `omnigent-connect` starts or reuses
a background host through the local CLI. If the CLI reports that the HTTPS
host tunnel was rejected with HTTP 403, Emacs runs `omnigent login` in a
hidden terminal. Enter your username and password in the minibuffer.
Emacs shows the terminal if it cannot complete the prompts there.
After login succeeds, Emacs retries registration once. The host stays
online after Emacs disconnects.

## TRAMP performance

When a session uses a remote runner, setting the conversation buffer's
`default-directory` to the workspace's TRAMP path can make routine Emacs
operations contact the runner. For example, Emacs can look for
`.dir-locals.el` when it opens the conversation. Emacs can become
unresponsive while it waits for the runner to respond.

To keep unnecessary TRAMP calls from blocking Emacs, Omnigent uses your
local home directory as `default-directory` in the session list,
conversations, and diff buffers. These buffers skip directory-local
settings. Omnigent requests workspace changes through its server and
displays the patch in Emacs.

When you open a workspace file from a transcript link or attachment button,
Emacs downloads it through the session API and opens a read-only local copy.
The preview keeps the session and the original server path to attach the file
or selected lines.

From a regular remote file buffer, `omnigent-attach-file-to-session` checks
whether the file path starts with a session's mapped workspace directory,
including its TRAMP prefix. It compares the path text without resolving
remote symlinks.

## Alternatives

For other ways to use AI agents in Emacs, see
[gptel](https://github.com/karthink/gptel) and
[agent-shell](https://github.com/xenodium/agent-shell).
