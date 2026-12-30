# Saved workflows

This design covers [on-demand runs](https://github.com/junyi-hou/emacs-omnigent/issues/128)
and [workflow sharing](https://github.com/junyi-hou/emacs-omnigent/issues/169).

Choose where to start a run based on the user's entry point.

| Entry point | Session |
|---|---|
| `/workflow` in the composer | Use the current conversation and its context. |
| `M-RET r` in the workflow list or detail buffer | Always create a new session, even if the user opened the list from a conversation. |

## Composer completion

Use the existing [slash command](composer.md#slash-commands) completion to
select `/workflow`. When the session offers the skill, start a second
completion at the space after `/workflow`, even with no search text.
Use Emacs completion at point. Support both automatic completion and manual
completion with `M-TAB`.

1. Show saved workflow names with their descriptions as annotations.
2. Filter the names as the user types. Accept names that contain spaces.
3. On selection, replace only the search text with the quoted name and a
   trailing space. Stop offering workflow names. Leave point after the space
   so the user can add instructions.
4. Submit with `C-c C-c`. Send the arguments through the normal skill path
   in the current session. Selecting a name never submits the draft.

For example, the user selects “Development loop” and adds an issue number.

```text
/workflow "Development loop" for issue #128
```

Completion is optional. The user can dismiss the menu and describe a task
directly, such as `/workflow Investigate the failing tests and verify a fix`.
Leave the draft intact if the workflow list fails to load. A list failure
does not prevent use of an available skill.

## Workflow manager

Open `M-x omnigent-workflows` without an active session. Show a read-only
list with columns for name, step count, role, owner, and last update.
Keep the selected workflow by server ID across refreshes. Press `RET` in
`omnigent-workflow-list-mode` to inspect the selected workflow. Press
`M-RET` for actions on that row. In both views, press `g` to refresh.

| List menu key | Action |
|---|---|
| `c` | Open a new, empty workflow. |
| `r` | Run in a new session. |
| `C` | Clone the selected workflow. |
| `d` | Confirm deletion by name, then delete the selected workflow. |
| `s` | Share an owned workflow with a user or group. |
| `p` | View current grants. |
| `u` | Revoke a grant. |

In `omnigent-workflow-detail-mode`, show the introduction and each step
as separate sections. Highlight only the section at point. Use `n` and
`p` to move between headings and `TAB` to fold or unfold a section.
Press `RET` to open the introduction or step at point. Keep previous
runs separate and use `RET` on a run link to visit its session. Press
`q` to kill the detail buffer and close its window.

Press `M-RET` for section actions. Use `a` to append a step from the
introduction or insert one after the current step. On a step, use `b`
to insert before it, `m` to change its position, or `d` to remove it
after confirmation. Generate a unique step ID when adding a step.
Preserve that ID when renaming or moving the step.

### Shared workflows

When `GET /v1/info` reports `workflow_sharing`, append the shared list
to the owned list. Follow each cursor, even on empty pages. Keep owned
workflows available if discovery or the shared request fails.

Show the server's viewer role and owner name. Viewers can inspect, run
and clone a workflow. A clone belongs to the viewer. Show only the run
sessions that the server returns. In composer completion, include the
owner and ID for shared choices. Insert the ID after the quoted name
so identical names resolve to the selected definition.

Offer grant actions to the owner when the server marks the workflow
`shareable`. Prompt for a user or group ID without directory lookup.
Confirm the recipient and workflow because a grant can create a user.
The only grant level is read (1). Use the permissions endpoint to list
current grants and complete recipient IDs for revocation. Confirm before
revoking a grant. Revocation leaves existing run sessions intact.

### Create and edit

Create opens a local detail buffer. The server requires a nonempty
description. Keep any steps added before the first introduction save
in the local buffer. Ask before discarding them. Reject an empty or
whitespace-only introduction and explain why. Ask for a name on the
first save if the user has not set one.

Open the introduction or a step in `omnigent-workflow-edit-mode`. Show
the settings and instructions above the Markdown text. Keep them out
of the saved text. Show instructions in the comment face. Explain
that a numbered list in the description does not create steps.
Viewers can read the section but cannot change it.

Show active bindings in the editor header. Use `C-c C-o` to change the
name and, for a step, its position and dependencies. Update the summary
as settings change. Use `C-c C-c` to save the section and its settings
together. Return to that section. Use `C-c C-k` to close the editor.
Ask before discarding edits. Keep the draft open if the user declines.
Do not cancel while a save is in progress.

Before updating an existing workflow, check whether
the server copy changed since editing began. On conflict or save failure,
keep the draft and report the problem. Refresh the list and detail buffer
after a successful save. Saving never starts a run.

### Start a new run

Press `M-RET r` to run the saved version. Allow additional instructions and use
the usual [session creation](session-tree.md) choices for the target
workspace and runner. Cancel before submission without creating a session.

Start the run with the selected workflow ID. Open the resulting conversation
and follow progress in the [conversation plan](conversation-buffer.md).
Use the server journal for step status and links to child sessions. If the
server already recorded a starting plan, do not start the workflow again.

## Server state and scope

Use the authenticated Omnigent API. No local checkout or TRAMP access is
required. Share one list cache between the manager and composer for the
same server and account. Refresh asynchronously. Do not fetch on each
keystroke or let a late response change the draft.

[Scheduling](https://github.com/junyi-hou/emacs-omnigent/issues/170) remains
separate. Keep the [automation editor](automations.md#scope-boundaries)
restrictions on generated workflow instructions.
