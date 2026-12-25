"""Recording and comparing the Git HEAD associated with a plan."""

import hashlib
import json
import os
import shlex
import shutil
import subprocess

from context_read_support import ContextReadCase


class PlanRecordTests(ContextReadCase):
    def record_plan(self):
        result = self.run_ctx("plan", "record")
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        return json.loads((self.context / "plan-record.json").read_text())

    def commit(self):
        self.git("commit", "-qm", "fixture", "--allow-empty")
        return self.git("rev-parse", "HEAD")

    def test_records_head_and_plan_hash_and_compares_them_independently(self):
        self.git("init", "-q")
        original_head = self.commit()
        self.complete_plan()
        plan = self.context / "MASTER_PLAN.md"
        before = plan.stat()
        plan_bytes = plan.read_bytes()
        self.write_jsonl("work-log/timeline.jsonl", [{"fullCommit": original_head}])
        initial = self.handoff("--limit", "0")
        self.assertEqual(initial["git"]["planRecord"]["status"], "missing")
        self.assertEqual(initial["git"]["head"], original_head)

        record = self.record_plan()
        self.assertEqual(record["head"], original_head)
        self.assertEqual(record["planSha256"], hashlib.sha256(plan_bytes).hexdigest())
        self.assertTrue(record["recordedAt"].endswith("+00:00"))
        self.assertEqual(plan.read_bytes(), plan_bytes)
        self.assertEqual((plan.stat().st_ino, plan.stat().st_mtime_ns), (before.st_ino, before.st_mtime_ns))
        self.assertEqual(self.git("rev-parse", "HEAD"), original_head)
        same = self.handoff("--limit", "0")
        self.assertEqual(same["snapshotId"], initial["snapshotId"])
        self.assertEqual(same["git"]["planRecord"]["headComparison"], "same")
        self.assertEqual(same["git"]["planRecord"]["planStatus"], "match")

        current_head = self.commit()
        observed = self.handoff()
        self.assertEqual(observed["git"]["head"], current_head)
        self.assertEqual(observed["git"]["planRecord"]["recordedHead"], original_head)
        self.assertEqual(observed["git"]["planRecord"]["headComparison"], "different")
        self.assertEqual(observed["git"]["planRecord"]["planStatus"], "match")
        self.assertFalse(observed["grantsAuthority"])
        result = self.run_ctx("view")
        self.assertEqual(result.returncode, 0, result.stderr)
        html = self.read_view_model()["handoff"]["text"]
        self.assertIn('"recordedHead": "' + original_head + '"', html)
        self.assertIn('"head": "' + current_head + '"', html)
        self.assertIn('"headComparison": "different"', html)

        self.complete_plan("\nRecorded after a plan edit.\n")
        edited = self.handoff("--limit", "0")["git"]["planRecord"]
        self.assertEqual(edited["headComparison"], "different")
        self.assertEqual(edited["planStatus"], "changed")
        self.assertEqual(self.record_plan()["head"], current_head)
        updated = self.handoff("--limit", "0")["git"]["planRecord"]
        self.assertEqual(updated["headComparison"], "same")
        self.assertEqual(updated["planStatus"], "match")

    def test_invalid_or_unsafe_metadata_does_not_block_mandatory_handoff(self):
        self.complete_plan()
        path = self.context / "plan-record.json"
        log = self.write_jsonl("archive/timeline-2020-01.jsonl", [])
        log.write_bytes(b'{"bad":')
        original = self.handoff("--limit", "0")["snapshotId"]
        for data in (b'{"bad":', b"\xff", b'{"version":2}', b"x" * 4097):
            with self.subTest(data=data[:20]):
                path.write_bytes(data)
                packet = self.handoff("--limit", "0")
                self.assertEqual(packet["status"], "complete")
                self.assertEqual(packet["git"]["planRecord"]["status"], "invalid")
                self.assertEqual(packet["snapshotId"], original)
        path.unlink()
        target = self.context / "private-metadata.json"
        target.write_text("private marker")
        path.symlink_to(target.name)
        self.assertEqual(self.handoff("--limit", "0")["git"]["planRecord"]["status"], "invalid")
        self.assertEqual(target.read_text(), "private marker")

    def test_record_requires_a_commit_and_preserves_prior_record_on_failure(self):
        self.complete_plan()
        path = self.context / "plan-record.json"
        path.write_bytes(b"prior metadata")
        for git_initialized in (False, True):
            with self.subTest(git_initialized=git_initialized):
                if git_initialized:
                    self.git("init", "-q")
                result = self.run_ctx("plan", "record")
                self.assertEqual(result.returncode, 1, result.stdout + result.stderr)
                self.assertTrue(result.stderr)
                self.assertEqual(path.read_bytes(), b"prior metadata")

    def test_record_refuses_pending_archive_and_symlinked_files(self):
        self.git("init", "-q")
        self.commit()
        self.complete_plan()
        self.record_plan()
        record = self.context / "plan-record.json"
        saved = record.read_bytes()
        journal = self.context / "work-log/.ctx-archive-transaction.json"
        journal.write_text("{}")
        result = self.run_ctx("plan", "record")
        self.assertEqual(result.returncode, 1)
        self.assertIn("Incomplete archive transaction", result.stderr)
        self.assertEqual(journal.read_text(), "{}")
        self.assertEqual(record.read_bytes(), saved)
        journal.unlink()

        plan = self.context / "MASTER_PLAN.md"
        moved = plan.rename(self.context / "saved-plan.md")
        plan.symlink_to(moved.name)
        result = self.run_ctx("plan", "record")
        self.assertEqual(result.returncode, 1)
        self.assertIn("symbolic-link input", result.stderr)
        self.assertEqual(record.read_bytes(), saved)
        plan.unlink()
        moved.rename(plan)

        saved_record = record.rename(self.context / "saved-record.json")
        record.symlink_to(saved_record.name)
        result = self.run_ctx("plan", "record")
        self.assertEqual(result.returncode, 1)
        self.assertTrue(record.is_symlink())
        self.assertEqual(saved_record.read_bytes(), saved)

    def test_record_fails_if_head_changes_during_observation(self):
        self.git("init", "-q")
        first_head = self.commit()
        record = self.context / "plan-record.json"
        self.record_plan()
        original = record.read_bytes()
        second_head = self.commit()
        binaries = self.project / "bin"
        binaries.mkdir()
        git = binaries / "git"
        git.write_text(
            "#!/bin/sh\n"
            "if [ \"$5\" = rev-parse ] && [ \"$8\" = 'HEAD^{commit}' ]; then\n"
            "  if [ -f \"$CTX_TEST_HEAD_MARKER\" ]; then\n"
            "    echo " + second_head + "\n"
            "  else\n"
            "    : > \"$CTX_TEST_HEAD_MARKER\"\n"
            "    echo " + first_head + "\n"
            "  fi\n"
            "  exit 0\n"
            "fi\n"
            "exec " + shlex.quote(shutil.which("git")) + " \"$@\"\n"
        )
        git.chmod(0o755)
        self.env["CTX_TEST_HEAD_MARKER"] = str(self.project / "head-was-observed")
        self.env["PATH"] = str(binaries) + os.pathsep + self.env["PATH"]
        result = self.run_ctx("plan", "record")
        self.assertEqual(result.returncode, 1, result.stdout + result.stderr)
        self.assertIn("Git HEAD changed", result.stderr)
        self.assertEqual(record.read_bytes(), original)

    def test_record_preserves_previous_metadata_if_plan_changes_during_head_probe(self):
        self.git("init", "-q")
        self.commit()
        plan = self.context / "MASTER_PLAN.md"
        sidecar = self.context / "plan-record.json"
        self.record_plan()
        previous_record = sidecar.read_bytes()
        libraries = self.project / "fixture-python"
        libraries.mkdir()
        (libraries / "sitecustomize.py").write_text(
            "import os, subprocess\n"
            "from pathlib import Path\n"
            "actual_run = subprocess.run\n"
            "head_probes = 0\n"
            "def run(args, *positional, **options):\n"
            "    global head_probes\n"
            "    result = actual_run(args, *positional, **options)\n"
            "    if args[0] == 'git' and args[-1] == 'HEAD^{commit}':\n"
            "        head_probes += 1\n"
            "        if head_probes == 2:\n"
            "            Path(os.environ['CTX_TEST_PLAN']).write_text('## Current State\\nSaved during record.\\n')\n"
            "    return result\n"
            "subprocess.run = run\n"
        )
        self.env["PYTHONPATH"] = str(libraries)
        self.env["CTX_TEST_PLAN"] = str(plan)
        result = self.run_ctx("plan", "record")
        self.assertEqual(result.returncode, 1, result.stdout + result.stderr)
        self.assertIn("Plan or configuration changed", result.stderr)
        self.assertEqual(sidecar.read_bytes(), previous_record)
        self.assertIn("Saved during record.", plan.read_text())

    def test_record_accepts_a_case_alias_of_the_same_checkout(self):
        alias = self.project.with_name(self.project.name.upper())
        if not alias.is_dir():
            self.skipTest("Case-insensitive filesystem required")
        self.git("init", "-q")
        head = self.commit()
        result = subprocess.run(["bash", str(alias / "ctx.sh"), "plan", "record"],
                                cwd=self.project, env=self.env, capture_output=True, text=True, timeout=20)
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertEqual(json.loads((self.context / "plan-record.json").read_text())["head"], head)

    def test_sha256_git_head(self):
        result = subprocess.run(["git", "init", "-q", "--object-format=sha256"],
                                cwd=self.project, env=self.env, capture_output=True, text=True)
        if result.returncode and "unknown option" in result.stderr:
            self.skipTest("Git does not support --object-format")
        self.assertEqual(result.returncode, 0, result.stderr)
        initial = self.commit()
        self.assertEqual(len(initial), 64)
        self.assertEqual(self.record_plan()["head"], initial)
        self.assertEqual(self.handoff()["git"]["planRecord"]["headComparison"], "same")

    def age_warnings(self, report):
        return [group for group in report["warnings"]["byCode"] if group["code"] == "plan_outdated"]

    def doctor(self):
        return self.read_stdout_json(self.run_ctx("doctor", "--json"))

    def recorded_project(self):
        self.git("init", "-q")
        self.commit()
        self.complete_plan()
        return self.record_plan()["head"]

    def test_handoff_and_doctor_warn_about_commits_after_the_record(self):
        self.recorded_project()
        for report in (self.handoff("--limit", "0"), self.doctor()):
            self.assertEqual(self.age_warnings(report), [])
        for _ in range(3):
            self.commit()
        handoff, doctor = self.handoff("--limit", "0"), self.doctor()
        self.assertEqual(handoff["git"]["planRecord"]["commitsAhead"], 3)
        self.assertEqual(handoff["git"]["planRecord"]["commitsBehind"], 0)
        # Section completeness keeps its meaning for existing automation.
        self.assertEqual((handoff["status"], doctor["status"]), ("complete", "documented"))
        for report in (handoff, doctor):
            (warning,) = self.age_warnings(report)
            self.assertIn("커밋 3개", warning["samples"][0])
            self.assertIn("plan record", warning["samples"][0])
        for command in (("handoff", "--limit", "0"), ("doctor",)):
            opening = self.run_ctx(*command).stdout.split("\n## ", 1)[0]
            self.assertIn("커밋 3개", opening)
        self.assertEqual(self.run_ctx("view").returncode, 0)
        self.assertIn("커밋 3개", self.read_view_model()["handoff"]["text"])
        self.record_plan()
        for report in (self.handoff("--limit", "0"), self.doctor()):
            self.assertEqual(self.age_warnings(report), [])

    def test_age_warning_mentions_a_plan_edited_after_the_record(self):
        self.recorded_project()
        self.commit()
        self.complete_plan("\nEdited later.\n")
        for report in (self.handoff("--limit", "0"), self.doctor()):
            (warning,) = self.age_warnings(report)
            self.assertIn("수정", warning["samples"][0])

    def test_age_warning_distinguishes_older_and_diverged_checkouts(self):
        base = self.recorded_project()
        self.commit()
        self.commit()
        self.record_plan()
        self.git("checkout", "-q", "--detach", base)
        (warning,) = self.age_warnings(self.doctor())
        self.assertIn("이전 커밋", warning["samples"][0])
        self.assertNotIn("plan record", warning["samples"][0])
        self.git("commit", "-qm", "diverged", "--allow-empty")
        report = self.handoff("--limit", "0")
        self.assertEqual((report["git"]["planRecord"]["commitsAhead"], report["git"]["planRecord"]["commitsBehind"]), (1, 2))
        (warning,) = self.age_warnings(report)
        self.assertIn("갈라", warning["samples"][0])
        session = self.run_ctx("session", "start").stdout
        self.assertIn("different line of history", session)
        self.assertNotIn("since the plan was recorded", session)

    def test_age_warning_reports_a_recorded_commit_that_no_longer_exists(self):
        self.recorded_project()
        path = self.context / "plan-record.json"
        record = json.loads(path.read_text())
        record["head"] = "1" * 40
        path.write_text(json.dumps(record))
        for report in (self.handoff("--limit", "0"), self.doctor()):
            (warning,) = self.age_warnings(report)
            self.assertIn("찾을 수 없", warning["samples"][0])
        self.assertIn("not available in this checkout", self.run_ctx("session", "start").stdout)

    def test_doctor_reports_when_a_record_cannot_be_compared(self):
        self.recorded_project()
        (self.project / ".git").rename(self.project / "saved-git")
        report = self.doctor()
        self.assertEqual(report["status"], "documented")
        self.assertEqual([group["code"] for group in report["warnings"]["byCode"]], ["git_unavailable"])

    def test_handoff_compares_against_the_linked_worktree_head(self):
        self.git("init", "-q")
        recorded = self.commit()
        self.complete_plan()
        self.record_plan()
        current = self.commit()
        checkout = self.project / "linked checkout"
        self.git("worktree", "add", "--quiet", "--detach", str(checkout), recorded)
        for name in ("ctx.sh", "ctx.config.json"):
            shutil.copy2(self.project / name, checkout)
        destination = checkout / "context"
        destination.mkdir()
        for name in ("MASTER_PLAN.md", "plan-record.json"):
            shutil.copy2(self.context / name, destination)

        def linked_command(*args):
            result = subprocess.run(args, cwd=checkout, env=self.env, capture_output=True, text=True, timeout=30)
            self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
            return result.stdout

        args = ("/bin/bash", "ctx.sh", "handoff", "--limit", "0", "--json")
        before = json.loads(linked_command(*args))
        self.assertEqual(before["git"]["head"], recorded)
        self.assertEqual(before["git"]["planRecord"]["headComparison"], "same")
        linked_command("git", "checkout", "--quiet", "--detach", current)
        after = json.loads(linked_command(*args))
        self.assertEqual(after["git"]["head"], current)
        self.assertEqual(after["git"]["planRecord"]["recordedHead"], recorded)
        self.assertEqual(after["git"]["planRecord"]["headComparison"], "different")
        self.assertEqual(after["git"]["planRecord"]["planStatus"], "match")
