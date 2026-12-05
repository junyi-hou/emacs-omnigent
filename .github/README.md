# Upstream feature review

The [workflow](workflows/upstream-feature-review.yml) uses Claude Code to compare
upstream Omnigent releases with the Emacs client. It puts proposed issues in
the Actions run summary. A maintainer can file a proposal and use
`/implement` to request a draft pull request.

## Set up GitHub Actions

1. Make sure the workflow is on the repository's default branch.
2. Choose an authentication method. Add its repository secret under
   **Settings → Secrets and variables → Actions → Secrets**.
   - **OpenRouter:** Create an OpenRouter API key and save it as
     `OPENROUTER_API_KEY`.
   - **Claude subscription:** Sign in to Claude Code locally with your
     eligible Claude plan and run `claude setup-token`. Save the token as
     `CLAUDE_CODE_OAUTH_TOKEN`. See the
     [Claude Code Action setup guide](https://github.com/anthropics/claude-code-action/blob/main/docs/setup.md).
   If you set both secrets, the workflow uses the Claude Code OAuth token.
3. In the **Variables** tab, add any of the repository variables below.
4. To use `/implement`, go to **Settings → Actions → General → Workflow
   permissions** and enable **Allow GitHub Actions to create and approve
   pull requests**. Review the draft PR before merging it.

| Repository variable | Purpose |
| --- | --- |
| `UPSTREAM_LAST_REVIEWED_TAG` | Last upstream release you reviewed. The weekly scan starts after this tag. The initial default is `v0.21.0`. |
| `UPSTREAM_REVIEW_MODEL` | Model for manual and weekly release scans. |
| `IMPLEMENTATION_MODEL` | Model for `/implement`. |

With OpenRouter, use a full OpenRouter model ID. Both jobs default to
`anthropic/claude-sonnet-5.5`. With OAuth, use a Claude Code model name or
alias. Both jobs default to `sonnet`.

## Set up issue publication

1. Set the repository variable `UPSTREAM_LAST_REVIEWED_TAG` to the last
   upstream release you reviewed. Use `v0.21.0` to start from that baseline.
2. In **Settings → Environments**, create `upstream-review-manual` and add
   required reviewers. Create `upstream-review-scheduled` without required
   reviewers. Restrict both environments to your default branch.
3. Create a fine-grained GitHub token scoped to this repository with
   **Variables: Read and write**. Add it as the environment secret
   `UPSTREAM_REVIEW_TAG_UPDATE_TOKEN` in both environments.

The publication job uses the workflow token to create issues and the
environment token to read and update the review tag.

## Run and review a scan

Go to **Actions → Upstream feature review → Run workflow**. The defaults
review from `v0.21.0` (exclusive) through `v0.22.0` (inclusive). Inspect the
exact issue drafts in the run summary, then approve the publication job
through **Review deployments**.

The weekly scan is scheduled for Saturdays at 7:00 a.m. Pacific time. It
skips Claude Code if there is no newer stable release. When the scan produces a
complete report, publication starts automatically.

The publication job advances `UPSTREAM_LAST_REVIEWED_TAG` after every
draft has been filed or matched to an existing issue. A complete review
with no drafts also advances the tag. Incomplete coverage or a failed
issue creation leaves the tag in place. A retry checks existing issues
for matching keys or titles.

## Request an implementation

1. Choose an open issue with a clear scope and acceptance criteria.
2. From an account with repository write access, start a new comment with
   `/implement`. You can add instructions after a space or on the next line.
   For example, write `/implement Add a unit test for the empty state.`
   Claude Code applies these instructions within the approved issue scope.
3. Check the **Upstream feature review** run. Claude Code works on a GitHub-hosted
   runner. If it prepares a patch, a separate job opens a draft PR for
   you to review. If there is no patch, check the Claude Code step log.

For work that needs design, settle the design in the issue before using
the command or implement the change yourself.
