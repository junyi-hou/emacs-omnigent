# Emacs Frontend Presentation

**Status:** Implemented in `omnigent-sessions.el`, `omnigent-conversation.el`, and
`omnigent.el`. Session selection, conversation presentation, inline requests, and
optional side views follow this v1 design. This document owns presentation and window
arrangement. [session-tree.md](session-tree.md) owns session management,
[conversation-buffer.md](conversation-buffer.md) owns conversation behavior, and
[elicitation.md](elicitation.md) owns request and response handling.

## Arrangement

Use a chat-centered interface. Show one session per conversation buffer in the main
window. Offer the session list in a left side window. By default, open it after
the first successful server connection. The user can disable this behavior
with `omnigent-open-session-list-on-connect` or toggle the sidebar manually.
Do not reopen the session list on a connection retry. Do not merge transcripts.
Follow Emacs key binding conventions across all views.

## Session list

Use `*omnigent-sessions*`, with a mode derived from `special-mode`.
Group root sessions by server project. Show sessions without a project
under Unassigned. Press `A` to search archived titles and messages.
Confirm a match to restore and open it. Sort each group by most recent update first. Create
sessions with a keyboard command. Show each session's title and an
attention marker for pending elicitations. Keep point on the same row
after a refresh. If that row disappears, use the first surviving row
after it in the previous display order. If none survives, use the
nearest surviving row before it. Indent each child session one level
below its parent. Apply the same rule to descendants at every level.
Follow the [child session freshness rules](session-tree.md#child-session-freshness).

Show each session on one line. Show the conversation spinner before the
title of each running or waiting session. Show `!` in the left fringe
when an elicitation is pending. If the fringe is unavailable, show `!`
next to the age. Use the child's WebSocket `pending_elicitations_count`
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
refresh rules](session-tree.md#project-freshness). Press `+` or `-` on
a project heading or session row to change only that group's
limit. The commands start from the number of sessions shown in that
group. A numeric prefix changes the limit by that amount. A limit of
zero hides the group's session rows. Project fetches use the current
session view.

Use `c` or `C-c C-n` to create a session. On a project heading, the new session belongs
to that project. Use `C` to create a project. On a project heading, select Delete and confirm.
First, archive and unassign all of its sessions. If a session update
fails, keep the project. The server has no project archive action.

Use the `warning` face for a session row with `!` and its marker. Show a
dot in the left fringe of an idle session when its server update time
is later than the end of its last visit. If the fringe is unavailable,
show the dot before the age. Use the `success` face for the row and its
dot. The attention marker takes priority. A visit lasts while the
conversation is selected in a visible window. Clear the dot when a
visit starts. For rows without a marker, use the idle, failed, or
archived face. Use the archived face for these rows regardless of the
reported status of the archived session. Omit the spinner for archived
sessions.
Show failed actions with the action, session title, and available status and
diagnostics. Follow the [API callback
design](api-callbacks.md#validation-and-error-presentation) for one-shot
request-error presentation. Do not mark sessions that lack live updates. Do not add
stale-state visual indicators in v1. Keep the composer editable after a stream
disconnect or a snapshot failure when session permissions allow. Report a failed
snapshot and let the user recover by sending the draft. See
[reconnection.md](reconnection.md) for the recovery lifecycle. Keep open sessions
visible by merging the fetched list with watched sessions.

### Session creation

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
[session-tree.md](session-tree.md#session-creation) for defaults and
request behavior.

### Managed sandbox provisioning

Open a managed session or fork when the server returns its ID. Show an
animated status block before the composer while the agent starts. Keep
the status outside the saved transcript and preserve any composer text.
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

## Conversation

Use one buffer per session, named `*omnigent: TITLE [conv_XXXX]*`: the session
title (or `Untitled`) and the first characters of the session ID. The name is
for display only; identify buffers by their buffer-local session ID.

Use a mode derived from `text-mode`. Show a read-only transcript and an editable
composer headed by `>`. Start input on the same line after `> `.  Give the
protected prompt a text field boundary so Evil line edits operate on input.
Limit Evil change operations in the composer to the input bounds so line changes
preserve adjacent input lines.  Align explicit continuation lines and visually
wrapped lines with the first input character. This indentation is display-only
and is not sent as part of the message. `RET` inserts a newline; `C-c C-c` sends
the message. Distinguish user, agent, tool, reasoning, and error text with
faces. Show tool calls and reasoning in foldable blocks. Show streamed output
before the pending-message area and composer. Show steered and queued messages in
send order immediately above the composer, with `[steering] >` and `[queued] >` labels. Place new
pending messages below older ones. Insert incoming agent output above all
pending messages. Keep the target session clear in each buffer. Detailed
rendering and buffer behavior are in
[conversation-buffer.md](conversation-buffer.md).

### Queued messages

Steered messages are read-only. Show a confirmed pending message with a `[steering] >`
label. Queued messages are held by the buffer and can be edited; see
[conversation-buffer.md](conversation-buffer.md#queued-messages). When the server confirms consumption, move the message into normal read-only
history and remove the label. Trust server-reported acceptance and message state. If the
send outcome is unknown, show an unconfirmed state instead. After snapshot recovery,
render the server's current history and pending messages; earlier local labels need not
survive. Use standard Emacs commands to select and copy text; no dedicated copy command
is needed.

### Transcript and folds

| Item | Presentation |
|------|--------------|
| User message | `You:` label, Markdown when ready, no fold. |
| Assistant message | Agent name label, plain text while streaming, Markdown when ready, no fold. Group messages by response ID as described below. |
| Reasoning | Text inside a shared fold with tool calls, or a `Thinking` fold when there are no adjacent calls. |
| Function call | Foldable block with tool name, argument summary, and status in the header; full arguments and output in the body. |
| Function call output | Merge into its function-call block. |
| Error | Show an `Error:` heading and the full message in its own block, without a fold. |

Show each assistant response under one heading. Keep commentary, tool groups, and final
text in transcript order during streaming and after completion. A message without a
response ID has its own heading.

Group adjacent reasoning and tool calls with the same response ID. Items without
a response ID can share a fold with each other. Other visible transcript items
end the group. When a group contains reasoning and calls, use a summary such as
`Thought, ran 3 commands`. Update the summary as calls arrive and preserve the
fold state. Opening the group shows reasoning text and individual call folds in
transcript order. A call keeps its fold state when the group closes.

Separate blocks with a blank line. Use distinct headings and faces for error
and elicitation blocks, without literal borders. A fold has a `▶` or `▼`
header followed by its body. Bodies are flush left. Reasoning, tool groups,
and individual calls start collapsed. Only the user changes their fold
state. Use the `invisible` text property for folded bodies and reapply it when
streamed text is appended. Use the smallest folding implementation that works,
following agent-shell's approach. Show running, done, or failed in the tool
header. Incremental search uses its default fold behavior.

Bound tool output for display: lines longer than 32,768 characters retain 200
characters at each end and show the omitted count. Outputs longer than 1,000
lines retain the first and last 400 lines and show the omitted count. Apply
both limits deterministically on refresh. Fetching omitted content is deferred;
mark the constants with a `ponytail:` comment naming that upgrade path.

Faces: `omnigent-conversation-prompt` for the composer prompt and message labels,
`omnigent-conversation-reasoning` for reasoning, and `omnigent-conversation-error`
for error headings and interrupt markers. Apply Markdown to ready messages and
highlight composer text according to [markdown-rendering.md](markdown-rendering.md).
Do not add a plan panel in v1.

Show the main worktree folder name as the project name. For a linked
worktree, append its folder name in parentheses. Use the workspace folder
name when worktree information is unavailable. Show the host name in
brackets, followed by the model, reasoning effort, access mode, and context
window usage. Use the session's host ID to find the host name in the
server's host list. The buffer name shows the session name. Omit the
harness and session name from the header. Show
unknown values when they are unavailable.  Update the header from session
snapshots and stream events.

## Elicitations

Give each request an action-specific heading, such as `Approval
required` or `Question`.  Show each pending request only in a separate
inline block between the transcript and the composer, in arrival order
with the oldest first. Remove the whole block when resolution is
confirmed; retain it if submission fails. Elicitations are temporary
requests, not transcript items. Do not move point when a new request
arrives. Use the same display indentation as transcript
messages. Format the heading and reason as Markdown. Show the command
in a fenced code block and the working directory as inline code in a
block quote when the request includes them. Use the request message as
the prompt for questions and for approvals without a reason or
command. Show `Approve` and `Decline` for approvals and `Submit` and
`Decline` for questions. Treat an internal `/approve/...` URL as an
approval page. Show an external URL as a browser link without
in-buffer response actions.

Use normal Emacs widget navigation, including `TAB` between fields and actions.
Show editable form fields, including boolean and selectable options. Show an
editable field for an `isOther` option. Mask secret input: keep its clear value
in request state, not buffer text, undo history, or the transcript. Indicate all
invalid fields and their errors, and move point to the first invalid field.
During submission, keep the request visible, disable its response actions, and show
`Submitting...`. Remove it only after server confirmation or a resolved event. Request and draft state, validation,
and server interactions belong to [elicitation.md](elicitation.md).

The conversation implementation must keep separate boundaries for transcript,
request blocks, pending messages, and composer. Place request blocks above
pending messages. Stream insertion and transcript refresh must not overwrite
request drafts or composer text. Incoming output must not move point from the
composer or interrupt typing. Follow incoming output with normal Emacs scrolling
when needed to keep point visible. Restore the window's reading position after
transcript updates without forced recentering.

### Transcript updates

Keep unchanged transcript blocks in the buffer, including their display
properties. Append new blocks and replace only blocks whose rendering inputs
change. Track boundary markers and rendering inputs by item ID. For a grouped
reply, use the first message's item ID and include all messages in its
rendering inputs. Reconcile snapshot removals and ordering against the server
state.  This strategy applies to both stream updates and snapshots. The first
snapshot in an empty buffer inserts all blocks; later snapshots preserve
unchanged blocks. A stream update can replace the current block without
rebuilding the full transcript. Stream updates remain batched at 50 ms
intervals while a response is active.

Updates can target any existing item, including an earlier message. Compare
rendering inputs for each block. An update to any message in a grouped reply
can change that reply's block. Replace the affected block at its existing
position. Function-call rendering inputs include the output matched by call
ID, so late tool output updates its earlier call block. Opening or closing a
tool group changes the visibility of its calls.

The conversation layer decides whether to accept an event. Committed items
reject added-item events and text deltas. A later final full item or snapshot
can still replace their content. Rendering does not bypass these rules or infer
event order from the displayed block position.

When a ready message changes, discard its previous Markdown properties with the
replaced text. Apply Markdown again when the replacement enters the display
area. Preserve unchanged blocks, composer text, request drafts, folds, point,
and reading position. See [markdown-rendering.md](markdown-rendering.md) for
readiness and deferred processing.

Reconciliation still scans transcript items to compare rendering inputs. It
avoids deleting, inserting, and parsing all message text on each update; it does
not make each update constant-time.

## Linked pull requests

Show each linked PR under the session that owns it, at the same indentation
as child sessions. Use the format `PR #42 [open]` and omit the brackets
when the status is unavailable. Show open drafts as `PR #42 [draft]` with
the `shadow` face. Show merged and closed PRs with the
`omnigent-pr-resolved` face, which uses `shadow` and strike-through. Press
`RET` or click the row to open the PR in the browser. Press `x` on the PR
row to display its full patch or to select a commit by short SHA and
subject and display its patch. The commit picker uses the PR head to fetch the commit list and the
selected full SHA to fetch the patch.

Read linked PRs from `GET /v1/sessions/{id}/pull-requests`. This endpoint
returns the status last fetched by the server's runner or host. Read the PR
patch from `GET /v1/sessions/{id}/resources/github/diff?pr_url=...`.
When the sidebar opens or the session list updates, check the known sessions
and their known descendants. Repeat the check every 30 seconds while the
sidebar is visible. Limit automatic sidebar checks to one per session
every 30 seconds. Use `g` in the sidebar to refresh on demand. Refresh PRs
when the session stream reports terminal status. Keep cached rows on request
failure.

On each refresh, fetch check results for open GitHub PRs from
`GET /v1/sessions/{id}/resources/github?pr_url=...`. Add `checks failed`
if any check failed, `checks running` if any check is pending, or
`checks passed` if at least one check passed and the rest passed or were
skipped. Show the PR state alone if the check results are unavailable
or have none of these outcomes. Keep the `shadow` face for drafts. Use
`error`, `warning`, and `success` for the respective check outcomes on
other open PRs.

Display each linked PR patch as a unified diff in one buffer per session,
PR, and revision or comparison. Use a mode derived from `diff-mode` for
reviewable patches. Use the local home directory as the default directory.
Show progress in the echo area during the fetch. Show a message if the fetch
succeeds with an empty patch.

On a full PR diff with both revision IDs, select source lines on one
side of one hunk and press `C-c C-c` to edit a comment in a text buffer
displayed with `pop-to-buffer`.  Press `C-c C-c` to save the comment or
`C-c C-k` to discard the draft.
When point enters a commented range, highlight the range and show the
saved comments as Markdown in a posframe. Place it below and to the right
of point if it fits. Otherwise, place it above and to the left. Hide the
posframe when point leaves the range.
Check server capability before editing or saving PR comments. Use the
revisions and line numbers from the server patch so review works without
a checkout or TRAMP.

Press `C-c C-a` in the diff to select saved comments and attach them to
the session's composer. Show each comment's body and source range in the
draft. Open the original revision from a cached view or request it from
the server. Show an error if the server cannot return that revision.
Send the comment snapshots through the normal composer send command.
Keep the draft on a send failure.

## Workspace patches

Offer workspace changes in the session row action menu. Bind `C-c C-g`
in the conversation to show workspace changes for the session. Do not
bind session operations directly in the session list. Expose them only
through `x`. Fetch the workspace changes on demand and display the patch in
`diff-mode`.

Use the local home directory for the session list, conversations, and diff
buffers. Skip directory-local settings. Workspace links still use the
runner's filesystem mapping.

## Nongoals

No full dashboard, policy editor, Git staging or commit actions in v1.
Agent and policy definitions remain in configuration files.
