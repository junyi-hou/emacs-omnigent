# User journeys

This list maps each critical user journey to the integration test that
drives it. A journey marked `none` has no test yet.

When you add an interactive command or change its user-visible behavior,
update the row for the affected goal. Add a row for a new goal. See
[the integration test instructions](../test/integration/AGENTS.md) for when
and how to update this list.

| Journey | Integration test |
|---|---|
| Log in with a password | `omnigent-integration-auth-test.el` |
| Log in to a host from the minibuffer | `omnigent-integration-host-login-test.el` |
| Create and manage sessions, archive a session from the conversation action menu, create a session from a file or the buffer directory on its matching host directly or through the creation menu, pick a recent archived session or search archived messages, decline or confirm restoration and deletion of sessions, worktrees and local branches | `omnigent-integration-session-management-test.el` |
| Open a session from the session list and see its row highlighted while its conversation is selected | `omnigent-integration-conversation-directory-test.el` |
| Select a parent session | `omnigent-integration-session-management-test.el` (`omnigent-integration-session-management-parent-session`) |
| Jump between user and agent prompts | `omnigent-integration-messaging-test.el` (`omnigent-integration-messaging`) |
| Open a fired reminder to read its prompt | `omnigent-integration-messaging-test.el` (`omnigent-integration-messaging-fired-reminder`) |
| Send, steer and queue messages | `omnigent-integration-messaging-test.el` |
| Send a message while the agent is busy, reopen the conversation and see it until the agent takes it | `omnigent-integration-messaging-test.el` (`omnigent-integration-messaging-saved-message`) |
| Keep a selection while a reply streams, keep point when Markdown appears, and copy inline code with `M-w` | `omnigent-integration-messaging-test.el` (`omnigent-integration-messaging`) |
| Follow delegated work with an animated Braille spinner before the session age, inspect failed and successful tool calls, expand and collapse output, and read the parent agent's answer | `omnigent-integration-messaging-test.el` (`omnigent-integration-messaging-agent-delegation`) |
| Open Automations and Memory from the buttons in the session list | `omnigent-integration-session-management-test.el` (`omnigent-integration-session-navigation`) |
| Complete a workflow in chat, create with `?`, read hints, check the shared save binding, cancel edits, correct a blank introduction, save a step, check its highlight, fold and unfold it, reopen it with `RET`, quit, clone, run and delete | `omnigent-integration-workflows-test.el` |
| Share a workflow, inspect grants, read and clone as a viewer and revoke access | `omnigent-integration-workflows-test.el` |
| Create a personal memory in memory details mode, set its path and description from the settings menu, open it with `RET`, edit it in place, move it to a new path, discard changes, change a description from the list, delete it and change agent access | `omnigent-integration-memory-test.el` |
| Inspect pending reminders for this session | `omnigent-integration-automations-test.el` (`omnigent-integration-automations-pending-reminder`) |
| See the spinner and muted fold marker for running background processes and read their commands | `omnigent-integration-messaging-test.el` (`omnigent-integration-messaging-background-processes`) |
| Open the watcher list, decline cancellation, then ask the agent to cancel one watcher | `omnigent-integration-messaging-test.el` (`omnigent-integration-messaging-watchers`) |
| Follow the agent's plan in the status section, see pending, running, completed and failed steps and read why a step failed | `omnigent-integration-messaging-test.el` (`omnigent-integration-messaging-plan`) |
| Follow the agent's own to-do list with ○, animated Braille dots and ✓ in the status section | `omnigent-integration-messaging-test.el` (`omnigent-integration-messaging-todo-list`) |
| Show embedded assistant images | `omnigent-integration-messaging-test.el` (`omnigent-integration-messaging-embedded-image`) |
| Read an aligned table with symbol glyphs and alternating row backgrounds in an agent reply | `omnigent-integration-messaging-test.el` (`omnigent-integration-messaging-table`) |
| Answer approvals and forms, leaving optional choices unanswered, pick titled and multiple choices, and allow or decline Claude MCP links, without losing a draft | `omnigent-integration-messaging-test.el` (`omnigent-integration-messaging-elicitation-direct`) |
| Answer child requests from either conversation | `omnigent-integration-messaging-test.el` (`omnigent-integration-messaging-elicitation-mirrored`) |
| Interrupt a turn | `omnigent-integration-messaging-test.el` (`omnigent-integration-messaging-interrupt-and-continue`) |
| Fork a session | `omnigent-integration-session-management-test.el` (`omnigent-integration-session-management-fork-from-response`) |
| Start a conversation in the same workspace with `/new` | `omnigent-integration-messaging-test.el` (`omnigent-integration-messaging-new`) |
| Compact conversation history with `/compact`, see the compaction block in the success face, and see the status section clear | `omnigent-integration-messaging-test.el` (`omnigent-integration-messaging-compact`) |
| Replace a conversation with `/clear` | `omnigent-integration-messaging-test.el` (`omnigent-integration-messaging-clear`) |
| Open a side chat with `/side` or `/btw`, ask a question, use the shortcut in the empty composer to send a summary, return to the main chat and archive both chats | `omnigent-integration-messaging-test.el` (`omnigent-integration-messaging-side-chat`) |
| Move a session to another workspace and keep its draft | `omnigent-integration-session-management-test.el` (`omnigent-integration-session-management-move-workspace`) |
| Link and unlink pull requests, distinguish draft state from check results, and view color-coded PR diffs and select numbered commits | `omnigent-integration-pull-request-test.el` |
| Select a nested worktree, review color-coded changes and choose numbered commits in stack order | `omnigent-integration-workspace-review-test.el` |
| Search workspace contents, open a result at its matching line, edit it and save it to its session, merge independent changes and resolve conflicting edits with `smerge-mode` | `omnigent-integration-workspace-search-test.el` |
| Recover after sleep | `omnigent-integration-sleep-recovery-test.el` |
| Reconnect a visible idle conversation | `omnigent-integration-stream-drop-test.el` (`omnigent-integration-stream-drop-visible-idle`) |
| Reconnect on send, see the reconnection status block, and recover a streaming reply | `omnigent-integration-stream-drop-test.el` (`omnigent-integration-stream-drop-hidden-and-streaming`) |
| Follow managed sandbox provisioning in the status section, get a reply and reuse the host | `omnigent-integration-provisioning-test.el` (`omnigent-integration-managed-provisioning`) |
| Add, edit and delete PR review comments in Markdown and attach all saved comments | `omnigent-integration-pull-request-test.el` |
| Resume editing at the end of each quote in Markdown, mention sessions with completion, and send the draft from the composer or a side chat | `omnigent-integration-messaging-test.el` (`omnigent-integration-messaging-quote`) |
| Paste text and an image into the composer and reject multiple files | `omnigent-integration-messaging-test.el` (`omnigent-integration-messaging-paste`) |
| Upload a file into the composer | `omnigent-integration-messaging-test.el` (`omnigent-integration-messaging-upload`) |
| Queue, edit (with mention completion), delete and steer queued messages | `omnigent-integration-messaging-test.el` (`omnigent-integration-messaging-queue`) |
| Mention a session in the composer | `omnigent-integration-messaging-test.el` (`omnigent-integration-messaging-mention`) |
| Read a Mermaid diagram inline and open a workspace image | `omnigent-integration-messaging-test.el` (`omnigent-integration-messaging-images`) |
| See which numbered workspace commit comparison failed | `omnigent-integration-conversation-directory-test.el` |
| See which workspace folder failed to open, find a file, attach it to a conversation and reopen it | `omnigent-integration-conversation-directory-test.el` |
| Open a linked file in an agent reply and see why a missing file does not open | `omnigent-integration-messaging-test.el` (`omnigent-integration-messaging-linked-file`) |
| Open a nested agent’s workspace file from a parent reply | `omnigent-integration-messaging-test.el` (`omnigent-integration-messaging-child-file`) |
| Cancel a Claude rewind, then archive the original session tree, edit the restored prompt and resend it | `omnigent-integration-messaging-test.el` (`omnigent-integration-messaging-rewind`) |
| Set a goal and expand its objective above the composer | `omnigent-integration-messaging-test.el` (`omnigent-integration-messaging-goal`) |
| Change the model, reasoning effort and permission mode, check the first header row, then check informational commands | `omnigent-integration-settings-test.el` |
| Mute a session with [x] or toggle its unread dot | `omnigent-integration-session-management-test.el` |
| Create a session with Smart Routing | none |
| See an error for an unavailable action, close and reopen a PR, convert it to draft and mark it ready | `omnigent-integration-pull-request-test.el` (`omnigent-integration-pull-request-state`) |
| Cancel a squash merge and then merge the selected PR head | `omnigent-integration-pull-request-test.el` (`omnigent-integration-pull-request-merge`) |
| Select Merge to queue a PR and then remove it | `omnigent-integration-pull-request-test.el` (`omnigent-integration-pull-request-queue`) |
| See why a merge failed after the branch changed | `omnigent-integration-pull-request-test.el` (`omnigent-integration-pull-request-stale-head`) |
| See why GitHub denied a merge | `omnigent-integration-pull-request-test.el` (`omnigent-integration-pull-request-permission`) |

