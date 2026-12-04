#!/usr/bin/env python3
"""Prepare a release: bump the version and build number, commit, and tag.

    scripts/promote_release.py 1.5.0             # bump, commit, tag (nothing is pushed)
    scripts/promote_release.py v1.5.0 --dry-run  # show what would change, change nothing
    scripts/promote_release.py 1.5.0 --any-branch

What it does, in order:
  1. Checks the tree is clean, you are on main and not behind origin/main, the tag does not
     exist, and the version is higher than every existing v* tag.
  2. Sets MARKETING_VERSION to the given version and raises CURRENT_PROJECT_VERSION
     by one, in the app target's Debug and Release configurations only.
  3. Commits that change ("Release X.Y.Z (build N)").
  4. Creates the annotated tag vX.Y.Z on THAT commit.

The tag must point at the bump commit, because the publish workflow builds the
tagged commit. Tagging first would build the old version and build number.

It never pushes. It prints the push command for you to run.

The build number is a single number that only ever goes up. It is read from the
repo, so two releases cannot collide as long as every release goes through this
script. Standard library only.
"""

import argparse
import re
import subprocess
import sys
from pathlib import Path

PBXPROJ = "SnapSafe.xcodeproj/project.pbxproj"
APP_BUNDLE_ID = "com.darkrockstudios.apps.snapsafe"

# A buildSettings block has no nested braces, so the first closing brace at the
# same indent ends it.
BUILD_SETTINGS = re.compile(r"buildSettings = \{.*?\n\t\t\t\};", re.DOTALL)
SEMVER = re.compile(r"^\d+\.\d+\.\d+$")


class ReleaseError(Exception):
    """A precondition failed. The message is shown to the user."""


def git(*args: str, check: bool = True) -> str:
    result = subprocess.run(["git", *args], capture_output=True, text=True)
    if check and result.returncode != 0:
        raise ReleaseError(f"git {' '.join(args)} failed: {result.stderr.strip()}")
    return result.stdout.strip()


def version_key(version: str) -> tuple[int, ...]:
    return tuple(int(part) for part in version.split("."))


def check_preconditions(version: str, tag: str, any_branch: bool) -> str:
    """Raise ReleaseError unless a release can be cut. Returns the branch name."""
    if git("status", "--porcelain", "--untracked-files=no"):
        raise ReleaseError("working tree has uncommitted changes")

    branch = git("branch", "--show-current")
    if not any_branch and branch != "main":
        raise ReleaseError(f"on '{branch}', not main (use --any-branch to override)")

    # No --quiet: if a local tag differs from origin's, git says which one.
    git("fetch", "origin", "--tags")
    # Being ahead of origin/main is fine (unpushed commits ship with the release
    # push). Being behind or diverged is not: the release would miss or rewrite history.
    if not any_branch and subprocess.run(
            ["git", "merge-base", "--is-ancestor", "origin/main", "HEAD"]).returncode != 0:
        raise ReleaseError("main is behind or has diverged from origin/main (pull first)")

    if git("rev-parse", "-q", "--verify", f"refs/tags/{tag}", check=False):
        raise ReleaseError(f"tag {tag} already exists")

    released = [t[1:] for t in git("tag", "--list", "v[0-9]*").splitlines()
                if SEMVER.match(t[1:])]
    if released:
        latest = max(released, key=version_key)
        if version_key(version) <= version_key(latest):
            raise ReleaseError(f"{version} is not higher than the latest release v{latest}")
    return branch


def bump(text: str, version: str) -> tuple[str, str, int, int]:
    """Return (new text, old version(s), old build, new build) for the app target."""
    blocks = [m for m in BUILD_SETTINGS.finditer(text)
              if f"PRODUCT_BUNDLE_IDENTIFIER = {APP_BUNDLE_ID};" in m.group(0)]
    if len(blocks) != 2:
        raise ReleaseError(
            f"expected 2 app-target configurations (Debug, Release), found {len(blocks)}")

    builds = {int(re.search(r"CURRENT_PROJECT_VERSION = (\d+);", b.group(0)).group(1))
              for b in blocks}
    if len(builds) != 1:
        raise ReleaseError(
            f"Debug and Release disagree on CURRENT_PROJECT_VERSION: {sorted(builds)}")
    old_build = builds.pop()
    new_build = old_build + 1
    old_versions = "/".join(sorted(
        {re.search(r"MARKETING_VERSION = ([^;]+);", b.group(0)).group(1) for b in blocks}))

    # Replace from the end so earlier offsets stay valid.
    for b in reversed(blocks):
        block = re.sub(r"CURRENT_PROJECT_VERSION = \d+;",
                       f"CURRENT_PROJECT_VERSION = {new_build};", b.group(0))
        block = re.sub(r"MARKETING_VERSION = [^;]+;", f"MARKETING_VERSION = {version};", block)
        text = text[:b.start()] + block + text[b.end():]
    return text, old_versions, old_build, new_build


def main() -> int:
    parser = argparse.ArgumentParser(
        description="Bump the version and build number, commit, and tag. Never pushes.")
    parser.add_argument("version", help="new version, e.g. 1.5.0 or v1.5.0")
    parser.add_argument("--dry-run", action="store_true",
                        help="show what would change and change nothing")
    parser.add_argument("--any-branch", action="store_true",
                        help="allow a branch other than main")
    args = parser.parse_args()

    version = args.version.removeprefix("v")
    if not SEMVER.match(version):
        raise ReleaseError(f"version must look like 1.5.0, got '{version}'")
    tag = f"v{version}"

    root = Path(git("rev-parse", "--show-toplevel"))
    pbxproj = root / PBXPROJ
    if not pbxproj.is_file():
        raise ReleaseError(f"{PBXPROJ} not found")

    branch = check_preconditions(version, tag, args.any_branch)
    new_text, old_versions, old_build, new_build = bump(pbxproj.read_text(), version)
    summary = f"{old_versions} build {old_build} -> {version} build {new_build}"

    if args.dry_run:
        print(f"dry run: would change {summary}, commit, and tag {tag} on branch {branch}")
        return 0

    pbxproj.write_text(new_text)
    git("add", str(pbxproj))
    git("commit", "-q", "-m", f"Release {version} (build {new_build})")
    git("tag", "-a", tag, "-m", f"SnapSafe {version}")

    print(f"Changed {summary}")
    print(f"Committed {git('rev-parse', '--short', 'HEAD')} and tagged {tag} on it.")
    print()
    print("To build and release, push the commit and the tag together:")
    print(f"  git push --atomic origin {branch} {tag}")
    return 0


if __name__ == "__main__":
    try:
        sys.exit(main())
    except ReleaseError as error:
        print(f"error: {error}", file=sys.stderr)
        sys.exit(1)
