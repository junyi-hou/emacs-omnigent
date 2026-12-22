# Emacs Transport Design

**Status:** REST, SSE, session-updates WebSocket transport, connection setup,
and connection reset are implemented. Independent checks verified recovery
after laptop suspend and over a remote network. The transport implementation
is [omnigent-transport.el](../omnigent-transport.el). The existing interactive
entry points are in [omnigent.el](../omnigent.el).
[reconnection.md](reconnection.md) defines the client-outage recovery flow,
including stale-connection detection, the subscription gap, and manual recovery after
snapshot failure. Temporary snapshot failures retry automatically.

Transport owns the input and output protocols and their implementation: server
connections, requests, response parsing, SSE, and WebSocket frames. It exposes client
APIs for the other components to call. It forwards parsed data and request outcomes
without managing session-list state, reconciling conversation items, or rendering
UI. Those components process the data they receive.

[session-tree.md](session-tree.md) owns session management and list state;
[conversation-buffer.md](conversation-buffer.md) owns conversation state and
elicitations; [composer.md](composer.md) owns message input and sending;
[workspace.md](workspace.md) describes workspace file access. The [design
index](README.md) lists every document.

## Connection entry points

- `omnigent-start-server` runs
  `omnigent host --server "" --background --no-open --non-interactive` to start or
  reuse the local server and execution host. The empty server argument forces local
  mode, even when the CLI has a saved remote-server default.
- `omnigent-connect` selects an existing local or remote server URL without starting
  any local process. Session creation works on the connected server regardless of
  who started it. It discovers execution hosts and workspaces through REST, not the
  local CLI. Host and workspace selection belongs to [session-tree.md](session-tree.md).

## What the server offers

- REST endpoints under `/v1/sessions` for create, get, post-event, fork, delete, and
  file resources. One-shot request and response.
- `GET /v1/hosts` lists execution hosts owned by the caller, with online/offline status.
  It does not identify a default host. `GET /v1/hosts/{id}/filesystem` lists that host's
  home directory; `/filesystem/{path}` lists a native directory path. Listings include
  entry names, paths, types, and `has_more`; request further pages with `after`.
  These requests work before a session or runner exists.
- A session stream at `GET /v1/sessions/{id}/stream`. It is Server-Sent Events (SSE) and
  a live tail only: no replay, no sequence numbers, no `starting_after` parameter. The
  API document shows the stream ending with `data: [DONE]`; see the `[DONE]` ambiguity
  in the session-stream section.
- A live-only stream without replay or sequence numbers. The conversation layer owns
  snapshot and stream reconciliation.

## Decisions

### REST: `url-retrieve`

Use the built-in `url-retrieve` for one-shot requests. `omnigent-transport-request`
handles JSON encoding and response parsing. The endpoint helpers cover session
snapshots, top-level lists, child lists, and posted events.

