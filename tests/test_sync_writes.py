"""Rule sync preserves plan files, metadata, and backups."""

import json
import os
from pathlib import Path
import shutil
import subprocess
import tempfile
import unittest


REPO = Path(__file__).resolve().parents[1]
BACKUPS = ("file", "symlink", "broken-symlink", "directory")


class SyncWriteTests(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory(prefix="ctx-kit-sync-write-")
        self.addCleanup(self.temp.cleanup)
        self.base = Path(self.temp.name).resolve()
        self.env = dict(os.environ, PYTHONDONTWRITEBYTECODE="1")

    def prepare(self, name, scripts=False, content=None):
        self.project = self.base / (name + "'s 한글 space")
        self.script = self.project / ("scripts/ctx.sh" if scripts else "ctx.sh")
        self.script.parent.mkdir(parents=True)
        shutil.copy2(REPO / "ctx.sh", self.script)
        self.context = self.project / "context's 한글 folder"
        self.context.mkdir()
        self.source = self.context / "AGENT_RULES.md"
        self.source.write_text("# Shared rules\n", encoding="utf-8")
        config = {
            "source": self.context.name + "/AGENT_RULES.md",
            "agent_rules": [{"name": "Codex", "path": "AGENTS.md", "enabled": True}],
            "git_sync": {"enabled": False, "auto_log": False},
        }
        (self.project / "ctx.config.json").write_text(
            json.dumps(config, ensure_ascii=False), encoding="utf-8"
        )
        self.plan = self.context / "MASTER_PLAN.md"
        self.original = content if content is not None else (
            "# Master Plan\n> Last Updated: 2000-01-01\n\n사용자 계획\n"
            "> Last Updated: 2001-02-03\nKeep this last line"
        ).encode("utf-8")
        self.plan.write_bytes(self.original)
        self.plan.chmod(0o640)
        self.backup = self.context / "MASTER_PLAN.md.bak"
        # A file from another operation must survive our temporary-file cleanup.
        (self.context / ".ctx-write-user").write_bytes(b"Keep unrelated staging data\n")

    def prepare_backup(self, kind):
        if kind == "file":
            self.backup.write_bytes(b"Unique user backup\x00\xff\n")
            self.backup.chmod(0o600)
        elif kind == "symlink":
            target = self.context / "user-backup.md"
            target.write_bytes(b"Unique symlink target\n")
            target.chmod(0o640)
            self.backup.symlink_to(target.name)
        elif kind == "broken-symlink":
            self.backup.symlink_to("missing-user-backup.md")
        elif kind == "directory":
            self.backup.mkdir(mode=0o750)
            (self.backup / "user-backup.md").write_bytes(b"Unique directory backup\n")

    def snapshot(self):
        entries = {}
        for path in sorted(self.context.rglob("*")):
            info = path.lstat()
            content = os.readlink(path) if path.is_symlink() else (
                path.read_bytes() if path.is_file() else None
            )
            entries[str(path.relative_to(self.context))] = (
                info.st_ino, info.st_mode, info.st_mtime_ns, content
            )
        return entries

    def run_ctx(self, env=None):
        return subprocess.run(
            ["/bin/bash", str(self.script), "sync"], cwd=self.base,
            env=env or self.env, capture_output=True, text=True,
            encoding="utf-8", errors="replace", timeout=20,
        )

    def assert_only_links_change(self):
        before = self.snapshot()
        result = self.run_ctx()
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertEqual(self.snapshot(), before)
        self.assertEqual((self.project / "AGENTS.md").resolve(), self.source)

    def test_sync_preserves_plan_and_backup_entries(self):
        for kind in BACKUPS:
            with self.subTest(backup=kind):
                self.prepare(kind)
                self.prepare_backup(kind)
                self.assert_only_links_change()

    def test_root_and_scripts_installations_preserve_plan_bytes_inode_and_timestamp(self):
        for scripts in (False, True):
            with self.subTest(scripts=scripts):
                self.prepare("paths-" + str(scripts), scripts=scripts)
                os.utime(self.plan, ns=(1_600_000_000_000_000_000, 1_600_000_000_000_000_000))
                self.assert_only_links_change()
                self.assert_only_links_change()

    def test_plan_content_and_line_endings_are_preserved(self):
        for index, original in enumerate((b"", b"# No date\r\nKeep bytes\xff\n", b"# Plan\r\n> Last Updated: old\nEnd\r\n")):
            with self.subTest(content=original):
                self.prepare("content-" + str(index), content=original)
                self.assert_only_links_change()

    def test_sync_leaves_symlinked_and_nonregular_plans_alone(self):
        for kind in ("symlink", "broken-symlink", "directory"):
            with self.subTest(kind=kind):
                self.prepare("plan-" + kind)
                target = self.context / "user-plan.md"
                self.plan.rename(target)
                if kind == "directory":
                    self.plan.mkdir()
                else:
                    self.plan.symlink_to(target.name if kind == "symlink" else "missing-plan.md")
                self.prepare_backup("file")
                self.assert_only_links_change()

    def test_missing_plan_does_not_prevent_link_sync(self):
        self.prepare("missing-plan")
        self.plan.unlink()
        self.prepare_backup("file")
        before = self.snapshot()

        result = self.run_ctx()

        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertEqual(self.snapshot(), before)
        self.assertEqual((self.project / "AGENTS.md").resolve(), self.source)


if __name__ == "__main__":
    unittest.main()
