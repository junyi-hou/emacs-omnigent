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
| Create and manage sessions, search archived messages, decline or confirm restoration and deletion of sessions, worktrees and local branches | `omnigent-integration-session-management-test.el` |
| Select a parent session | `omnigent-integration-session-management-test.el` (`omnigent-integration-session-management-parent-session`) |
| Send, steer and queue messages | `omnigent-integration-messaging-test.el` |
| Keep a selection while a reply streams | `omnigent-integration-messaging-test.el` (`omnigent-integration-messaging`) |
| Follow delegated work, inspect failed and successful tool calls, expand and collapse output, and read the parent agent's answer | `omnigent-integration-messaging-test.el` (`omnigent-integration-messaging-agent-delegation`) |
| See the muted spinner and fold marker for running background processes and read their commands | `omnigent-integration-messaging-test.el` (`omnigent-integration-messaging-background-processes`) |
| Show embedded assistant images | `omnigent-integration-messaging-test.el` (`omnigent-integration-messaging-embedded-image`) |
| Read a table with symbol glyphs, such as ✓, aligned in an agent reply | `omnigent-integration-messaging-test.el` (`omnigent-integration-messaging-table`) |
| Answer approvals and forms, leaving optional choices unanswered, pick titled and multiple choices, and allow or decline Claude MCP links, without losing a draft | `omnigent-integration-messaging-test.el` (`omnigent-integration-messaging-elicitation-direct`) |
| Answer child requests from either conversation | `omnigent-integration-messaging-test.el` (`omnigent-integration-messaging-elicitation-mirrored`) |
| Interrupt a turn | `omnigent-integration-messaging-test.el` (`omnigent-integration-messaging-interrupt-and-continue`) |
| Fork a session | `omnigent-integration-session-management-test.el` (`omnigent-integration-session-management-fork-from-response`) |
| Start a conversation in the same workspace with `/new` | `omnigent-integration-messaging-test.el` (`omnigent-integration-messaging-new`) |
| Compact conversation history with `/compact` and see the compaction block in the archived face | `omnigent-integration-messaging-test.el` (`omnigent-integration-messaging-compact`) |
| Replace a conversation with `/clear` | `omnigent-integration-messaging-test.el` (`omnigent-integration-messaging-clear`) |
| Open a side chat with `/side` or `/btw` and ask a question | `omnigent-integration-messaging-test.el` (`omnigent-integration-messaging-side-chat`) |
| Move a session to another workspace and keep its draft | `omnigent-integration-session-management-test.el` (`omnigent-integration-session-management-move-workspace`) |
| Link and unlink pull requests and view PR and commit diffs | `omnigent-integration-pull-request-test.el` |
| Select a nested worktree, review changes and choose a comparison base | `omnigent-integration-workspace-review-test.el` |
| Search workspace contents and open a result at its matching line | `omnigent-integration-workspace-search-test.el` |
| Recover after sleep | `omnigent-integration-sleep-recovery-test.el` |
| Reconnect a visible idle conversation | `omnigent-integration-stream-drop-test.el` (`omnigent-integration-stream-drop-visible-idle`) |
| Reconnect on send and recover a streaming reply | `omnigent-integration-stream-drop-test.el` (`omnigent-integration-stream-drop-hidden-and-streaming`) |
| Add, edit, attach and delete PR review comments | `omnigent-integration-pull-request-test.el` |
| Resume editing at the end of each quote in Markdown and send the draft from the composer or a side chat | `omnigent-integration-messaging-test.el` (`omnigent-integration-messaging-quote`) |
| Paste text and an image into the composer and reject multiple files | `omnigent-integration-messaging-test.el` (`omnigent-integration-messaging-paste`) |
| Upload a file into the composer | `omnigent-integration-messaging-test.el` (`omnigent-integration-messaging-upload`) |
| Queue, edit, delete and steer queued messages | `omnigent-integration-messaging-test.el` (`omnigent-integration-messaging-queue`) |
| Mention a session in the composer | `omnigent-integration-messaging-test.el` (`omnigent-integration-messaging-mention`) |
| Show a workspace image inline and open it | `omnigent-integration-messaging-test.el` (`omnigent-integration-messaging-images`) |
| See which workspace commit comparison failed | `omnigent-integration-conversation-directory-test.el` |
| See which workspace folder failed to open, find a file, attach it to a conversation and reopen it | `omnigent-integration-conversation-directory-test.el` |
| Open a linked file in an agent reply and see why a missing file does not open | `omnigent-integration-messaging-test.el` (`omnigent-integration-messaging-linked-file`) |
| Open a nested agent’s workspace file from a parent reply | `omnigent-integration-messaging-test.el` (`omnigent-integration-messaging-child-file`) |
| Cancel a Claude rewind, then restore, edit and resend a prompt | `omnigent-integration-messaging-test.el` (`omnigent-integration-messaging-rewind`) |
| Set a goal and expand its objective above the composer | `omnigent-integration-messaging-test.el` (`omnigent-integration-messaging-goal`) |
| Change the model, reasoning effort and permission mode, check the first header row, then check informational commands | `omnigent-integration-settings-test.el` |
| Mute a session or toggle unread | none |
| Create a session with Smart Routing | none |
| Close and reopen a PR, convert it to draft and mark it ready | `omnigent-integration-pull-request-test.el` (`omnigent-integration-pull-request-state`) |
| Cancel a squash merge and then merge the selected PR head | `omnigent-integration-pull-request-test.el` (`omnigent-integration-pull-request-merge`) |
| Add a PR to the merge queue and remove it | `omnigent-integration-pull-request-test.el` (`omnigent-integration-pull-request-queue`) |
| See why a merge failed after the branch changed | `omnigent-integration-pull-request-test.el` (`omnigent-integration-pull-request-stale-head`) |
| See why GitHub denied a merge | `omnigent-integration-pull-request-test.el` (`omnigent-integration-pull-request-permission`) |
