# Design documents

These documents record the design decisions for the Emacs client. Each document
owns one feature or layer. Other documents link to it instead of repeating its
rules.

## Arrangement

Use a chat-centered interface. Show one session per conversation buffer in the main
window. Offer the session list in a left side window. By default, open it after
the first successful server connection. The user can disable this behavior
with `omnigent-open-session-list-on-connect` or toggle the sidebar manually.
Do not reopen the session list on a connection retry. Do not merge transcripts.
Follow Emacs key binding conventions across all views.

## Documents

| Document | Owns |
|---|---|
| [transport.md](transport.md) | Server connections, REST, SSE, and WebSocket transport, authentication, and the one-shot request callback contract |
| [reconnection.md](reconnection.md) | Recovery after a client outage: snapshots, retries, and drafts |
| [session-tree.md](session-tree.md) | Session management, the session list, session creation, and forks |
| [automations.md](automations.md) | Schedules, event triggers, automation drafts, session copies, and run history |
| [memory.md](memory.md) | Personal memory, Markdown drafts and agent access |
| [workflows.md](workflows.md) | Saved workflows, composer completion, and on-demand runs |
| [conversation-buffer.md](conversation-buffer.md) | One conversation buffer: lifecycle, transcript state, side chats, errors, and elicitations |
| [composer.md](composer.md) | Sending, steering and queuing, mentions, quotes, attachments, and slash commands |
| [transcript-rendering.md](transcript-rendering.md) | Transcript blocks, folds, incremental updates, and Markdown |
| [pull-requests.md](pull-requests.md) | Linked pull requests, PR patches, and review comments |
| [workspace.md](workspace.md) | Remote workspace file access, paths, finding and searching files, patches, and commits |
| [integration-testing.md](integration-testing.md) | How integration tests run |
| [user-journeys.md](user-journeys.md) | Critical user journeys and their integration tests |

## Nongoals

No full dashboard, policy editor, Git staging or commit actions in v1.
Agent and policy definitions remain in configuration files.
