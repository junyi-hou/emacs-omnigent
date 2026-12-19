# Workspace paths

Transcript links and attachment buttons open local read-only copies of
workspace files. The client uses the session's authenticated Workspace API
relay and falls back to the session filesystem REST endpoint. It needs a
workspace-relative path. For an absolute transcript link inside the
workspace, the client uses the session snapshot's `workspace` field to
compute that path.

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

## Workspace patches

The client requests the changed paths from `GET /v1/sessions/{id}/resources/environments/default/changes`.
It fetches each path's before and after contents from the corresponding
`diff/{path}` endpoint. It uses the local `diff` executable to combine them
into a unified patch relative to Git HEAD. An individual request can fail if
the workspace changes during the fetch.

## Workspace commits

The commit picker reads `ListBranchCommits` through the Workspace API
relay. It lists at most 200 commits beyond the default branch. For the
selected commit, the client resolves the parent with
`ResolveWorkingCopyBase`, using the revision comparison `<sha>^` to
`<sha>`. A root commit uses the Git empty tree as its base. The client
then reads the patch from `ReadComparisonPatch` and follows its pages.
The host names files that are too large to send in a trailing comment.
