# Workspace paths

Omnigent uses the session workspace directory to locate files in Emacs.
The client can also look up the environment root to open files linked from
conversation text.

The root listing endpoint is:

```text
GET /v1/sessions/{id}/resources/environments/default/filesystem
```

Its directory response includes an absolute `base` path. The session snapshot
from `GET /v1/sessions/{id}` also has a `workspace` field. That field can be
null or contain a path that differs from the environment root.

The workspace picker uses the host filesystem API to validate paths. For a
home-relative path, it gets the absolute directory from a child entry or
finds the directory in its parent's listing. If neither lookup gives an
absolute path, enter one explicitly.

The resolver in `omnigent-host-address-function` takes one alist. It contains
`host_id` and the available session fields. When Emacs has a host listing
from the current connection, the `host` key contains the matching record.
The host record's `name` is a display name.

Update custom resolvers to read the host ID with `(alist-get 'host_id
context)`. The default resolver returns the host in `omnigent-server-url`. A
return value of `localhost` also selects the server host. Use the loopback
address `127.0.0.1` to select the local filesystem explicitly.

To run a command in the current conversation's workspace, bind the directory:

```elisp
(let ((default-directory (omnigent-workspace-default-directory)))
  (project-current))
```

You can also pass a session row explicitly. The helper constructs the path
in Emacs. Commands that access a remote path can start an SSH connection.

During runner startup, a host-only filesystem listing can omit the root.
The client retries that response every half second for up to five seconds.
Disconnecting stops retries.

## Workspace patches

The client requests the changed paths from `GET /v1/sessions/{id}/resources/environments/default/changes`.
It fetches each path's before and after contents from the corresponding
`diff/{path}` endpoint. It uses the local `diff` executable to combine them
into a unified patch relative to Git HEAD. An individual request can fail if
the workspace changes during the fetch.
