#!/usr/bin/env python3
"""Deterministic unit tests for the generic open-source recalld-followup companion."""

from __future__ import annotations

import importlib.util
import json
import sys
import tempfile
import unittest
from pathlib import Path

MODULE_PATH = Path(__file__).resolve().parent / "recalld-followup.py"
SPEC = importlib.util.spec_from_file_location("recalld_followup", MODULE_PATH)
assert SPEC and SPEC.loader
rf = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(rf)


class RecalldFollowupTests(unittest.TestCase):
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


if __name__ == "__main__":
    unittest.main()
