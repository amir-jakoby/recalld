#!/usr/bin/env python3
"""Deterministic unit tests for the generic open-source recalld-followup companion."""

from __future__ import annotations

import contextlib
import importlib.util
import io
import json
import plistlib
import sys
import tempfile
import unittest
from pathlib import Path
from unittest import mock

MODULE_PATH = Path(__file__).resolve().parent / "recalld-followup.py"
SPEC = importlib.util.spec_from_file_location("recalld_followup", MODULE_PATH)
assert SPEC and SPEC.loader
rf = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(rf)


class RecalldFollowupTests(unittest.TestCase):
    def test_print_launchd_arguments_round_trip_through_the_run_parser(self) -> None:
        # Inspect generated arguments in memory. Never install a job or start the runner.
        for cli in (None, "/test path/recalld"):
            with self.subTest(cli=cli):
                global_args = ["--state-dir", "/test path/A&B meeting state"]
                if cli is not None:
                    global_args.extend(["--recalld-bin", cli])
                agent = "/test/fixture --offline --arg='a<b&c'"
                with contextlib.redirect_stdout(io.StringIO()) as output:
                    result = rf.main([
                        *global_args, "print-launchd", "--agent-cmd", agent,
                        "--min-speech-ms", "30000", "--apps", "example.meeting",
                    ])
                self.assertEqual(result, 0)
                program = plistlib.loads(output.getvalue().encode())["ProgramArguments"]
                self.assertEqual(program[:2], [sys.executable, str(MODULE_PATH.resolve())])
                with mock.patch.object(rf, "cmd_run", return_value=0) as run:
                    self.assertEqual(rf.main(program[2:]), 0)
                run.assert_called_once()
                args = run.call_args.args[0]
                self.assertEqual(args.state_dir, "/test path/A&B meeting state")
                self.assertEqual(args.recalld_bin, cli)
                self.assertEqual(args.agent_cmd, agent)
                self.assertEqual(args.min_speech_ms, 30_000)
                self.assertEqual(args.apps, "example.meeting")

    def test_start_cursor_is_saved_before_first_event_and_reused_on_restart(self):
        with tempfile.TemporaryDirectory() as td:
            args = ["--state-dir", td, "--recalld-bin", "fake", "run", "--apps", "us.zoom.xos"]
            child = mock.Mock(stdout=[])
            child.wait.return_value = 0
            boot = mock.Mock(returncode=0, stdout='{"checkpoint":"me1.start"}')
            with mock.patch.object(rf.subprocess, "run", return_value=boot) as initial, mock.patch.object(
                rf.subprocess, "Popen", return_value=child
            ) as watch:
                for _ in range(2):
                    self.assertEqual(rf.main(args), 0)
                self.assertEqual(initial.call_count, 1)
                self.assertEqual(watch.call_count, 2)
                self.assertEqual(initial.call_args.args[0][1], "events")
                for call in watch.call_args_list:
                    self.assertEqual(call.args[0][-2:], ["--after", "me1.start"])
                    self.assertEqual(call.args[0][2:-1], initial.call_args.args[0][2:-1])

    def test_app_scope_reaches_live_and_resumed_agent_jobs(self):
        with tempfile.TemporaryDirectory() as td:
            args = ["--state-dir", td, "--recalld-bin", "fake", "run", "--apps", "example.meeting",
                    "--agent-cmd", "agent", "--min-speech-ms", "0"]
            event = dict(event="transcript_ready", meeting_id=2, revision=1,
                         speech_ms=55000, quality="complete", checkpoint="me1.first")
            child = mock.Mock(stdout=[json.dumps(event)])
            child.wait.return_value = 0
            ok = mock.Mock(returncode=0, stdout='{"checkpoint":"me1.start"}')
            with mock.patch.object(rf.subprocess, "run", return_value=ok) as run, mock.patch.object(
                rf.subprocess, "Popen", return_value=child
            ):
                self.assertEqual(rf.main(args), 0)
                self.assertEqual(run.call_count, 2)
                self.assertEqual(run.call_args.kwargs["env"]["RECALLD_FOLLOWUP_APP_SCOPED"], "1")
                conn = rf.open_state_db(Path(td))
                with conn:
                    key = conn.execute("SELECT filter_key FROM feed_state").fetchone()[0]
                    rf.ingest_event(conn, dict(event, meeting_id=3, checkpoint="me1.next"), filter_key=key,
                                    min_speech_ms=0, allow_partial=False, allow_interrupted=False)
                conn.close()
                child.stdout = []
                self.assertEqual(rf.main(args), 0)
                self.assertEqual(run.call_count, 3)
                self.assertEqual(run.call_args.kwargs["env"]["RECALLD_FOLLOWUP_APP_SCOPED"], "1")

    def test_pending_jobs_do_not_follow_a_change_of_agent(self):
        with tempfile.TemporaryDirectory() as td:
            state = Path(td)
            conn = rf.open_state_db(state)
            rf.ingest_event(conn, {"event": "transcript_ready", "meeting_id": 2, "revision": 1,
                                  "speech_ms": 55000, "checkpoint":"old"}, filter_key="old",
                            min_speech_ms=0, allow_partial=False, allow_interrupted=False)
            child = mock.Mock(stdout=[])
            child.wait.return_value = 0
            with mock.patch.object(rf.subprocess, "run", return_value=mock.Mock(
                returncode=0, stdout='{"checkpoint":"me1.now"}'
            )) as run, mock.patch.object(rf.subprocess, "Popen", return_value=child):
                rf.main(["--state-dir", td, "run", "--agent-cmd", "new-agent"])
                self.assertEqual(run.call_count, 1)
                self.assertEqual(conn.execute("SELECT status FROM jobs").fetchone()[0], "skipped")
            conn.close()

    def test_manual_replay_cannot_mark_a_live_job_done(self):
        with tempfile.TemporaryDirectory() as td:
            state = Path(td)
            conn = rf.open_state_db(state)
            event = {"event":"transcript_ready", "meeting_id":2, "revision":1, "speech_ms":55000}
            rf.ingest_event(conn, event, filter_key="test", min_speech_ms=0, allow_partial=False,
                            allow_interrupted=False)
            with mock.patch.object(rf.subprocess, "run", return_value=mock.Mock(returncode=0)) as launch:
                for synthetic in (True, False, False):
                    rf.run_agent_for_job(conn, state, 2, 1, dict(event, synthetic=synthetic), ["agent"], "fake")
                    if synthetic:
                        self.assertEqual(conn.execute("SELECT status FROM jobs").fetchone()[0], "queued")
                self.assertEqual(launch.call_count, 2)
                self.assertEqual(tuple(conn.execute("SELECT status, attempts FROM jobs").fetchone()), ("done",1))
            conn.close()

    def test_start_failure_marks_job_failed(self):
        with tempfile.TemporaryDirectory() as td:
            state = Path(td)
            conn = rf.open_state_db(state)
            event = {"event":"transcript_ready", "meeting_id":2, "revision":1, "speech_ms":55000}
            rf.ingest_event(conn, event, filter_key="test", min_speech_ms=0, allow_partial=False,
                            allow_interrupted=False)
            with mock.patch.object(rf.subprocess, "run", side_effect=FileNotFoundError()):
                rf.drain_queued_jobs(conn, state, ["missing"], "fake")
            self.assertEqual(tuple(conn.execute("SELECT status, attempts FROM jobs").fetchone()), ("failed",1))
            conn.close()

    def test_lint_blocks_private_links_paths_and_unverified_emails(self) -> None:
        clean = {
            "subject": "Platform weekly recap",
            "body": "Decisions:\n- Ship v10 on Monday.\n\nNext steps:\n- Dana: publish release notes.",
            "suggested_recipients": [{"name": "Dana", "email": "dana@example.com"}],
        }
        self.assertEqual(rf.lint_attendee_draft(clean, allowed_emails={"dana@example.com"}), [])

        leaky = {
            "subject": "Recap",
            "body": "See recalld://meeting/42?t=5000 and /Users/amir/notes.md",
            "suggested_recipients": [{"name": "Unknown", "email": "stranger@evil.example"}],
        }
        errors = rf.lint_attendee_draft(leaky, allowed_emails={"dana@example.com"})
        self.assertEqual(len(errors), 3)

    def test_ingest_deduplicates_filters_and_coalesces_revisions(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            state_dir = Path(tmp)
            conn = rf.open_state_db(state_dir)

            # Short 8s mic blip is skipped, checkpoint still advances atomically.
            st, _ = rf.ingest_event(
                conn,
                {
                    "seq": 1,
                    "event": "transcript_ready",
                    "meeting_id": 10,
                    "revision": 1,
                    "speech_ms": 8_000,
                    "quality": "complete",
                    "interrupted": False,
                    "checkpoint": "me1.seq1",
                },
                filter_key="fk",
                min_speech_ms=30_000,
                allow_partial=False,
                allow_interrupted=False,
            )
            self.assertEqual(st, "skipped")

            # Two revisions queued for meeting 42 before agent runs -> coalesce to rev 2 only!
            for rev, seq in ((1, 2), (2, 3)):
                st, _ = rf.ingest_event(
                    conn,
                    {
                        "seq": seq,
                        "event": "transcript_ready",
                        "meeting_id": 42,
                        "revision": rev,
                        "speech_ms": 60_000,
                        "quality": "complete",
                        "interrupted": False,
                        "checkpoint": f"me1.seq{seq}",
                    },
                    filter_key="fk",
                    min_speech_ms=30_000,
                    allow_partial=False,
                    allow_interrupted=False,
                )
                self.assertEqual(st, "queued")

            # Run a tiny deterministic fake agent that writes recap.md and clean draft.json.
            fake_agent = state_dir / "fake_agent.py"
            fake_agent.write_text(
                "import json, os, pathlib\n"
                "pathlib.Path(os.environ['RECALLD_RECAP_PATH']).write_text('Private rev ' + os.environ['RECALLD_REVISION'])\n"
                "pathlib.Path(os.environ['RECALLD_DRAFT_PATH']).write_text(json.dumps({'subject':'Sync','body':'Clean recap','suggested_channel':{'channel':'slack','reason':'internal team'}}))\n",
                encoding="utf-8",
            )
            rf.drain_queued_jobs(conn, state_dir, [sys.executable, str(fake_agent)], "recalld")

            statuses = {
                r["revision"]: r["status"]
                for r in conn.execute("SELECT revision, status FROM jobs WHERE meeting_id=42").fetchall()
            }
            self.assertEqual(statuses, {1: "skipped", 2: "done"})
            recap = conn.execute("SELECT revision, suggested_channel FROM recaps WHERE meeting_id=42").fetchone()
            self.assertEqual(recap["revision"], 2)
            self.assertEqual(recap["suggested_channel"], "slack")
            conn.close()


if __name__ == "__main__":
    unittest.main()
