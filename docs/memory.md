# Personal memory

[Issue #403](https://github.com/junyi-hou/emacs-omnigent/issues/403)
lets users inspect and correct the notes that guide future agent turns.
Omnigent v0.27.0 stores these notes for the signed-in user across sessions.
Factory project memory (#301) is separate.

## List and menus

Open a server-specific `tabulated-list-mode` buffer with
`M-x omnigent-memory`. Show path, description and last update. Use
`?` to open a Transient. Its keys apply only while the menu is open.
Keep standard Emacs navigation and quit commands. Expose each operation
as an interactive command so users can bind it themselves.

| Menu key | Action |
|---|---|
| RET | Open the entry in memory details mode |
| d | Edit the description in the minibuffer |
| c | Create an entry in memory details mode |
| k | Confirm deletion by path |
| s | Search when the server supports it |
| g | Reload all entries and the preference |
| t | Toggle agent access and show the saved preference |

`RET` in the list also opens the entry at point.

Turning off agent access blocks agent reads and writes. Users can still
inspect and manage saved notes. Reopen the list to verify the setting.

## Memory details mode

`omnigent-memory-detail-mode` edits one note in place, like a workflow
step or an automation draft. Show the path and description in a summary
above the content. The summary is not part of the buffer text. Edit the
Markdown content directly below it.

The header shows the active bindings. The defaults are `C-c C-c` to save,
`C-c C-k` to cancel and `C-c C-o` to open the settings menu. In the
settings menu, `p` changes the path and `d` changes the description.
Settings stay local until the user saves. Confirm before discarding
changes. Keep drafts on request failure.

Use one `completing-read` prompt with free input for the path. Offer
`/user/`, `/feedback/`, project prefixes from saved paths and the current
repository when known. A path identifies a note. The runner prioritizes
matching project paths at startup. Paths do not restrict access. If a new
note has no path when the user saves, ask for one.

Changing the path of a saved note moves it. Confirm the move on save,
and show the pending move in the summary. The server has no rename call.
Write the note at the new path, then delete the old path. If the new path
already holds a note, keep the draft and write nothing.

## Server contract

Use authenticated REST requests. Read `memory` and `memory_search` from
`/v1/info`. Follow `next_page_token` on `GET /v1/memory/entries`.
Use `POST /v1/memory/search` for ranked matches. Refresh restores the list.
Read and update `/v1/settings/managed-memory` with GET and PUT.

Use GET, PUT and DELETE on `/v1/memory/entry`. Read the full note
before editing. Check again before saving to detect a duplicate path,
deletion or concurrent edit. A move checks both the old and the new
path. The server has no atomic conditional write, so another write can
still occur between the check and save. Report server errors
separately from an empty list. Never use local files or TRAMP for
storage.
