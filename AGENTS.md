# Agent Instructions

## Project scope

Support Emacs-native workflows for communicating with coding agents and
reviewing their work. Before adding a feature, identify how it directly
enables one of these workflows. Keep unrelated features out of the client.
Keep session sharing, a separate inbox, and remote browser or terminal
control out of the client.

- Reuse existing Emacs commands and conventions where they meet the need.
  Feature parity with other Omnigent clients is not a goal.
- Design for remote execution first. Keep chat and review usable without a
  local checkout or direct access to the execution host's filesystem.
- Support graphical Emacs only. Do not add fallbacks or tests for
  terminal frames.
- Prefer the Omnigent API for workspace operations. Avoid TRAMP calls during
  routine buffer updates. Preserve support for existing TRAMP buffers.

## Design

Follow the applicable design decisions in `docs/` and `docs/adr/` when implementing
changes. If a change conflicts with a design decision, ask before changing the
implementation or the decision.

## Style

- Do not use `cl-loop`.
- Run `make format` after editing Emacs Lisp files.
- Define all user options in `omnigent-options.el`.

## Interactive functions

- Define all interactive functions in `omnigent.el`.

## Docstrings

- Add a docstring to every function, including private functions and test functions.
- Add a docstring to every public variable.

## Tests

- Put unit tests in `test/unit/` in files named `*-test.el`. Use unit tests for
  behavior you can check without starting the Omnigent server or the local mock.
- Put each live integration test in its own `*-test.el` file in
  `test/integration/fixtures/`. Define exactly one `ert-deftest` per file.
- Call `omnigent-integration-with-run` once per integration test. The macro
  starts an isolated environment for the test and cleans up its resources.
  Keep shared setup and cleanup in `test/integration/omnigent-integration-fixture.el`.
- When a change adds or changes a user journey, add integration test coverage
  for it in the same change. A user journey is a sequence of user-visible
  steps that reaches a goal, such as showing a workspace image inline in a
  reply. Extend the integration test that covers the closest existing
  journey, or add a new fixture file if no test covers it. Drive the journey
  through the steps below and check the visible result. Unit tests alone
  are not sufficient for a new journey. Update
  [the user journey list](docs/user-journeys.md) to name the test.
- Act as the user in integration tests with the steps in
  `test/integration/omnigent-integration-steps.el`. Press keys, choose menu
  items, and answer prompts through these steps. Do not call private
  `omnigent--` functions to skip a menu or a prompt. Add a step when a
  journey needs a user action that no step covers.
- Run `make test-deps` to install the unit test dependencies in `.tools/test-elpa`.
  Then run `make unit-test` to check unit test changes.
- Run `make integration-deps` to install the integration test dependencies.
  Then run `make integration-test` to check integration test changes.
  See the [integration testing guide](docs/integration-testing.md) for setup details.

## Markdown

- Run `fill-region` on changed Markdown text with `emacsclient` when it is available. Use `$TMPDIR` prefix to find the emacsclient socket.
