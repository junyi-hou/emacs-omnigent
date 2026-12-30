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
| RET | Read the full entry in a read-only Markdown buffer |
| e | Edit the Markdown body |
| d | Edit the description in the minibuffer |
| c | Create an entry |
| k | Confirm deletion by path |
| s | Search when the server supports it |
| g | Reload all entries and the preference |
| t | Toggle agent access and show the saved preference |

Turning off agent access blocks agent reads and writes. Users can still
inspect and manage saved notes. Reopen the list to verify the setting.

## Paths and drafts

Use one `completing-read` prompt with free input. Offer `/user/`,
`/feedback/`, project prefixes from saved paths and the current repository
when known. A path identifies a note. The runner prioritizes matching
project paths at startup. Paths do not restrict access.

Keep the path fixed during editing. Show the path and description
in the header and only the note text in the Markdown buffer.
Ask for an optional description on creation only. Show the active save
and cancel bindings before the path and description in the editor
header. The defaults are `C-c C-c` to save and `C-c C-k` to cancel.
Confirm before discarding changes. Keep drafts on request failure.

## Server contract

Use authenticated REST requests. Read `memory` and `memory_search` from
`/v1/info`. Follow `next_page_token` on `GET /v1/memory/entries`.
Use `POST /v1/memory/search` for ranked matches. Refresh restores the list.
Read and update `/v1/settings/managed-memory` with GET and PUT.

Use GET, PUT and DELETE on `/v1/memory/entry`. Read the full note before
editing. Check again before saving to detect a duplicate path, deletion
or concurrent edit. The server has no atomic conditional write, so another
write can still occur between the check and save. Report server errors
separately from an empty list. Never use local files or TRAMP for storage.
