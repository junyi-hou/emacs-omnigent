# Conversation Buffer Design

**Status:** Implemented in `omnigent-conversation.el` and `omnigent.el`. This document
covers one conversation buffer: session lifecycle, transcript state, reconciliation,
elicitations, and layout. [composer.md](composer.md) owns message input and sending,
[transcript-rendering.md](transcript-rendering.md) owns transcript blocks, folds, and
Markdown, [transport.md](transport.md) owns server connections, and
[session-tree.md](session-tree.md) owns session management.

## What the server offers

Facts come from the server API document and the installed server.

- The session items endpoint returns committed transcript items in pages. Item
  types: `message` (user or assistant), `function_call`,
  `function_call_output`, and `reasoning`. Each item has a stable server
  `id`. A `function_call` and its `function_call_output` share a `call_id`.
- The SSE stream (`GET /v1/sessions/{id}/stream`) is a live tail with no replay.
  Relevant events:
  - `response.output_item.added` / `response.output_item.done` with the full item
    payload.
  - `response.output_text.delta` and `response.reasoning_text.delta` /
    `response.reasoning_summary_text.delta` for streamed text.
  - `response.error` and `response.failed` for errors during a response.
  - `session.status` can report a failed startup with an error, without a
    `response.failed` event.
  - `session.interrupted` after a user interrupt.
  - `session.input.consumed` with the committed item and, when available, the cleared
    pending-input ID.
  - `response.elicitation_request` when the agent needs a user response.
  - `response.elicitation_resolved` when a request is answered or ends.
- A session snapshot includes outstanding requests in `pending_elicitations`.
- When `GET /v1/info` reports `session_journal`,
  `GET /v1/sessions/{id}/journal` returns the session journal in pages:
  `plan`, `status`, and `note` entries. A `resource_event` transcript item
  marks each plan and status change.