## Automation fixture

The [automation design](automations.md) defines these journeys.

Use `test/integration/fixtures/omnigent-integration-automations-test.el` with
one real server that supports scheduled tasks and the upstream mock
model. Give each test fresh sessions and automations. Clean them up even after
a failure. Schedule runs well in the future and use Run now to avoid waiting
for the clock. Check saved settings and run records through the API.

Press `RET` to open a row, `TAB` to toggle history, or `?` for actions.
Each row names a separate ERT test.

| Journey | Integration test |
|---|---|
| Refresh the four-column list with `? g`, keep the selected row, and identify a paused name and the latest run result by their independent faces and text cues | `omnigent-integration-automations-test.el` `omnigent-integration-automations-list` |
| Check the editor shortcuts and write a multiline Markdown prompt, choose a schedule and time zone in Transient, return without saving, then save and reopen the automation | `omnigent-integration-automations-test.el` `omnigent-integration-automations-create` |
| Cancel a picker, dismiss settings, switch buffers, then decline and confirm discarding a modified draft | `omnigent-integration-automations-test.el` `omnigent-integration-automations-discard` |
| Correct a rejected schedule and save again without losing the prompt or settings | `omnigent-integration-automations-test.el` `omnigent-integration-automations-save-retry` |
| Edit only the prompt and verify that the original recurrence rule and other settings survive | `omnigent-integration-automations-test.el` `omnigent-integration-automations-edit` |
| Choose a remote host with `h`, workspace with `w`, and model with `m` and verify the saved settings | `omnigent-integration-automations-test.el` `omnigent-integration-automations-execution` |
| Configure a managed repository without a connected host | `omnigent-integration-automations-test.el` `omnigent-integration-automations-managed` |
| Create an automation from a conversation, add a later message, and verify two runs start from the saved conversation without that message or each other's replies | `omnigent-integration-automations-test.el` `omnigent-integration-automations-from-conversation` |
| Create an automation from a session row with empty instructions and verify the default replay prompt | `omnigent-integration-automations-test.el` `omnigent-integration-automations-from-row` |
| Run twice in new sessions, expand the automation in place, and open each distinct conversation from its run row | `omnigent-integration-automations-test.el` `omnigent-integration-automations-new-sessions` |
| Continue an existing session and verify that both prompts arrive there | `omnigent-integration-automations-test.el` `omnigent-integration-automations-continue` |
| Pause with `? t`, run manually, see the latest result while still paused, then resume | `omnigent-integration-automations-test.el` `omnigent-integration-automations-run-now` |
| Check the fold markers, expand five recent runs, load older runs, sort and refresh without losing the group or selected run, then fold back to the parent | `omnigent-integration-automations-test.el` `omnigent-integration-automations-history` |
| Open a failed run without a conversation and read the launch error | `omnigent-integration-automations-test.el` `omnigent-integration-automations-launch-failure` |
| Decline deletion with `? k`, check that the automation remains, then confirm and verify removal | `omnigent-integration-automations-test.el` `omnigent-integration-automations-delete` |

