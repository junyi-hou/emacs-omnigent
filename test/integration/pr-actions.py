"""Local gh responses for the PR lifecycle journeys. Never contact GitHub."""

import json
import sys
from pathlib import Path

ROOT = Path(__file__).parent
HEAD = "b" * 40
REPO = "github.com/example/repo"


def reply(**fields):
    """Return one gh JSON result."""
    print(json.dumps(fields))


def queue(body):
    """Serve queue queries and mutations for PR 46."""
    variables = body["variables"]
    state = ROOT / "pr-46"
    if "number" in variables:
        enabled = variables["number"] == 46
        node = dict(id="PR46", headRefOid=HEAD, isMergeQueueEnabled=enabled,
                    isInMergeQueue=enabled and state.exists())
        reply(data={"repository": {"pullRequest": node}})
    elif variables["input"] == {"pullRequestId": "PR46", "expectedHeadOid": HEAD}:
        state.write_text("queued")
        reply(data={"enqueuePullRequest": {"mergeQueueEntry": {"position": 1}}})
    elif variables["input"] == {"id": "PR46"}:
        state.unlink()
        reply(data={"dequeuePullRequest": {"mergeQueueEntry": {"id": "entry"}}})
    else:
        sys.exit("Unexpected queue mutation")


def main(args):
    """Apply only the commands expected for each fixture PR."""
    if args == ["auth", "token", "-h", "github.com"]:
        return print("fixture-only")
    if args[:4] == ["repo", "view", REPO, "--json"]:
        return reply(squashMergeAllowed=True)
    if args[:7] == ["api", "--hostname", "github.com", "-X", "POST", "graphql", "--input"]:
        return queue(json.loads(Path(args[7]).read_text()))
    if args[:2] == ["pr", "ready"] and args[2:] == ["--undo", "44", "-R", REPO]:
        return (ROOT / "pr-44").write_text("draft")
    if len(args) < 5 or args[0] != "pr" or args[3:5] != ["-R", REPO]:
        sys.exit(1)
    action, number = args[1:3]
    if number not in ("44", "45", "46", "47", "48"):
        sys.exit(1)
    path = ROOT / f"pr-{number}"
    state = path.read_text() if path.exists() else "OPEN"
    if action == "view":
        return reply(number=int(number), url=f"https://{REPO}/pull/{number}",
                     title="Lifecycle", isDraft=state == "draft",
                     state=state if state in ("CLOSED", "MERGED") else "OPEN",
                     headRefOid="c" * 40 if state == "moved" else HEAD)
    if number == "44":
        return path.write_text({"close": "CLOSED", "reopen": "OPEN", "ready": "OPEN"}[action])
    if action == "merge" and args[5:] == ["--squash", "--match-head-commit", HEAD]:
        if number == "47":
            path.write_text("moved")
            sys.exit("Head branch was modified")
        if number == "48":
            sys.exit("Resource not accessible (HTTP 403)")
        if number == "45":
            return path.write_text("MERGED")
    sys.exit(1)


if __name__ == "__main__":
    main(sys.argv[1:])
