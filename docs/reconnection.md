# Client Reconnection and State Recovery

**Status:** Implemented with unit test coverage. Independent checks verified
recovery after laptop suspend and over a remote network. This document covers
client outages, not execution-host outages or recovery of an agent process
that stops.

[transport.md](transport.md) owns connections and requests.
[session-tree.md](session-tree.md) owns the session list and watch set.
[conversation-buffer.md](conversation-buffer.md) owns transcript reconciliation and drafts.

REST reads and writes follow the [API callback design](transport.md#one-shot-request-callbacks) for
result delivery and invalidation. Composite snapshot reads have a bounded deadline.
Temporary snapshot failures retry automatically with capped backoff. SSE and WebSocket callbacks have separate
subscription contracts.

## Goal and deployment

A user can disconnect Emacs or suspend the laptop while a remote task continues.
After reconnection, the client loads current server state and resumes live updates.
It does not restart the agent or resend earlier requests.

The server and execution host must remain available independently of the laptop.
They can share an always-on remote machine. A client-only outage does not stop the
agent, although an unanswered elicitation can pause its work.

No SSH connection is required if Emacs can reach an authorized HTTP(S) endpoint.
Use a private network or authenticated HTTPS, not an unauthenticated public port.
Remote-server authentication uses a token function or password login. See
[transport authentication](transport.md#authentication).

## Existing behavior and gaps

| Area | Implemented | Remaining work |
|---|---|---|
| SSE | Detect exit, inactivity, and long scheduling gaps. Retry active turns with capped backoff. | Verify deployed proxies. |
| Session snapshot | Serialize bounded composite reads; invalidate on read failure, timeout, or malformed data. | Verify commits during real-server snapshot pagination. |
| Conversation state | Keep the composer editable after a stream disconnect. Reconcile full items by ID. | None for this flow. |
| Session updates | Detect inactivity, reconnect, restore the watch set, and refresh the list on open. | Verify deployed proxies. |
| Initial connection | Reset state, select the server URL, start session updates, and load the list. | None for this flow. |

`curl -N` disables buffering. It does not reconnect or replay events. During laptop
sleep, curl can remain suspended with a socket that no longer works after resume.
A process that still exists is not proof of a live connection.

## Recovery source

The server remains authoritative. Recover committed transcript items, current status,
and outstanding elicitations through REST. Do not build a client-side offline event log.

The SSE interface has no general durable event cursor for replaying every missed event.
Some server versions emit current state on subscription. That is not a guarantee that
all missed text deltas can be replayed. Completed items replace provisional streamed text.

Use the existing metadata and item requests:

- `GET /v1/sessions/{id}?include_items=false` for metadata and pending elicitations.
- `GET /v1/sessions/{id}/items` for paginated committed history.
- `GET /v1/sessions` for the session list; a WebSocket watch snapshot is not the full list.

Respect `omnigent-transport-history-limit`, currently 5,000 items by default. Recovery
loads that bounded window, not unlimited history. Older items remain on the server;
interactive loading of older history remains deferred.

## Reconnection flow

1. Detect a closed or stale connection. Retain the last known state and keep
   the composer editable.
2. Retry automatically with capped backoff when the
   [retry rule](#retry-rule) allows it. Otherwise, reconnect when the rule
   allows it again, when the user sends a prompt, or when the user invokes
   `C-c C-r`. Show the reconnection status block for prompt-triggered
   recovery and retain the draft if reconnection fails. See
   [conversation-buffer.md](conversation-buffer.md#session-state-blocks). Keep at most one active process
   and reconnect timer per stream handle.
3. Start the session SSE request, then fetch session metadata and bounded committed
   history without waiting for the SSE response. Buffer events during the snapshot read.
   Allow only one active snapshot operation per handle, including refreshes after an
   interrupt. Coalesce another refresh request until that operation completes.
4. Keep the existing display while the snapshot loads. After all reads succeed and pass
   validation, replace server-derived history, pending inputs, and pending elicitations
   with snapshot state. Preserve the composer, valid elicitation drafts, point, and fold
   state. Reconcile live events by item and elicitation ID; do not blindly append deltas
   that may overlap the snapshot. Submit a waiting prompt and restore other
   server actions after the same stream receives live traffic and its
   snapshot confirms write access.
5. If any snapshot read or validation fails, invalidate the conversation as described
   below. Retry connection errors, timeouts, HTTP 408 and 429, and temporary server
   errors (500, 502, 503, and 504) when the retry rule allows it. Preserve drafts
   during each retry.
6. Report stream failures. Restore the WebSocket watch set and refresh the session list
   when its connection opens.

Each conversation recovers independently. Follow the frontend policy: do not
add stale-state visual indicators in v1.

### Retry rule

One rule controls each automatic reconnect of a conversation. A
conversation may reconnect automatically only when both conditions are
true:

1. The server is reachable. The session-updates WebSocket is connected, or
   no WebSocket exists. While the WebSocket is down, its own reconnect loop
   is the only retry loop.
2. The conversation has an active turn, or a window of a visible frame
   shows its buffer. The frame does not need focus.

Apply the rule when the SSE stream closes (including the planned close
after 270 seconds), when a snapshot read fails with a temporary error, and
again when a scheduled snapshot retry fires. A hidden idle conversation
does not reconnect, to save resources.

When the rule stops a retry, resume recovery when the rule can become true
again: when the WebSocket opens, check each open conversation; when a
buffer becomes visible, check that conversation. Explicit user actions
(`C-c C-r`, a send, `omnigent-refresh-all-connections`) always try once.

### Conversation visibility

Check the conversation when its buffer becomes visible, for example when
the user switches to it, reopens it from the session list, or restores its
frame. If SSE disconnected, or a temporary snapshot failure is waiting
for the retry rule, restart the stream and load a fresh REST snapshot.
The snapshot keeps point, so the user can find the new content after it.
Leave a pending retry or an active recovery alone. Do not retry a snapshot
failure that is not temporary.

If SSE is connected, keep the stream open. Refresh only the REST snapshot
when the cached session row has a later `updated_at` than the last successful
snapshot. Equal or missing timestamps do not trigger a read. This comparison
can miss changes within the same second or changes that do not update the
timestamp. Live events can also have delivered the changes already.

### Subscription readiness and overlap

Spawning curl does not establish an SSE subscription. HTTP response headers alone
are not sufficient unless the server contract guarantees registration before them.

Follow the official web frontend's request ordering: start SSE first, but do not wait
for its response before requesting the snapshot. A proxy can delay SSE headers while no
events arrive. Starting the request does not prove that the server registered the
subscription before the snapshot. An item committed after the history read but before
subscription registration can be missed. We accept this potential gap because the
official frontend uses the same request ordering. This design does not guarantee
gap-free recovery. Closing that gap requires a verified server guarantee or a server
contract change.

The web frontend processes live events during its snapshot request and merges the
snapshot by item ID. This client buffers events during snapshot loading. During
reconciliation, discard buffered text and reasoning deltas because their overlap with
snapshot text is unknown. Apply full items and lifecycle, input, and elicitation events
in arrival order. An added item cannot replace an already committed item. New live
deltas update provisional items only; snapshot and final items remain authoritative.
Partial streamed text can remain incomplete until a final full item arrives.

The interface also has no shared snapshot/event sequence number. Stable item IDs
support full-item deduplication, but do not by themselves deduplicate text deltas.
Test snapshot/stream overlap explicitly. Do not promise exact token replay; committed
server items are the recovery source when partial text cannot be reconstructed.

### Composite snapshot consistency

The current API does not provide an atomic snapshot of metadata, pending inputs,
elicitations, and the bounded history window. Even `GET /v1/sessions/{id}` with items
included reads metadata and items separately and returns only the latest 100 items. It
cannot replace the paginated recovery reads without reducing the history window. Keep
the existing bounded pagination; do not add a server snapshot protocol in this work.

Installing the result only after all reads pass validation prevents partial client
updates. It does not make the server reads atomic. Check pending-input consumption,
elicitation resolution, status changes, and active-response changes between metadata and
history reads and during pagination. Reconcile buffered events against the result. These
checks do not remove the subscription gap described above.

### Liveness and retry rules

- Omnigent 0.21.0 sends SSE heartbeats every 15 seconds and WebSocket heartbeats after
  30 idle seconds. Check connections every five seconds. Reconnect after 90 seconds
  without traffic, or a scheduling gap longer than 15 seconds. Any stream traffic
  updates the activity time; normal idle heartbeats keep connections alive.
- Allow 30 seconds for the first SSE frame or WebSocket open, and 30 seconds for the
  complete composite snapshot. The transport timeout options control these deadlines.
  Buffer at most 10,000 events or approximately 8 MiB during snapshot loading; the
  conversation recovery options control these limits.
- After laptop resume or a long scheduling gap, restart stale connections through
  their existing handles. Do not call the destructive server-selection reset.
- When session updates reopen after a detected loss (a scheduling gap, inactivity, or a
  failed attempt), close the server's pooled REST connections before the open callback
  runs. Fail pending REST requests with a connection error and do not send them again,
  because the server can have received them. A routine reopen keeps the connections.
- When a GET on a reused REST connection gets 403, close the server's pooled connections
  and send the GET once more on a new connection. A connection opened on an earlier
  network route can get 403 from an IP access list. Report a 403 on a new connection, or
  for another method, as an access failure.
- Give connection establishment and snapshot reads bounded timeouts. Cancel or ignore
  superseded work using connection generations and stream attempt numbers. A snapshot
  timeout invalidates the conversation; late results must not change it.
- Bound temporary event buffering. Overflow invalidates the conversation, just like a
  snapshot failure. Do not discard events and continue as if recovery succeeded.
- Report authentication and authorization failures separately. Do not treat them as
  ordinary network outages or bypass authentication. Authentication recovery needs
  the separate authentication design.
- An unavailable session follows the session-management removal policy: stop its stream
  retries, keep its composer editable, and clear its cached PRs. A missing
  session in the list or a REST 404 can also mean the user lost access.
  Report that the session is unavailable.
- Closing a conversation or selecting another server cancels its recovery work.
  Late callbacks must not revive a stopped stream or update another server's state.

### Failed snapshot and manual recovery

Any failed snapshot read, malformed required data, or snapshot timeout invalidates that
conversation buffer. Stop its stream, reconnect timer, and pending recovery work.
Discard buffered events and reject late callbacks. Preserve the last display and
local drafts. Keep the composer editable. Block server writes while the
conversation is invalid or recovering.

Report the error with its status and diagnostics. Editing a draft does not start
recovery. Sending a draft starts recovery immediately and cancels any scheduled
retry. If recovery is already active, the message waits for it to finish.
Submit the message only after the stream receives live traffic and the snapshot
confirms write access. If recovery fails, report the error and keep the draft
editable so the user can send it again. The user can also invoke `C-c C-r` to
recover without sending.

Temporary snapshot failures can retry automatically with capped backoff.
Keep the composer editable during these retries.

## Drafts and mutating requests

Transient reconnection keeps the existing conversation buffer. Preserve composer
text and drafts for elicitations that remain pending. Refresh the elicitation set
so requests resolved while offline do not remain actionable.

Do not automatically retry messages, interrupts, session creation, or elicitation
answers after an uncertain response. The server may already have accepted them.
Refresh state, preserve unconfirmed drafts, and report the uncertain result. Reconnect
must not become an implicit resend operation.

After Emacs exits, reopening a session loads server state. Restoring unsent drafts,
fold state, or the previous set of open buffers across Emacs restarts is out of scope.

## Ownership and scope

Reuse the existing transport handles, attempt counters, session hooks, and conversation
state. No separate recovery service or generic retry framework is required. Transport
detects connection loss and reconnects streams. It serializes snapshot operations and
forwards their results without automatically retrying failed reads. Conversation
handling retries temporary snapshot failures. For other failures, the user can
start recovery by sending a draft or invoking `C-c C-r`. Session management
refreshes its list and watch set. Conversation handling reconciles snapshots and preserves drafts.
The frontend reports recovery failures without adding stale-state visual indicators.

This work does not manage SSH tunnels, restart servers or hosts, recover lost server
data, or guarantee that an agent continues through a server outage.

## Acceptance checks

- Drop an idle conversation's SSE stream. Confirm the composer stays editable
  and that no reconnect timer is scheduled. Send a prompt and check that the
  reconnect spinner appears and clears when the reply starts. Compare the
  recovered transcript with the server to confirm the prompt appears once.

- Disconnect only the client while a real remote-style server and mock agent continue.
  Let the task finish, reconnect, and compare committed item IDs, order, content,
  and current session status with REST. Each item must appear once.
- Commit items during the subscription/snapshot handoff. Check for missing items,
  duplicate items, and duplicated text under snapshot/stream overlap. Include a case
  that demonstrates the accepted gap before subscription registration; do not treat
  this design as a guarantee against that gap.
- Change pending inputs, elicitations, status, and the active response between metadata
  and history reads and during pagination. Check reconciliation of buffered events,
  including committed A with pending B and duplicate consumption of A.
- Fail or time out a snapshot read while SSE remains healthy, and return malformed
  required data. Check that each failure stops recovery, preserves the display and
  drafts, and reports an error. Edit the composer and check that editing alone
  starts no recovery. Send and check that the prompt waits for both live traffic
  and a valid snapshot. If the next snapshot fails, check that the draft remains
  editable. Deliver late callbacks and check that they cannot revive the invalid
  buffer.
- Request another refresh during a snapshot read. Check that only one snapshot operation
  is active and that successful completion permits a coalesced refresh.
- Overflow the temporary event buffer. Check invalidation without automatic retry.
- Simulate a silent broken socket and laptop resume. Check bounded detection and
  recovery without duplicate curl processes or reconnect timers.
- Add, change, and remove sessions while the WebSocket is offline. Check that REST
  refresh and watch restoration recover the current list within its configured limit.
- Resolve elicitations while offline. Check their refreshed state and preservation
  of unrelated composer text and still-valid drafts in multiple open buffers.
- Close a buffer or change servers during recovery. Deliver late callbacks and check
  that they cannot restart stopped streams or change current state.
- Accept a message on the server but lose its acknowledgement. Reconnect and check
  that the client does not submit the message again.
- Accumulate more items than the history limit. Check that recovery loads the bounded
  window without claiming older server history was deleted.

The conversation command `omnigent-conversation-reconnect` (`C-c C-r`) restarts
the session stream and loads a fresh snapshot without replacing the composer draft.
Successful recovery restores server writes when the stream is connected and
permissions allow them.
