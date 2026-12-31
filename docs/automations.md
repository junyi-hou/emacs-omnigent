# Automation design

Scheduled prompts are implemented for
[#64](https://github.com/junyi-hou/emacs-omnigent/issues/64). The event
editor and revised Transient implement
[#274](https://github.com/junyi-hou/emacs-omnigent/issues/274). The API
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
5. In the automation list, press `? r` to test the saved automation. Press
   `? RET` to inspect its runs, then `? RET` on a run to open its conversation.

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
`(completed)` to inactive names. Mark failures with `!`, successes with `✓`, and skipped
runs with `–`. Show active runs
as `Running`. Show the exact state and latest result in the echo area on
selection and in `help-echo` for mouse users.

| Key | Action |
|---|---|
| `?` | Open the automation menu |
| `? RET` or `? TAB` | Expand or fold the selected automation |
| `? c` | Open a new draft with an empty prompt |
| `? e` | Edit the saved automation or return to its open draft |
| `? r` | Run the saved automation now, including when paused |
| `? t` | Pause an active automation or resume a paused one |
| `? k` | Confirm deletion by name, then delete |
| `g` | Refresh |
| `q` | Quit the window |

### Faces and highlighting

Apply `face` properties with `propertize` when building cells from server
values. Avoid font-lock patterns that could match words in a name. Use the
same result faces for last run times and the status text of child rows.

| Meaning | Face |
|---|---|
| Active name, trigger, next run, run start, scheduled or queued, cost | `default` |
| Paused or completed name, skipped run | `omnigent-shadow` |
| Starting or running | `omnigent-status-running` |
| Succeeded | `omnigent-status-succeeded` |
| Failed | `omnigent-status-failed` |
| Pending approval marker and count | `omnigent-status-attention` |
| Duration, missing values, never run | `shadow` |

Use the theme's fonts and colors. Enable `hl-line-mode` without obscuring cell
faces. Keep the standard column headers. Right-align durations and
costs. Reserve the session spinner for a future live refresh mode. See the
[shared status faces](session-tree.md#shared-status-faces).

## Editor and settings

Show the active save, cancel and settings bindings in the editor
header so they stay visible when the user scrolls. The example shows
the default bindings.

Open the editor immediately. Keep it open for the entire draft. Users can
write a long prompt before choosing any settings. The protected summary above
the separator reflects the draft. Everything below it is the editable Markdown
prompt, including headings, lists, and code blocks.

```text
*Omnigent Automation: Daily review*

  C-c C-c Save  C-c C-k Cancel  C-c C-o Settings

  Name          Daily review
  Schedule      Weekdays at 09:00 America/Los_Angeles
  Session       Copy of “Review recent commits”
  Agent         Codex
  Workspace     devbox:~/projects/emacs-omnigent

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

Keep Automation, Execution, and Finish in the first column. Give each
trigger type its own column. This example shows Event selected.

```text
Automation                       Schedule              Event
 n Name        Review changes     s Schedule  Daily     E Events          Turn completed
 T Trigger     Event              z Time zone UTC       P From projects   backend, frontend
 S Session     New session                              A From agents     Codex
 a Agent       Codex                                    s From sessions   All
                                                        C Created by      Any
Execution                                               L Labels          None
 t Host type   External                                 f Title contains  Any
 h Host        dev-server                               M Muted sessions  None
 w Workspace   ~/projects/review                        O Include own     No
 m Model       gpt-5.5
 e Effort      Medium
 p Permission  Read-only

Finish
 RET Back to prompt
```

- Press `T` to cycle through the visible trigger types. Keep each column's
  draft values. Submit only the active trigger.
- Trigger columns can reuse keys. For example, `s` opens Schedule when
  Schedule is active and From sessions when Event is active. Reserve all
  first-column keys across trigger types.
- Bind commands only for the active trigger column. Show inactive headings,
  keys, and values with the `shadow` face. Refresh the bindings when the
  trigger changes. Inactive columns must never intercept a shared key.
- Press `t` to cycle between External and Managed sandbox. Only Execution
  changes. Replace Host and Workspace with `r` Repository and `b` Base branch
  for a sandbox. Restore prior choices on return. Send only the active
  location. Keep inherited execution settings fixed for a bound session.
- Show every trigger type that Emacs implements by default. Define
  `omnigent-automation-trigger-types` in `omnigent-options.el`. Use `all`
  by default or a nonempty list of types such as `(schedule event)`.
  Use the same selection for columns and cycling. Always show the current
  type when editing a saved automation. This preference never changes
  which automations appear in the list or run on the server.
- Apply the same rule to future provider columns. Do not infer availability
  from installed tools or hide columns based on server flags.

### Schedule

Support common recurrence choices and direct
RRULE entry. Preserve the exact rule when the menu cannot represent it.  Show
the effective IANA time zone. Omission uses UTC. Keep scheduling on the server
and show its next run time after save.

Use `completing-read` for choices and the minibuffer for short values.  Fetch
remote choices through the API. A connected workspace needs a host.  A fresh
managed sandbox cannot take a pinned host. Offer only compatible
settings. Keep the agent's permission default unless the user overrides it.
Warn that an unattended run can wait for approval.

### Event sources and filters

Use **Events from** to identify the source. Explain the filters above the
execution settings. Omit filters that have no effect.

```text
Automation:   Review changes
Trigger:      Event · Turn completed
Events from:  Projects: backend, frontend
              Agents: Codex
              Only events that match all these filters start a run.

Execution:    Codex · gpt-5.5 · Medium · Read-only
Session:      New session
Host:         dev-server
Workspace:    ~/projects/review
```

Either project matches in this example. The source agent must also be
Codex. The execution workspace determines where the review runs. With no
source filters, show “All accessible sources” subject to server scope.

Use `completing-read-multiple` for events, projects, agents, sessions, and
muted sessions. Prefill existing selections. Resolve names to server IDs.
Include “separate with commas” in each prompt. For optional source filters,
add “empty for all”. For muted sessions, use “empty for none”.

A label is a key and value on a session or ticket. For example, the filter
`team=infra,priority=high` requires both labels. Prompt separately for
comma-separated `key=value` pairs. This filter reads existing labels.
It does not add labels to the automation or its runs.

| Control | Field in `trigger_config` | Meaning |
|---|---|---|
| Events | `events` | Any selected event starts a run if the filters match |
| From projects | `project_ids` | Source projects for sessions or tickets |
| From agents | `agent_ids` | Agents of source sessions |
| From sessions | `session_ids` | Specific source sessions |
| Created by | `created_by_session_id` | Sessions descended from the selected session |
| Labels | `labels` | All specified pairs must match |
| Title contains | `title_contains` | Match part of the title, ignoring case |
| Muted sessions | `muted_session_ids` | Suppress routine events from these sessions |
| Include own | `include_own_sessions` | Include this automation's sessions and their subagents |

Keep Include own off by default. Explain that enabling it can cause the
automation to trigger itself. Muting never suppresses `input.requested`,
`turn.failed`, or `ticket.ask`.

### Event catalog

Keep one ordered list of event IDs and display names in
`omnigent-automations.el`. Use it for completion, summaries, and list rows.
Adding an event with existing filter semantics requires one entry. Preserve
unknown IDs and filters when editing an existing record.

| Category | [v0.26.0 event IDs][events] |
|---|---|
| Session | `session.created`, `session.renamed`, `session.archived`, `session.unarchived` |
| Turn | `turn.completed`, `turn.failed` |
| Input | `input.requested`, `input.resolved` |
| Comment | `comment.created` |
| Ticket | `ticket.created`, `ticket.updated`, `ticket.ask`, `ticket.comment` |

The server does not publish an automation event catalog. The
`session_event_types` field in `/v1/info` describes the session protocol.
Use `scheduled_task_session_triggers` to explain an explicit server
restriction on save. If the flag is absent, let the server validate the
request.

### Validation

Use `user-error` for local validation on save. Keep the draft open and
preserve the prompt. Give the user a specific correction.

- “Select at least one event with E.”
- “Use S to select Continue or t to select an external host. Managed
  sandboxes require Continue for event triggers.”
- “Enter each label as key=value. Separate labels with commas.”
- “This server has event triggers disabled. Use T to select Schedule.”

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
| `? RET` | Open the [conversation](conversation-buffer.md) or show details if no session exists |
| `? i` | Inspect run times, status, error code, and available error details |
| `? TAB` | Fold the parent and move point to it |
| `? RET` on Show older runs | Append the next five runs under this automation |
| `g` | Refresh the list and expanded histories |

Offer **Show older runs** only when the server returns `next_cursor`.  Sort
automation rows as groups. Keep their runs attached and newest first.
Preserve expanded groups, loaded depth, and point by automation and run ID on
refresh. Ignore late replies for folded rows. Restrict edit, run, pause, and
delete actions to automation rows. Start with manual refresh.

For event triggers, show the server run status and the scheduled, fired,
and finished times when available. Open the continued conversation to
inspect delivered event details. The v0.26.0 run response has no per-event
match or delivery log. Do not infer individual deliveries from a batch
or from the conversation status.

## Server contract

Use the [transport callback
contract](transport.md#one-shot-request-callbacks).  Keep interactive commands
in `omnigent.el` and automation state and rendering in
`omnigent-automations.el`. Use the [upstream routes][routes] under `/v1`.

| Request | Purpose |
|---|---|
| `GET /info` | Discover capabilities for the connected server |
| `GET /scheduled-tasks` | List owned automations with their latest results |
| `POST /scheduled-tasks` | Create a scheduled or event-triggered prompt |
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
prompt, with applicable execution and session fields. For an event trigger,
send `trigger_config` with `provider` set to `omnigent`, the event IDs, and
applicable filters. Omit `rrule` on creation. The server matches events
without a polling agent. Show the event name and “On event” in the Trigger
and Next run columns. Use the same inline history for both trigger types.

A manual run returns HTTP 202. Report acceptance and refresh history. Each
request can start a separate run, so never retry it automatically.

## Delivery and verification

Cover draft changes, schedule preservation, and request payloads in unit
tests. Add [user journeys](user-journeys.md) and integration tests with each
user-visible change. Exercise both enabled and disabled servers, a failed
save, and a failed run without a session.

## Scope boundaries

Exclude workflow creation, selection, and editing. Existing workflow and
provider automations remain visible, runnable, and inspectable. Protect
generated prompts and embedded metadata by disabling unsupported editors.

Explain missing provider connections when known. A missing MCP catalog entry
alone cannot rule out GitHub CLI access or tools supplied by a managed
sandbox. Keep provider filters and polling settings separate from worker
instructions (#126, #171, #173).  Retry and overlap controls (#172) and
policy inspection (#406) remain separate work.  Conversation loops (#189)
belong to the current session. Sharing and a separate inbox are outside the
client scope.

[upstream]: https://github.com/omnigent-ai/omnigent/blob/v0.26.0/docs/AUTOMATIONS.md
[routes]: https://github.com/omnigent-ai/omnigent/blob/v0.26.0/omnigent/server/routes/scheduled_tasks.py
[events]: https://github.com/omnigent-ai/omnigent/blob/v0.26.0/omnigent/server/scheduled/session_triggers.py
