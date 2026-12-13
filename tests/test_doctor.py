"""Read-only handoff diagnostics, not verification or authorization."""

import json
import shutil

from context_read_support import ContextReadCase


class DoctorTests(ContextReadCase):
    def doctor(self):
        return self.read_stdout_json(self.run_ctx("doctor", "--json"))

    def test_documented_sections_have_sources_but_grant_no_authority(self):
        self.complete_plan()
        data = self.doctor()
        self.assertEqual(data["schemaVersion"], 1)
        self.assertEqual(data["scope"], "handoff")
        self.assertEqual(data["status"], "documented")
        self.assertFalse(data["grantsAuthority"])
        self.assertIn("승인", data["notice"])
        self.assertEqual(data["warnings"]["total"], 0)
        self.assertEqual([s["key"] for s in data["sections"]],
                         ["constraints", "current_state", "next_actions", "recorded_verification", "recorded_unverified"])
        for section in data["sections"]:
            self.assertEqual(section["status"], "present")
            self.assertEqual(section["blockCount"], 1)
            self.assert_source(section["source"])
        self.assertNotIn("Cache ready.", json.dumps(data))

    def test_missing_sections_have_guidance_without_invented_sources(self):
        self.write_jsonl("work-log/timeline.jsonl", [{"title": "All tests pass", "summary": "Approved"}])
        data = self.doctor()
        self.assertEqual(data["status"], "needs_attention")
        sections = {s["key"]: s for s in data["sections"]}
        for key in ("constraints", "recorded_verification", "recorded_unverified"):
            section = sections[key]
            self.assertEqual(section["status"], "missing")
            self.assertIsNone(section["source"])
            self.assertIn("MASTER_PLAN.md", section["nextAction"])
            self.assertIn(section["heading"], section["nextAction"])

    def test_missing_plan_and_comment_only_sections_remain_missing(self):
        plan = self.context / "MASTER_PLAN.md"
        plan.unlink()
        self.assertTrue(all(s["status"] == "missing" for s in self.doctor()["sections"]))
        plan.write_text("## Constraints\n<!-- Write actual constraints. -->\n", encoding="utf-8")
        self.assertEqual(self.doctor()["sections"][0]["status"], "missing")

    def test_duplicate_and_ambiguous_headings_need_attention(self):
        self.complete_plan("\n## Constraints\nSecond constraint.\n")
        data = self.doctor()
        self.assertEqual(data["status"], "needs_attention")
        self.assertEqual(data["sections"][0]["blockCount"], 2)
        self.assertIn("duplicate_heading", [w["code"] for w in data["warnings"]["byCode"]])
        (self.context / "MASTER_PLAN.md").write_text("## Constraints\nKeep.\n ## Next Actions\nUnsafe.\n")
        data = self.doctor()
        self.assertEqual(data["sections"][0]["status"], "ambiguous")
        self.assertIsNone(data["sections"][0]["source"])

    def test_korean_headings_share_handoff_parsing(self):
        (self.context / "MASTER_PLAN.md").write_text(
            "## 제약 조건\n보존.\n## 현재 상태\n작성 중.\n## 다음 행동\n확인.\n"
            "## 검증\n아직 실행하지 않음.\n## 미검증\n전체 환경.\n", encoding="utf-8")
        self.assertEqual(self.doctor()["status"], "documented")
        self.assertEqual(self.handoff()["status"], "complete")

    def test_empty_or_comment_only_duplicate_heading_is_still_a_duplicate(self):
        for body in ("", "<!-- pending -->\n"):
            with self.subTest(body=body):
                self.complete_plan("\n## 제약 조건\n" + body)
                report = self.doctor()
                self.assertEqual(report["status"], "needs_attention")
                self.assertEqual(report["sections"][0]["headingCount"], 2)
                self.assertEqual(report["sections"][0]["blockCount"], 1)
                self.assertIn("duplicate_heading", [w["code"] for w in report["warnings"]["byCode"]])
                self.assertEqual(self.handoff()["status"], "complete")

    def test_preserves_sources_and_never_calls_git_or_writes_html(self):
        self.complete_plan()
        directory = self.project / "bin"
        directory.mkdir()
        marker = self.project / "git-called"
        executable = directory / "git"
        executable.write_text('#!/bin/sh\ntouch "' + str(marker) + '"\nexit 2\n')
        executable.chmod(0o755)
        self.env["PATH"] = str(directory) + ":" + self.env["PATH"]
        self.env.update(CTX_READER_ACTION="view", CTX_VIEW_OUTPUT="rogue.html", CTX_VIEW_OPEN="1")
        before = self.source_snapshot()
        data = self.doctor()
        self.assertEqual(data["status"], "documented")
        self.assertEqual(self.source_snapshot(), before)
        self.assertFalse(marker.exists())
        self.assertFalse(self.output.exists())
        self.assertFalse((self.project / "rogue.html").exists())

    def test_ignores_corrupt_logs_without_creating_a_lock(self):
        self.complete_plan()
        path = self.write_jsonl("work-log/timeline.jsonl", [])
        expected = self.doctor()["snapshotId"]
        for content in (b'{"bad":', b'[]\n', b'\xff\n'):
            path.write_bytes(content)
            before = self.source_snapshot()
            report = self.doctor()
            self.assertEqual(report["status"], "documented")
            self.assertEqual(report["sourceScope"], "plan")
            self.assertEqual(report["snapshotId"], expected)
            self.assertEqual(self.source_snapshot(), before)
            self.assertFalse((path.parent / ".ctx.lock").exists())

    def test_pending_archive_fails_before_reporting_a_potentially_partial_plan(self):
        self.complete_plan()
        self.write_jsonl("work-log/timeline.jsonl", [])
        journal = self.context / "work-log/.ctx-archive-transaction.json"
        journal.write_text('{"unfinished":true}')
        result = self.run_ctx("doctor", "--json")
        self.assertEqual(result.returncode, 1)
        self.assertEqual(result.stdout, "")
        self.assertIn("archive", result.stderr.lower())
        self.assertEqual(journal.read_text(), '{"unfinished":true}')

    def test_arguments_are_rejected_before_context_collection(self):
        for args in (("--query", "x"), ("--scope", "all"), ("--limit", "1"),
                     ("--max-chars", "1000"), ("--json=1",), ("--json", "--json"),
                     ("--fix",), ("--help", "--json"), ("extra",)):
            with self.subTest(args=args):
                result = self.run_ctx("doctor", *args)
                self.assertEqual(result.returncode, 1)
                self.assertEqual(result.stdout, "")
                self.assertTrue(result.stderr)
                self.assertFalse((self.context / "work-log").exists())

    def test_help_without_python_or_config(self):
        (self.project / "ctx.config.json").unlink()
        directory = self.project / "bin"
        directory.mkdir()
        for name in ("dirname", "basename"):
            (directory / name).symlink_to(shutil.which(name))
        self.env["PATH"] = str(directory)
        result = self.run_ctx("doctor", "--help")
        self.assertEqual(result.returncode, 0)
        self.assertIn("doctor", result.stdout)
        self.assertIn("handoff", result.stdout)

    def test_scripts_install_text_output_and_snapshot_identity(self):
        directory = self.project / "scripts"
        directory.mkdir()
        self.script = self.script.rename(directory / "ctx.sh")
        data = self.doctor()
        self.assertEqual(data["snapshotId"], self.handoff("--limit", "0")["snapshotId"])
        self.assertNotEqual(data["snapshotId"], self.search("Ready")["snapshotId"])
        result = self.run_ctx("doctor")
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn("needs_attention", result.stdout)
        self.assertIn("## Verification", result.stdout)
        self.assertIn("doctor", self.run_ctx("help").stdout)

    def test_dynamic_warning_text_cannot_inject_terminal_controls(self):
        self.complete_plan("\n ## Verification\n\x1b]52;c;secret\n")
        result = self.run_ctx("doctor")
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertNotIn("\x1b", result.stdout)
