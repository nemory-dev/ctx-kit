"""Standalone initialization and session-closure CLI regression checks."""

import json
import os
from pathlib import Path
import shutil
import subprocess
import tempfile
import unittest


REPO = Path(__file__).resolve().parents[1]


class InitTests(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory(prefix="ctx-kit-test-")
        self.addCleanup(self.temp.cleanup)
        self.project = Path(self.temp.name).resolve()

    def install(self, source="sample-context/AGENT_RULES.md", scripts=False):
        self.script = self.project / ("scripts/ctx.sh" if scripts else "ctx.sh")
        self.script.parent.mkdir(parents=True, exist_ok=True)
        shutil.copy2(REPO / "ctx.sh", self.script)
        config = json.loads((REPO / "ctx.config.json").read_text(encoding="utf-8"))
        config["source"] = source
        (self.project / "ctx.config.json").write_text(
            json.dumps(config), encoding="utf-8"
        )
        self.context = self.project / Path(source).parent

    def run_ctx(self, *args):
        return subprocess.run(
            ["bash", str(self.script), *args],
            cwd=self.project,
            capture_output=True,
            text=True,
            timeout=30,
        )

    def initialize(self):
        result = self.run_ctx("init", "--no-hook", "--no-backfill")
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)

    def test_standalone_init_matches_documented_rules(self):
        self.install()
        self.initialize()
        self.assertEqual(
            (self.context / "AGENT_RULES.md").read_text(encoding="utf-8"),
            (REPO / "AGENT_RULES.md").read_text(encoding="utf-8"),
        )
        for link in ("AGENTS.md", "CLAUDE.md", ".cursor/rules/context.mdc"):
            self.assertEqual(
                (self.project / link).resolve(), self.context / "AGENT_RULES.md"
            )

    def test_context_only_init_preserves_existing_entry_points_and_config(self):
        self.install()
        agents = self.project / "AGENTS.md"
        agents.write_bytes(b"# Team instructions\r\nProtect existing notes.\r\n")
        claude = self.project / "CLAUDE.md"
        claude.symlink_to("AGENTS.md")
        config = (self.project / "ctx.config.json").read_bytes()
        for _ in range(2):
            result = self.run_ctx("init", "--no-agent-links", "--no-hook", "--no-backfill")
            self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertEqual(agents.read_bytes(), b"# Team instructions\r\nProtect existing notes.\r\n")
        self.assertEqual(os.readlink(claude), "AGENTS.md")
        self.assertEqual((self.project / "ctx.config.json").read_bytes(), config)
        self.assertTrue((self.context / "MASTER_PLAN.md").is_file())
        self.assertFalse((self.project / ".cursor").exists())
        collision = self.run_ctx("init", "--no-hook", "--no-backfill")
        self.assertNotEqual(collision.returncode, 0)
        self.assertIn("--no-agent-links", collision.stderr)

    def test_standalone_init_without_config_uses_same_rules(self):
        self.install()
        (self.project / "ctx.config.json").unlink()
        self.initialize()
        self.assertEqual(
            (self.context / "AGENT_RULES.md").read_text(encoding="utf-8"),
            (REPO / "AGENT_RULES.md").read_text(encoding="utf-8"),
        )

    def test_generated_rules_offer_context_lookup_on_demand(self):
        self.install()
        self.initialize()
        rules = (self.context / "AGENT_RULES.md").read_text(encoding="utf-8")
        self.assertIn("bash ctx.sh handoff --limit 0", rules)
        self.assertIn("bash ctx.sh search --query", rules)
        self.assertNotIn("read in this order", rules.lower())
        self.assertNotIn("[Context Loaded]", rules)
        self.assertNotIn("[Session Summary]", rules)

    def test_custom_context_renders_document_links(self):
        self.install(source="docs/team context/AGENT_RULES.md")
        self.initialize()
        rules = (self.context / "AGENT_RULES.md").read_text(encoding="utf-8")
        expected = (REPO / "AGENT_RULES.md").read_text(encoding="utf-8").replace(
            "sample-context/", "docs/team context/"
        )
        self.assertEqual(rules, expected)
        plan = (self.context / "MASTER_PLAN.md").read_text(encoding="utf-8")
        for name in ("decisions.md", "backlog.md"):
            self.assertIn(f"docs/team context/{name}", plan)
        self.assertNotIn("sample-context/", plan)

    def test_scripts_install_renders_executable_cli_examples(self):
        self.install(source=".ctx-local/AGENT_RULES.md", scripts=True)
        self.initialize()
        rules = (self.context / "AGENT_RULES.md").read_text(encoding="utf-8")
        expected = (
            (REPO / "AGENT_RULES.md")
            .read_text(encoding="utf-8")
            .replace("sample-context/", ".ctx-local/")
            .replace("bash ctx.sh", "bash scripts/ctx.sh")
        )
        self.assertEqual(rules, expected)
        self.assertIn("bash scripts/ctx.sh handoff --limit 0", rules)
        self.assertIn("bash scripts/ctx.sh search --query", rules)
        recorded = self.run_ctx("log", "--summary", "Verified scripts installation")
        self.assertEqual(recorded.returncode, 0, recorded.stderr)
        log_readme = (self.context / "work-log/README.md").read_text(encoding="utf-8")
        self.assertIn("bash scripts/ctx.sh log", log_readme)

    def test_reinitialization_preserves_customized_context(self):
        self.install()
        self.initialize()
        rules = self.context / "AGENT_RULES.md"
        customized = b"# Project-specific rules\r\nKeep existing instructions.\r\n"
        rules.write_bytes(customized)
        plan = self.context / "MASTER_PLAN.md"
        with plan.open("a", encoding="utf-8") as stream:
            stream.write("\nProject-specific next action.\n")
        self.initialize()
        self.assertEqual(rules.read_bytes(), customized)
        self.assertIn("Project-specific next action.", plan.read_text(encoding="utf-8"))
        self.assertFalse((self.context / "work-log/timeline.jsonl").exists())

    def test_new_plan_has_handoff_headings_but_no_claimed_content(self):
        self.install()
        self.initialize()
        plan = (self.context / "MASTER_PLAN.md").read_text(encoding="utf-8")
        self.assertIn("> Last Updated: YYYY-MM-DD\n", plan)
        for heading in ("Constraints", "Current State", "Next Actions", "Verification", "Unverified"):
            self.assertIn("## " + heading + "\n", plan)
        result = self.run_ctx("handoff", "--json")
        self.assertEqual(result.returncode, 0, result.stderr)
        data = json.loads(result.stdout)
        self.assertEqual(data["status"], "incomplete")
        self.assertTrue(all(s["status"] == "missing" for s in data["mandatory"]))

    def test_init_guides_to_doctor_and_doctor_does_not_upgrade_existing_plan(self):
        self.install(scripts=True)
        result = self.run_ctx("init", "--no-hook", "--no-backfill")
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn("bash scripts/ctx.sh doctor", result.stdout)
        self.assertIn("bash scripts/ctx.sh handoff --limit 0", result.stdout)
        plan = self.context / "MASTER_PLAN.md"
        legacy = b"# Existing plan\n## Current State\nKeep this exact content.\n"
        plan.write_bytes(legacy)
        diagnosed = self.run_ctx("doctor", "--json")
        self.assertEqual(diagnosed.returncode, 0, diagnosed.stderr)
        self.assertEqual(json.loads(diagnosed.stdout)["status"], "needs_attention")
        self.assertEqual(plan.read_bytes(), legacy)
        self.initialize()
        self.assertEqual(plan.read_bytes(), legacy)

    def test_closure_log_can_be_verified_through_cli(self):
        self.install(source="docs/context/AGENT_RULES.md")
        self.initialize()
        result = self.run_ctx(
            "log", "--summary", "Updated documentation; validation passed",
            "--files", "README.md", "--type", "docs",
        )
        self.assertEqual(result.returncode, 0, result.stderr)
        readback = self.run_ctx("timeline", "--limit", "1", "--json")
        self.assertEqual(readback.returncode, 0, readback.stderr)
        entries = json.loads(readback.stdout)
        self.assertEqual(len(entries), 1)
        self.assertEqual(entries[0]["summary"], "Updated documentation; validation passed")
        self.assertEqual(entries[0]["files"], ["README.md"])
        self.assertEqual(entries[0]["type"], "docs")

    def test_failed_log_does_not_report_success(self):
        self.install()
        self.initialize()
        # A directory at the log path makes append fail on every supported OS.
        (self.context / "work-log/timeline.jsonl").mkdir(parents=True)
        result = self.run_ctx("log", "--summary", "Cannot persist this work unit")
        self.assertNotEqual(result.returncode, 0)
        self.assertNotIn("Recorded work-log entry:", result.stdout)


if __name__ == "__main__":
    unittest.main()
