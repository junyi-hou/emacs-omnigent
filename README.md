# Omnigent for Emacs

[Omnigent](https://github.com/omnigent-ai/omnigent) is a server that
coordinates multiple coding agents across local and remote hosts. This
package provides an Emacs client for Omnigent. The Omnigent API enables a
remote-first workflow in Emacs so you can chat with agents, browse files,
and review changes without TRAMP.

## Why Omnigent?

Omnigent separates the Emacs client, the server, and the hosts that run your
agents. This design gives you four benefits.

- **Continue on another device.** Start a task in Emacs with the server and
  agent running remotely. Close your laptop and answer the agent's questions
  on your phone. Return to Emacs to review the changes.

- **Review remote work without TRAMP.** Browse files and inspect diffs through
  the Omnigent API. You need no local checkout and avoid [delays from remote
  file access](#tramp-performance).

- **Choose an agent for each task.** Use Codex, Claude Code, Cursor, or Pi
  with the same Emacs commands for chat and review.

- **Track several tasks at once.** See sessions across hosts in one project
  tree. Spot agents waiting for input and jump straight to the conversation.

### How other Emacs clients compare

- [agent-shell](https://github.com/xenodium/agent-shell) uses TRAMP to start
  agents in remote working directories. During review, opening files through
  TRAMP can make Emacs wait for repeated network requests. Omnigent fetches
  file previews, workspace diffs, and GitHub pull request diffs through its
  API. It displays them in [local buffers](#tramp-performance) so routine
  buffer updates avoid TRAMP calls.

- [gptel](https://github.com/karthink/gptel) runs client-side tools inside
  Emacs. Those tools need Emacs to stay open. Omnigent agents run their
  tools on the execution host and can keep working after you close Emacs.

- [AI Code Interface](https://github.com/tninja/ai-code-interface.el)
  provides common Emacs commands across backends. Some backends also support
  mobile access. For example, [Claude Code Remote
  Control](https://code.claude.com/docs/en/remote-control) lets you continue
  a running session on the web or in the Claude mobile app. With Omnigent,
  you can use one mobile client for sessions across agents and hosts.

## Features

### Remote workspace review

1. Open a session with `RET`. Press `C-c C-g` in the conversation to see
   the workspace diff.
2. Select lines on one side of a hunk. Press `C-c C-c` to write a comment.
3. Press `RET` to add the comment to your draft. In the conversation,
   press `C-c C-c` to send your feedback.

### Sessions and Projects

- Browse live session status in a project tree. Expand child sessions and see which
  sessions need attention.
- Find, create, rename, and delete projects. Move sessions between projects, rename,
  toggle archive, or delete them. Undo or redo moves and archive changes from the
  session list.
- Create a session with your defaults or review its settings in a Transient menu. Start
  a session from a local or TRAMP file buffer.

### Automations

Run `M-x omnigent-automations` to list scheduled tasks. Press `TAB` to show
recent runs and `RET` on a run to open its conversation. Press `r` on the
automation to run it now, `t` to pause or resume it, or `k` to delete it.

Press `c` to create an automation or `e` to edit one. Write instructions
in Markdown. Use `C-c C-o` for settings, `C-c C-c` to save, and `C-c C-k` to
cancel. To start each run from a copy of an existing conversation, press `C-c
C-o` in that conversation or choose **Create automation** from its session row
menu.

In settings, press `T` to switch between Schedule and Event. Press `t` to
change the host type. For events, choose event types with `E` and source
sessions with `s`. Use `S` to select the conversation that receives the
instructions. The server must enable session triggers. See the
[automation design](docs/automations.md).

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
  Inspect a single commit or browse read-only files in the remote workspace.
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

- **Pull requests.** The client supports GitHub only.
- **Permissions and MCP.** Inline approvals work. Changing the agent's
  permission mode requires agent support. You cannot manage MCP connections.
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

### Choose where to run Omnigent

The simplest setup runs the server and agent on the same machine as
Emacs. Install the [Omnigent
CLI](https://github.com/omnigent-ai/omnigent#readme) and configure your
agent there. Make sure Emacs can find `omnigent` or set
`omnigent-executable` to its path.

To keep agents working when you close your laptop, run the server and agent
on a remote machine that stays online. You do not need the CLI on your
laptop. The examples below assume Omnigent listens on `127.0.0.1:6767` on
the remote machine.

#### SSH tunnel

For reverse port forwarding, run this command on the remote machine. It
requires SSH access to your laptop.

```sh
ssh -N -R 127.0.0.1:6767:127.0.0.1:6767 user@laptop
```

If you normally connect from your laptop to the remote machine, run this
command on your laptop instead.

```sh
ssh -N -L 127.0.0.1:6767:127.0.0.1:6767 user@server
```

Keep the tunnel open while you use Emacs. Both commands give Emacs the
server URL `http://127.0.0.1:6767`.

#### HTTPS

For access from multiple devices, enable Omnigent authentication before you
expose the server. Point your domain at the remote machine and allow
connections on ports 80 and 443. For example, run
[Caddy](https://caddyserver.com/docs/quick-starts/reverse-proxy) on that
machine with your domain in place of `agents.example.com`.

```sh
caddy reverse-proxy --from agents.example.com --to 127.0.0.1:6767
```

### Connect and start a session

- **Local server:** Run `M-x omnigent-start-server` to start or reuse the
  local server and execution host.
- **SSH tunnel:** Run `M-x omnigent-connect` and enter `http://127.0.0.1:6767`.
- **HTTPS:** Run `M-x omnigent-connect` and enter your server URL, such as
  `https://agents.example.com`.

Press `c` in the session list to create a session. Type your message in the
conversation composer and press `C-c C-c` to send it.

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

Set `omnigent-workspace-search-delay` to change how long Emacs waits after
you type before it requests matching file names. The default is 0.5
seconds.

### Session Buffer

Run `omnigent-session-list` to show or hide the session list.

The session list starts with the active sessions you own. Omnigent
subscribes to live updates for known sessions and refreshes the list
periodically.

| Key | Command | Action |
|---|---|---|
| `x` | `omnigent-session-action-at-point` | Open the Transient menu for the current row. |
| `RET` | `omnigent-session-open-at-point` | Open the session or the linked PR at point. |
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

Use `omnigent-archive` to archive or unarchive the selected session without
deleting its history.

Run `omnigent-session-toggle-unread` on a session row or in a conversation
to mark the session as read or unread. Use `omnigent-session-toggle-mute`
to mute or unmute a session or project. A project mute also applies to
future sessions.

The `x` menu provides these commands.

| Row | Commands |
|---|---|
| Session | `omnigent-rename-session`, `omnigent-session-delete-at-point`, `omnigent-workspace-diff`, `omnigent-workspace-commit-diff`, `omnigent-session-link-pr`, `omnigent-session-move-session`, `omnigent-session-move-to-host`, `omnigent-session-archive-at-point` |
| Project | `omnigent-session-rename-project`, `omnigent-session-delete-project` |
| PR | `omnigent-session-pull-request-diff`, `omnigent-session-pr-commit-diff`, `omnigent-session-pr-compare`, `omnigent-session-unlink-pr` |

Customize `omnigent-session-actions`, `omnigent-session-project-actions`, and
`omnigent-session-pr-actions` to change the actions for each row type. Each
entry pairs a label with a command or a PR action keyword.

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
whose address resolves to the file's TRAMP prefix. With a prefix argument,
the command opens the session creation menu with these settings.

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
| `omnigent-remove-worktree-if-archive` | Remove the worktree on archive. Requires random worktrees and server support. The default is `nil`. **You can lose uncommitted changes.** |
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

Press `x` on a session row and choose `d` to open its workspace diff, or
`D` to select a branch commit and view its diff. You can also press
`C-c C-g` in its conversation. The picker lists the commits beyond the
default branch and shows the first line of each commit message body. On a
linked PR row, press `RET` to open the PR in your browser. Press `x` to
view the full PR diff, select a commit by short SHA and subject, or select
a base commit and compare it to the pinned PR head. The picker labels
commits that head related PRs when the server supplies this information.

In a workspace diff, select lines on one side of a hunk and press
`C-c C-c`. Type a comment and press `RET` to add it to the session’s
chat draft. Send the draft when you finish the review.

To write review comments, use a server that supports PR comments. Open
the full PR diff and select lines on one side of a single hunk.

| Key | Command | Review action |
|---|---|---|
| `C-c C-c` | `omnigent-diff-add-comment` | Start a comment on the selected lines. Press again in the editor to save it. |
| `C-c C-k` | `omnigent-diff-cancel-comment` | Discard the current draft. |
| `C-c C-e` | `omnigent-diff-edit-comment` | Edit the saved comment at point. |
| `C-c C-d` | `omnigent-diff-delete-comment` | Delete the saved comment at point after confirmation. |
| `C-c C-a` | `omnigent-diff-attach-comments` | Choose saved comments to attach to the session's chat draft. |

From Emacs Lisp, call `(omnigent-workspace-show-diff ID)` with a session ID.

Omnigent uses your local home directory in session list, conversation, and
diff buffers. Omnigent reads its settings from your Emacs
configuration. Diff commands that find or edit files use paths relative to
your home directory.  Omnigent's workspace links still open files from the
session workspace.

| Option | Default | Description |
|---|---|---|
| `omnigent-host-address-function` | Server hostname lookup. | Resolve a runner address from a session or host alist for file access. |

See [workspace changes](docs/workspace.md#workspace-patches) for details on Git baselines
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
| `C-c C-k` on a watcher row | `omnigent-conversation-watch-cancel` | Confirm and send the agent a cancellation request. |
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
| `RET` on a link | `omnigent-conversation-follow-link` | Open the link. |
| `C-y` | `omnigent-conversation-paste` | Paste an attachment or yank text. |
| `DEL` | `omnigent-conversation-delete-backward` | Delete the preceding mention, attachment, or character. |

During a turn, `C-c C-c` sends the message for the agent's next checkpoint
by default. Use `C-u C-c C-c` to queue it until the turn ends. Set
`omnigent-conversation-default-delivery` to `queue` instead of `steer` to
reverse these bindings.

| Key on a queued message | Command |
|---|---|
| `e` | `omnigent-conversation-queue-edit` |
| `d` | `omnigent-conversation-queue-delete` |
| `s` | `omnigent-conversation-queue-steer` |
| `r` | `omnigent-conversation-queue-resume` |

Select part of an agent reply and run
`omnigent-conversation-quote-response` to quote it in the composer. Use a
prefix argument to collect quotes in an edit buffer. In the edit buffer,
`C-c C-c` sends the quotes from the composer with any draft there, and
`C-c C-s` sends them in a new side chat. During a running turn, they steer
or queue as `omnigent-conversation-default-delivery` says. Use a prefix
argument to choose the other mode.

Use these bindings in the queue and quote editors.

| Key | Queue editor | Quote editor |
|---|---|---|
| `C-c C-c` | `omnigent-queue-edit-commit` | `omnigent-quote-edit-commit` |
| `C-c C-k` | `omnigent-queue-edit-discard` | `omnigent-quote-edit-discard` |
| `C-c C-s` | | `omnigent-quote-edit-side-chat` |

Use `omnigent-session-overview` to check context usage, costs, and
workspace changes. Run `omnigent-conversation-upload-file` to attach a
local file. Run `omnigent-conversation-clear` to clear the session and
follow its replacement.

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
Use `C-c C-p` to change the permission mode. The client does not support
`/permissions`, `/context`, `/mcp`, or `/help`.

Corfu is the only supported autocomplete frontend for conversation buffers.
To enable this integration, install Corfu and set `omnigent-completion-frontend`
to `corfu`. The integration is off by default.

| Option | Default | Description |
|---|---|---|
| `omnigent-completion-frontend` | `nil` | Set to `corfu` to enable Corfu in conversations and session search. |
| `omnigent-side-chat-display-action` | Right side window, 40% width. | Choose where side chats open; `nil` leaves them undisplayed. |
| `omnigent-conversation-mode-map` | See bindings above. | Customize conversation bindings. |
| `omnigent-conversation-peer-message-display` | `collapse` | Use `collapse`, `show`, or `hide` for messages from other sessions. |
| `omnigent-conversation-queue-map` | See above. | Customize queued message bindings. |
| `omnigent-queue-edit-mode-map` | See above. | Customize the queue editor bindings. |
| `omnigent-quote-edit-mode-map` | See above. | Customize the quote editor bindings. |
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
| `omnigent-username` | `nil` | Supply the username for password login. |
| `omnigent-password-function` | `nil` | Supply a function with no arguments that returns the password. |
| `omnigent-extra-headers` | `nil` | Add headers to REST, SSE, and WebSocket requests. |
| `omnigent-transport-snapshot-timeout` | `30` | Limit snapshot loading time in seconds. |
| `omnigent-transport-connect-timeout` | `30` | Limit stream or WebSocket connection time in seconds. |
| `omnigent-transport-inactivity-timeout` | `90` | Reconnect after this many seconds without stream traffic. |

Header values can be strings or functions. A header function receives a session
ID, or `nil` for a request without one. Authentication headers take precedence.
See [authentication](docs/transport.md#authentication) and [transport](docs/transport.md).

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
