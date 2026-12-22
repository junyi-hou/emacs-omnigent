# Integration test instructions

Read these instructions before you add or change a user journey, and before
you add or change an integration test.

## What to test

A user journey is the sequence of steps a user takes to reach a goal.
For example, a user opens a PR diff, comments on a line, and attaches the
comment to the chat draft.

When you add an interactive command or change its user-visible behavior,
add or update the journey record and integration test in the same change.
Update an existing journey if the command helps the user reach the same
goal. Add a journey if the command supports a new goal.

Apply the same rule if a step changes without a command change. For
example, a streaming reply can affect the user's text selection. Compare
what the user can do, must do, and sees at each step. Skip the update if
only the implementation changes.

For each journey, the test must:

1. Start the journey from the command, key binding, or menu item that the
   user uses.
2. Answer each prompt that the journey asks.
3. Check the result of each affected step before the next test action
   can hide or change that result.
4. Check the server state through the API when the journey changes it.
5. Check the failure or cancel path when the journey has one that the user
   can reach, such as a confirmation that the user declines.

Unit tests alone are not sufficient for a journey. Use unit tests in
`test/unit/` for logic that you can check without a server.

## How to test

- Put each journey group in its own `*-test.el` file in `fixtures/`, such
  as messaging or PR review. Define one `ert-deftest` for each sub-journey
  in the group, so that a failure in one sub-journey does not hide the
  others. Keep steps in the same test when they depend on the result of
  an earlier step.
- Add a new journey as a step of the sub-journey that it continues, or as a
  new `ert-deftest` in the file of its group. Add a new file when no group
  covers the journey.
- Start one Omnigent server per fixture file. Share it across all selected
  tests in that file. Stop it after the last selected test, even if a
  test fails.
- Each test must run on its own and in any order. Create fresh sessions
  for each test that needs them. Clean up changes that could affect other
  tests, even when a test fails.
- Act as the user with the steps in `omnigent-integration-steps.el`:
  - `omnigent-integration-press` runs the command bound to a key.
  - `omnigent-integration-row-action` and `omnigent-integration-pr-action`
    choose a row menu item by its label.
  - `omnigent-integration-answering` answers prompts by matching their text.
    A prompt with no answer fails the test.
  - `omnigent-integration-compose` and `omnigent-integration-send` type in
    the composer and send.
  - `omnigent-integration-mock-reply` sets what the mock model replies.
- Make agent messages with the upstream mock model. Set the reply with
  `omnigent-integration-mock-reply`, then send a prompt that matches it, so
  the reply comes through a real agent turn. Do not post agent messages or
  other conversation items to the server API to stand in for a reply.
  Post an item only when it comes from outside a model turn and the mock
  cannot produce it, such as an assistant image part from an imported
  session. Say why in the docstring of the function that posts it.
- Do not call private `omnigent--` functions to skip a menu or a prompt.
  Do not stub `transient-setup` or the minibuffer by hand. If no step covers
  a user action, add a step to `omnigent-integration-steps.el` and add a
  unit test for it in `test/unit/omnigent-integration-steps-test.el`.
- Always use `ert-info` around integration assertions and waits, including
  those in shared helpers. Describe the action and expected result so a
  failure identifies the step. Group related assertions for one result in
  the same block. Include the command or input when a loop checks several
  cases.
- Wait for asynchronous results with `omnigent-integration--wait`. Do not
  use fixed sleeps.
- The tests run in a graphical frame. Check graphical results, such as an
  image or a posframe, directly. Do not stub `display-images-p` or
  `display-graphic-p`.
- Keep shared setup and cleanup in `omnigent-integration-fixture.el`.

## How to run

- Run `make integration-deps` once to install the dependencies.
- Run `make integration-test INTEGRATION_SELECTOR='"NAME"'` to run the tests
  whose names match `NAME`.
- Run `make integration-test` to run all tests before you finish.
- Run `make unit-test` when you change the steps or the fixture.

See the [integration testing guide](../../docs/integration-testing.md) for
setup details.

## Records to update

Update these records in the same change as the test:

- [The user journey list](../../docs/user-journeys.md): add or change the
  row for the journey. Name the journey as the user would describe it, and
  name the test file that covers it. Do not leave a journey that you changed
  marked `none`.
- The docstring of the `ert-deftest`: list the journeys that the test
  covers, in the order that the test takes them.
- [The integration testing guide](../../docs/integration-testing.md): update
  it when you add a step, a fixture helper, or a run option.