Use a separate server configuration for the disabled case. Verify that
`/v1/info` reports automations unavailable before testing the commands.
Disabling `automations_v2` alone can leave the legacy scheduler available.

| Journey | Integration test |
|---|---|
| See why listing automations and creating one from a session are unavailable | `omnigent-integration-automation-disabled-test.el` (`omnigent-integration-automations-disabled`) |

### Automation journeys for #274

The automation fixture exercises the
[event editor](automations.md#event-sources-and-filters). Enable native
event triggers for delivery tests. Keep schedules available when testing
a server with event triggers disabled.

| Journey | Test |
|---|---|
| Cycle with `T`, check inactive keys and faces, and restore both trigger drafts | `omnigent-integration-automations-trigger-cycle` |
| Press `s` for Schedule, switch to Event with `T`, then press `s` for From sessions. Switch back and verify `s` opens Schedule again | `omnigent-integration-automations-trigger-keys` |
| Restrict the visible columns and cycle order without hiding saved rows or losing their current trigger | `omnigent-integration-automations-trigger-preference` |
| Cycle with `t`, restore the repository and branch, and verify the trigger and prompt stay unchanged | `omnigent-integration-automations-host-cycle` |
| Select multiple events with comma hints. Save, reopen, and replace the event trigger with a schedule | `omnigent-integration-automations-event-create` |
| Save both label filters and verify that the server excludes the automation’s own sessions by default | `omnigent-integration-automations-event-filters` |
| Correct missing events, invalid labels, and an incompatible sandbox session mode without losing edits | `omnigent-integration-automations-event-validation` |
| Keep Event visible on a server with events disabled. Explain the restriction on save and switch to Schedule | `omnigent-integration-automations-event-disabled` |
| Select multiple projects, agent, creator, and muted sessions. Enable own sessions and check the warning and saved IDs | `omnigent-integration-automations-event-sources` |
| Filter by source session, trigger a run, inspect its history, and open the continued conversation | `omnigent-integration-automations-event-history` |
