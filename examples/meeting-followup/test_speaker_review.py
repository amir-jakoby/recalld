"""Synthetic Zoom observations only. No real CLI, model, microphone or Slack calls."""

import datetime as dt
import io
import json
import os
import runpy
import sys
import tempfile
import unittest
from pathlib import Path
from unittest.mock import patch

import recalld_speakers as speakers

HERE = Path(__file__).resolve().parent
adapter = runpy.run_path(str(HERE / "recalld-recap.py"))["main"].__globals__
BASE = 1767225600000
FIRST = "Casey Brooks"
SECOND = "Robin West"
PEOPLE = [{"name": person, "in_call": True} for person in (FIRST, SECOND)]
INVITED = {"name": "Alex Invite", "invited": True, "in_call": False}
BODY = "**Meeting summary**\n\nThe release is ready.\n\n**Action items**\n\n- Check the build."


def stamp(ms):
    return dt.datetime.fromtimestamp((BASE + ms) / 1000, dt.timezone.utc).isoformat()


def row(n, speaker="Speaker 1", *, channel="system", start=None, length=10000):
    at = start if start is not None else n * 10000
    return dict(channel=channel, speaker_label=speaker, offset_ms=at, chunk_id=n + 1,
                started_at_iso=stamp(at), ended_at_iso=stamp(at + length), text=f"Example speech {n}")


def cue(at, name=FIRST, source="zoom_tile"):
    return dict(observed_at_ms=BASE + at, name=name, source=source)


def scan(*items, complete=True):
    return dict(meeting_id=42, transcript_revision=3, frames_planned=8,
                frames_examined=8 if complete else len(items), scan_complete=complete, items=list(items))


