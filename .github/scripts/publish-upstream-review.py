"""Preview issue drafts, then publish them and advance the release cursor."""

import json
import os
import re
import subprocess
import sys
from pathlib import Path


def validate(review):
    """Reject malformed drafts before publishing any issues."""
    if not review["report"].strip() or type(review["coverage_complete"]) is not bool:
        raise ValueError("The review must contain a report and a coverage decision.")
    keys = set()
    titles = set()
    for issue in review["issues"]:
        key, title, body = (issue[field] for field in ("key", "title", "body"))
        if not re.fullmatch(r"[a-z0-9][a-z0-9-]{0,99}", key) or key in keys:
            raise ValueError(f"Invalid or duplicate issue key: {key!r}")
        version(issue["release_tag"])
        normalized_title = title.strip().casefold()
        if not normalized_title or normalized_title in titles or len(title) > 256 or "\n" in title or "\r" in title:
            raise ValueError("Issue titles must be unique, nonempty, and on one line.")
        if not body.strip() or len(body) > 65000 or "<!-- upstream-review:" in body:
            raise ValueError(f"Invalid body for issue {key!r}")
        keys.add(key)
        titles.add(normalized_title)


def summary(message):
    """Append a message to the Actions run summary."""
    with open(os.environ["GITHUB_STEP_SUMMARY"], "a", encoding="utf-8") as output:
        output.write(message + "\n")


def preview(path):
    """Show the exact drafts and save a validated batch for publication."""
    review = json.loads(os.environ["REVIEW_RESULT"])
    for issue in review["issues"]:
        marker = f"<!-- upstream-review:{issue['key']} -->"
        body = issue["body"].rstrip()
        if body.endswith("\n" + marker):
            issue["body"] = body.removesuffix(marker).rstrip()
    validate(review)
    summary(review["report"])
    summary("\n## Issue drafts")
    for issue in review["issues"]:
        summary(f"\n### {issue['title']}\n\nLabel: `{issue['release_tag']}`\n\n{issue['body']}\n")
    if not review["coverage_complete"]:
        summary("\nCoverage is incomplete. Publication and tag update are skipped.")
        return
    path.write_text(json.dumps(review), encoding="utf-8")
    with open(os.environ["GITHUB_OUTPUT"], "a", encoding="utf-8") as output:
        output.write("publishable=true\n")


def gh(*args, payload=None, token=None):
    """Call GitHub CLI with an optional separate credential and JSON input."""
    env = os.environ.copy()
    env.pop("UPSTREAM_REVIEW_TAG_UPDATE_TOKEN", None)
    if token is not None:
        env["GH_TOKEN"] = token
    return subprocess.run(
        ["gh", *args],
        input=json.dumps(payload) if payload is not None else None,
        env=env,
        text=True,
        stdout=subprocess.PIPE,
        check=True,
    ).stdout


def version(tag):
    """Convert a stable release tag to its numeric version."""
    if not re.fullmatch(r"v[0-9]+\.[0-9]+\.[0-9]+", tag):
        raise ValueError(f"Invalid stable tag: {tag!r}")
    return tuple(map(int, tag[1:].split(".")))


def publish(path):
    """Publish each draft once by key or title, then save the validated tag."""
    review = json.loads(path.read_text(encoding="utf-8"))
    validate(review)
    if not review["coverage_complete"]:
        sys.exit("Cannot publish an incomplete review.")
    token = os.environ["UPSTREAM_REVIEW_TAG_UPDATE_TOKEN"]
    if not token:
        sys.exit("Configure UPSTREAM_REVIEW_TAG_UPDATE_TOKEN in the publication environment.")

    repo = os.environ["GITHUB_REPOSITORY"]
    name = "UPSTREAM_LAST_REVIEWED_TAG"
    current = gh("variable", "get", name, "--repo", repo, token=token).strip()
    start, end = os.environ["FROM_TAG"], os.environ["THROUGH_TAG"]
    if version(current) >= version(end):
        summary(f"Already reviewed through {current}.")
        return
    if version(start) > version(current):
        sys.exit(f"Cannot advance from {current}: this review starts after {start}.")

    for issue in review["issues"]:
        if not version(start) < version(issue["release_tag"]) <= version(end):
            sys.exit(f"Release label outside the review range: {issue['release_tag']}")

    pages = json.loads(gh("api", "--paginate", "--slurp", f"repos/{repo}/issues?state=all&per_page=100"))
    existing = [issue for page in pages for issue in page if "pull_request" not in issue]
    labels = set()
    if review["issues"]:
        pages = json.loads(gh("api", "--paginate", "--slurp", f"repos/{repo}/labels?per_page=100"))
        labels = {label["name"].casefold() for page in pages for label in page}

    for issue in review["issues"]:
        marker = f"<!-- upstream-review:{issue['key']} -->"
        title = issue["title"].strip()
        label = issue["release_tag"]
        previous = next((item for item in existing if marker in (item["body"] or "")), None)
        if previous is None and any(item["title"].strip().casefold() == title.casefold() for item in existing):
            summary(f"Skipped existing issue: {title}")
            continue

        if label.casefold() not in labels:
            gh(
                "api", "--method", "POST", f"repos/{repo}/labels", "--input", "-",
                payload={"name": label, "color": "0366d6"},
            )
            labels.add(label.casefold())

        if previous is not None:
            if not any(item["name"].casefold() == label.casefold() for item in previous["labels"]):
                gh(
                    "api", "--method", "POST", f"repos/{repo}/issues/{previous['number']}/labels",
                    "--input", "-", payload={"labels": [label]},
                )
            summary(f"Skipped existing issue: {title}")
            continue

        result = json.loads(gh(
            "api", "--method", "POST", f"repos/{repo}/issues", "--input", "-",
            payload={"title": title, "body": f"{issue['body']}\n\n{marker}", "labels": [label]},
        ))
        if not any(item["name"].casefold() == label.casefold() for item in result["labels"]):
            sys.exit(f"GitHub did not apply {label} to {result['html_url']}.")
        summary(f"Created {result['html_url']} with label `{label}`.")

    gh("variable", "set", name, "--repo", repo, "--body", end, token=token)
    summary(f"Saved `{name}` as `{end}`.")


if __name__ == "__main__":
    command, path = sys.argv[1:]
    {"preview": preview, "publish": publish}[command](Path(path))
