# Saved workflows

This design covers [on-demand runs](https://github.com/junyi-hou/emacs-omnigent/issues/128)
and [workflow sharing](https://github.com/junyi-hou/emacs-omnigent/issues/169).

Choose where to start a run based on the user's entry point.

| Entry point | Session |
|---|---|
| `/workflow` in the composer | Use the current conversation and its context. |
| `r` in the workflow list or detail buffer | Always create a new session, even if the user opened the list from a conversation. |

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
Keep the selected workflow by server ID across refreshes. Press `?` for
the action menu.

| Key | Action |
|---|---|
| `RET` | Inspect the selected workflow. |
| `c` | Create a workflow. |
| `e` | Choose what to edit. |
| `r` | Run in a new session. |
| `C` | Clone the selected workflow. |
| `d` | Confirm deletion by name, then delete the selected workflow. |
| `s` | Share an owned workflow with a user or group. |
| `p` | View current grants. |
| `u` | Revoke a grant. |
| `g` | Refresh from the server. |

Show the name and description in the detail buffer. Use the conversation
plan's folding conventions for steps. Show each step's instructions and
dependencies. Keep previous runs separate from the saved definition.
Show run status when available and let the user visit the linked session.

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

Use separate drafts for the name, description, and Markdown instructions
of individual steps. Provide commands to add, remove, and reorder steps and
change dependencies. Preserve step IDs when reordering. Keep server metadata
out of the editable text.

Show instructions above the draft in the comment face. Keep them out
of the saved text. For a new workflow, explain how to save a description,
add steps with `e`, and set dependencies. A numbered list in the
description does not create steps. For other drafts, explain what to
enter for the name, description, or step goal.

Show the active save and cancel bindings in the editor header.
The defaults are `C-c C-c` to save and `C-c C-k` to cancel.
Ask before discarding the draft. Keep it open if the user declines.
Do not cancel while a save is in progress.

Before updating an existing workflow, check whether
the server copy changed since editing began. On conflict or save failure,
keep the draft and report the problem. Refresh the list and detail buffer
after a successful save. Saving never starts a run.

### Start a new run

Press `r` to run the saved version. Allow additional instructions and use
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