class Evidence(unittest.TestCase):
    def setUp(self):
        self.rows = [row(n) for n in range(5)]

    def check(self, packet, *, roster=PEOPLE, **kwargs):
        return speakers.section(roster, self.rows, packet, **kwargs)

    def test_clean_and_bilingual(self):
        packet = scan(cue(2000), cue(2300), cue(18000))
        result = self.check(packet)
        self.assertIn("Casey Brooks · likely Speaker 1", result)
        self.assertIn("2 turns, first at 00:02", result)
        self.assertNotIn(SECOND, result)
        person = "דנה לוי"
        he = self.check(scan(cue(2100, person), cue(16000, person)),
                        roster=[dict(name=person, in_call=True)], hebrew=True)
        self.assertIn("**דוברים**", he)
        self.assertIn(person, he)
        self.assertIn("כנראה דובר 1", he)

    def test_no_confidence_from_timed_out_or_old_cli(self):
        valid = scan(cue(2500), cue(12100))
        for change in [dict(scan_complete=False), dict(scan_complete=1), dict(frames_examined=3),
                       dict(frames_planned=49), dict(frames_examined=True), dict(frames_planned=None)]:
            text = self.check(dict(valid, **change))
            self.assertNotIn("likely", text)
            self.assertIn("Incomplete scan", text)
            self.assertIn("Zoom highlight at", text)
        self.assertNotIn("likely", self.check(dict(items=valid["items"])))

    def test_no_vote_for_overlap_repeats_handoffs_or_same_instant(self):
        for packet in [scan(cue(2000), cue(8500)), scan(cue(9999), cue(10000)),
                       scan(cue(1100), cue(8000, SECOND), cue(11000)),
                       scan(cue(4000), cue(50000)), scan(cue(1000, source="calendar"), cue(11000))]:
            self.assertNotIn("likely", self.check(packet))
        self.rows.append(row(9, "Speaker 2", start=1000))
        self.assertNotIn("likely", self.check(scan(cue(1500), cue(14000))))

    def test_mixed_label_even_with_strong_majority(self):
        packet = scan(cue(1000), cue(11000), cue(21000), cue(33000), cue(45000, SECOND))
        text = self.check(packet)
        self.assertNotIn("likely", text)
        self.assertIn("Different names", text)
        self.assertIn(FIRST, text)
        self.assertNotIn(SECOND, text)

    def test_split_labels_keep_moments_only(self):
        self.rows = [row(n, f"Speaker {n + 1}") for n in range(3)]
        text = self.check(scan(cue(700), cue(11200), cue(20500)), roster=PEOPLE[:1])
        self.assertIn("Zoom highlight at 00:00", text)
        self.assertNotIn("likely", text)
        no_border = self.check(scan(), roster=PEOPLE[:1])
        self.assertIn("Seen in the call", no_border)
        self.assertIn("unconfirmed", no_border)

    def test_ignore_echo_short_turns_and_microphone(self):
        text = "Exactly the same sentence on both channels"
        self.rows[0]["text"] = text
        self.rows.append(dict(row(9, "me", channel="mic", start=35), text=text))
        self.assertNotIn("likely", self.check(scan(cue(2000), cue(13000))))
        self.rows = [row(0, length=500), row(1), row(2, channel="mic")]
        self.assertNotIn("likely", self.check(scan(cue(100), cue(12000), cue(23000))))

    def test_names_need_explicit_in_call_provenance(self):
        for person in [INVITED, dict(name=FIRST, in_call=1), dict(name=FIRST), dict(name=FIRST, invited=True)]:
            self.assertFalse(self.check(scan(cue(1500), cue(12000)), roster=[person]))
        self.assertFalse(self.check(scan(), roster=[PEOPLE[0], PEOPLE[0]]))
        self.assertNotIn("Alex Invite", self.check(scan(), roster=PEOPLE + [INVITED]))
        for value in ["<https://example.test>", "First @everyone", "Zoom User", "Pat\nTest", "Sam\u202e West",
                      "Bot Notetaker", "someone@example.test", "Meeting Assistant", "Speaker 1", "Casey"]:
            self.assertFalse(self.check(scan(), roster=[dict(name=value, in_call=True)]))

    def test_named_transcript_and_limit(self):
        self.rows = [row(0, FIRST), row(1, INVITED["name"])]
        section = self.check(scan(), roster=PEOPLE + [INVITED])
        self.assertIn("named in transcript", section)
        self.assertNotIn(INVITED["name"], section)
        self.assertEqual(self.check(scan(), budget=5), "")
        self.assertFalse(self.check(scan(), roster=[]))

    def test_budget_keeps_whole_entries_and_caveats(self):
        self.rows[0] = row(0, FIRST)
        self.rows[1] = row(1, SECOND)
        packet = scan(cue(21500), cue(32000), complete=False)
        text = self.check(packet, budget=120)
        self.assertTrue(text.startswith(f"**Speakers**\n• {FIRST} · named in transcript at 00:00"))
        self.assertNotIn(SECOND, text)
        self.assertIn("Incomplete scan", text)
        self.assertLessEqual(len(text), 120)