Follow the [one-shot API callback design](transport.md#one-shot-request-callbacks) for result
arguments, success detection, validation, error presentation, notification
ordering, and callback lifetimes. That document owns the common request-result
contract; this document owns its transport implementation.

### Session stream: a `curl` subprocess

Run `curl -N <url>` as an Emacs subprocess. Attach a process filter to the curl
process. The filter splits the process buffer on blank lines (SSE frame boundary) and
parses `event:` and `data:` lines. Keep partial frames in the buffer between filter
calls.

curl is an external dependency, not a guaranteed platform tool. At connect time, check
`executable-find`. If curl is missing, refuse to open a session stream and report an
error that names curl as the requirement. REST through `url-retrieve` keeps working
without it.

curl handles chunked transfer, TLS, and proxies. Emacs code parses only complete
frames. Set `omnigent-server-url` to the canonical server URL because curl does not
follow redirects.

Like the web UI, limit each SSE request to 270 seconds so it can reconnect
before the gateway cuts the stream at about 300 seconds. Suppress curl errors
after live traffic and report failures before the stream receives traffic.

Treat a `[DONE]` frame and a curl process exit as a connection close. A
conversation reconnects with a one-second minimum delay and capped backoff
for failed connects when the [retry rule](reconnection.md#retry-rule)
allows it. Otherwise it waits until the rule allows it again, a prompt, or
a manual reconnect. The snapshot callback runs after each connection
starts. The conversation layer reconciles snapshot items and stream
events.

The transport builds the session snapshot in this order:

1. Fetch session metadata with `GET /v1/sessions/{id}?include_items=false`.
2. If a side chat or subagent has no `host_id`, follow its parent chain with
   metadata requests. Use the first host ID found. If the lookup fails or finds
   no host ID, continue with the host unknown.
3. If the caller requests history, fetch pages from `/v1/sessions/{id}/items`
   up to `omnigent-transport-history-limit`. Return items in chronological
   order. If the caller skips history, return an empty items array.

### Session updates: the session-updates WebSocket

Provide a subscription to `WS /v1/sessions/updates`. The session-management component
decides when to subscribe and processes the frames. The connection uses the GNU ELPA
`websocket` package, which this project declares as a dependency.  `url-retrieve` cannot
speak WebSocket, and the protocol needs bidirectional watch-set updates.

`omnigent-transport-start-session-updates` takes a frame callback and an optional error
callback. The frame callback receives one parsed JSON frame. The error callback receives
an error string. The function returns a handle.
`omnigent-transport-set-session-updates-watch` replaces the full watch set. It accepts
up to 500 session ID strings. The transport sends the current set when the connection
opens and re-sends it after reconnect. It stores watch-set changes made while the
connection is opening. `omnigent-transport-stop-session-updates` closes the connection
and stops reconnects.

The connection uses the `ws` or `wss` scheme that matches the server URL.  A missing
`websocket` package produces an error that names the package. REST and SSE transport
code does not load WebSocket functions until a connection starts.

See [session-tree.md](session-tree.md) for the caller's list refresh and frame handling.

## Server connection and request lifecycle

A server connection is the client's association with one server URL, not a single
socket. The session-updates WebSocket is scoped to the server and user, not to one
session. The client also makes REST requests and can open a separate SSE stream for each
conversation buffer.

The WebSocket does not provide the initial session list. Its snapshot contains only the
IDs in the watch set supplied by the client; an empty watch set gives an empty
snapshot. Session management opens the WebSocket, fetches the initial list with REST,
and builds watch sets from fetched session rows and open conversations. Each
WebSocket supplies updates for up to 500 IDs. Reconcile the lists
with REST as described in [session-tree.md](session-tree.md).

V1 supports one server at a time. Keep global connection state with the server URL, the
session-updates handles, open session-stream handles, and a connection generation to
invalidate outstanding callbacks. This is transport state, not a globally selected
session. Before connecting, including to the same URL, stop the old WebSockets, session
streams and reconnect timers; invalidate callbacks; and reset server-specific client
state. Then establish the new association and load its list. Conversation buffer cleanup
belongs to [conversation-buffer.md](conversation-buffer.md). If list loading or the
WebSocket fails, report the failure; do not claim watched sessions are up to date.

The server protocol does not require a single global server. Separate URLs and
connection state could support multiple servers; that support is deferred.

Requests and stream handles belong to the connection on which they started.  Cancel
outstanding work where possible; discard late callbacks from the old connection so they
cannot affect the new connection. Report HTTP failures, transport failures, and
uncertain timeouts distinctly. A timeout does not prove that a mutating request failed;
do not automatically resend it. The caller owns its draft and decides how to present the
outcome.

## Public APIs

The following transport functions are implemented in `omnigent-transport.el`:

- `omnigent-transport-reset` stops registered streams and invalidates outstanding REST
  callbacks before a server change.
- `omnigent-transport-request`, `omnigent-transport-get-session`,
  `omnigent-transport-list-sessions`, and `omnigent-transport-post-session-event` issue
  asynchronous REST requests.
- `omnigent-transport-start-session-stream` and `omnigent-transport-stop-session-stream`
  manage a session SSE handle. The existing start function also requests a snapshot
  after each connection attempt and invokes the supplied snapshot callback.
- `omnigent-transport-refresh-session-stream` requests another snapshot without
  restarting SSE. It invokes the connection callback before loading, so the conversation
  buffers live events during the refresh. It enforces one active snapshot operation per
  handle and coalesces refresh requests received during a read. It does not
  automatically retry a failed snapshot. A composite deadline and operation identity
  prevent late responses from changing recovered state.
- Session stream startup accepts an optional state callback with `connecting`,
  `connected`, or `disconnected`. Connected means a complete stream frame arrived, not
  that the snapshot/event handoff is gap-free. Inactivity and scheduling-gap watchdogs
  reconnect SSE and WebSocket handles without resetting the server association.
- `omnigent-transport-start-session-updates`,
  `omnigent-transport-set-session-updates-watch`, and
  `omnigent-transport-stop-session-updates` manage the session-updates WebSocket.

`omnigent-connect` and `omnigent-start-server` are existing interactive entry points in
`omnigent.el`, not transport functions. `omnigent-connect` resets the old transport,
then starts the frontend and session management. Session management opens the
session-updates WebSocket and loads the session list.

## Authentication

Authentication has two paths. The client selects a path based on whether
`omnigent-auth-token-function` is set. This design removes
`omnigent-auth-method`.

When `omnigent-auth-token-function` is set, the client calls it before
each REST request, SSE connection, or WebSocket handshake. The function
takes no arguments and returns a bearer token. The client reports an empty
token or an HTTP 401 as an authentication error. The function owns token
renewal.

When the function is unset, the client uses the login token cached for the
server. If there is no cached token, the client starts without
credentials. Both paths send a bearer token in the same header:

```text
Authorization: Bearer <token>
```

The `omnigent-extra-headers` option applies to all three transports. Each
value is a string or a function. The function receives the session ID, or
nil when the request has no single session. A nil return omits that
header.

### Password login

When the token function is unset, a confirmed HTTP 401 starts password
login. This applies to a REST response, an SSE connection response, and a
WebSocket handshake response. Each transport must make the HTTP status
available to the authentication code. A generic curl failure or connection
error does not start login.

For a remote server, use HTTPS for password login. Prompt for the username
and password, then send them as JSON to `POST /auth/login`. Read the
`token` field from the successful response. Cache the token in memory by
server scheme, host, and port. Keep the password out of the cache and keep
both credentials out of logs.

For each server, share one login attempt across requests and connections
that receive a 401. Discard the token only if the 401 rejected the token
currently in the cache. If another request already obtained a replacement,
use it without another prompt.

After login succeeds, retry each rejected request or connection once with
the new token. If login fails, the user cancels, or the retry receives
another 401, stop the attempt and report the result. A 401 from the login
endpoint is a login failure.

## Event dispatch

`omnigent-transport-start-session-stream` calls the event callback with the SSE event
name and parsed JSON payload. The caller dispatches on the payload's `type` field. The
WebSocket callback likewise receives parsed frames; its caller interprets frame types
and updates session-list state.

## One-shot request callbacks

This section defines the client contract for one-shot HTTP requests and
composite data operations. It does not define SSE or WebSocket subscription
callbacks. Transport owns protocol implementation; feature modules own response
processing and state; frontends own presentation.

Use this flow for one-shot operations:

```text
Collect local input
  -> dispatch an asynchronous request
  -> receive (STATUS BODY) in a callback
  -> process data, update state, report failure, or present the next prompt
```

- Transport owns request encoding, response decoding, response-buffer cleanup, and
  invalidation after a server change. It does not update feature state or display
  request errors.
- Endpoint helpers construct requests and forward results. Composite operations
  can make several requests and produce one derived result.
- Processing callbacks interpret endpoint data and apply state changes. Keep this
  processing separate from request dispatch. A named handler or a local callback
  is sufficient; no generic dispatcher is required.
- Commands collect user input and choose how to present results. When a prompt
  requires remote choices, fetch them asynchronously before presenting the prompt.
  Show an echo-area message during the fetch. Completion tables must not wait for
  network output; they can use cached results and refresh when a listing arrives.
- Local UI continuations can receive selected values instead of `(STATUS BODY)`.
  A selection continuation is not a request-result callback.

### Result contract

Request-result callbacks receive exactly two arguments: `(STATUS BODY)`.

| STATUS | Meaning | BODY |
|---|---|---|
| HTTP integer | An HTTP response is available. | The decoded response, or the operation's documented success value. |
| Transport status plist | No HTTP status is available; transport forwards the `url-retrieve` status plist. | Response content, if any. |
| `nil` | Client-side response processing failed. | An error description string. |

Use `omnigent-transport-success-p` for HTTP success detection. Only integer
codes from 200 through 299 are successful. Acceptance of a request does not
prove that an agent turn, interruption, or other background server action has
finished.

Raw requests return parsed JSON when possible, raw response text otherwise, and
nil for an empty body. JSON objects become alists with symbol keys; arrays
become vectors. JSON null becomes nil, and JSON false becomes `:json-false`.

Each composite operation documents its derived success value.
On an HTTP or transport failure, forward the original status and body unchanged.
Do not invent an HTTP code for a local failure or turn a failed request into an
empty success.

The callback is the result interface. Function return values are not documented
result or cancellation handles. Callers must not depend on incidental retrieval
buffers or the return value of a composite operation.

### Validation and error presentation

The server owns domain decisions and remote filesystem validation. Processing
code checks the response fields needed for safe use before changing state or
presenting choices. Check required arrays and identifiers, not a second copy of
the complete server schema. Keep these checks in the feature module, not in the
shared transport request function.

A missing array is not an empty array. A malformed list response must preserve
existing state, including its truncation indicator. Report a client processing
failure instead. An explicit empty array is a valid empty result.

Keep the status and body until the command or frontend presents the outcome. Use
`omnigent-transport-error-message` for common error text. It includes the status
and prefers server `detail` or `error` fields, with the response body as
fallback. It formats text only. Callers choose an error hook, an echo-area
message, or another presentation method.

### Exceptions and notifications

Input validation and synchronous request setup can signal errors instead of
invoking a result callback. If an owner sets pending state before dispatch, it
must clear that state when setup fails. Preserve unsent drafts and the original
setup error.

Catch expected processing failures around the processing code only. Do not
convert an exception from a consumer callback into an operation failure or call
the consumer again with that exception. Consumer exceptions remain client
errors.

Complete required state changes before notifying observers. Notification errors
must not prevent pending-state cleanup or completion callback delivery.
Elicitation submission reports change-hook errors as client warnings so dispatch
and result handling can continue. It does not suppress external callback errors.

A mutation callback can schedule a list refresh. The mutation result does not
wait for that refresh to finish. A refresh failure must not hide the original
mutation result. Observers use the list's change hook to learn when refreshed
state is available.

### Lifetime and callback context

Deliver at most one result per operation. This is not a guarantee that every
call eventually invokes its callback. Setup can fail synchronously, and lifetime
checks can discard a result.

- Transport discards callbacks from an earlier server generation.
- State owners reject obsolete results, such as an older list refresh.
- Buffer-owned handlers check that their target buffer is live. They can discard
  results after that buffer dies, including any external callback they own.
- Prompt-owned completion handlers discard results after the prompt closes.
- Recheck server identity after user prompts, because prompts allow other events
  to run before the workflow continues.

These checks have different owners and purposes. Do not replace them with a
shared token solely for uniformity. Discarding a result does not cancel or undo
a server mutation.

Callbacks must not depend on the current buffer. Raw transport callbacks run in
a temporary response buffer. Buffer-owned handlers capture their target and
restore its context explicitly. Transport removes its response buffer even if a
callback changes buffers or signals an error.

### Retries and deadlines

One-shot requests do not automatically retry mutations. A lost response or
uncertain timeout does not prove that the server rejected a write. Preserve
unconfirmed drafts and report the uncertain outcome instead of resending.

There is no common application-level request deadline today. If deadlines are
added, implement them in transport rather than introducing synchronous wait
loops or separate timeout policies in each feature. Persistent connection
recovery is outside this contract; see [reconnection.md](reconnection.md).

### Checks and feature contracts

Regression checks must cover malformed responses without state loss, retained
server diagnostics, notification failures, callback exceptions, stale results,
and asynchronous selection with mocked user input. Check HTTP success range
endpoints and non-integer failure statuses through the shared predicate.

Feature documents specify payloads, state changes, and owner lifetimes without
redefining this common contract:

- [Session management](session-tree.md)
- [Conversation buffers](conversation-buffer.md)
- [Composer](composer.md)
- [Workspace](workspace.md)

## Non-goals

- Do not stream SSE through `url-retrieve`.
- Do not add endpoint-specific policy to the shared request helper.
- Do not implement client-side replay. The server has none; the conversation layer
  handles the incomplete snapshot/stream handoff.

## Checks

Run `make test` for the unit tests. The transport unit tests use a mocked
WebSocket connection to check URL, watch messages, frame parsing, and
reconnect behavior.

## Open decisions

1. Whether the SSE parser needs an `Accept: text/event-stream` header workaround for any
   Emacs-side proxy in front of the server.

## References

- [Omnigent server
  API](https://github.com/omnigent-ai/omnigent/blob/main/omnigent/server/API.md) —
  stream endpoint, stream events, reconnect contract
- [curl manual](https://curl.se/docs/manpage.html)
