# Pull Request Review Design

**Status:** Implemented in `omnigent-sessions.el`, `omnigent-diff.el`, and
`omnigent.el`. This document covers linked pull requests in the session list,
PR and commit patches, and review comments. [session-tree.md](session-tree.md)
owns the session list. [composer.md](composer.md) owns sending attached
comments.

## Linked pull requests

Show each linked PR under the session that owns it, at the same indentation
as child sessions. Use the format `PR #42 [open]` and omit the brackets
when the status is unavailable. Show open drafts as `PR #42 [draft]` with
the `omnigent-shadow` face. Show merged and closed PRs with the
`omnigent-resolved` face, which uses `shadow` and strike-through. Press
`RET` or click the row to open the PR in the browser. Press `x` on the PR
row to display its full patch or to select a commit by short SHA and
subject and display its patch. The commit picker uses the PR head to fetch the commit list and the
selected full SHA to fetch the patch.

## Status and checks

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
or have none of these outcomes. Use `omnigent-default` for open, non-draft PRs.
Apply the [shared status faces](session-tree.md#shared-status-faces)
for failure, running and success to the check text only, including on
drafts. An open PR without checks implies no check result.

## Patches

Display each linked PR patch as a unified diff in one buffer per session,
PR, and revision or comparison. Use a mode derived from `diff-mode` for
reviewable patches. Use the local home directory as the default directory.
Show progress in the echo area during the fetch. Show a message if the fetch
succeeds with an empty patch.

## Review comments

On a full PR diff with both revision IDs, select source lines on one
side of one hunk and press `C-c a` to edit a comment in a text buffer
displayed with `pop-to-buffer`.  Without an active region, `C-c a`
comments on the source line at point.  Press `C-c C-c` to save the
comment or `C-c C-k` to discard the draft.
When point enters a commented range, highlight the range and show the
saved comments as Markdown in a posframe. Place it below and to the right
of point if it fits. Otherwise, place it above and to the left. Hide the
posframe when point leaves the range.
Check server capability before editing or saving PR comments. Use the
revisions and line numbers from the server patch so review works without
a checkout or TRAMP.

Press `C-c C-c` in the diff to select saved comments and attach them to
the session's composer. Show each comment's body and source range in the
draft. Open the original revision from a cached view or request it from
the server. Show an error if the server cannot return that revision.
Send the comment snapshots through the normal composer send command.
Keep the draft on a send failure.
