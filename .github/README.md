# Upstream feature review

The [workflow](workflows/upstream-feature-review.yml) uses Codex to compare
upstream Omnigent releases with the Emacs client. It puts proposed issues in
the Actions run summary. A maintainer can file a proposal and use
`/implement` to request a draft pull request.

## Set up GitHub Actions

1. Make sure the workflow is on the repository's default branch.
2. Create an OpenAI API key in a project with API billing enabled. In the
   GitHub repository, go to **Settings → Secrets and variables → Actions →
   Secrets**. Add a repository secret named `OPENAI_API_KEY`.
3. In the **Variables** tab, add any of the repository variables below.
4. To use `/implement`, go to **Settings → Actions → General → Workflow
   permissions** and enable **Allow GitHub Actions to create and approve
   pull requests**. Review the draft PR before merging it.

| Repository variable | Purpose |
| --- | --- |
| `UPSTREAM_LAST_REVIEWED_TAG` | Last upstream release you reviewed. The weekly scan starts after this tag. The initial default is `v0.21.0`. |
| `UPSTREAM_REVIEW_MODEL` | OpenAI model ID for manual and weekly release scans. |
| `IMPLEMENTATION_MODEL` | OpenAI model ID for `/implement`. |
| `CODEX_MODEL` | Shared fallback for either model setting. If neither setting for a job is set, Codex chooses its default model. |

## Run and review a scan

For a first run, go to **Actions → Upstream feature review → Run workflow**.
The manual defaults review the range from `v0.21.0` (exclusive) through
`v0.22.0` (inclusive). Change both tags as needed for a backfill.

The weekly scan is scheduled for Mondays at 16:23 UTC. It reviews all stable
releases after `UPSTREAM_LAST_REVIEWED_TAG`. If there is no newer stable
release, the run skips Codex.

Open the run summary and check the coverage and proposals. File issues
for the proposals you want to track. When you finish reviewing the range,
set `UPSTREAM_LAST_REVIEWED_TAG` to the last release you reviewed. You update
this variable manually. If a run fails or its coverage is incomplete, keep
the old tag and rerun the range after you resolve the problem.

## Request an implementation

1. Choose an open issue with a clear scope and acceptance criteria.
2. From an account with repository write access, post a new comment that
   contains exactly `/implement`.
3. Check the **Upstream feature review** run. Codex works on a GitHub-hosted
   runner. If it prepares a patch, a separate job opens a draft PR for
   you to review. If there is no patch, check the Codex step log.

For work that needs design, settle the design in the issue before using
the command or implement the change yourself.
