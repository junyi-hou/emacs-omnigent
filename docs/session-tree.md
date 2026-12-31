# Session Management Design

**Status:** Session-list state, buffer registration, creation, and lower-level actions
are implemented in `omnigent-sessions.el`. Conversation integration and frontend
presentation remain incomplete. This document owns session-list data, actions, and
update-frame handling. It calls the APIs in [transport.md](transport.md) for all server
input and output. Transport parses and forwards frames; this component interprets them
and updates list state. It also defines the session list presentation.

## Public APIs

The v1 client needs these server APIs. One-shot requests follow the [API
callback design](transport.md#one-shot-request-callbacks) for result delivery, response validation, and
callback lifetimes. This document specifies session payloads and state changes;
the WebSocket subscription has its own transport contract.

| Operation | Server API | Client helper |
|---|---|---|
| List sessions | `GET /v1/sessions?limit=1000&sort_by=updated_at&order=desc&visibility=mine` | `omnigent-transport-list-sessions` |
| List child sessions | `GET /v1/sessions/{id}/child_sessions` | `omnigent-transport-list-child-sessions` |
| List projects | `GET /v1/projects` | `omnigent-sessions-refresh-projects` |
| Move session | `PATCH /v1/sessions/{id}` with `project_id` | `omnigent-sessions-move` |
| List agents | `GET /v1/agents` | `omnigent-transport-request` |
| List execution hosts | `GET /v1/hosts` | `omnigent-transport-request` |
| Browse host directories | `GET /v1/hosts/{host_id}/filesystem` or `/filesystem/{path}` | `omnigent-transport-request` |
| Create session | `POST /v1/sessions` with an agent and draft settings | `omnigent-transport-request` |
| Interrupt | `POST /v1/sessions/{id}/events`, type `interrupt` | `omnigent-transport-post-session-event` |
| Toggle archive | `GET /v1/sessions/{id}`, then `PATCH` with the opposite `archived` boolean | `omnigent-sessions-toggle-archive` |
| Delete | `DELETE /v1/sessions/{id}?delete_branch=true` | `omnigent-transport-delete-session` |
| List updates | `WS /v1/sessions/updates` | `omnigent-transport-start-session-updates`, `omnigent-transport-set-session-updates-watch`, `omnigent-transport-stop-session-updates` |

Use the session row's `project_id` to identify its project. Send an empty
`project_id` string to remove the assignment. After the server confirms a move,
update the row and refresh loaded pages for the source and destination projects.
Use the confirmed title after a rename. Update each row as its archive or delete
request succeeds. Refresh loaded pages for affected projects after the writes.

Toggle Archive reads the selected session’s current server state. It archives
or unarchives the session, its subagents and its saved side chats. Read all
pages of both `child_sessions` and `side_chats` before changing any session.
Both operations preserve history and parent-child links.
Press `A` to pick an archived session. Before the user types, show the 10
most recently updated archived sessions from `GET /v1/sessions` with
`visibility=archived`. When the user types a query, replace the list with
server matches: send `search_query` with `visibility=archived`. Follow `last_id` with `after` while
`has_more` is true. Show each page in the same completion session. After
confirmation, unarchive only the selected session and open it on success.
The server controls agent cleanup. When both
`omnigent-session-use-random-worktree` and `omnigent-remove-worktree-if-archive`
are non-nil, request worktree removal for sessions that become archived and
have a server-reported worktree branch. Check that the server advertises
`archive_worktree_cleanup` before sending `delete_worktree`. The server
keeps the Git branch. Worktree removal can discard uncommitted changes.
Use Interrupt to cancel the current turn.

Delete permanently removes the selected session and all its descendants.
Before deleting the subtree, ask for confirmation with `y-or-n-p`. Warn
that the server removes managed worktrees and their local Git branches.
This can discard uncommitted changes and unmerged commits. Git cleanup
can fail even if the session deletion succeeds. Rewind archives the original
session, its subagents and its side chats. It keeps the shared worktree.
Do not use deletion as a close operation.

Both commands fetch all pages of the subtree before making changes. They
update descendants before their parents and stop at the first failure. The
server applies each request separately, so earlier changes can remain after
a failure.

### Session creation

Create sessions on the connected server. See
[transport authentication](transport.md#authentication) for the current
authorization requirements.

Both creation paths start with the individual user options in the
`omnigent-session-creation` Customize group. A Transient edit overrides
the corresponding option for one request. Clearing an
optional field leaves it out of the request so the server can apply its
default. Quick creation has no draft edits and prompts only for required
values that it cannot resolve. The server requires an agent ID for
ordinary creation. Fetch the agent list to resolve a configured agent
name or ID, or use completion if the draft has neither. Show agent names
in completion and add IDs when names are shared. Apply fields from
`omnigent-session-agent-overrides` when creation resolves an agent. Keep
fields already set in the draft, including fields cleared in the menu.
Choosing an agent in the menu applies its overrides immediately. An
omitted title lets the server derive one.

#### Execution host and workspace

The client starts with `omnigent-session-default-host-type`. Press `t` in
the menu to toggle the draft between external and managed execution.

External creation from a session row starts a new runner on that row's
host. This also applies to an existing managed sandbox. If the row
lacks the host or workspace, fetch the current session
details. Managed creation uses the sandbox settings.

External sessions need an online execution host and a workspace on that
host.  When no complete row location is available, use the session at point
or the current conversation to fill missing location fields. Use the context
workspace only when its host matches the chosen host.

If the draft needs a host, fetch `GET /v1/hosts`. Select the sole online
host automatically. When several are online, prompt with their names.
Show duplicate names as `NAME [ID]`. Report an error when none are
online. When the host is known and the draft still needs a workspace,
browse that host's filesystem through the server. The Emacs project root
does not supply a remote path.

Offer directories only. Fetch all listing pages and cache them during
the prompt. Validate the chosen directory with a fresh request, including
when the user types the path. Resolve relative input under the host's
home directory. Accept absolute and host-relative tilde paths. Reject
TRAMP paths. Send the host ID and native workspace path.

The client uses `GET /v1/hosts/{host_id}/worktrees?path=...` to find
the main checkout for the draft workspace. It keeps the input path
when the host finds no Git repository. Press `g` to choose the main
checkout, another checkout, or a new worktree. Set
`omnigent-session-use-random-worktree` to `t` to request a fresh
worktree by default in Git repositories. The client generates a
`worktree-xxxxxxxx` branch name and uses the main checkout as the
source. You can edit the branch name and choose a base branch in the
picker. The server resolves the new checkout path during creation.

#### Managed sandbox

Set `host_type` to `"managed"` to request a managed sandbox. Omit
`sandbox_provider` to let the server choose. Use `GET /v1/info` to discover
providers and the server's default provider. If the draft has no profile,
check `GET /v1/sandbox-profiles` and prompt when the provider requires a
profile. Send the selected profile ID and revision.

Managed requests use the selected provider, profile, and repositories.
Press `r` to choose repositories. The client offers GitHub repository
completion when `GET /v1/info` advertises GitHub and the account is connected.
You can also enter repository URLs with optional `#branch` fragments.
The server provisions the sandbox after creating
the session. Open the conversation as soon as the server returns its ID.
Apply the same provisioning status rules to creation and forks. See
[Managed sandbox provisioning](#managed-sandbox-provisioning).

Set `omnigent-session-default-sandbox` to an alist of sandbox defaults.
Omit entries to use the server defaults or the profile picker. This
example sets all four entries.

```elisp
(setq omnigent-session-default-host-type "managed"
      omnigent-session-default-agent "codex-native-ui"
      omnigent-session-default-sandbox
      '((sandbox_provider . "my-provider")
        (sandbox_profile_id . "my-profile")
        (sandbox_profile_revision . "my-revision")
        (workspaces "https://example.com/repo.git#main")))
```

#### Requests and results

Fetch picker data asynchronously. Use cached directory results during
completion and refresh them when another listing arrives. Abort
submission if the server changes during selection.

Add the confirmed session to the list and refresh its project if the client has
loaded that project page. Pass the create response to
`omnigent-sessions-open-hook`. See
[Creation menu](#creation-menu) for menu and error behavior.

#### Creation menu

Run `omnigent-sessions-create` for quick creation. With a prefix argument,
open a Transient that displays the draft values. Use `RET` to submit.
The Transient edits only this draft and does not save user options.
Cancel a picker with `C-g` to return to the menu with the same draft.
Cancel at the menu to leave the creation flow. In quick creation,
canceling a required picker ends the command.

Press `t` to toggle between external and managed execution. The menu shows
both sets of controls and dims the inactive column. Both host types show
agent, model ID, reasoning effort, title, and native launch arguments.

Fetch host, workspace, checkout, agent, provider, and profile choices
asynchronously and use `completing-read`. For managed repository selection,
use the GitHub catalog when available and accept repository URLs. Use a fixed completion list for reasoning
effort. Read the model ID, title, and native launch arguments as text.
When a create request reports failure, return to the draft if it still
belongs to the active server. Do not resubmit automatically. See
[Session creation](#session-creation) for defaults and
request behavior.

#### Managed sandbox provisioning

Open a managed session or fork when the server returns its ID. Show the
sandbox provisioning status block while the agent starts. See
[conversation-buffer.md](conversation-buffer.md#session-state-blocks).
Keep the status outside the saved transcript and preserve any composer
text.
Users can edit the composer while the conversation loads and during
provisioning. A send waits for the initial snapshot and stream. During
provisioning, the server queues the message until the agent can receive it.
If provisioning fails or requires user action, keep the composer editable
and block sending.

Use the snapshot's `sandbox_status` on open and after reconnect. Update
the block from `session.sandbox_status` events. On `ready`, remove the
block and refresh session metadata. Show server instructions if the
provider needs user action. On failure, stop the spinner and show the
error in the session buffer.

## List and updates

Fetch sessions on each connection, on manual refresh, and
periodically.  Request active sessions owned by the current account for
the session tree. The server defaults to 20
entries; request 1,000, sorted by most recently updated first. The
server must sort before applying the limit. Pagination beyond that is
post-v1. Do not silently represent a truncated result as complete.

Check that list responses contain an array and the string fields needed to
process each row. Check the session ID before opening a created session. Missing
or malformed fields are client processing failures, not empty results. Preserve
the previous list and truncation state when a response is malformed. An explicit
empty array is valid.

Subscribe to session updates for known root and project rows, loaded child rows,
and open conversations. Reconcile the watch sets after a successful REST list
response. A watch message replaces the complete set for one WebSocket. Use
additional connections when the known IDs exceed the server's limit of 500 per
watch. Close extra connections when their watch sets are no longer needed. The
transport reconnects and resends each watch set. The frontend allows up to 500
open conversation buffers and can reuse an existing buffer at that limit.

The server sends a snapshot after each watch, changed and removed frames, and
heartbeats. Merge the fetched root list with watched sessions that have open
conversation buffers. Keep each open session visible even when it falls outside
the fetched list. Sort merged rows by their last known `updated_at`. Apply watched
updates to its row. A removed frame removes its
row. Treat a `removed` frame as session deletion, even though the server can also
send it when access is lost. If its conversation buffer is open, freeze it as-is,
including any draft,
and keep its composer editable. Clear its cached PRs. Do not
report the deletion or infer it from a list refresh that omits the session. After a conversation buffer closes, retain its row until the next successful
list refresh; remove it then if it is absent from the fetched list. Reconcile on
reconnect and manual refresh.

### REST and WebSocket reconciliation

REST list responses supply membership for the requested list. WebSocket frames
keep known rows current and can signal that a list needs a fresh REST request.
An ID missing from a WebSocket snapshot gives no information about deletion.

During a root, project, or child list request, record live row changes and
explicit removals. Start recording before the first page, including the first
load of a child list. When the response arrives, apply recorded changes to
returned rows and omit explicitly removed rows. A confirmed local write must
also protect the affected list from older responses. If another root refresh
arrives during a request, run one follow-up refresh after that request
finishes.

An archive, unarchive, move, or rename response confirms the fields that its
request changed. Apply those fields to the current row and preserve its other
fields. A removal during a write prevents its response from restoring the row.
If a live update or another write overlaps the write, refresh the affected
lists after the write. This includes a retained child list whose parent buffer
closed.  Arrival order does not establish server order across REST and
WebSocket.  `updated_at` has second precision and does not track all live
state changes.

### Project freshness

Refresh the project catalog on `projects_changed`, after local project
changes, and during periodic, manual, and reconnect reconciliation.
Use the catalog to refresh known names and remove deleted projects.
Keep projects the user has shown and add projects referenced by root
sessions. The project picker offers every project in the catalog.
Refresh loaded project pages when their project changes. Use the
current name in requests that filter by project name.

Project catalog and detail requests belong to the current project generation.
Project changes advance that generation and trigger a replacement catalog
request. Discard results from obsolete requests. A delayed result must never
restore deleted project data or replace a newer name.

The server owns session state. Use a 60-second timer to refresh the list while
connected, even when the session side window is hidden. Reset the timer on each
refresh and stop it on disconnect. The frontend owns the list's display and
ordering. The conversation frontend owns user-facing actions.

### Child session freshness

1. **List membership.** Fetch the full child list alongside the parent snapshot
   each time the parent conversation opens. Follow pagination until the server
   returns the last page. While the parent is open, refresh its child list when
   its SSE stream reports `session.created` for a child. Combine nearby spawn
   events into one refresh. If an event arrives during a fetch, reconcile again
   after that fetch completes. Refresh on parent stream reconnect and manual
   refresh to recover missed events. If a WebSocket change reports an unknown
   child of an open parent, fetch that parent's child list. A WebSocket
   removal for a watched child removes that row. Use event-driven refreshes
   without a per-turn request or periodic child-list timer.
2. **Child row state.** Add the known child IDs to the session-updates WebSocket
   watch set. Apply snapshot and change frames to the child rows. Open a child's
   SSE stream when the user opens its conversation.

When the parent conversation closes, stop its routine child-list
requests. Known children remain watched until they are removed or the
connection resets. Apply a child-list response for an open
conversation only to the buffer that requested it. An overlapping
write can trigger a one-time refresh of the retained list. Opening the
parent again starts a fresh request alongside its snapshot. Tree
folding only changes which rows are visible.

## Session list

Use `*omnigent-sessions*`, with a mode derived from `special-mode`.
Show a vertical list of buttons above the project tree. Use the `default`
face and align the icons with the project arrows. Show `⚙ [Workflows]`
when `omnigent-workflows` is available, then `◷ [Automations]` and
`◇ [Memory]`. Each button opens its own buffer on click or `RET`.

Start point on the first project. Use `n` and `p` to move between rows.
Leave one line of visual space below Memory so that one keypress moves
between Memory and the first project. Keep the selected button on refresh.

Group root sessions by server project. Show sessions without a project
under Unassigned. Press `A` to search archived titles and messages.
Confirm a match to restore and open it. Sort each group by most recent update first. Create
sessions with a keyboard command. Show each session's title and an
attention marker for pending elicitations. Keep point on the same row
after a refresh. If that row disappears, use the first surviving row
after it in the previous display order. If none survives, use the
nearest surviving row before it. Indent each child session one level
below its parent. Apply the same rule to descendants at every level.
Follow the [child session freshness rules](#child-session-freshness).

Show each session on one line. Reserve one indicator column between
the title and the right-aligned age. Keep it aligned across all depths
and age lengths. Leave it empty when idle. Prefix muted project and
session titles with `[x]`. Muting does not occupy the indicator column.

Show `!` on a collapsed project when any root or descendant needs input.
Use the attention face for the project heading and its indicator. When
the project is open, show the request on the visible session instead.
Use the child's WebSocket `pending_elicitations_count`
for its marker. If a fold hides a child with a pending request, show
the marker on the visible folded ancestor. Stop using a child's cached
count for that ancestor when its watch ends. Keep
using updates for a child that remains watched because its own conversation is
open. Truncate long titles rather than wrap lines, and keep the attention marker visible
in narrow windows. Do not show a legend in the buffer. Use `g` for manual refresh.
Use a 60-second timer to refresh the list, even if the side window is hidden.
Reset the timer on each refresh and stop it on disconnect.
If refresh fails, report the failure and keep the existing rows, which may be
stale. If a project fetch reports more sessions, show `...` below that
project’s session rows. `RET` opens the selected session's conversation buffer in the main
window and keeps the session side window visible. Move point to the
conversation buffer. Bind `TAB` to one tree toggle command. On a project
heading, the command folds or unfolds the project. On a session row with
children or linked PRs, it folds or unfolds the session's branch. Keep point
on the row that the user toggles. Show session branches collapsed by
default. Preserve the user's fold choice across refreshes and as more rows
appear. Keep fold state independent of whether a conversation buffer is
open. Press `x` to choose an action for the row at point. On a session row,
select Move to project to choose a destination
with completion. Select `[Unassigned]` to remove the
project assignment. Moving a session changes its server project
membership. Its workspace stays the same. Select Move to host to open the
session and choose another machine or sandbox, as `C-c C-h` does in the
conversation buffer. Follow Treemacs or Neotree
conventions for other bindings where applicable. Select Toggle archive or
Delete from the action menu. Archiving preserves history. Ask for
confirmation before permanent deletion with `y-or-n-p`. The conversation
commands use `C-c C-a` to toggle archive and `C-c C-d` for Delete.

In the session list, press `u` to undo the last completed move or archive
change. A move undo restores the previous project assignment.  An archive
undo restores the prior archive states of affected sessions.  Press `u`
again to undo an earlier change. Press `C-r` to redo an undone change. A new
move or archive change clears the redo history. The undo and redo history
lasts until the session list buffer closes or the server changes.

On connection, fetch the configured global session limit. The default
is 20 sessions total. Use the current project catalog for project
names. Press `/` to find a project, show its heading, and fetch its
sessions. Search and move also use the catalog. See the [project
refresh rules](#project-freshness). Press `+` or `-` on
a project heading or session row to change only that group's
limit. The commands start from the number of sessions shown in that
group. A numeric prefix changes the limit by that amount. A limit of
zero hides the group's session rows. Project fetches use the current
session view.

Use `c` or `C-c C-n` to create a session. On a project heading, the new session belongs
to that project. Use `C` to create a project. On a project heading, select Delete and confirm.
First, archive and unassign all of its sessions. If a session update
fails, keep the project. The server has no project archive action.

### Shared status faces

Use `M-x customize-face` to change a status across buffers. The shared
faces inherit theme colors and specify no background. Keep the labels,
markers and spinners visible when the current line is highlighted.

| Face | Inherits | Use |
|---|---|---|
| `omnigent-resolved` | `omnigent-shadow` with strike-through | Closed or merged PRs |
| `omnigent-default` | `default` | Idle sessions, open or unknown PRs and nested items |
| `omnigent-shadow` | `shadow` | Archived sessions, draft PRs, inactive automations, tool and status headings |
| `omnigent-status-running` | `font-lock-function-name-face` | Busy sessions, running PR checks and active automation runs |
| `omnigent-status-succeeded` | `success` | Passed PR checks and successful runs |
| `omnigent-status-failed` | `error` | Failures and errors |
| `omnigent-status-attention` | `warning` | Requests for input |
| `omnigent-status-unread` | `success` | Unread sessions |

Use these faces directly. The indicator takes the face of the text it
belongs to. Use Braille dots for busy work, `✓` for done, `x` for
failure, `!` for attention, `●` for unread and `○` for pending.
Define each indicator in `omnigent-faces.el`. Use a string for a static
glyph and a list of strings for animation. Advance all lists with one
timer per buffer. Each list wraps at its own length.

Choose the session face and indicator together. Attention takes priority
over busy, busy over unread, and unread over idle. Show `x` for a failed
session. Archived rows stay muted without an indicator. Mark an idle
session unread when the server update time is later than the end of
its last visit. A visit lasts while the conversation is selected in a
visible window. Clear the dot when a visit starts. Highlight the row
of the visited session with `omnigent-session-current`, which inherits
`hl-line` and extends to the window edge. `highlight` often sets a
foreground that hides the status color.
Update the highlight when the visit changes. The conversation SVG
header keeps `diff-header` for settings and usage.

Show failed actions with the action, session title, and available status and
diagnostics. Follow the [API callback
design](transport.md#validation-and-error-presentation) for one-shot
request-error presentation. Do not mark sessions that lack live updates. Do not add
stale-state visual indicators in v1. Keep the composer editable after a stream
disconnect or a snapshot failure when session permissions allow. Report a failed
snapshot and let the user recover by sending the draft. See
[reconnection.md](reconnection.md) for the recovery lifecycle. Keep open sessions
visible by merging the fetched list with watched sessions.


See [pull-requests.md](pull-requests.md) for linked PR rows.

## Checks

Use fixture list responses and update frames to check root updates, unknown IDs,
removals, reconnect, buffer open and close, and refusal to open a 501st buffer.
Check that the request selects the 1,000 most recently updated sessions and that
a truncated list is not presented as complete. Check that commands return
between requests and that completion does not duplicate pending directory
requests. Real-server tests mock user choices, browse nested directories, and
reject a missing typed path before creation. Existing transport tests cover the
WebSocket.

Check child-list loads on open and reopen, spawn events during a fetch, and
reconciliation after reconnect. Check that closing the parent ignores pending
responses and keeps known children watched. Check that additional WebSockets
cover all known IDs at the server limit.

## Deferred

Root-list cursor pagination beyond 1,000,
custom ordering, automatic remote-host setup, TRAMP-to-host inference,
managed sandbox creation and advanced creation options are
post-v1. Selecting an existing online remote host is supported.

## Forking

`C-c C-f` forks a conversation with its existing agent and history. The
client launches a new runner on the source host in the source workspace
and opens the fork after launch succeeds.

### Fork menu

Keep the quick fork on the source host and workspace, including when the source uses a
managed sandbox. Use `C-u C-c C-f` to open the session creation menu for the fork. The
draft holds the source session in `fork_source` and starts with the source host type,
host, and workspace. The menu uses the same host, workspace, worktree, sandbox, agent,
model, effort, title, and launch argument commands as session creation. It hides the
parent, project, and repository commands, because a fork does not use them. It adds a
history command. The response picker lists response IDs from the loaded conversation.

A fork uses the source agent and full history by default. The menu shows unset agent,
model, effort, and launch arguments as `Inherit`. The effort picker adds `default`,
which resets the effort to the agent default. A fork does not apply
`omnigent-session-agent-overrides`.

Resolve the host, workspace, and worktree before creating the fork. Send the history,
agent, and session options in the fork request. After the server creates the fork,
launch its runner on the selected host with the selected worktree options. If launch
fails, report the fork ID so the user can find the session that already exists. Keep the
fork request separate from runner launch.

To provision a new managed sandbox, use the managed host type in the menu. The server
inherits the source repositories. The client selects a provider and profile through the
same discovery requests as creation.  The fork request leaves host and workspace binding
to the server.

## References

- [Conversation buffer design](conversation-buffer.md)
- [Transport design](transport.md)
- Omnigent 0.19.1: `server/routes/sessions/routes_core.py` and
  `server/routes/sessions/routes_events.py`.
