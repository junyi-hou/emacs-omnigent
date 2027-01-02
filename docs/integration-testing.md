# Integration testing

`make integration-test` starts a real Omnigent server and the official
local mock LLM server. The integration tests cover service health and
cleanup, session list setup, session creation, and the messaging
journey. The messaging test checks the composer, queued messages,
streamed replies, recovered history, and the running and idle states
in the session list. The test runs Codex with the local mock model.

`make unit-test` checks that the integration test fixtures isolate each run and
clean up its resources. These checks can run without either server.

The workflow and automation journeys check that expanded headings show
`▼` and folded headings show `▶`.

## Fixture lifetime

The runner groups the selected tests by fixture file and runs each group
in sequence. The first call to `omnigent-integration-with-run` starts
the Omnigent server and mock model. The remaining tests in the file reuse
them. The runner releases the resources after the group finishes.
A single selected test releases them when its `with-run` form ends.

Use `(omnigent-integration-with-session (run id "Title") ...)` when a test
starts in a fresh mock conversation. It calls `omnigent-integration-with-run`,
connects to the fixture server, and opens the new session from the list.
The body runs in the conversation buffer with `run` bound to the fixture
and `id` bound to the session ID. The helper disconnects on success or
failure. Use `omnigent-integration-with-run` directly when the test needs
different connection or session setup.

Mock sessions reuse the host until disconnect stops it. For a session that
requires its own agent configuration, use
`omnigent-integration--bundle-session`. It uploads the agent files
with the session and leaves the server defaults intact.

The fixture sets `CLAUDE_CODE_DISABLE_OFFICIAL_MARKETPLACE_AUTOINSTALL`, so
Claude Code does not clone its plugin marketplace into the fixture `HOME`.
After stopping the host, the runner sends `SIGTERM` to remaining processes
that run with the fixture’s `HOME`, such as Claude Code, to processes whose
arguments name a path in the fixture directory, and to Codex app servers
and MCP bridges that use the fixture’s bridge directory. Linux exposes
`HOME` through procfs; other systems match only the arguments. A process
that is still running 10 seconds after `SIGTERM` gets `SIGKILL`. The runner waits for these processes and the other
descendants to exit before deleting the directory. If the wait times out,
the runner reports the remaining process IDs and
leaves the fixture directory intact.

Use the same server settings throughout a file. Create fresh sessions in
each test and disconnect on exit. Use distinct mock prompts and workspace
paths when tests write files. Keep dependent steps in the same test.

## Graphical frame

The client supports graphical Emacs only, so `make integration-test` runs
the tests in a graphical frame, not in batch mode. On Linux without a
`DISPLAY` or `WAYLAND_DISPLAY`, the target starts Emacs with `xvfb-run`.
Install the `xvfb` package to use it. On macOS, Emacs opens a window in the
current desktop session. The target passes `--chdir`, because
Emacs.app starts in the home directory. `test/integration/omnigent-integration-runner.el`
copies the ERT output to standard error and exits with the ERT status.
Set `EMACS` to a build with graphical support. CI installs one from snap on
Linux and from the Homebrew cask on macOS, because the Emacs that
`setup-emacs` installs is terminal-only.

A graphical frame waits for minibuffer input that batch mode rejects. The
runner fails a test that opens the minibuffer and prints the prompt, so
answer every prompt that a test reaches. Like batch mode, the runner
ignores unsafe directory-local variables and kills conversation buffers
without asking to discard drafts. The runner stops the suite after
50 minutes if a test still hangs.

Set `INTEGRATION_SELECTOR` to an ERT selector to run some of the tests:

```sh
make integration-test INTEGRATION_SELECTOR='"pull-request"'
```

CI runs three groups of fixture files in parallel on each OS. Each file
stays on one runner so its tests can share a server. The runner assigns
files with the most tests first to the group with the fewest tests.

To reproduce the first group locally, run
`SHARD_INDEX=0 SHARD_COUNT=3 make integration-test`. The index starts at
zero. Omit both variables to run all selected tests.

## Journey steps

`test/integration/omnigent-integration-steps.el` holds the user actions
that integration tests take. `omnigent-integration-press` runs the command
bound to a key. `omnigent-integration-row-action` and
`omnigent-integration-pr-action` choose an item from a row menu by its
label. The PR step waits for the menu and each specified prompt.
Use `omnigent-integration-with-pr` to link a fresh session to a PR in
a separate workspace. The local `gh` stub handles each PR change.

`omnigent-integration-answering` answers prompts, including file prompts,
by matching their text and fails the test on a prompt it cannot answer. It also presses keys
in Transient menus such as the session creation and move menus: list the
keys under the menu's symbol, for example
`(omnigent--create-menu "a" "RET")`. A key that the menu hides or disables
fails the test. `omnigent-integration-run-command` runs a command that has
no key binding in the current buffer, as with `M-x`. Other steps open a PR
diff, type in the composer, send a message, and set mock model replies.

Use `omnigent-integration-search` for asynchronous search prompts. It types
the query in the minibuffer, waits for a matching candidate and selects
it. Supply answers for any confirmation prompts that follow the search.
Workspace content search uses Consult from `make test-deps`.

The optional fourth argument to `omnigent-integration-mock-reply` lists the
tools a request must offer. It defaults to `["exec_command"]` for Codex.
Use `[]` to match a worker prompt without requiring any tools.

The delegation test uses `omnigent-integration--start-mock-host` to set up
the mock provider and start the host. It uses `tar` and `curl` to upload
the parent agent, worker, and skill when it creates the session. Other
messaging tests use the same server with its default agents.

## Dependencies and setup

Install Node.js 24 with npm before you run the setup commands.

```sh
make integration-deps
make integration-test
```

`make integration-deps` clones the official Omnigent `v0.27.0` tag into
`.tools/omnigent-upstream-v0.27.0` if that checkout is missing. Set
`OMNIGENT_REPO` for both commands to use an existing checkout at a different
path.

`make integration-deps` runs `make test-deps` to install Emacs packages in
`.tools/test-elpa`. It uses npm to install Codex and Claude Code in
`.tools/agents`. The test target adds both executables to `PATH`.
If `uv` is missing, the target uses `curl` to download its
installer and installs `uv` in `.tools/uv/bin`. The target uses the upstream
lock file to install the server in `.tools/omnigent-server` and the mock
dependencies in `.tools/omnigent-mock`. It stores managed Python and the
download cache under `.tools/uv`. Repeat the setup command to reuse these files.
