# Automation design

**Status:** Proposed for
[#64](https://github.com/junyi-hou/emacs-omnigent/issues/64).  The API
baseline is [Omnigent v0.26.0][upstream]. The server schedules and runs the
work even when Emacs is closed. Emacs lets users write instructions, choose
when and where to run them, and inspect the resulting sessions.

## User journey

After a code review, the user wants to repeat the review every weekday using
the conventions established in the conversation.

1. Choose **Create automation from session** in the conversation or on its
   [session list](session-tree.md) row.
2. In the editor, type “Review the last 24 hours of commits using these rules.”
3. Press `C-c C-o` to name the automation and select weekdays, time, and time
   zone. Press `RET` to return to the instructions.
4. Check the summary and press `C-c C-c` to save. The server takes a snapshot
   of the conversation. The original session remains available.
5. In the automation list, press `r` to test the saved automation. Press `RET`
   to inspect its runs, then `RET` on a run to open its conversation.

## Automation list

Use one `tabulated-list-mode` buffer. Start with all automations folded.  Use
the list response for the latest result. Fetch history only on expansion.
Distinguish an empty list from a failed request.

```text
  Name                       Trigger      Next run    Last run
▸ Daily review               Weekdays     Tomorrow    2h ago
▾ Weekly report (paused)     Friday       -           ! 3h ago
    Today 09:00              Failed          12s       $0.03
    Fri 09:00                Succeeded    2m 14s       $0.32
▸ Dependency audit           Daily        18:00       Never
```

Apply the automation state face to the name and the latest result face to the
last run time. For example, a paused automation with a failed run has a dim
name and an error face on the time. Keep four columns. Append `(paused)` or
`(completed)` to inactive names. Mark failures with `!` and show active runs
as `Running`. Show the exact state and latest result in the echo area on
selection and in `help-echo` for mouse users.

| Key | Action |
|---|---|
| `RET` or `TAB` | Expand or fold the selected automation |
| `c` | Open a new draft with an empty prompt |
| `e` | Edit the saved automation or return to its open draft |
| `r` | Run the saved automation now, including when paused |
| `t` | Pause an active automation or resume a paused one |
| `k` | Confirm deletion by name, then delete |
| `g` | Refresh |
| `q` | Quit the window |

### Faces and highlighting

Apply `face` properties with `propertize` when building cells from server
values. Avoid font-lock patterns that could match words in a name. Use the
same result faces for last run times and the status text of child rows.

| Meaning | Face | Inherits |
|---|---|---|
| Active name, trigger, next run, run start | `default` | |
| Paused or completed name, skipped run | `omnigent-automation-inactive` | `shadow` |
| Starting or running | `omnigent-automation-running` | `font-lock-keyword-face` |
| Succeeded | `omnigent-automation-succeeded` | `success` |
| Failed | `omnigent-automation-failed` | `error` |
| Scheduled or queued, cost | `default` | |
| Pending approval marker and count | `warning` | |
| Duration, missing values, never run | `shadow` | |

Use the theme's fonts and colors. Enable `hl-line-mode` without obscuring cell
faces. Keep the standard column headers. Right-align durations and
costs. Reserve the session spinner for a future live refresh mode.  [Issue
#420](https://github.com/junyi-hou/emacs-omnigent/issues/420) tracks shared
status faces across sessions, pull requests, and automations.

## Editor and settings

Open the editor immediately. Keep it open for the entire draft. Users can
write a long prompt before choosing any settings. The protected summary above
the separator reflects the draft. Everything below it is the editable Markdown
prompt, including headings, lists, and code blocks.

```text
*Omnigent Automation: Daily review*

  Name          Daily review
  Schedule      Weekdays at 09:00 America/Los_Angeles
  Session       Copy of “Review recent commits”
  Agent         Codex
  Workspace     devbox:~/projects/emacs-omnigent

  C-c C-o Settings    C-c C-c Save    C-c C-k Cancel
-------------------------------------------------------
Review the last 24 hours of commits using these rules.
```

Store structured values in a buffer-local draft. Keep the original server
record for comparison. Read the prompt directly from the editable region.
Never parse the summary or interpret Markdown headings as field names.
Updating the summary must preserve the prompt, point, and editing history.

### Settings Transient

`C-c C-o` opens a temporary menu over the editor. Follow the [session creation
menu](session-tree.md#creation-menu) for asynchronous choice loading and
completion. Show current values next to each command.

| Group | Settings |
|---|---|
| General | Name, trigger, schedule, time zone |
| Session | New, continue, or copy and the applicable source session |
| Execution | Agent, model, reasoning effort, permission mode |
| Workspace | Execution target, connected host and workspace, or managed repository |

Offer scheduled prompts first. Support common recurrence choices and direct
RRULE entry. Preserve the exact rule when the menu cannot represent it.  Show
the effective IANA time zone. Omission uses UTC. Keep scheduling on the server
and show its next run time after save.

Use `completing-read` for choices and the minibuffer for short values.  Fetch
remote choices through the API. A connected workspace needs a host.  A fresh
managed sandbox cannot take a pinned host. Offer only compatible
settings. Keep the agent's permission default unless the user overrides it.
Warn that an unattended run can wait for approval.

### Draft lifetime

- A setting change updates the draft and summary immediately. Both setting
  changes and prompt edits mark the editor modified.
- `C-g` in a picker cancels that selection. In the menu, `C-g` or `RET`
  returns to the editor with accepted changes intact. Neither saves.
  In the prompt, `RET` inserts a newline.
- `C-c C-c` validates and saves the draft. On success, finish editing and
  refresh the list. On failure, show the server error and retain the draft.
- Switching buffers or closing a window leaves the draft available.
  `C-c C-k` and killing a modified buffer require confirmation before discard.
- Bind the draft to its server and automation ID. A list refresh must never
  overwrite a draft. Send only changed fields on update so unrelated server
  settings survive.

## Session behavior

| Choice | Request | Context for each run |
|---|---|---|
| New | `session_mode: "new"` | Independent session with the prompt |
| Continue | `session_mode: "continue"`, optional `session_id` | Same session, including earlier runs |
| Copy | `session_mode: "new"` with `source_session_id` on creation | Fresh session from the same snapshot |

**Continue.** Without a selected session, the first run creates one. An
existing session keeps its agent, host, workspace, model, and permissions.
Show inherited settings as fixed. Success can mean prompt delivery while the
agent is still working. Make that distinction visible in history.

**Copy.** Offer the creation command on an owned top-level session. Prefill
the source and agent. Show that saving captures the conversation through the
last finished reply. Later edits to the original and earlier runs do not
change the snapshot. An empty prompt requests the server's default replay
instruction. The response identifies the saved copy. Keep that source fixed
when editing. The server validates harness support.

## Inline run history

Expand a row in place to show up to five recent runs, newest first. Indent
each run and show start time, status, duration, and available cost. Add an
approval count when attention is required. Keep runs without sessions visible.
Show loading, empty, and failure messages under the affected automation.

| Key | Action |
|---|---|
| `RET` | Open the [conversation](conversation-buffer.md) or show details if no session exists |
| `i` | Inspect run times, status, error code, and available error details |
| `TAB` | Fold the parent and move point to it |
| `RET` on Show older runs | Append the next five runs under this automation |
| `g` | Refresh the list and expanded histories |

Offer **Show older runs** only when the server returns `next_cursor`.  Sort
automation rows as groups. Keep their runs attached and newest first.
Preserve expanded groups, loaded depth, and point by automation and run ID on
refresh. Ignore late replies for folded rows. Restrict edit, run, pause, and
delete actions to automation rows. Start with manual refresh.

## Server contract

Use the [transport callback
contract](transport.md#one-shot-request-callbacks).  Keep interactive commands
in `omnigent.el` and automation state and rendering in
`omnigent-automations.el`. Use the [upstream routes][routes] under `/v1`.

| Request | Purpose |
|---|---|
| `GET /info` | Discover capabilities for the connected server |
| `GET /scheduled-tasks` | List owned automations with their latest results |
| `POST /scheduled-tasks` | Create a scheduled prompt |
| `GET /scheduled-tasks/{id}` | Load the full record for editing |
| `PATCH /scheduled-tasks/{id}` | Save changed fields or change state |
| `DELETE /scheduled-tasks/{id}` | Delete after confirmation |
| `POST /scheduled-tasks/{id}/run` | Request a manual run |
| `GET /scheduled-tasks/{id}/runs` | Fetch five runs with `limit=5` and pass the previous cursor as `after` for older runs |

Check `automations_enabled` before offering commands. If unavailable, explain
why the command cannot run. Check `scheduled_task_source_sessions`,
`scheduled_task_session_modes`, and `scheduled_task_one_time` separately.  The
server's internal `automations_v2` flag alone cannot establish availability.

Send `name`, `agent_id`, `prompt`, `rrule`, and `timezone` for a scheduled
prompt, with applicable execution and session fields. A manual run returns
HTTP 202. Report acceptance and refresh history. Each request can start a
separate run, so never retry it automatically.

## Delivery and verification

Start #64 with availability detection, the list, latest failure state, Run
now, and creation from a session. Then add general editing, lifecycle
commands, and paginated history. Cover draft changes, schedule preservation,
and request payloads in unit tests. Add [user journeys](user-journeys.md) and
integration tests with each user-visible change. Exercise both enabled and
disabled servers, a failed save, and a failed run without a session.

## Scope boundaries

Exclude workflow creation, selection, and editing. Existing workflow and
provider automations remain visible, runnable, and inspectable. Protect
generated prompts and embedded metadata by disabling unsupported editors.

Future trigger menus should show only supported choices and explain missing
connections. A missing MCP catalog entry alone cannot rule out GitHub CLI
access or tools supplied by a managed sandbox. Keep provider filters and
polling settings separate from worker instructions (#126, #171, #173).
Session events use a separate trigger configuration (#274). Retry and overlap
controls (#172) and policy inspection (#406) remain separate work.
Conversation loops (#189) belong to the current session. Sharing and a
separate inbox are outside the client scope.

[upstream]: https://github.com/omnigent-ai/omnigent/blob/v0.26.0/docs/AUTOMATIONS.md
[routes]: https://github.com/omnigent-ai/omnigent/blob/v0.26.0/omnigent/server/routes/scheduled_tasks.py
