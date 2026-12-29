# Transcript Rendering Design

**Status:** Implemented in `omnigent-conversation.el`. This document defines how a
conversation buffer draws transcript items: blocks, folds, incremental updates, and
Markdown. [conversation-buffer.md](conversation-buffer.md) owns transcript state and
event reconciliation.

## Blocks and folds

| Item | Presentation |
|------|--------------|
| Fired reminder | Fold the prompt under the optional title and local scheduled time. Identify the native UTC header in user messages, including restored history. |
| User message | `You:` label, Markdown when ready, no fold. |
| Assistant message | Agent name label, plain text while streaming, Markdown when ready, no fold. Group messages by response ID as described below. |
| Reasoning | Text inside a shared fold with tool calls, or a `Thinking` fold when there are no adjacent calls. |
| Function call | Foldable block with tool name, argument summary, and status in the header; full arguments and output in the body. |
| Function call output | Merge into its function-call block. |
| Compaction | A top-level block in the tool header format, without a fold marker or body. Show `Conversation compacted` with the done icon when a compaction completes. While compaction runs, show its status block instead; see [conversation-buffer.md](conversation-buffer.md#session-state-blocks). A failed compaction adds no block. A snapshot replaces the live block with the server's compaction item. The block ends a tool group. |
| Error | Show an `Error:` heading and the full message in its own block, without a fold. |

Show each assistant response under one heading. Keep commentary, tool groups, and final
text in transcript order during streaming and after completion. A message without a
response ID has its own heading.

Group adjacent reasoning and tool calls with the same response ID. Items without
a response ID can share a fold with each other. Other visible transcript items
end the group. When a group contains reasoning and calls, use a summary such as
`Thought, ran 3 commands`. Update the summary as calls arrive and preserve the
fold state. Opening the group shows reasoning text and individual call folds in
transcript order. A call keeps its fold state when the group closes.

Use `omnigent-shadow` for top-level tool headings and `omnigent-default`
for nested calls. Use `omnigent-status-failed` for failures. Give each
indicator the face of its text. Keep `omnigent-conversation-fold-marker`
on tool folds at both levels.

Separate blocks with a blank line. Use distinct headings and faces for error
and elicitation blocks, without literal borders. A fold has a `▶` or `▼`
header followed by its body. Bodies are flush left. Reasoning, tool groups,
and individual calls start collapsed. Only the user changes their fold
state. Use the `invisible` text property for folded bodies and reapply it when
streamed text is appended. Use the smallest folding implementation that works,
following agent-shell's approach. Show running, done, or failed in the tool
header. Incremental search uses its default fold behavior.

Bound tool output for display: lines longer than 32,768 characters retain 200
characters at each end and show the omitted count. Outputs longer than 1,000
lines retain the first and last 400 lines and show the omitted count. Apply
both limits deterministically on refresh. Fetching omitted content is deferred;
mark the constants with a `ponytail:` comment naming that upgrade path.

Faces: `omnigent-conversation-prompt` for the composer prompt and message labels,
`omnigent-conversation-reasoning` for reasoning, and `omnigent-status-failed`
for error headings and interrupt markers. Apply Markdown to ready messages and
highlight composer text as described in [Markdown](#markdown).
Show the session plan in the plan block described in
[conversation-buffer.md](conversation-buffer.md#status-blocks). Do not add a
separate plan panel.

Show the main worktree folder name as the project name. For a linked
worktree, append its folder name in parentheses. Use the workspace folder
name when worktree information is unavailable. Show the host name in
brackets, followed by the model, reasoning effort, access mode, and context
window usage. Use the session's host ID to find the host name in the
server's host list. The buffer name shows the session name. Omit the
harness and session name from the header. Show
unknown values when they are unavailable.  Update the header from session
snapshots and stream events.

## Transcript updates

Keep unchanged transcript blocks in the buffer, including their display
properties. Append new blocks and replace only blocks whose rendering inputs
change. Track boundary markers and rendering inputs by item ID. For a grouped
reply, use the first message's item ID and include all messages in its
rendering inputs. Reconcile snapshot removals and ordering against the server
state.  This strategy applies to both stream updates and snapshots. The first
snapshot in an empty buffer inserts all blocks; later snapshots preserve
unchanged blocks. A stream update can replace the current block without
rebuilding the full transcript. Stream updates remain batched at 50 ms
intervals while a response is active.

Updates can target any existing item, including an earlier message. Compare
rendering inputs for each block. An update to any message in a grouped reply
can change that reply's block. Replace the affected block at its existing
position. Function-call rendering inputs include the output matched by call
ID, so late tool output updates its earlier call block. Opening or closing a
tool group changes the visibility of its calls.

The conversation layer decides whether to accept an event. Committed items
reject added-item events and text deltas. A later final full item or snapshot
can still replace their content. Rendering does not bypass these rules or infer
event order from the displayed block position.

When a ready message changes, discard its previous Markdown properties with the
replaced text. Apply Markdown again when the replacement enters the display
area. Preserve unchanged blocks, composer text, request drafts, folds, point,
and reading position. See [Markdown](#markdown) for
readiness and deferred processing.

Reconciliation still scans transcript items to compare rendering inputs. It
avoids deleting, inserting, and parsing all message text on each update; it does
not make each update constant-time.

## Markdown

This section defines when message text is ready for Markdown and how the
client applies Markdown properties.

### Scope

Apply Markdown highlighting and display properties to agent messages,
user messages, submitted pending messages, request card text, and the
composer. Use `markdown-mode` to interpret Markdown, including native
syntax highlighting for fenced code.  Tool output, reasoning folds,
error messages, labels, and request widgets keep their existing
presentation.

Keep the source text unchanged. Message display can conceal Markdown delimiters.
The composer keeps delimiters visible so the user can edit the source. Sending
uses the exact composer text, without display properties.

### Ready for Markdown

A block is ready when the frontend can apply Markdown without processing each
incoming text delta. Ready does not mean immutable.

| Text | Ready condition |
|---|---|
| User message | The message is accepted or loaded from a snapshot. |
| Submitted pending message | The submitted text is available in full. |
| Agent message | A final full item arrives, the next block starts, or the response ends. |
| Request card text | The request card is inserted. |
| Snapshot message | The full message is available from the snapshot. |
| Composer | The user edits the draft. |

An active agent message remains plain text while its text streams. Starting a
new block ends the previous active text section for Markdown purposes. The final
message in a response becomes ready when its final item arrives or the response
ends. Snapshot messages are ready even if the session is still running.

Readiness permits processing. It does not require immediate processing
of text outside the window. Apply Markdown to request card text when
the card is inserted, before adding the response widgets.

### Visible text and deferred processing

A message can be expanded but outside the window. Expanded messages are not
necessarily visible on screen. The composer can also be outside the window when
the user reads earlier history.

Use Emacs fontification to defer Markdown processing until ready text enters the
area that Emacs requests for display. Fontification can include nearby text.
When any part of a ready message needs processing, interpret the whole message.
This preserves Markdown constructs that span lines, such as fenced code blocks.

Apply the resulting faces and display properties directly to the existing text.
Mark the block as processed. Leave those properties in place on later updates
that do not change the block. Do not keep a separate cache of Markdown strings
or parsed messages.

After a composer edit, invalidate its Markdown properties and request
fontification. Interpret the whole composer when fontification runs. Do not
apply message delimiter hiding to the composer.

### Transcript updates and later corrections

Preserve unchanged transcript blocks in the buffer. Append new blocks. Replace
only blocks whose rendering inputs change. Tool output can change the associated
tool-call block. Snapshots can also remove or reorder blocks.

Track item IDs, rendering inputs, and boundary markers to identify affected
blocks. This tracking supports transcript reconciliation; it is not a Markdown
cache. Preserve composer text, request drafts, folds, point, and reading
position.

A later final item or snapshot can correct an existing message. Readiness does
not prevent that correction. Replace the affected block and discard its old
Markdown properties. If the replacement is ready, apply Markdown again when it
enters the display area. Other blocks retain their properties.

### Images

Show a Markdown image (`![alt](path)`) that names a PNG, JPEG, GIF, or
WebP file inline in ready message text. Download it once through the
Omnigent API, without TRAMP. A path in the session workspace uses the
workspace read. An absolute path outside it uses the family read,
which the server resolves to a same-host child session's workspace.

Fit each image to the table width: the narrowest window showing the
conversation, less the line prefix. Never enlarge an image. Keep the
downloaded bytes for the buffer, so a resize re-fits the image without
a new download. These bytes are file content, not a Markdown cache.

Keep the image text a link that opens the file in a read-only
buffer. If the download fails or the bytes are not an image, show the
link.

### Performance boundaries

A snapshot can contain thousands of blocks. Insert their source text and mark
ready messages without parsing Markdown for the entire history. Defer Markdown
work for messages outside the display area.

During streaming, update the active block without parsing its Markdown on every
delta. Existing transcript batching can still combine stream updates. Completed
messages require no repeat Markdown processing unless their rendering inputs
change.

Transcript reconciliation still scans item state. This design avoids rebuilding
all transcript text and parsing all Markdown on each update. It does not provide
constant-time reconciliation or incremental Markdown parsing within a block.

### Checks

Check that active text remains plain until ready. Check readiness after a final
item, a new section, response completion, and snapshot loading. Check that
messages outside the display area remain unprocessed until requested.

Check that unchanged blocks retain their properties. Check that later
corrections invalidate only affected blocks. Check composer highlighting after
edits, visible delimiters, exact source text, and read-only transcript
protection.  Use large histories to check that one active update does not render
all items.
