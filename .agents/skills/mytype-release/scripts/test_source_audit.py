"""Exercise release source gates using disposable local Git repositories."""

from pathlib import Path
import subprocess
import tempfile
import unittest

from source_audit import audit


class SourceAuditTests(unittest.TestCase):
    """Verify integration and sibling-worktree evidence without live changes."""

    def setUp(self):
        """Create a disposable repository with one committed main revision."""
        self.temp = tempfile.TemporaryDirectory()
        self.addCleanup(self.temp.cleanup)
        self.repo = Path(self.temp.name) / "source"
        self.repo.mkdir()
        self.git("init", "-b", "main")
        self.commit("initial")

    def git(self, *args):
        """Execute a bounded Git command in this test's disposable checkout.

        Args:
            args: Git arguments required by the fixture.

        Returns:
            Stripped Git output.
        """
        return subprocess.run(
            ["git", "-C", str(self.repo), "-c", "user.name=Fixture",
             "-c", "user.email=fixture@example.invalid", "-c", "commit.gpgsign=false", *args],
            check=True, capture_output=True, text=True, timeout=10,
        ).stdout.strip()

    def commit(self, text):
        """Commit a fixture file and return its revision.

        Args:
            text: Distinct fixture content and commit message.

        Returns:
            Full commit identifier.
        """
        (self.repo / "feature.txt").write_text(text)
        self.git("add", "feature.txt")
        self.git("commit", "-m", text)
        return self.git("rev-parse", "HEAD")

    def test_clean_integrated_source_is_ready(self):
        """A clean main reports source readiness and its limited scope."""
        result = audit(self.repo, "main", [])
        self.assertEqual(result["gate"], "ready")
        self.assertEqual(result["scope"], "local_git_only_not_build_install_or_remote_freshness")
        self.assertEqual(len(result["worktrees"]), 1)

    def test_uncommitted_source_blocks(self):
        """Modified tracked files cannot masquerade as a committed release."""
        (self.repo / "feature.txt").write_text("not committed")
        self.assertIn("candidate_has_uncommitted_changes", audit(self.repo, "main", [])["blockers"])

    def test_untracked_source_blocks(self):
        """An untracked feature file is included in the source gate."""
        (self.repo / "new-feature.swift").write_text("new feature")
        self.assertEqual(audit(self.repo, "main", [])["gate"], "blocked")

    def test_old_branch_missing_main_is_blocked(self):
        """A clean checkout that omits an integrated fix cannot be packaged."""
        self.git("branch", "old-feature")
        self.commit("integrated fix")
        self.git("switch", "old-feature")
        result = audit(self.repo, "main", [])
        self.assertIn("candidate_missing_revision:main", result["blockers"])
        self.assertEqual(result["revisions"]["main"]["missing_commits"], 1)

    def test_unmerged_branch_requires_review_not_automatic_merge(self):
        """An unrelated branch is exposed for classification without modification."""
        self.git("switch", "-c", "experiment")
        self.commit("experiment only")
        self.git("switch", "main")
        original_head = self.git("rev-parse", "HEAD")
        result = audit(self.repo, "main", [])
        self.assertEqual(result["gate"], "review")
        self.assertEqual(result["unmerged_branches"][0]["branch"], "experiment")
        self.assertEqual(self.git("rev-parse", "HEAD"), original_head)
        self.assertFalse(self.git("status", "--porcelain"))

    def test_dirty_sibling_worktree_is_not_missed(self):
        """A promised but uncommitted sibling change remains visible."""
        sibling = Path(self.temp.name) / "other checkout"
        self.git("worktree", "add", "-b", "other", str(sibling))
        (sibling / "feature.txt").write_text("pending smart Go")
        result = audit(self.repo, "main", [])
        self.assertEqual(result["gate"], "review")
        self.assertIn(f"classify_pending_worktree:{sibling.resolve()}", result["reviews"])
        self.assertFalse(result["blockers"])

    def test_missing_required_fix_blocks(self):
        """A specifically promised fix must be present even on clean main."""
        self.git("switch", "-c", "fix")
        required = self.commit("required fix")
        self.git("switch", "main")
        self.assertIn(f"candidate_missing_revision:{required}", audit(self.repo, "main", [required])["blockers"])

    def test_committed_detached_sibling_requires_review(self):
        """Committed work without a named branch must not disappear from review."""
        sibling = Path(self.temp.name) / "detached checkout"
        self.git("worktree", "add", "--detach", str(sibling))
        candidate = self.repo
        self.repo = sibling
        required = self.commit("detached fix")
        self.repo = candidate
        result = audit(self.repo, "main", [])
        self.assertEqual(result["gate"], "review")
        self.assertFalse(result["unmerged_branches"])
        self.assertIn(f"classify_unmerged_worktree:{sibling.resolve()}", result["reviews"])
        detached = next(item for item in result["worktrees"] if item["head"] == required)
        self.assertFalse(detached["dirty"])
        self.assertEqual(detached["missing_commits"], 1)

    def test_included_required_fix_is_ready(self):
        """An integrated required revision satisfies the additional gate."""
        required = self.commit("required fix")
        self.assertEqual(audit(self.repo, "main", [required])["gate"], "ready")

    def test_missing_base_blocks(self):
        """An absent integration reference is not treated as success."""
        self.assertIn("revision_unavailable:unknown", audit(self.repo, "unknown", [])["blockers"])

    def test_invalid_required_reference_blocks(self):
        """Option-like untrusted revisions are handled as missing revisions."""
        self.assertIn("revision_unavailable:--help", audit(self.repo, "main", ["--help"])["blockers"])

    def test_detached_integrated_checkout_is_supported(self):
        """Worktree isolation alone is not an error when content is complete."""
        self.git("checkout", "--detach")
        result = audit(self.repo, "main", [])
        self.assertIsNone(result["branch"])
        self.assertEqual(result["gate"], "ready")

    def test_ignored_build_output_does_not_block(self):
        """Ignored build artifacts do not look like uncommitted product changes."""
        (self.repo / ".gitignore").write_text(".build/\n")
        self.git("add", ".gitignore")
        self.git("commit", "-m", "ignore build output")
        (self.repo / ".build").mkdir()
        (self.repo / ".build" / "receipt.json").write_text("{}")
        self.assertEqual(audit(self.repo, "main", [])["gate"], "ready")


if __name__ == "__main__":
    unittest.main()
