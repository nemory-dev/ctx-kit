"""Agent session hooks deliver a compact handoff without being asked."""

import json
import os
from pathlib import Path
import shutil
import subprocess
import tempfile
import unittest


REPO = Path(__file__).resolve().parents[1]
PLAN = """# Plan
<!-- guidance that is not recorded content -->
## Constraints
Keep the public API.
<!-- hidden guidance -->
## Current State
Timeout is C:\\new and 10s.
## Next Actions
Raise the timeout.
## Verification
Unit tests passed at abc123.
## Unverified
Windows.
"""


class SessionHookTests(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory(prefix="ctx-kit-session-test-")
        self.addCleanup(self.temp.cleanup)
        self.base = Path(self.temp.name).resolve()
        self.main = self.base / "main's checkout"
        self.main.mkdir()
        self.linked = self.base / "linked checkout"
        self.context = self.main / "sample-context"
        self.claude = self.main / ".claude/settings.json"
        self.codex = self.main / ".codex/hooks.json"
        self.antigravity = self.main / ".agents/hooks.json"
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
        self.env.pop("CLAUDE_PROJECT_DIR", None)
        for name in ("ctx.sh", "ctx.config.json"):
            shutil.copy2(REPO / name, self.main / name)
        self.git("init", "--quiet")
        (self.main / ".gitignore").write_text("/sample-context/\n", encoding="utf-8")
        self.ctx("init", "--no-hook", "--no-backfill")
        self.plan = self.context / "MASTER_PLAN.md"

    def run_command(self, args, cwd=None, stdin=""):
        return subprocess.run(args, cwd=cwd or self.main, env=self.env, input=stdin,
                              capture_output=True, text=True, timeout=30)

    def git(self, *args, cwd=None):
        result = self.run_command(["git", *args], cwd)
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        return result.stdout.strip()

    def ctx(self, *args, cwd=None, code=0, stdin=""):
        result = self.run_command(["bash", "ctx.sh", *args], cwd, stdin)
        self.assertEqual(result.returncode, code, result.stdout + result.stderr)
        return result

    def commit(self, message="commit"):
        self.git("add", "-A")
        self.git("commit", "--quiet", "--allow-empty", "-m", message)

    def context_from(self, result):
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        output = json.loads(result.stdout)["hookSpecificOutput"]
        self.assertEqual(output["hookEventName"], "SessionStart")
        return output["additionalContext"]

    def start(self, cwd=None, **event):
        event = dict({"hook_event_name": "SessionStart", "source": "startup"}, **event)
        return self.context_from(self.ctx("session", "start", "--hook", cwd=cwd, stdin=json.dumps(event)))

    def antigravity_context(self, result):
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        steps = json.loads(result.stdout)["injectSteps"]
        self.assertEqual(len(steps), 1)
        return steps[0]["systemMessage"]["systemMessage"]

    def antigravity_command(self):
        return json.loads(self.antigravity.read_text(encoding="utf-8"))["ctx-kit"]["SessionStart"][0]["command"]

    def installed_command(self, path, index=-1):
        return json.loads(path.read_text(encoding="utf-8"))["hooks"]["SessionStart"][index]["hooks"][0]["command"]

    # Session output

    def test_start_quotes_recorded_sections_without_guidance_or_bookkeeping(self):
        self.plan.write_text(PLAN, encoding="utf-8")
        text = self.start()
        for expected in ("Keep the public API.", "Timeout is C:\\new and 10s.", "Raise the timeout.",
                         "Unit tests passed at abc123.", "Windows."):
            self.assertIn(expected, text)
        for noise in ("guidance", "sha256", "snapshotId"):
            self.assertNotIn(noise, text)
        self.assertLess(len(text), 1000)
        self.assertEqual(self.ctx("session", "start").stdout.strip(), text.strip())

    def test_start_names_sections_that_are_not_recorded(self):
        self.plan.write_text("## Current State\nReady.\n", encoding="utf-8")
        text = self.start()
        self.assertIn("Not recorded: Constraints, Next Actions, Verification, Unverified", text)

    def test_unfilled_template_stays_short(self):
        self.assertLess(len(self.start()), 400)

    def test_long_plan_keeps_every_section_and_reports_the_cut(self):
        long = "".join("상태 기록 {}\n".format(number) for number in range(3000))
        self.plan.write_text(PLAN.replace("Timeout is C:\\new and 10s.\n", long), encoding="utf-8")
        text = self.start()
        self.assertLess(len(text), 8000)
        self.assertIn("상태 기록 0", text)
        for expected in ("Keep the public API.", "Raise the timeout.", "Windows.", "lines omitted"):
            self.assertIn(expected, text)

    def test_start_counts_commits_since_the_plan_was_recorded(self):
        self.plan.write_text(PLAN, encoding="utf-8")
        self.commit()
        self.ctx("plan", "record")
        self.assertNotIn("since the plan", self.start())
        for _ in range(3):
            self.commit()
        self.assertIn("3 commits since the plan was recorded", self.start())

    def test_inline_comment_markers_do_not_hide_later_content(self):
        self.plan.write_text("## Constraints\nKeep `<!-- BEGIN` markers.\nNever drop this line.\n", encoding="utf-8")
        self.assertIn("Never drop this line.", self.start())

    def test_terminal_controls_are_escaped(self):
        self.plan.write_text("## Current State\nred \x1b[31m text\n", encoding="utf-8")
        self.assertNotIn("\x1b", self.start())

    # A broken context must not break the agent session

    def test_failures_are_reported_as_context_with_a_successful_exit(self):
        self.plan.write_bytes(b"\xff\xfe broken")
        self.assertIn("unavailable", self.start())
        (self.main / "ctx.config.json").write_text("{broken", encoding="utf-8")
        self.assertIn("unavailable", self.start())

    def test_uninitialized_checkout_and_malformed_input_stay_harmless(self):
        self.plan.write_text(PLAN, encoding="utf-8")
        for stdin in ("", "not json", "[]", '{"cwd": 3}', '{"cwd": "/nonexistent"}'):
            with self.subTest(stdin=stdin):
                self.assertIn("Raise the timeout.", self.context_from(
                    self.ctx("session", "start", "--hook", stdin=stdin)))
        (self.main / "ctx.config.json").unlink()
        self.assertEqual(self.ctx("session", "start", "--hook", stdin="{}").stdout, "")

    def test_hook_is_silent_when_a_clone_has_no_context(self):
        self.commit()
        clone = self.base / "clone"
        self.git("clone", "--quiet", str(self.main), str(clone))
        self.assertEqual(self.ctx("session", "start", "--hook", cwd=clone, stdin="{}").stdout, "")

    # Linked worktrees

    def add_worktree(self):
        self.plan.write_text(PLAN, encoding="utf-8")
        self.commit()
        self.git("worktree", "add", "--quiet", "--detach", str(self.linked))

    def test_start_repairs_rule_links_and_supplies_the_rules_that_were_missed(self):
        self.add_worktree()
        self.assertFalse((self.linked / "CLAUDE.md").exists())
        first = self.start(cwd=self.linked)
        self.assertIn("Raise the timeout.", first)
        self.assertIn("Record changes worth carrying forward", first)
        self.assertTrue((self.linked / "CLAUDE.md").is_file())
        self.assertEqual(self.git("status", "--porcelain", cwd=self.linked), "")
        self.assertNotIn("Record changes worth carrying forward", self.start(cwd=self.linked))

    def test_start_follows_the_session_directory_reported_by_the_agent(self):
        # Claude Desktop runs worktree session hooks in the main checkout.
        self.add_worktree()
        (self.linked / "sub").mkdir()
        self.context_from(self.ctx("session", "start", "--hook",
                                   stdin=json.dumps({"cwd": str(self.linked / "sub")})))
        self.assertTrue((self.linked / "CLAUDE.md").is_file())

    def test_start_ignores_a_session_directory_in_another_repository(self):
        self.plan.write_text(PLAN, encoding="utf-8")
        other = self.base / "other"
        other.mkdir()
        self.git("init", "--quiet", cwd=other)
        for name in ("ctx.sh", "ctx.config.json"):
            shutil.copy2(REPO / name, other / name)
        text = self.context_from(self.ctx("session", "start", "--hook", stdin=json.dumps({"cwd": str(other)})))
        self.assertIn("Raise the timeout.", text)
        self.assertFalse((other / "sample-context").exists())

    def test_start_supplies_rules_when_a_leftover_directory_blocks_the_link(self):
        self.add_worktree()
        stranded = self.linked / "sample-context/work-log/timeline.jsonl"
        stranded.parent.mkdir(parents=True)
        stranded.write_text("{}\n", encoding="utf-8")
        text = self.start(cwd=self.linked)
        self.assertIn("Record changes worth carrying forward", text)
        self.assertIn("ctx.sh sync", text)
        self.assertEqual(stranded.read_text(encoding="utf-8"), "{}\n")

    # Antigravity uses its own hook file structure and output fields

    def test_antigravity_hook_runs_from_a_subdirectory_and_injects_one_message(self):
        self.plan.write_text(PLAN, encoding="utf-8")
        self.ctx("session", "install", "antigravity")
        self.assertFalse(self.claude.exists() or self.codex.exists())
        nested = self.main / "src"
        nested.mkdir()
        event = json.dumps({"hookEventName": "SessionStart", "cwd": str(nested)})
        text = self.antigravity_context(self.run_command(["sh", "-c", self.antigravity_command()], nested, event))
        self.assertIn("Raise the timeout.", text)

    def test_antigravity_follows_the_reported_worktree(self):
        self.add_worktree()
        event = json.dumps({"hookEventName": "SessionStart", "cwd": str(self.linked)})
        text = self.antigravity_context(self.ctx("session", "start", "--hook", "antigravity", stdin=event))
        self.assertIn("Record changes worth carrying forward", text)
        self.assertTrue((self.linked / "CLAUDE.md").is_file())

    def test_antigravity_always_receives_valid_json(self):
        hook = ("session", "start", "--hook", "antigravity")
        self.plan.write_bytes(b"\xff\xfe broken")
        self.assertIn("unavailable", self.antigravity_context(self.ctx(*hook, stdin="{}")))
        (self.main / "ctx.config.json").write_text("{broken", encoding="utf-8")
        self.assertIn("unavailable", self.antigravity_context(self.ctx(*hook, stdin="{}")))
        (self.main / "ctx.config.json").unlink()
        self.assertEqual(json.loads(self.ctx(*hook, stdin="{}").stdout), {})

    def test_antigravity_install_and_uninstall_preserve_other_hooks(self):
        original = {"lint": {"enabled": False, "PostToolUse": [{"matcher": "*", "hooks": [{"command": "lint"}]}]}}
        self.antigravity.parent.mkdir()
        self.antigravity.write_text(json.dumps(original), encoding="utf-8")
        self.ctx("session", "install", "antigravity")
        self.assertEqual(json.loads(self.antigravity.read_text(encoding="utf-8"))["lint"], original["lint"])
        before = self.antigravity.read_bytes()
        self.ctx("session", "install", "antigravity")
        self.assertEqual(self.antigravity.read_bytes(), before)
        self.ctx("session", "uninstall", "antigravity")
        self.assertEqual(json.loads(self.antigravity.read_text(encoding="utf-8")), original)

    def test_antigravity_status_reports_a_disabled_hook_and_install_enables_it(self):
        self.ctx("session", "install", "antigravity")
        data = json.loads(self.antigravity.read_text(encoding="utf-8"))
        data["ctx-kit"]["enabled"] = False
        self.antigravity.write_text(json.dumps(data), encoding="utf-8")
        self.assertIn("disabled", self.ctx("session", "status", "antigravity").stdout)
        self.ctx("session", "install", "antigravity")
        self.assertIn("Installed (", self.ctx("session", "status", "antigravity").stdout)

    def test_antigravity_refuses_an_unrelated_hook_with_the_same_name(self):
        self.antigravity.parent.mkdir()
        for value in ({"Stop": [{"command": "mine"}]}, []):
            with self.subTest(value=value):
                content = json.dumps({"ctx-kit": value})
                self.antigravity.write_text(content, encoding="utf-8")
                self.assertIn(".agents/hooks.json", self.ctx("session", "install", code=1).stderr)
                self.assertEqual(self.antigravity.read_text(encoding="utf-8"), content)
                self.assertFalse(self.claude.exists())

    # Installation

    def test_installed_commands_run_from_a_subdirectory(self):
        self.plan.write_text(PLAN, encoding="utf-8")
        self.ctx("session", "install")
        nested = self.main / "src/deep"
        nested.mkdir(parents=True)
        for path in (self.claude, self.codex):
            with self.subTest(path=path.name):
                result = self.run_command(["sh", "-c", self.installed_command(path)], nested, "{}")
                self.assertIn("Raise the timeout.", self.context_from(result))

    def test_installed_command_is_silent_without_ctx(self):
        self.ctx("session", "install", "claude")
        command = self.installed_command(self.claude)
        (self.main / "ctx.sh").unlink()
        result = self.run_command(["sh", "-c", command], stdin="{}")
        self.assertEqual((result.returncode, result.stdout, result.stderr), (0, "", ""))

    def test_scripts_layout_installs_a_working_command(self):
        self.plan.write_text(PLAN, encoding="utf-8")
        (self.main / "scripts").mkdir()
        (self.main / "ctx.sh").rename(self.main / "scripts/ctx.sh")
        installed = self.run_command(["bash", "scripts/ctx.sh", "session", "install", "claude"])
        self.assertEqual(installed.returncode, 0, installed.stderr)
        text = self.context_from(self.run_command(["sh", "-c", self.installed_command(self.claude)], stdin="{}"))
        self.assertIn("bash scripts/ctx.sh search", text)

    def test_install_and_uninstall_preserve_other_settings(self):
        original = {"permissions": {"allow": ["Bash(ls)"]}, "hooks": {
            "Stop": [{"hooks": [{"type": "command", "command": "echo stop"}]}],
            "SessionStart": [{"matcher": "startup", "hooks": [{"type": "command", "command": "echo 한글"}]}]}}
        self.claude.parent.mkdir()
        self.claude.write_text(json.dumps(original, ensure_ascii=False), encoding="utf-8")
        self.claude.chmod(0o600)
        self.ctx("session", "install", "claude")
        merged = json.loads(self.claude.read_text(encoding="utf-8"))
        self.assertEqual(merged["permissions"], original["permissions"])
        self.assertEqual(merged["hooks"]["Stop"], original["hooks"]["Stop"])
        self.assertEqual(merged["hooks"]["SessionStart"][0], original["hooks"]["SessionStart"][0])
        self.assertEqual(len(merged["hooks"]["SessionStart"]), 2)
        self.assertEqual(self.claude.stat().st_mode & 0o777, 0o600)
        before = self.claude.read_bytes()
        self.ctx("session", "install", "claude")
        self.assertEqual(self.claude.read_bytes(), before)
        self.ctx("session", "uninstall")
        self.assertEqual(json.loads(self.claude.read_text(encoding="utf-8")), original)

    def test_reinstall_replaces_an_outdated_ctx_command(self):
        self.ctx("session", "install", "claude")
        data = json.loads(self.claude.read_text(encoding="utf-8"))
        handler = data["hooks"]["SessionStart"][0]["hooks"][0]
        current = handler["command"]
        handler["command"] = 'bash "old/ctx.sh" session start --hook'
        self.claude.write_text(json.dumps(data), encoding="utf-8")
        self.assertIn("outdated", self.ctx("session", "status").stdout)
        self.ctx("session", "install", "claude")
        groups = json.loads(self.claude.read_text(encoding="utf-8"))["hooks"]["SessionStart"]
        self.assertEqual([h["command"] for g in groups for h in g["hooks"]], [current])

    def test_uninstall_removes_files_that_only_held_the_ctx_hook(self):
        self.ctx("session", "install")
        paths = (self.claude, self.codex, self.antigravity)
        self.assertTrue(all(path.is_file() for path in paths))
        self.ctx("session", "uninstall")
        self.assertFalse(any(path.exists() for path in paths))
        self.ctx("session", "uninstall")

    def test_install_defaults_to_enabled_agents(self):
        self.ctx("disable", "Codex")
        self.ctx("session", "install")
        self.assertTrue(self.claude.is_file() and self.antigravity.is_file())
        self.assertFalse(self.codex.exists())

    def test_invalid_settings_stop_installation_before_any_write(self):
        self.codex.parent.mkdir()
        for content in ("{broken", "[]", '{"hooks": []}', '{"hooks": {"SessionStart": {}}}'):
            with self.subTest(content=content):
                self.codex.write_text(content, encoding="utf-8")
                result = self.ctx("session", "install", code=1)
                self.assertIn(".codex/hooks.json", result.stderr)
                self.assertEqual(self.codex.read_text(encoding="utf-8"), content)
                self.assertFalse(self.claude.exists())

    def test_symlinked_settings_are_not_replaced(self):
        target = self.base / "personal.json"
        target.write_text("{}", encoding="utf-8")
        self.claude.parent.mkdir()
        self.claude.symlink_to(target)
        self.ctx("session", "install", "claude", code=1)
        self.assertTrue(self.claude.is_symlink())
        self.assertEqual(target.read_text(encoding="utf-8"), "{}")

    def test_status_and_invalid_arguments(self):
        self.assertIn("Not installed", self.ctx("session", "status").stdout)
        self.ctx("session", "install", "claude")
        self.assertIn("Installed", self.ctx("session", "status").stdout)
        for args in (("install", "unknown"), ("start", "--bad"), ("start", "--hook", "unknown"), ("bad",)):
            with self.subTest(args=args):
                self.assertTrue(self.ctx("session", *args, code=1).stderr)


if __name__ == "__main__":
    unittest.main()
