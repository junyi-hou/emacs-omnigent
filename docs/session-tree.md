# Session Management Design

**Status:** Session-list state, buffer registration, creation, and lower-level actions
are implemented in `omnigent-sessions.el`. Conversation integration and frontend
presentation remain incomplete. This document owns session-list data, actions, and
update-frame handling. It calls the APIs in [transport.md](transport.md) for all server
input and output. Transport parses and forwards frames; this component interprets them
and updates list state. [frontend.md](frontend.md) owns presentation.

## Public APIs

The v1 client needs these server APIs. One-shot requests follow the [API
callback design](api-callbacks.md) for result delivery, response validation, and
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
| Delete | `DELETE /v1/sessions/{id}` | `omnigent-transport-delete-session` |
| List updates | `WS /v1/sessions/updates` | `omnigent-transport-start-session-updates`, `omnigent-transport-set-session-updates-watch`, `omnigent-transport-stop-session-updates` |

Use the session row's `project_id` to identify its project. Send an empty
`project_id` string to remove the assignment. After the server confirms a move,
update the row and refresh loaded pages for the source and destination projects.
Use the confirmed title after a rename. Update each row as its archive or delete
request succeeds. Refresh loaded pages for affected projects after the writes.

Toggle Archive reads the selected session’s current server state. It archives
or unarchives that session and all its descendants. Both operations preserve
history and parent-child links.
Press `A` to search archived titles and messages. Send `search_query` with
`visibility=archived` to `GET /v1/sessions`. Follow `last_id` with `after` while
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
Request confirmation with `y-or-n-p` before deleting the subtree.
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
[frontend.md](frontend.md#managed-sandbox-provisioning).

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
[frontend.md](frontend.md#session-creation) for menu and error behavior.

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

- [Frontend design](frontend.md)
- [Transport design](transport.md)
- Omnigent 0.19.1: `server/routes/sessions/routes_core.py` and
  `server/routes/sessions/routes_events.py`.
