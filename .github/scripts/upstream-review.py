"""Prepare upstream release data for the GitHub Actions review."""

import json
import os
import re
import sys
from pathlib import Path


def select_releases(directory):
    """Select the upstream release range."""
    releases = {
        release["tag_name"]: release
        for page in json.loads((directory / "releases.json").read_text())
        for release in page
        if not release["draft"] and not release["prerelease"]
        and re.fullmatch(r"v\d+\.\d+\.\d+", release["tag_name"])
    }

    def version(tag):
        return tuple(map(int, tag[1:].split(".")))

    scheduled = os.environ["GITHUB_EVENT_NAME"] == "schedule"
    start = os.environ["FROM_TAG"]
    end = os.environ["THROUGH_TAG"] or max(releases, key=version, default="")
    for tag in (start, end):
        if tag not in releases:
            sys.exit(f"Upstream stable release was not found: {tag}")
    if scheduled and start == end:
        with open(os.environ["GITHUB_STEP_SUMMARY"], "a") as summary:
            summary.write(f"No new stable upstream release after {start}.\n")
        return
    if version(start) >= version(end):
        sys.exit("Supply stable tags in ascending order, such as v0.21.0 and v0.22.0.")

    selected = [
        releases[tag] for tag in sorted(releases, key=version)
        if version(start) < version(tag) <= version(end)
    ]
    (directory / "selected.json").write_text(json.dumps(selected))
    with open(os.environ["GITHUB_OUTPUT"], "a") as output:
        output.write(f"from_tag={start}\nthrough_tag={end}\n")


def render_releases(directory):
    """Render the upstream release range."""
    changelog = (directory / "changelog.md").read_text()
    sections = re.split(r"(?m)^## \[(v\d+\.\d+\.\d+)\][^\n]*\n", changelog)
    sections_by_tag = dict(zip(sections[1::2], sections[2::2]))
    changelog_ref = (directory / "changelog-ref").read_text().strip()
    changelog_url = f"https://github.com/omnigent-ai/omnigent/blob/{changelog_ref}/CHANGELOG.md"
    with (directory / "release-range.md").open("w") as report:
        for release in json.loads((directory / "selected.json").read_text()):
            tag = release["tag_name"]
            section = sections_by_tag.get(tag, "Detailed changelog section unavailable.")
            report.write(
                f"# {tag}\n\nRelease notes: {release['html_url']}\n\n"
                f"{release['body'] or 'Release notes unavailable.'}\n\n"
                f"Detailed changelog: {changelog_url}\n\n{section}\n\n"
            )


if __name__ == "__main__":
    command, directory = sys.argv[1:]
    commands = {"select": select_releases, "render": render_releases}
    commands[command](Path(directory))
