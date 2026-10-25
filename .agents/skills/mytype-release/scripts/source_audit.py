#!/usr/bin/env python3
"""Inspect release source completeness without changing Git state."""

import argparse
import json
from pathlib import Path
import socket
import subprocess


class GitReader:
    """Run bounded, read-only Git commands."""

    def __init__(self, repo: Path, timeout: float = 10):
        """Initialize a repository reader.

        Args:
            repo: Checkout directory to inspect.
            timeout: Maximum seconds per Git command.
        """
        self.repo = repo
        self.timeout = timeout

    def run(self, *args: str) -> str:
        """Return Git output, failing without exposing raw command diagnostics.

        Args:
            args: Read-only Git command and arguments.

        Returns:
            Git standard output with only a final newline removed.

        Raises:
            RuntimeError: Git fails or the command times out.
        """
        try:
            result = subprocess.run(
                ["git", "--no-optional-locks", "-C", str(self.repo), *args],
                capture_output=True, text=True, timeout=self.timeout, check=False,
            )
        except (OSError, subprocess.TimeoutExpired) as error:
            raise RuntimeError(f"Git {args[0]} unavailable or timed out") from error
        if result.returncode:
            raise RuntimeError(f"Git {args[0]} failed with exit {result.returncode}")
        return result.stdout.removesuffix("\n")

    def commit(self, ref: str) -> str:
        """Resolve a revision as a commit without interpreting it as an option.

        Args:
            ref: Revision name supplied by the caller.

        Returns:
            Full commit object identifier.
        """
        return self.run("rev-parse", "--verify", "--end-of-options", f"{ref}^{{commit}}")

    def missing(self, commit: str, head: str) -> int:
        """Count commits reachable from a revision but absent from the candidate.

        Args:
            commit: Resolved commit to compare.
            head: Resolved candidate commit.

        Returns:
            Number of missing commits.
        """
        return int(self.run("rev-list", "--count", f"{head}..{commit}"))


def audit(repo: Path, base: str, required: list[str], timeout: float = 10) -> dict:
    """Inspect a release checkout and all registered sibling worktrees.

    Args:
        repo: Checkout to inspect.
        base: Integration branch name, normally main.
        required: Additional revisions that the candidate must include.
        timeout: Maximum seconds per Git command.

    Returns:
        JSON-compatible evidence and ready, review, or blocked gate status.
    """
    git = GitReader(repo, timeout)
    root = Path(git.run("rev-parse", "--show-toplevel"))
    head = git.commit("HEAD")
    blockers = []
    reviews = []
    if git.run("status", "--porcelain=v1", "-z", "--untracked-files=normal"):
        blockers.append("candidate_has_uncommitted_changes")
    revisions = {}
    for ref in dict.fromkeys([base, *required]):
        try:
            commit = git.commit(ref)
            count = git.missing(commit, head)
            revisions[ref] = {"commit": commit, "missing_commits": count}
            if count:
                blockers.append(f"candidate_missing_revision:{ref}")
        except RuntimeError:
            blockers.append(f"revision_unavailable:{ref}")

    unmerged = []
    refs = git.run("for-each-ref", "--format=%(refname:short) %(objectname)", "refs/heads")
    for line in refs.splitlines():
        name, commit = line.split(" ", 1)
        count = git.missing(commit, head)
        if count:
            unmerged.append({"branch": name, "commit": commit, "missing_commits": count})
    if unmerged:
        reviews.append("classify_unmerged_local_branches")

    worktrees = []
    for record in git.run("worktree", "list", "--porcelain", "-z").split("\0\0"):
        if not record:
            continue
        fields = dict(entry.partition(" ")[::2] for entry in record.split("\0") if entry)
        if "bare" in fields:
            continue
        path = Path(fields["worktree"])
        item = {"path": str(path), "head": fields.get("HEAD"), "branch": fields.get("branch")}
        if item["head"]:
            try:
                item["missing_commits"] = git.missing(item["head"], head)
                if item["missing_commits"] and path.resolve() != root.resolve():
                    reviews.append(f"classify_unmerged_worktree:{path}")
            except RuntimeError:
                item["missing_commits"] = None
                reviews.append(f"unreadable_worktree_history:{path}")
        try:
            item["dirty"] = bool(GitReader(path, timeout).run(
                "status", "--porcelain=v1", "-z", "--untracked-files=normal"))
            if item["dirty"] and path.resolve() != root.resolve():
                reviews.append(f"classify_pending_worktree:{path}")
        except RuntimeError:
            item["dirty"] = None
            reviews.append(f"unreadable_worktree:{path}")
        worktrees.append(item)

    return {
        "host": socket.gethostname(), "repo": str(root), "head": head,
        "branch": git.run("branch", "--show-current") or None,
        "base": base, "revisions": revisions, "worktrees": worktrees,
        "unmerged_branches": unmerged, "blockers": blockers, "reviews": reviews,
        "gate": "blocked" if blockers else "review" if reviews else "ready",
        "scope": "local_git_only_not_build_install_or_remote_freshness",
    }


def main() -> int:
    """Parse CLI settings and print a source-only audit.

    Returns:
        Zero for ready, two for blocked, or three for items requiring review.
    """
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--repo", type=Path, default=Path.cwd())
    parser.add_argument("--base", default="main")
    parser.add_argument("--required-commit", action="append", default=[])
    parser.add_argument("--timeout", type=float, default=10)
    args = parser.parse_args()
    if args.timeout <= 0:
        parser.error("--timeout must be positive")
    try:
        result = audit(args.repo.expanduser(), args.base, args.required_commit, args.timeout)
    except RuntimeError as error:
        result = {"gate": "blocked", "error": str(error)}
    print(json.dumps(result, ensure_ascii=False, indent=2))
    return {"ready": 0, "blocked": 2, "review": 3}[result["gate"]]


if __name__ == "__main__":
    raise SystemExit(main())