- A session snapshot includes the harness's own to-do list in `todos`. The
  `session.todos` stream event replaces it. See
  [Status blocks](#status-blocks).
- `POST /v1/sessions/{id}/events` with `{"type":"message",...}` returns 202
  `{"queued":true}`. While the session is `running`, the server queues the message
  behind the current turn and consumes it at the next iteration checkpoint. No separate
  steer event exists. The client displays server-reported input state for steered
  messages. Like the web client, Emacs holds queued messages itself and posts each
  one when the turn ends.

## Buffer and mode

Open-or-reuse scans live conversation buffers for the buffer-local session ID, not
the buffer name. A major mode `omnigent-conversation-mode`, derived from `text-mode`,
owns each buffer. The session tree passes
the selected session ID when it creates the buffer. Bind the ID dynamically while
activating the mode; the mode copies it into a buffer-local variable after the
major-mode reset and starts the session stream. Activating the mode without a session ID
signals an error. Reusing an existing buffer does not restart its stream.  The
transcript is read-only text. An editable prompt region sits at the end. Two markers,
`prompt-start` and `prompt-end`, delimit it. All output is inserted before
`prompt-start`.

Buffer-local state:

- `session-id` and the stream handle from `omnigent-transport-start-session-stream`.
- A hash table keyed by item ID holds transcript state and prevents duplicate
  entries from snapshots and stream events. Existing items can still change.
- Presentation state tracks rendering inputs and boundary markers by item ID.  A
  separate hash table holds fold state. Unchanged blocks retain their text and
  display properties; changed blocks are replaced in place.
- Pending elicitations, keyed by elicitation id, stored separately from transcript
  items.
- Pending messages, kept in server queue order and separate from committed transcript
  items. Track server identifiers for reconciliation.

The conversation buffer holds the client-side transcript state while it is open. The
server remains authoritative for persisted session state. Mode activation
calls `omnigent-transport-start-session-stream` with the buffer-local session
ID. The transport starts the SSE stream and builds a snapshot on each
connection attempt.  The snapshot contains session metadata, including
`pending_elicitations`, and committed `items` in chronological order. See the
[transport design](transport.md#session-stream-a-curl-subprocess) for how the
transport assembles the snapshot. The conversation layer owns reconciliation
and deduplication. Follow the web frontend's approach to reconciling snapshot
items and stream events: use item IDs to avoid duplicate transcript entries,
and reconcile pending inputs with their server IDs. Buffer stream events while
the snapshot is in flight. After installing the snapshot, discard buffered
text and reasoning deltas whose overlap with committed text is unknown. Apply
other buffered events in arrival order. Reconcile full items by ID and update
existing blocks rather than rendering duplicates. Added items and later deltas
cannot change committed snapshot or final items. A final full item replaces
its partial representation. Partial text can remain incomplete until that full
item arrives.  Reconcile elicitation requests and resolutions by elicitation
ID.

Use the official web frontend as a reference for snapshot and stream
reconciliation. Do not copy a FIFO fallback that can remove an unrelated
pending message when replaying an event already represented in the
snapshot. If the stream or snapshot fails, report the error; do not silently
present an empty transcript as complete. Follow [reconnection.md](reconnection.md) for snapshot recovery and retries.

A snapshot refresh replaces transcript state with server state. The presentation
layer reconciles that state with existing blocks by item ID. Keep unchanged
blocks, replace changed blocks, and remove or reorder blocks as needed. Preserve
fold state and point by item ID, composer text, and elicitation drafts.
Reopening a killed buffer restores only server state, not unsent drafts or local
fold state. See [transcript-rendering.md](transcript-rendering.md#transcript-updates) for rendering.

### Multiple buffers and stream lifecycle

A user may keep several sessions live at once on one server. Each session has its own
endpoints, so each conversation buffer owns its own SSE stream: N open buffers means N
curl processes, each writing to exactly one buffer. Each session stream has its own
handle. Conversation buffers do not share transcript or request state. Transport keeps a
global server connection record for cleanup. No stream sharing or cap in v1; add a cap
only if resource use becomes a measured problem. Closing a buffer stops its stream on
`kill-buffer-hook`. Creating a conversation buffer adds its session ID to the
session-management WebSocket watch sets. After closing a conversation, its
session remains watched while the session list still knows about it. See
[session-tree.md](session-tree.md) for watch-set ownership.

Conversation-buffer actions read the buffer-local session ID. There is no global session
selection state. Opening a buffer does not start or restart the agent. Killing it stops
its stream, but does not stop the agent or delete history. The user can close the buffer
without confirmation; unsent composer text and elicitation drafts are lost. Reopening
fetches committed history and currently pending requests from the server. Pending
requests may resolve while closed or be lost on a server restart.

Selecting or creating a session opens or reuses its conversation buffer. A message to a
stopped session normally relaunches its runner on the online host; there is no separate
resume REST call. Stop belongs to session management in
[session-tree.md](session-tree.md). A conversation buffer can call those operations with
its session ID. Server connection reset is owned by [transport.md](transport.md). On
server reset, close the conversation buffers; their unsent drafts are lost.

## Public APIs

- `GET /v1/sessions/{id}`: committed history, status, and pending requests.
- `GET /v1/sessions/{id}/stream`: live SSE events, no replay.
- `POST /v1/sessions/{id}/events`: message and interrupt events.
- `GET /v1/sessions/{id}/journal`: the session's plan and step statuses.
- `omnigent-transport-get-session`, `omnigent-transport-start-session-stream`,
  `omnigent-transport-stop-session-stream`, and `omnigent-transport-post-session-event`
  provide the existing transport interface. Opening or reusing a conversation buffer
  needs a new public client operation; its name is not yet decided.

## Presentation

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
send order above the composer, with `[steering] >` and `[queued] >` labels.
Place new pending messages below older ones. Insert incoming agent output above all
pending messages. Keep the target session clear in each buffer. See
[composer.md](composer.md) for the composer and
[transcript-rendering.md](transcript-rendering.md) for transcript blocks.

### Sections

The buffer has three sections, from top to bottom:

1. **History** holds the session's items: the transcript, then pending
   requests, then pending messages. Incoming output goes into the
   transcript.
2. **Status** holds a status block for each part of the session's current
   state. See [Status blocks](#status-blocks). Status blocks are not
   transcript items.
3. **Composer** holds the prompt and the input. The turn's busy indicator
   stays in the prompt's column. See [composer.md](composer.md).

### Status blocks

Show a status block for each active state, in this order: the goal, the
plan, tasks, background processes, watchers, reminders, compaction, sandbox provisioning,
and reconnection. Show all active blocks at the same time. Format each block
like a tool group, with the same indentation and blank lines. Give a block
a fold marker only when it has more to show: the goal, the plan, tasks,
background processes, watchers, and reminders. Show the text of a block without a fold where a
fold heading starts. Close each fold by default. Show each heading in the
`omnigent-shadow` face, except where this section names another
face. Show the text inside an open block in the default face. Keep point
on a block when a fold in it opens or closes. While a block is busy, show
the spinner in the two columns before its heading. Animate all spinners
with the same frame.

Show pending reminders in one closed fold with a count. Open it to see
local times and names, earliest first. Open a reminder to read its prompt.
Refresh the list on connection, reconnection and changes in turn activity.
Hide the block when the session has no pending reminders.

When a Codex session has a goal, show `Goal: STATUS` as its heading. Open
the fold to read the objective. Close the fold when the objective changes.
Hide the block when the goal clears. The goal is busy while it is active
and the conversation shows its busy indicator.

The plan block shows the session journal's plan. The tasks block shows
the harness's own to-do list. Each block has its own data, fold, and hide
rule, and the two can show at the same time. Both use this format, with
`Plan` or `Tasks` as the heading's label:

```
[spinner] ▶ Plan: 2/5 done

    ▶ [status] step name

```

The heading counts done steps out of all steps. Append `, N needs input`
and `, N failed` when those counts are not zero. Show the heading in the
`omnigent-status-failed` face when a step failed. Otherwise, show it
in the `omnigent-status-attention` face when a step needs input. Opening
the block lists the steps in order, each with a status icon and its name.
Use the tool call icons and faces for `started`, `done`, and `failed`.
Show `○` for pending and `!` for needs input. Use the same face for an
indicator and its text. Use `omnigent-shadow` for top-level status fold
markers, including the goal. Nested fold markers retain
`omnigent-conversation-fold-marker`. Use `omnigent-default` for nested
names unless a warning or failure applies. Show the name
line of a failed step in the error face and of a step that needs input in
the attention face. A block is busy while one of its steps is `started`
and the conversation shows its busy indicator.

Hide a block when it has no steps or when every step is `done`. Keep it
while a step is pending, started, waiting for input, or failed, including
after the turn ends and after the user stops the run.

#### Plan block

Show each plan step as a fold. A step fold opens to show the step's latest
status text, then its goal as Markdown. Key the step folds by step ID, so
they keep their state across status updates and replans. Take the plan and
statuses from the session journal, as the web UI does:

- Use the journal only when `GET /v1/info` reports `session_journal` as
  true. The server reports false when it disables workflows.
- Read the newest plan with
  `GET /v1/sessions/{id}/journal?kind=plan&order=desc&limit=1`. Its
  `content.steps` lists each step's `id`, `name`, `goal`, and
  `depends_on`.
- Read the statuses with `kind=status&order=asc`, one page after another.
  The newest status for a step ID wins. A step without a status is
  pending. Show only the steps of the newest plan.
- Load the journal after each snapshot.
- The server records each journal change as a `resource_event` transcript
  item with `resource_type` `journal`, and publishes it with
  `response.output_item.done`. For a status, `event_type` is
  `session.journal.task`, `resource_id` is the step ID, and `resource`
  carries `status`, `text`, and `native`. Apply a task event whose `native`
  is false to its step without a request. Load the journal again on a
  `session.journal.plan` event. Ignore task events whose `native` is true:
  the tasks block takes them from the to-do list. Do not render journal
  events in the transcript.
- Keep at most one journal load in flight per buffer. If a journal event
  arrives during a load, load once more after it finishes, since the load
  may predate the event.
- Report load failures and keep the last plan.

#### Tasks block

Claude and Codex sessions report the harness's own to-do list. Take it
from the `todos` field of the session snapshot. A `session.todos` event
replaces the list with its `todos`. The server does not persist the event,
so the next snapshot restores the list. Each to-do has `content`, `status`,
and `activeForm`, and can have an `id`:

- `completed` shows as `done`, `in_progress` as `started`, and `pending` as
  pending. To-dos never fail or need input.
- Show `content` as the name. While a to-do is in progress, show its
  `activeForm` instead, such as `Fixing the bug` for `Fix the bug`.
- Show to-dos without folds. They have no further text to show.

#### Background processes block

While background processes run, show a block with this heading format:

```
[spinner] ▶ N background processes

    ▶ [status] description

```

Opening the block lists a fold for each process with a status icon and the
description, or the command when there is no description. A process fold
opens to show its command. The block is busy while it shows. Hide the
block when no process runs. Take the processes from the server, as the web
UI does: `background_task_count` and `background_tasks` in the session
snapshot, a `session.status` event that carries the count, and the
`session.background_tasks` event. A `session.status` event without a count
keeps the processes. A failed status clears them. Do not detect background
processes in the client.

#### Watchers

Open `Watch 1 background process` or `Watch N background processes` to see
each watcher ID and its note or command. On a watcher row, press
`C-c C-k` and confirm to ask the agent to call `sys_watch_cancel`. This
sends a chat message and can use a model turn. Elsewhere in the
conversation, the key still interrupts the session.

The list shows the last state in the loaded transcript. A successful
`sys_watch_set` adds a watcher. A cancellation result of `cancelled` or
`not_found` removes it. A runner notice also removes a watcher when it
expires, fails, or fires once. A repeating watcher stays after it fires.
The runner can restart without sending a notice, so a row can be stale.

#### Session state blocks

These blocks have no fold:

- **Compaction** shows `Compacting conversation` while the server compacts
  the conversation, and is busy while it shows. Hide it when compaction
  completes or fails, and after a snapshot. A completed compaction adds a
  transcript block. See
  [transcript-rendering.md](transcript-rendering.md#blocks-and-folds).
- **Sandbox provisioning** shows the stage of a managed sandbox while the
  agent starts: `Provisioning sandbox`, `Cloning repositories`,
  `Connecting host`, or `Starting agent`. It is busy in these stages. When
  provisioning fails, show `Sandbox provisioning failed (ERROR)` in the
  error face. When the provider needs user action, show the server's
  instructions, or `Sandbox provisioning needs your attention`, in the
  `omnigent-status-attention` face. Hide the block when the sandbox is
  ready. See
  [session-tree.md](session-tree.md#managed-sandbox-provisioning).
- **Reconnection** shows `Reconnecting session` while a send waits for the
  session to reconnect, and is busy while it shows. See
  [reconnection.md](reconnection.md).

### Header

Draw the header as an SVG image with these rows:

1. `model [effort] | permission mode | token usage`
2. `Workspace root [host name]`

Show the full workspace root on the second row. Use the session's host
ID to find the host name in the server's host list.
Draw the rows with the pixel size of the default font, and
start the image at the left edge of the text area, so the header lines up
with the transcript. Keep the rows as plain text in
`omnigent-conversation-header-text`, so searches find the values. Draw
the image again only when a row, a header color, or the frame font
changes. The buffer name shows the session name. Omit the
harness and session name from the header. Show
unknown values when they are unavailable.  Update the header from session
snapshots and stream events.

### Boundaries

The conversation implementation must keep separate boundaries for transcript,
request blocks, pending messages, each status block, and composer.
Place request blocks above pending messages. Stream insertion and transcript
refresh must not overwrite request drafts or composer text. Incoming output
must not move point from the composer or interrupt typing. Follow incoming
output with normal Emacs scrolling when needed to keep point visible. Restore
the window's reading position after transcript updates without forced
recentering.

## Transcript state

Merge function calls and outputs by `call_id`. Group consecutive reasoning and
calls when their response IDs match or when all lack a response ID.  Keep each
group at its position in the transcript. Each call keeps its own fold inside the
group. See [transcript-rendering.md](transcript-rendering.md) for display and output size limits.

Unknown stream events are ignored. Ignore is better than error: the server adds event
types faster than any client tracks them.

## Fold state

Keep fold state in a buffer-local hash table. Key an item fold by its item ID.
When a group starts with reasoning, use the first reasoning item's fold key. If
a group starts with a call, use a separate key based on the first call
ID. Preserve fold state across snapshot refreshes. See
[transcript-rendering.md](transcript-rendering.md) for fold presentation.

## Side chat

`omnigent-conversation-side-chat` opens a separate conversation buffer. The
server forks the source history for the agent. The buffer loads session
metadata and displays items from the live stream. Use `/side` or `/btw` in
the composer. Add a question to send it in the new chat once its buffer
becomes writable. See [slash commands](composer.md#slash-commands) for draft behavior.

`omnigent-sessions-side-chat` creates the private fork with `side_chat:
true` and attaches it to the source runner. The source runner must be
connected. In the session list, press `TAB` on the source session to show
its saved side chats alongside any family sessions and subagents. Press
`RET` on a side chat to reopen it. Killing its buffer closes the stream.
The server retains the chat and its history.

When the snapshot identifies the main chat, the empty side chat composer
shows the shortcut for `omnigent-conversation-send-to-main`. An overlay
shows the hint after the cursor in the `shadow` face. It is outside the
editable text and disappears when the composer contains text. Press
`C-c C-s` to request a summary. The side chat agent sends the summary to the
source session with `sys_session_message`. Other Omnigent clients send the
same request. The command keeps the composer draft. It refuses while the side
chat reply is in progress. The header line keeps its session settings.

Lisp callers can bind `omnigent-side-chat-display-action` to nil to keep the
buffer hidden. The command captures the option before the request. Its
optional callback receives the HTTP status and buffer on success. Wait for
the buffer to become writable before inserting text at `point-max` and
calling `omnigent-conversation-send`.

Use `omnigent-side-chat-ask` for one answer without a conversation buffer.
Pass the source session ID, the question, and a callback. The callback
receives the status and the final assistant text or error details.

Both paths use `omnigent-sessions-side-chat` to create the fork. The
bufferless path loads session metadata and waits for the live stream before
posting a user message. The POST callback reports acceptance. The stream
provides the answer through `response.output_item.done`. Native harnesses
report the turn ID through `session.status`. An empty
`response.completed` can acknowledge input delivery before the turn
finishes. If the stream disconnects or the exchange times out, the function
closes the stream and reports the error.

## Harness and session errors

Show a live error as its own transcript item, including errors reported by
`response.error`, `response.failed`, and failed `session.status` events. Treat error
items like other transcript items. On snapshot or reconnect, construct history from
snapshot items only. Do not synthesize history from `last_task_error`, or retain an
error that is absent from the snapshot. Live errors that are not persisted in the
snapshot can disappear on refresh or reconnect. Use the error face for error items.

## Elicitations

An elicitation is a temporary server request, not a conversation item.

### Elicitation APIs

- `GET /v1/sessions/{id}` returns `pending_elicitations` alongside committed
  items. Re-fetch it on open and reconnect.
- The session SSE stream sends `response.elicitation_request` and
  `response.elicitation_resolved` events.
- `POST /v1/sessions/{id}/elicitations/{elicitation_id}/resolve` accepts an
  `action` of `accept`, `decline`, or `cancel`. An approval option can
  include `content` or `_meta`, according to the fields advertised by the
  server. A form answer uses `content`.

One-shot resolve requests follow the [one-shot callback contract](transport.md#one-shot-request-callbacks) for
result delivery, exception handling, and notification ordering. This document
owns elicitation validation, drafts, and pending-state changes, not a separate
callback contract. SSE event handling remains outside the one-shot contract.

### Elicitation state and response

Keep requests and unsent drafts in their conversation buffer, keyed by
elicitation ID. Add or update requests on request events and remove them on
resolved events. Reconcile the snapshot with events as described in
[Buffer and mode](#buffer-and-mode). A request resolved by
another client disappears on its resolved event or the next snapshot.

Build form content with schema property names or question IDs as keys. Use the
question text as the key when the request omits the question ID. Initialize
drafts from schema defaults, but require an explicit submission. Omit unanswered
optional fields. Send `null` only when the schema permits it and the user chooses
it. Validate against `requestedSchema`; reject constraints the client cannot
validate. Preserve drafts across re-rendering.

Disable submission while a resolve request is pending. A successful response
confirms resolution: remove the request and clear its draft. On failure, retain
the request and draft. A resolved event may arrive before the response; removal
by ID must be harmless when repeated.

During submission, report change-hook errors as client warnings. These errors must not
prevent request dispatch, pending-state cleanup, or completion callback delivery. A
synchronous request failure clears pending state and retains the request and draft. On
an uncertain timeout, report failure and retain the request and draft. Do not
automatically retry or reconcile the submission in v1. Retry handling is deferred.
Completion callback errors remain client errors; do not deliver a second result.

Closing a buffer needs no confirmation. A still-pending server request can be
loaded again when the buffer opens. Unsubmitted draft answers are lost. Pending
requests are held in server memory and can be lost on server restart; a request
can also resolve while the buffer is closed. Do not promise recovery in those
cases.

Show a child request in the child conversation and in each ancestor conversation
where the server mirrors it. Use `params.target_session_id` to send the answer
to the child from an ancestor buffer. The server sends a resolution event to
each conversation so each buffer can clear the request. The session tree shows
pending requests as attention markers. See [the session list
design](session-tree.md#session-list).

### Elicitation presentation

Give each request an action-specific heading, such as `Approval
required` or `Question`.  Show each pending request only in a separate
inline block between the transcript and the composer, in arrival order
with the oldest first. Remove the whole block when resolution is
confirmed; retain it if submission fails. Elicitations are temporary
requests, not transcript items. Do not move point when a new request
arrives. Use the same display indentation as transcript
messages. Format the heading and reason as Markdown. Show the command
in a fenced code block and the working directory as inline code in a
block quote when the request includes them. Show the whole native call
when the request includes it, because `content_preview` is cut off. Take
the command from `tool_input.command` when `command` is absent. Show the
`tool_input` description when it differs from the reason. Show the
remaining `tool_input` fields as a JSON block. List
`networkApprovalContext`, `additionalPermissions` and `environmentId`
under `Grants requested`. Show a Claude `file_edit` as a `diff` block
under its file path. Codex posts a pending file change to the
transcript before its approval. Use the request message as
the prompt for questions and for approvals without a reason or
command. Show `Approve` and `Decline` for approvals and `Submit` and
`Decline` for questions. Treat an internal `/approve/...` URL as an
approval page. When a Claude MCP request (`policy_name`
`claude_native_mcp_elicitation` or `claude_sdk_mcp_elicitation`) has an
`http` or `https` URL, show the link under a `Link request` heading with
`Allow link`, `Decline` and `Cancel` actions. Each action sends its action
with no `content`. Explain that allowing gives consent to open the link and
that authorization finishes on the external page. Open the link with
`browse-url` on the user's machine. Show any other external URL as a browser
link without in-buffer response actions.

Use normal Emacs widget navigation, including `TAB` between fields and actions.
Show editable form fields, including boolean and selectable options. Label
choices with titles from `oneOf` or `anyOf` constants, or with `enumNames`.
Show an `array` field of choices as a checklist. Treat an empty string,
`false` and `0` as answers. Show an
editable field for an `isOther` option. Mask secret input: keep its clear value
in request state, not buffer text, undo history, or the transcript. Indicate all
invalid fields and their errors, and move point to the first invalid field.
During submission, keep the request visible, disable its response actions, and show
`Submitting...`. Remove it only after server confirmation or a resolved event. Request and draft state, validation,
and server interactions are described above.

### Elicitation checks

Check request and resolve events around snapshot loading, duplicate resolution,
failed submission, and reopening a buffer with a pending request. Check that
unsent drafts are not sent or restored on reopening.

## Non-goals

- No full client-state recovery after reconnecting or reopening a conversation. Recover
  the server's current committed history and pending inputs, not earlier local labels,
  unmatched submission records, or removed pending text. Preserve drafts only while the
  existing buffer remains open.
- No editing or resending past messages.
- No client-side event replay or recovery of history absent from the snapshot.
  Comparing rendering inputs to preserve unchanged blocks is presentation work.
- No reordering of queued messages and no cancellation of steered messages.

## References

- [Omnigent server
  API](https://github.com/omnigent-ai/omnigent/blob/main/omnigent/server/API.md)
  - session events, stream events, interrupt semantics
- [Transport design](transport.md)
- [Composer design](composer.md)
- [Transcript rendering design](transcript-rendering.md)
- [Session tree design](session-tree.md)

## Checks

Check mode activation with and without a session ID, reuse without restarting the
stream, reopening from a snapshot, send failure draft preservation, and event/snapshot
overlap. Check that closing a buffer stops its stream without stopping the session.
See [composer checks](composer.md#checks) for sending and queues.
