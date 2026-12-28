"""Linked worktrees share the main checkout's context instead of losing records."""

import json
import os
from pathlib import Path
import shutil
import subprocess
import tempfile
import unittest


REPO = Path(__file__).resolve().parents[1]
PLAN = """# Plan
## Constraints
Keep the public API.
## Current State
Shared plan marker.
## Next Actions
Raise the timeout.
## Verification
Fixture only.
## Unverified
Other platforms.
"""


class WorktreeContextTests(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory(prefix="ctx-kit-worktree-test-")
        self.addCleanup(self.temp.cleanup)
        self.base = Path(self.temp.name).resolve()
        self.main = self.base / "main checkout"
        self.main.mkdir()
        self.linked = self.base / "linked checkout"
        self.context = self.main / "sample-context"
        self.log = self.context / "work-log/timeline.jsonl"
        self.env = dict(
            os.environ,
            GIT_CONFIG_GLOBAL=os.devnull,
            GIT_CONFIG_NOSYSTEM="1",
            GIT_AUTHOR_NAME="ctx-kit test",
            GIT_AUTHOR_EMAIL="test@example.invalid",
            GIT_COMMITTER_NAME="ctx-kit test",
            GIT_COMMITTER_EMAIL="test@example.invalid",
            PYTHONDONTWRITEBYTECODE="1",
        )
        for name in ("ctx.sh", "ctx.config.json"):
            shutil.copy2(REPO / name, self.main / name)
        self.git("init", "--quiet")
        self.ctx("init", "--no-hook", "--no-backfill")
        self.ctx("hook", "install")
        (self.context / "MASTER_PLAN.md").write_text(PLAN, encoding="utf-8")
        self.git("add", "-A")
        self.git("commit", "--quiet", "-m", "tracked rule links")

    def run_command(self, args, cwd):
        return subprocess.run(args, cwd=cwd, env=self.env, capture_output=True, text=True, timeout=30)

    def git(self, *args, cwd=None):
        result = self.run_command(["git", *args], cwd or self.main)
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        return result.stdout.strip()

    def ctx(self, *args, cwd=None, code=0):
        result = self.run_command(["bash", "ctx.sh", *args], cwd or self.main)
        self.assertEqual(result.returncode, code, result.stdout + result.stderr)
        return result

    def add_worktree(self, path=None):
        self.git("worktree", "add", "--quiet", "--detach", str(path or self.linked))

    def titles(self):
        return [json.loads(line)["title"] for line in self.log.read_text(encoding="utf-8").splitlines()]

    def test_reading_commands_use_the_main_checkout_context(self):
        self.add_worktree()
        packet = json.loads(self.ctx("handoff", "--limit", "0", "--json", cwd=self.linked).stdout)
        self.assertEqual(packet["status"], "complete")
        self.assertIn("Shared plan marker", json.dumps(packet["mandatory"]))
        for command in (("search", "--query", "marker"), ("doctor",), ("export",),
                        ("timeline",), ("status",)):
            with self.subTest(command=command):
                self.ctx(*command, cwd=self.linked)
        self.assertIn("Shared plan marker", self.ctx("status", cwd=self.linked).stdout)
        self.assertFalse(os.path.lexists(self.linked / "sample-context"))

    def test_records_survive_worktree_removal(self):
        self.add_worktree()
        self.ctx("log", "--summary", "Manual worktree record", cwd=self.linked)
        (self.linked / "app.txt").write_text("linked\n", encoding="utf-8")
        self.git("add", "app.txt", cwd=self.linked)
        self.git("commit", "--quiet", "-m", "Commit from worktree", cwd=self.linked)
        self.assertFalse(os.path.lexists(self.linked / "sample-context"))
        self.git("worktree", "remove", str(self.linked))
        self.assertIn("Manual worktree record", self.titles())
        self.assertEqual(self.titles().count("Commit from worktree"), 1)

    def test_records_describe_the_worktree_that_wrote_them(self):
        self.git("worktree", "add", "--quiet", "-b", "feature", str(self.linked))
        self.ctx("log", "--summary", "Feature record", cwd=self.linked)
        self.assertEqual(json.loads(self.log.read_text(encoding="utf-8").splitlines()[-1])["branch"], "feature")

    def test_worktree_nested_inside_the_main_checkout_shares_context(self):
        nested = self.main / ".claude/worktrees/nested"
        self.add_worktree(nested)
        self.ctx("log", "--summary", "Nested record", cwd=nested)
        self.assertIn("Nested record", self.titles())

    def test_project_in_a_repository_subdirectory_shares_context(self):
        project = self.main / "packages/app"
        project.mkdir(parents=True)
        for name in ("ctx.sh", "ctx.config.json"):
            shutil.copy2(REPO / name, project / name)
        self.git("add", "packages")
        self.git("commit", "--quiet", "-m", "nested project")
        self.ctx("init", "--no-hook", "--no-backfill", "--no-agent-links", cwd=project)
        self.add_worktree()
        self.ctx("log", "--summary", "Package record", cwd=self.linked / "packages/app")
        log = project / "sample-context/work-log/timeline.jsonl"
        self.assertIn("Package record", log.read_text(encoding="utf-8"))
        self.assertNotIn("Package record", self.titles())

    def test_sync_repairs_tracked_rule_links_without_git_changes(self):
        self.add_worktree()
        self.assertFalse((self.linked / "CLAUDE.md").exists())
        self.ctx("sync", cwd=self.linked)
        rules = (self.context / "AGENT_RULES.md").read_text(encoding="utf-8")
        for name in ("CLAUDE.md", "AGENTS.md", ".cursor/rules/context.mdc"):
            with self.subTest(name=name):
                self.assertEqual((self.linked / name).read_text(encoding="utf-8"), rules)
        self.assertEqual(self.git("status", "--porcelain", cwd=self.linked), "")
        self.assertEqual(self.git("status", "--porcelain"), "")
        exclude = (self.main / ".git/info/exclude").read_bytes()
        self.ctx("sync", cwd=self.linked)
        self.assertEqual((self.main / ".git/info/exclude").read_bytes(), exclude)

    def test_commands_and_removal_are_safe_after_sync(self):
        self.add_worktree()
        self.ctx("sync", cwd=self.linked)
        self.ctx("log", "--summary", "After sync", cwd=self.linked)
        self.ctx("handoff", "--json", cwd=self.linked)
        self.git("worktree", "remove", str(self.linked))
        self.assertIn("After sync", self.titles())
        self.assertEqual((self.context / "MASTER_PLAN.md").read_text(encoding="utf-8"), PLAN)

    def test_sync_preserves_a_real_directory_in_the_worktree(self):
        self.add_worktree()
        stranded = self.linked / "sample-context/work-log/timeline.jsonl"
        stranded.parent.mkdir(parents=True)
        stranded.write_text('{"title": "written by an older ctx"}\n', encoding="utf-8")
        before = stranded.read_bytes()
        result = self.ctx("sync", cwd=self.linked, code=1)
        self.assertIn("sample-context", result.stderr)
        self.assertEqual(stranded.read_bytes(), before)

    def test_partial_worktree_directory_does_not_capture_new_records(self):
        self.add_worktree()
        stranded = self.linked / "sample-context/work-log/timeline.jsonl"
        stranded.parent.mkdir(parents=True)
        stranded.write_text('{"title": "written by an older ctx"}\n', encoding="utf-8")
        before = stranded.read_bytes()
        self.ctx("log", "--summary", "New shared record", cwd=self.linked)
        self.assertIn("New shared record", self.titles())
        self.assertEqual(stranded.read_bytes(), before)

    def test_stranded_records_are_reported_once_without_corrupting_json(self):
        self.add_worktree()
        stranded = self.linked / "sample-context/work-log/timeline.jsonl"
        stranded.parent.mkdir(parents=True)
        stranded.write_text('{"title": "written by an older ctx"}\n', encoding="utf-8")
        result = self.ctx("handoff", "--json", cwd=self.linked)
        self.assertEqual(json.loads(result.stdout)["status"], "complete")
        self.assertEqual(result.stderr.count(str(stranded)), 1)
        # export resolves the context again through timeline.
        self.assertEqual(self.ctx("export", cwd=self.linked).stderr.count(str(stranded)), 1)

    def test_shared_worktrees_without_stranded_records_stay_quiet(self):
        self.add_worktree()
        self.assertEqual(self.ctx("handoff", cwd=self.linked).stderr, "")
        self.ctx("sync", cwd=self.linked)
        self.ctx("log", "--summary", "Shared record", cwd=self.linked)
        self.assertEqual(self.ctx("handoff", cwd=self.linked).stderr, "")

    def test_explicit_init_keeps_a_separate_context_and_says_so(self):
        self.add_worktree()
        result = self.ctx("init", "--no-hook", "--no-backfill", cwd=self.linked)
        self.assertIn("separate context", result.stdout)
        self.ctx("log", "--summary", "Separate record", cwd=self.linked)
        self.assertNotIn("Separate record", self.titles())
        self.assertIn("Separate record", (
            self.linked / "sample-context/work-log/timeline.jsonl").read_text(encoding="utf-8"))

    def test_tracked_context_stays_with_its_branch(self):
        (self.main / ".gitignore").write_text("", encoding="utf-8")
        shutil.rmtree(self.context / ".git")
        self.git("add", "-A")
        self.git("commit", "--quiet", "-m", "track context")
        self.add_worktree()
        plan = self.linked / "sample-context/MASTER_PLAN.md"
        plan.write_text(PLAN.replace("Shared plan marker", "Branch plan marker"), encoding="utf-8")
        self.assertIn("Branch plan marker", self.ctx("handoff", "--limit", "0", cwd=self.linked).stdout)

    def test_writes_are_refused_when_no_checkout_has_context(self):
        self.add_worktree()
        shutil.rmtree(self.context)
        for command in (("log", "--summary", "Lost"), ("backfill",)):
            with self.subTest(command=command):
                result = self.ctx(*command, cwd=self.linked, code=1)
                self.assertIn("no context", result.stderr)
        self.assertFalse(os.path.lexists(self.linked / "sample-context"))
        commit = self.run_command(["git", "commit", "--quiet", "--allow-empty", "-m", "still commits"], self.linked)
        self.assertEqual(commit.returncode, 0, commit.stderr)
        self.assertFalse(os.path.lexists(self.linked / "sample-context"))

    def test_worktree_of_a_bare_repository_refuses_unsaved_records(self):
        bare = self.base / "bare.git"
        self.git("clone", "--quiet", "--bare", str(self.main), str(bare))
        self.git("worktree", "add", "--quiet", "--detach", str(self.linked), cwd=bare)
        result = self.ctx("log", "--summary", "Lost", cwd=self.linked, code=1)
        self.assertIn("no context", result.stderr)

    def test_plan_record_and_view_use_shared_context(self):
        self.add_worktree()
        self.ctx("plan", "record", cwd=self.linked)
        self.assertTrue((self.context / "plan-record.json").is_file())
        self.ctx("view", cwd=self.linked)
        self.assertIn("Shared plan marker", (
            self.context / "generated/view.html").read_text(encoding="utf-8"))
        self.ctx("view", "--output", "local.html", cwd=self.linked)
        self.assertTrue((self.linked / "local.html").is_file())
        rejected = self.ctx("view", "--output", str(self.main / "outside.html"), cwd=self.linked, code=1)
        self.assertIn("inside the project", rejected.stderr)

    def test_generate_reads_the_worktree_and_writes_shared_output(self):
        self.add_worktree()
        (self.linked / "README.md").write_text("Worktree readme marker\n", encoding="utf-8")
        self.ctx("generate", "project", cwd=self.linked)
        output = (self.context / "generated/project-raw.md").read_text(encoding="utf-8")
        self.assertIn("Worktree readme marker", output)
        self.assertFalse(os.path.lexists(self.linked / "sample-context"))

    def test_hook_status_reports_the_shared_context(self):
        self.add_worktree()
        result = self.ctx("hook", "status", cwd=self.linked)
        self.assertIn(str(self.context), result.stdout)
        self.assertNotIn("Not ignored!", result.stdout)
        self.assertIn("Active", result.stdout)

    def test_archive_from_a_worktree_updates_the_shared_context(self):
        for number in range(3):
            self.ctx("log", "--summary", "Record {}".format(number))
        self.add_worktree()
        self.ctx("archive", "--keep", "1", cwd=self.linked)
        self.assertEqual(len(self.titles()), 1)
        self.assertTrue(list((self.context / "archive").glob("timeline-*.jsonl")))
        self.assertFalse(os.path.lexists(self.linked / "sample-context"))


if __name__ == "__main__":
    unittest.main()
