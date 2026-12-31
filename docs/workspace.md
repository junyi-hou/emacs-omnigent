# Workspace Design

**Status:** Implemented in `omnigent-workspace.el`, `omnigent-diff.el`, and
`omnigent.el`. This document covers how the client finds, searches, and
reaches files, paths, changes, and commits in a session's workspace on the
execution host. The session list and conversation buffers only offer entry
points to these features.

## Remote file access

Assume the workspace is on another machine. Reach its contents through the
Omnigent server, not through the local filesystem or TRAMP.

- Read files, changes, and patches through the session's Workspace API relay
  or the session REST endpoints. Routine buffer updates, such as rendering a
  transcript, refreshing the session list, or showing a patch, make no TRAMP
  calls.
- Open a workspace file as a local copy. The copy keeps the session and the
  original server path, so the user can attach the file or selected lines to
  a session. Saving the copy uploads it to that session and path. See
  [Saving files](#saving-files).
- Use the local home directory for the session list, conversations, and diff
  buffers. Skip directory-local settings. Workspace links still use the
  runner's filesystem mapping.
- Keep TRAMP buffers that the user opened working. See [Attaching
  files](#attaching-files).
- A command that the user runs in the workspace directory can start an SSH
  connection. See [Workspace paths](#workspace-paths).

## Workspace paths

Transcript links and attachment buttons open local copies of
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

## Attaching files

`omnigent-attach-file-to-session` adds a reference to the visited file or the
active region to a matching session's composer. For a downloaded workspace
copy, it uses the original session and server path. For a remote file buffer,
it checks whether the file path starts with a session's mapped workspace
directory, including its TRAMP prefix. It compares the path text without
resolving remote symlinks.

## Saving files

Each workspace copy keeps its session, path, and the server bytes used
as the base for edits. Initially, the base is the downloaded file.
Before writing the local copy, Emacs reads the file from the same session.
If the read fails, Emacs stops the save and keeps the edits.

If the server file changed, Emacs runs `git merge-file` locally with the
edited buffer, the base, and the latest server file. No checkout is
necessary. Emacs applies the merge as one undoable change. The latest
server file becomes the new base, even when the merge has conflicts.

- A clean merge continues the save. Emacs reports success after the
  server accepts the upload.
- For conflicts, Emacs stops before writing either file, enables
  `smerge-mode`, and moves to the first conflict. The upper section holds
  local edits. The lower section holds server edits. Resolve all conflicts
  and save again. Any resolution is valid if the server file still
  matches the base.
- If Git is unavailable or the merge fails, Emacs preserves the edits
  and the base and offers a diff.

After the local save, Emacs uploads UTF-8 text with `PUT` to the original
session filesystem endpoint. Absolute paths use `base=host`. The request
uses the SHA-256 ETag of the base in `If-Match`. If the server file changes
during the save, the server rejects the upload with HTTP 412. Emacs offers
a diff and keeps the edits for the next save. It never retries without
`If-Match`.

A successful upload makes the uploaded bytes the new base. A save during
an upload queues the latest local file for a conditional upload after the
first succeeds. A failed upload leaves the buffer modified. Emacs refuses
invalid UTF-8 and copies from an earlier connection. No step uses TRAMP.

## Finding files

`omnigent-workspace-find-file` opens a local copy of a workspace file.
Run it from a conversation, a session row, or a workspace preview; a preview
uses its own session. A preview from an earlier server connection is
rejected.

The picker calls `SearchFiles` through the Workspace API relay. It sends the
first request with an empty query and shows the paths in host order. As the
user types, it sends the minibuffer input as a fuzzy query and updates the
candidates. A directory prefix in the input becomes the search root. Wait
`omnigent-workspace-search-delay` seconds after the last input change before
sending a request, and use only the response for the latest input. Reject
response paths that are absolute or contain `..`. On a request error, report
it and keep the previous candidates.

A host that does not implement `SearchFiles` answers with 501, or with 404
or 400 and an "unimplemented" body. Remember that answer per execution host
for the current connection and browse that host one directory at a time
through the host filesystem listing instead. Selecting a directory lists its
contents.

## Searching contents

`omnigent-workspace-search-content` searches file contents on the server and
requires Consult. Run it from a conversation or a session row. The runner needs
workspace access and ripgrep.

Send the input as a literal, case-insensitive query to the session's
`content-search` environment endpoint, 0.25 seconds after the last change.
Skip blank input and reject input over 4,096 characters. Discard responses for
earlier input. Show each match as `PATH:LINE: TEXT`; select one to open a
local copy at that line. Report a server warning, a truncated result as
partial, or the absence of matches in the echo area.

Both commands abort when the server connection changes while the minibuffer is
open.

## Workspace patches

Offer workspace changes in the session row action menu. Bind `C-c C-g`
in the conversation to show workspace changes for the session. Do not
bind session operations directly in the session list. Expose them only
through `x`. Fetch the workspace changes on demand and display the patch in
`diff-mode`.

The client requests the changed paths from `GET /v1/sessions/{id}/resources/environments/default/changes`.
It fetches each path's before and after contents from the corresponding
`diff/{path}` endpoint. It uses the local `diff` executable to combine them
into a unified patch relative to Git HEAD. An individual request can fail if
the workspace changes during the fetch.

When the host lists `comparison.working_copy_snapshot` in
`GetCapabilities`, the client first reads the changes from the host's
working-copy snapshot instead. It calls `ListWorkingCopyChanges` with
`fromSnapshot`, then reads each file's base blob at HEAD and its new blob
at the snapshot commit with `ReadBaseFile`. Every file then comes from
the same moment, even while the agent keeps editing. The patch ends with
a comment that counts files the snapshot left out.

The client falls back to the live reads above when the host doesn't
serve snapshots, a capture is still pending, or the comparison is
unavailable, such as for a workspace with several repositories. When the
host reports that the snapshot was replaced, the client lists the
comparison again, up to three times.

## Workspace commits

The commit picker reads `ListBranchCommits` through the Workspace API
relay. It lists at most 200 commits beyond the default branch. For the
selected commit, the client resolves the parent with
`ResolveWorkingCopyBase`, using the revision comparison `<sha>^` to
`<sha>`. A root commit uses the Git empty tree as its base. The client
then reads the patch from `ReadComparisonPatch` and follows its pages.
The host names files that are too large to send in a trailing comment.

In the session row menu, use `D` for one commit. Use `C-u D` to select
the head commit and then a base from the same list. Press `RET` at the
base prompt to use the parent. The comparison shows the changes from
the selected base to the head.

When the host serves working-copy snapshots, the picker asks
`ListBranchCommits` for `includeWorkingCopy`. A finished snapshot with
uncommitted changes appears first as "Uncommitted changes". With `D`, it
shows the snapshot's changes since HEAD. With `C-u D`, choose a commit
to compare with the snapshot, or the parent for HEAD. The client lists
these changes with `ListWorkingCopyChanges`, using an empty head
revision and `fromSnapshot`, and reads each file as the workspace diff
does. While a capture is pending, the picker leaves the row out.

## Nested repositories

When the host lists worktrees inside the session workspace, `d`, `D` and
`C-u D` ask which repository to review. Choose `.` for the workspace
root. If the host cannot list worktrees, review the workspace as usual.

For a linked worktree, `d` uses `ListWorkingCopyChanges` and compares
each base blob with the working file. Paths include the worktree folder.
Commit review sends the same folder to each host request.

When the runner reports changes from independent repositories, `d`
can filter those changes by repository. The host restricts commit
comparisons to the workspace repository and its linked worktrees.
