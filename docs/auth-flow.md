# Authentication Design

## Status

Accepted for issue #91.

## Decision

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

## Password login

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
