# Composer Design

**Status:** Implemented in `omnigent-conversation.el` and `omnigent.el`. This
document covers the editable composer of a conversation buffer: sending,
steering and queuing, mentions, quotes, attachments, and slash commands.
[conversation-buffer.md](conversation-buffer.md) owns the buffer, the transcript
state, and side chats. [transport.md](transport.md) owns requests and the
[one-shot callback contract](transport.md#one-shot-request-callbacks).

## Delivery modes

Each send uses one of two delivery modes. A steered message goes to the server
immediately: the server starts a turn or delivers the message to the running turn at
its next checkpoint. A queued message stays in the buffer until the running turn ends;
see [Queued messages](#queued-messages). Show steered and queued messages in the
conversation buffer. Steered messages are read-only. Queued messages can be edited,
steered, or deleted until they are sent.

## Composer and sending

The composer stays editable while the session loads and after a stream
disconnect, a snapshot failure, or session removal. Session permissions and
sandbox state restrict server writes. Sending starts recovery for a
disconnected or recoverable session. Interrupt and elicitation submission
require a live stream and a valid snapshot.
Session status alone does not block typing. Send and interrupt requests follow
the [API callback design](transport.md#one-shot-request-callbacks). Transport delivers outcomes; conversation
callbacks own draft updates and outcome handling. Keep the draft until a successful
POST. On failure or uncertain timeout, preserve it and report the outcome. Do not resend
a potentially accepted message automatically.

Type `@` in the composer and invoke completion to see workspace files, cached sessions,
and the current session's subagents. Session choices show their title, type, and
ID. Select a session to insert an inline `@title` button. Activate the button in the
composer or transcript to open the session. Press Backspace immediately after a mention
in the composer to delete it. On send, the agent receives the session ID and a tool
hint. The transcript hides the hint. Server access rules still apply.

- **Send** steers or queues the composer text; see [Queued messages](#queued-messages).
  A steer posts `{"type":"message",...}` through
  `omnigent-transport-post-session-event` without checking session status. The server
  accepts or rejects the request. Report a rejection and keep the draft.
- **Accepted messages** remain visible after the server confirms acceptance. Trust the
  server response and its identifiers: render a committed item as history, or show a
  pending input with a `[steering]` label. A `queued: true` response can also include an
  already-persisted `item_id`, so the flag alone does not distinguish these states. A
  successful HTTP response can report denial; do not treat that as acceptance. Do not
  infer message state from session status.
- **Pending messages** are separate from committed history and retain server queue
  order. See [Pending message presentation](#pending-message-presentation).
- **Consumption**: dispatch `session.input.consumed` from the existing session SSE
  stream. Store the server-provided pending ID with each pending item. Match the event's
  `cleared_pending_id` to that ID when possible. An explicit but unmatched pending ID
  must not trigger FIFO removal. If the committed item is already in the snapshot or
  transcript, remove only an exactly matched pending entry. For a new committed item
  without a pending ID, use the web frontend's FIFO fallback for eligible user messages;
  do not remove a pending message for a system marker or an unsent draft. Render the
  event's committed item in read-only history, deduplicated by `item_id`, and remove the
  `[steering]` label. Do not poll or POST to check consumption. Keep submission order in
  the buffer-local pending state; no separate temporary ID is required. The POST
  callback retains a stable item reference and must not recreate an item already
  consumed before the response arrived. Do not infer consumption from an interrupt or a
  status change. If the send outcome is unknown, show an explicit unconfirmed label
  rather than claiming acceptance.
- **Refresh and recovery**: the server is the single source of truth. On a
  successful snapshot refresh, replace committed history and pending-input data
  with server state, then reconcile buffered live events. Update displayed
  transcript blocks by item ID; replacing data state does not require
  replacing unchanged text. Render snapshot pending inputs with `[steering]`
  labels in server order. A refresh does not change queued messages. Do not merge unmatched local submission records back
  into the recovered queue. A previously queued message can appear as
  committed history or be absent from the recovered state. Full recovery of
  earlier client state is not required. Preserve composer text across
  refreshes in an open buffer. Keep the composer editable during automatic
  snapshot retries. If recovery invalidates the buffer, stop applying live events
  and report the error. Keep the draft available for another send attempt.
- **Uncertain sends**: keep the composer draft and show a persistent warning that the
  server may have accepted it. Do not automatically resend it. A failed or uncertain
  send must not appear as confirmed queued input.
- **Interrupt** posts `{"type":"interrupt","data":{}}`. After `session.interrupted`, the
  buffer marks the turn as interrupted and refreshes pending input state. An interrupt
  does not itself confirm that pending inputs were cancelled or consumed. The refreshed
  snapshot determines which messages remain visible. No dedicated copy or correction
  command is required.

The installed Omnigent 0.21.0 server publishes consumption events on the session SSE
stream and includes pending inputs in snapshots. The stream has no history replay, so
refresh the snapshot after reconnect and after interrupt; buffer live events during the
snapshot as described above. Check the exact identifiers and interrupt behavior for each
supported harness before implementation.

### Queued messages

`omnigent-conversation-default-delivery` selects `steer` (the default) or `queue` for
`C-c C-c`. `C-u C-c C-c` uses the other mode for one message. When the session has no
running turn, both modes send immediately. A session has a running turn while its
status is `running` or `waiting`, while it has an active response, or while a steered
message is still pending on the server.

The queue lives in the buffer, in send order. It is not sent to the server, so other
clients do not see it and it is lost with the buffer. Killing the buffer asks with
`y-or-n-p` when the composer or the queue is not empty. A queued entry keeps the
composer text, attachment paths, and attachment-free prompt; sending it later uses the
same dispatch as the composer, including slash commands.

When the turn ends, send the first queued message as a steer. Send the next one only
after that turn ends. Each queued message shows a `[queued]` label and these keys,
active only while point is on the message:

- `e` opens the message in an edit buffer, displayed with `pop-to-buffer`. `C-c C-c` saves the edit and
  `C-c C-k` discards it. The message keeps its place in the queue. The edit buffer works
  like the composer: it shows the attachments in a block, completes `@` mentions, and
  `DEL` after an attachment name removes it.
- `d` deletes the message.
- `s` steers the message immediately.
- `r` resumes a paused queue.

While a message is open for editing, it shows `[editing]` and every message after it
shows `[held]`. Messages before it are still sent as turns end. Saving or discarding
the edit releases the hold. `C-u C-c C-c` with an empty composer steers every message
before the hold. An interrupt, a failed response, or a failed session pauses the queue
and shows `[paused]`. `r` on a queued message or any new send resumes it.

The server acknowledges a queued message only when the client posts it. The label shows
the mode: `[queued]` while the buffer holds the message, then `[steering]` from the
server's response, then committed history.

### Pending message presentation

Steered messages are read-only. Show a confirmed pending message with a `[steering] >`
label. Queued messages are held by the buffer and can be edited; see
[Queued messages](#queued-messages). When the server confirms consumption, move the message into normal read-only
history and remove the label. Trust server-reported acceptance and message state. If the
send outcome is unknown, show an unconfirmed state instead. After snapshot recovery,
render the server's current history and pending messages; earlier local labels need not
survive. Use standard Emacs commands to select and copy text; no dedicated copy command
is needed.

## Quotes

Select text from one agent response and run
`omnigent-conversation-quote-response` to insert it as a Markdown block quote at
the end of the composer. The selection must lie within a single assistant
message. Leave point at the end of the quote so the user can keep typing. A
read-only session rejects quoting.

With a prefix argument, collect quotes in a dedicated edit buffer instead.
While that buffer exists, later quotes from the same conversation also go
there. The edit buffer completes `@` mentions as the composer does, with
completed files in an attachment block that moves to the composer or side chat
when the text is sent. In the edit buffer, `C-c C-c` appends the text to the
composer draft and sends both together, `C-c C-s` sends the text in a new side
chat, and `C-c C-k` discards the quotes. During a running turn, both send
commands steer or queue as `omnigent-conversation-default-delivery` says. A
prefix argument uses the other mode.

## Attachments

The composer keeps attachments in a block after the draft text, headed by
`[Attached (files): ...]`. An attachment is a workspace path, optionally with a
line range, or an uploaded file. Activate a workspace path to open the file as
described in [workspace.md](workspace.md). `DEL` after an attachment deletes
it. A queued message keeps its attachments.

- `omnigent-conversation-upload-file` uploads a regular local file through the
  session API and attaches the returned file ID. Images are sent as
  `input_image` and other files as `input_file`. On failure, report the error
  and leave the draft unchanged. Reject remote files; attach them by workspace
  path instead.
- `C-y` in the composer runs `omnigent-conversation-paste`. It uploads a file
  or an image from the clipboard. It accepts one file from a `text/uri-list`
  selection and rejects several. It uploads PNG, JPEG, WebP, and TIFF images
  through a temporary file. Otherwise, and with a prefix argument, it yanks
  text as usual.
- `omnigent-attach-file-to-session` adds a reference to the visited file or
  the active region to a matching session's composer. See [Attaching
  files](workspace.md#attaching-files).
- Saved PR review comments can be attached from a diff. See [Review
  comments](pull-requests.md#review-comments).

## Slash commands

**Status:** Proposed. This section defines command dispatch in the composer.

### Dispatch

When the user submits the composer with `C-c C-c`, check for an Omnigent command.
Omnigent owns the command names in the inventory below. An Omnigent command takes
precedence when a harness defines the same name.

Recognize a command only at the start of the composer. The name ends at the first
space, tab, newline, or end of input. Match the name exactly and case sensitively.
For an owned command, spaces and tabs after the name separate it from its argument.
Trim spaces and tabs around the argument. Treat an empty argument as absent. An
owned command with a newline is invalid: report the error and keep the draft.
Do not send an invalid owned command to the harness.

After checking owned commands, match the session skill catalog. Send a matched
skill as a structured `slash_command` event. Send all remaining nonempty input
unchanged through the existing message POST. The harness decides how to interpret
that input. Use the existing pending and transcript reconciliation flow for both
messages and skill commands.

### Omnigent commands

The following names belong to Omnigent. Unsupported commands call one shared
no-op handler. It reports that the command is not supported and preserves
the draft. It does not send the text to the harness. MCP controls and
permission controls are deferred.

| Command | Emacs behavior |
|---|---|
| `/model [name]` | Reuse the existing model command. Select a model without an argument; set the supplied model directly. |
| `/effort [level]` | Reuse the existing effort command. Select a level without an argument; set the supplied level directly. |
| `/compact` | Dispatch from the composer through an internal POST. Reject arguments. No separate interactive function is required. |
| `/clear` | Call a new interactive clear command. Follow the server to the new session, create its conversation buffer, and select it in the current window. |
| `/rewind` | Pick an earlier Claude prompt and open it as a draft in a replacement session. |
| `/context` | No-op. The header line presents context information. |
| `/mcp` | No-op. MCP controls are deferred. |
| `/permissions` | No-op. A permission setting command is planned; harness-specific handling is deferred. |
| `/new` | Call `omnigent-sessions-create` interactively and clear the composer. |
| `/btw [question]` | Alias for `/side [question]`. |
| `/side [question]` | Open a private side chat on the source runner. Send the optional question in the side chat. |
| `/help` | No-op. |

The clear command starts a session with no title or prior context on the same host
and workspace. The server handles session creation. The client opens and selects
its conversation buffer in the current window. The installed server's native clear
path reports the replacement through `session.superseded`; the client must follow
that event and use the replacement session ID. Check other harness paths before
assuming they use the same event. Reject arguments to `/clear` and `/new`.

Rewind requires Claude SDK or Claude Code native and a server that reports
`session_rewind`. Choose an earlier user prompt. The server creates a session
with the history before that prompt and copies the title. Emacs opens the new
session in the same window and puts the prompt and its attachments in the
composer. Emacs hides the original session and archives its subagents and
side chats first. It adds the `[rewined]` prefix to the original title and
archives the original session. It discards any edits to the original draft
and closes that buffer. Both sessions share the worktree. If a request fails,
Emacs shows the original again. Sessions already archived stay archived.

The installed server's `compact` control event forwards only the event type to the
runner. The official frontend instead sends `/compact` as a message for some
native harnesses. Confirm the correct event or message path per harness before
implementation.

The official frontend matches skills from session data and posts a structured
`slash_command` event with `kind: skill`, `name`, and `arguments`. The server asks
the runner to resolve the skill on its host. It records a visible slash-command
item and a hidden message with the skill instructions. It sends the hidden message
to the runner. A resolution error is reported; the server does not fall back to a
plain message in this path. Render the visible skill command as a normal user
message, including its name and arguments. Reconcile its server item ID using the
existing submission and transcript flow. Do not render the hidden message.

Skill discovery is harness-aware. It can include the agent bundle, workspace,
host, and harness-specific skill or plugin directories. The catalog is not one
central list shared by all harnesses. The official frontend has additional prefix
and collision rules; this design uses the agreed Omnigent command precedence.
Use the catalog refresh behavior below.

Reuse `omnigent-conversation-set-model` and `omnigent-conversation-set-effort`.
Pass the complete trimmed argument as the value. Do not prompt again when a value
is present. Let the server validate the value. Both commands use the existing
session setting endpoints and obey the conversation's read-only state. Reset values
need a separate path: a missing argument currently opens a selector, while a reset
requires a JSON null setting.

These functions report request outcomes through messages. Preserve their existing
interactive behavior. A successful HTTP response means the server accepted the
request; it does not prove that a later background change completed.

### Skill catalog discovery

Fetch `GET /v1/skills?session_id=SESSION_ID` for the current conversation. The
server uses the session's host, workspace, agent bundle, and skill filters. The
request requires session edit access. The host must be online and ready.

The response contains a `skills` array and a `warnings` array. Each skill has a
`name`, `description`, and optional `display_name`. Match the invocation against
skill names. Use descriptions and display names for presentation when useful. The
server and runner load skill contents; the client does not read `SKILL.md`.

A nonempty `warnings` array means discovery is incomplete. Report the warnings;
do not present the catalog as complete. A failed request also does not establish
an empty catalog. If the client cannot determine whether a slash command names a
skill, preserve the draft and report the discovery problem instead of sending it
as plain text. This prevents a missed skill from bypassing the structured route.

Fetch the catalog asynchronously when the session stream first connects. Cache its
skill names for completion at the start of the composer, alongside supported local
commands. Side chats skip this fetch and offer only built-in slash commands
for completion. Report discovery warnings. Fetch a fresh catalog when a slash
command needs skill matching, so dispatch uses current and complete results.

For the `workflow` skill, offer [saved workflow completion](workflows.md#composer-completion)
after the first space. Keep the normal skill dispatch rules.

### Draft and request behavior

For `/new`, clear the submitted command and call `omnigent-sessions-create`
interactively. This uses the quick creation path and its configured defaults.
See [session creation](session-tree.md#session-creation). For `/model` and
`/effort`, clear the submitted command when invoking the existing command.
Preserve later edits.

For other commands, keep the submitted command in the composer during selection
and request processing.
On cancellation, validation failure, setup error, or request failure, report the
outcome and preserve any remaining draft. A transport failure can leave the outcome unknown;
do not retry a mutation automatically. If the server accepts the request, clear
the submitted command only if the composer still contains exactly that text.
Preserve edits made while the request was in flight. Results for a closed buffer or
an earlier server connection follow the lifetime rules in
[the one-shot callback contract](transport.md#one-shot-request-callbacks).

Do not block the UI while fetching choices or sending a request. Prevent a second
submission of the same local command while its selection or request is pending.
Report the pending state when the user attempts another submission. Normal message
submission remains governed by the existing sending state.

For `/side` and `/btw`, clear the original command after the side chat
opens. Preserve any edits to the source draft. If there is a question, put
it in the side chat composer and send it when the buffer becomes writable.
If the send fails, the side chat composer keeps the question. See [side
chat](conversation-buffer.md#side-chat).

### Slash command sources and open decisions

The inventory comes from the installed Omnigent web frontend bundle
`NewChatDialog-Cw9Z1J88.js` and its dispatch in `index-CzcMPENv.js`, plus
`server/routes/sessions/routes_events.py` and `_sessions/helpers.py` in the installed
Omnigent package. The frontend uses capability checks and does not offer every
command for every session. Its `/compact` and `/clear` behavior depends on the
harness; the server also defines `compact` and `clear` session events.

Confirm the compact dispatch and clear replacement event for each harness before
implementation. MCP presentation and permission controls need their own design.
The draft and request rules above apply to setting mutations; other
commands need outcome and cancellation rules appropriate to their action.

### Slash command checks

Check exact command matching, argument trimming, invalid multiline owned commands,
and unchanged forwarding of unknown commands. Check both setting commands with and
without arguments, including cancellation and server errors. Check that an accepted
request clears only the original draft, and that edits during a request survive.
Check read-only and pending states, server changes, and closed buffers. Check that
interactive setting commands still work independently of slash dispatch.

## Checks

Check queued ordering, output insertion above the queue, SSE consumption by ID and FIFO
fallback, system markers, consumption before the POST response, snapshot and stream
overlap, identical messages, interrupt refresh, uncertain sends, and draft preservation.
Replay consumption of A after installing a snapshot with committed A and pending B; B
must remain pending. Check that recovery renders snapshot pending inputs and drops
unmatched local submission records.