class Adapter(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.path = Path(tmp.name) / "recap.md"
        self.event = dict(event="transcript_ready", meeting_id=42, revision=3, chunk_count=2, quality="complete")
        self.brief = dict(meeting_id=42, transcript_revision=3, transcript_state="ready", ended_at_iso=stamp(20100),
                          people=PEOPLE + [INVITED])
        self.current = dict(self.brief)
        self.calls = []

    def simulate(self, *, opt=True, packet=None, scoped=False, dm=False, named=False):
        rows = [row(0, FIRST), row(1, SECOND)] if named else [row(0), row(1)]
        args = ["adapter", "--claude", sys.executable]
        if opt:
            args.append("--speaker-review")
        if dm:
            args.extend(["--self-dm", "https://example.slack.com/archives/D1234567890"])

        def query(binary, *cmd):
            if cmd[0] == "brief":
                self.calls.append("brief")
                return dict(items=[self.current])
            self.assertEqual(cmd, ("speaker-cues", "42", "--if-revision", "3"))
            self.calls.append("scan")
            if isinstance(packet, Exception):
                raise packet
            return packet if packet is not None else scan(cue(1100), cue(15500))

        def summarize(claude, evidence):
            self.calls.append("model")
            self.assertEqual(evidence, rows)
            for name in ([INVITED["name"]] if named else [FIRST, SECOND, INVITED["name"]]):
                self.assertNotIn(name, json.dumps(evidence))
            return BODY

        def send(claude, path, message, link, rev):
            self.calls.append("dm")
            self.assertEqual(path.read_text().strip(), message)
            self.assertEqual(rev, 3)
            self.assertEqual(link, "https://example.slack.com/archives/D1234567890")

        env = dict(RECALLD_HOME=str(self.path.parent), RECALLD_BIN="fixture", RECALLD_RECAP_PATH=str(self.path),
                   RECALLD_MEETING_ID="42", RECALLD_REVISION="3", RECALLD_FOLLOWUP_APP_SCOPED=str(int(scoped)))
        with (
            patch.dict(os.environ, env, clear=True),
            patch.object(sys, "stdin", io.StringIO(json.dumps(self.event))),
            patch.object(sys, "argv", args),
            patch.dict(adapter, read_meeting=lambda *args: (3, rows, self.brief), query=query,
                       summarize=summarize, send=send),
            patch("subprocess.run", side_effect=AssertionError("unexpected external call")),
        ):
            adapter["main"]()
        return self.path.read_text().strip()

    def test_local_first_and_exact_body(self):
        self.assertTrue(self.simulate().startswith("**Speakers**"))
        self.assertEqual(self.calls, ["scan", "model", "brief"])
        self.assertTrue(self.path.read_text().strip().endswith(BODY))

    def test_named_transcript_avoids_image_scan(self):
        self.assertIn("named in transcript", self.simulate(named=True))
        self.assertEqual(self.calls, ["model", "brief"])

    def test_disabled_or_scope_never_reads_tiles(self):
        for options in [dict(opt=False), dict(scoped=True)]:
            self.calls.clear()
            self.assertEqual(self.simulate(**options), BODY)
            self.assertEqual(self.calls, ["model", "brief"])

    def test_explicit_dm_and_replay_gates(self):
        self.assertIn(FIRST, self.simulate(dm=True))
        self.assertEqual(self.calls[-1], "dm")
        self.event["synthetic"] = True
        self.calls.clear()
        self.assertIn(FIRST, self.simulate(dm=True))
        self.assertNotIn("dm", self.calls)
        self.event["interrupted"] = True
        self.calls.clear()
        self.assertEqual(self.simulate(dm=True), BODY)
        self.assertNotIn("scan", self.calls)
        self.assertNotIn("dm", self.calls)

    def test_wrong_revision_and_mismatched_ids_fail_closed(self):
        for packet in [dict(scan(), meeting_id=13), dict(scan(), transcript_revision=4)]:
            with self.assertRaises(adapter["RevisionChanged"]):
                self.simulate(packet=packet, dm=True)
            self.assertFalse(self.path.exists())
            self.assertNotIn("dm", self.calls)

    def test_revalidation_after_model(self):
        self.current["transcript_revision"] = 4
        with self.assertRaises(adapter["RevisionChanged"]):
            self.simulate(dm=True)
        self.assertFalse(self.path.exists())
        self.assertNotIn("dm", self.calls)

    def test_changed_roster_discards_earlier_highlights(self):
        self.current["people"] = PEOPLE[1:]
        self.assertEqual(self.simulate(), BODY)

    def test_new_call_invalidates_in_flight_scan(self):
        self.assertEqual(self.simulate(packet=adapter["RevisionChanged"]()), BODY)
        self.assertEqual(self.calls, ["scan", "brief", "model", "brief"])
        self.current["transcript_revision"] = 4
        with self.assertRaises(adapter["RevisionChanged"]):
            self.simulate(packet=adapter["RevisionChanged"](), dm=True)
        self.assertNotIn("dm", self.calls)

    def test_unavailable_reader(self):
        self.assertEqual(self.simulate(packet=RuntimeError()), BODY)
