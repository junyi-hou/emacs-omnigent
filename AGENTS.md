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

Follow the applicable design decisions in `docs/` when implementing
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
- When you add an interactive command or change its user-visible behavior,
  add or update the affected user journey and its integration test in the
  same change. This rule also applies when a journey changes outside a
  command. Follow the [integration test instructions](test/integration/AGENTS.md).
- Run `make test-deps` to install the unit test dependencies in `.tools/test-elpa`.
  Then run `make unit-test` to check unit test changes.

## Markdown

- Run `fill-region` on changed Markdown text with `emacsclient` when it is available. Use `$TMPDIR` prefix to find the emacsclient socket.
