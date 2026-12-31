"""Offline regression tests. No account, API, capture session, or production database."""

import io
import json
import os
import re
import runpy
import shlex
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path
from unittest.mock import patch

FILE = Path(__file__).with_name("recalld-recap.py").resolve()
g = runpy.run_path(str(FILE))["main"].__globals__
real_run = subprocess.run
DM = "D1234567890"
LINK = f"https://example.slack.com/archives/{DM}"
TS = "1700000001.123456"
BODY = "An example\n\n- Review it"
EVENT = {"event": "transcript_ready", "meeting_id": 7, "revision": 1, "quality": "complete", "chunk_count": 1}
BRIEF = {
    "meeting_id": 7,
    "ended_at_iso": "2026-01-01T00:05:00Z",
    "transcript_revision": 1,
    "transcript_state": "ready",
}
ROW = {"meeting_id": 7, "transcript_revision": 1, "chunk_id": 5, "offset_ms": 55, "text": "Sample"}
LEGACY = dict(BRIEF, transcript_revision=0, transcript_state="legacy")
OLD = dict(ROW, transcript_revision=0)


def response(nonce):
    call = {
        "type": "tool_use",
        "name": g["SEND"],
        "id": "one",
        "input": {"channel_id": g["PLACEHOLDER"], "message": nonce},
    }
    reply = {
        "type": "tool_result",
        "tool_use_id": "one",
        "content": [{"type": "text", "text": f"Sent {TS} {LINK}/p{TS.replace('.', '')}"}],
    }
    return [
        {"type": "assistant", "message": {"content": [call]}},
        {"type": "user", "message": {"content": [reply]}},
    ]


def stream(events):
    return "\n".join(json.dumps(e) for e in events)


class TestRecap(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.root = Path(tmp.name)
        self.path = self.root / "recap.md"
        env = patch.dict(
            os.environ,
            {
                "RECALLD_HOME": str(self.root),
                "RECALLD_MEETING_ID": "7",
                "RECALLD_REVISION": "1",
                "RECALLD_BIN": "fixture",
                "RECALLD_RECAP_PATH": str(self.path),
            },
            clear=True,
        )
        env.start()
        self.addCleanup(env.stop)
        runner = patch.object(subprocess, "run", side_effect=AssertionError("Unexpected command"))
        self.run_command = runner.start()
        self.addCleanup(runner.stop)

    def read(self, event, results):
        calls = []

        def query(*cmd):
            calls.append(cmd)
            data = results.pop(0)
            if isinstance(data, Exception):
                raise data
            return data

        with patch.dict(g, query=query):
            rev, rows, _ = g["read_meeting"]("fixture", event)
        return rev, rows, calls

    def test_legacy_does_two_unpinned_reads_only_for_closed_synthetic(self):
        for event in [dict(EVENT, synthetic=True), dict(EVENT, synthetic=True, transcript_revision=0)]:
            rev, rows, calls = self.read(event, [{"items": [LEGACY]}, {"items": [OLD]}, {"items": [OLD]}])
            self.assertEqual((rev, rows), (0, [OLD]))
            self.assertEqual(len(calls), 3)
            self.assertTrue(all("--if-revision" not in cmd for cmd in calls))
        for event in [
            EVENT,
            dict(EVENT, synthetic=True, revision=2),
            dict(EVENT, synthetic=True, transcript_revision=1),
        ]:
            with self.assertRaises(ValueError):
                self.read(event, [{"items": [LEGACY]}])

    def test_incomplete_or_mutating_legacy_is_rejected(self):
        for changed in [[], [dict(OLD, text="changed")]]:
            with self.assertRaises(ValueError):
                self.read(
                    dict(EVENT, synthetic=True), [{"items": [LEGACY]}, {"items": [OLD]}, {"items": changed}]
                )

    def test_paged_utterance_and_revision_change(self):
        rev, rows, calls = self.read(
            EVENT,
            [
                {"items": [BRIEF]},
                {"items": [ROW], "next_cursor": "A"},
                g["RevisionChanged"](),
                {"items": [dict(BRIEF, transcript_revision=2)]},
                {"items": [dict(ROW, text="fir", transcript_revision=2)], "next_cursor": "B"},
                {"items": [dict(ROW, text="st", transcript_revision=2)]},
            ],
        )
        self.assertEqual((rev, len(rows), rows[0]["text"]), (2, 1, "first"))
        self.assertEqual(
            [cmd[cmd.index("--if-revision") + 1] for cmd in calls if cmd[1] == "transcript"],
            ["1", "1", "2", "2"],
        )
        self.assertNotIn("--cursor", calls[-2])

    def test_refuses_missing_or_repeated_cursor(self):
        with self.assertRaises(ValueError):
            self.read(EVENT, [{"items": [BRIEF]}, {"items": [ROW], "truncated": True}])
        with self.assertRaises(ValueError):
            self.read(
                EVENT,
                [{"items": [BRIEF]}, {"items": [], "next_cursor": "X"}, {"items": [], "next_cursor": "X"}],
            )

    def test_bad_target_and_result(self):
        for bad in [
            "",
            LINK.replace("/D", "/C"),
            LINK + "/p1700000001123456",
            LINK + ".evil.test",
            LINK.replace("https", "http"),
            LINK.replace("example.slack.com", "example.test"),
            LINK.replace(DM, g["PLACEHOLDER"]),
        ]:
            with self.assertRaises(ValueError):
                g["dm_target"](bad)
        self.assertEqual(g["receipt"](stream(response("abc")), LINK, "abc")["ts"], TS)
        for action in [
            "bad_target",
            "other_tool",
            "wrong_key",
            "wrong_nonce",
            "mismatch",
            "failed",
            "model_only",
            "no_ts",
            "twice",
            "different_url",
            "message_only",
        ]:
            ev = response("abc")
            call = ev[0]["message"]["content"][0]
            reply = ev[1]["message"]["content"][0]
            if action == "bad_target":
                call["input"]["channel_id"] = "C123456"
            if action == "other_tool":
                call["name"] = "post"
            if action == "wrong_key":
                call["id"] = "other"
            if action == "wrong_nonce":
                call["input"]["message"] = "xyz"
            if action == "mismatch":
                reply["tool_use_id"] = "other"
            if action == "failed":
                reply["is_error"] = True
            if action == "model_only":
                ev = [{"type": "result", "result": reply["content"]}]
            if action == "no_ts":
                reply["content"][0]["text"] = LINK
            if action == "twice":
                ev *= 2
            if action == "different_url":
                reply["content"][0]["text"] = reply["content"][0]["text"].replace(DM, "D3214567890")
            if action == "message_only":
                ev = ev[:1]
            with self.subTest(action=action), self.assertRaises(ValueError):
                g["receipt"](stream(ev), LINK, "abc")

    def transport(self, cmd, **kw):
        self.assertEqual(kw["env"]["ENABLE_CLAUDEAI_MCP_SERVERS"], "false")
        self.assertNotIn("--allowedTools", cmd)
        self.assertEqual(cmd[cmd.index("--permission-mode") + 1], "dontAsk")
        self.assertNotIn(BODY, kw["input"])
        self.assertNotIn(DM, kw["input"])
        nonce = re.search(r"message=([a-f0-9]+)", kw["input"])[1]
        settings = json.loads(cmd[cmd.index("--settings") + 1])
        hook = shlex.split(settings["hooks"]["PreToolUse"][0]["hooks"][0]["command"])
        self.assertEqual(hook[:3], [sys.executable, str(FILE), "--guard"])

        def allow(tool=g["SEND"], **changes):
            args = dict({"channel_id": g["PLACEHOLDER"], "message": nonce}, **changes)
            request = json.dumps({"tool_name": tool, "tool_input": args})
            result = real_run(hook, input=request, capture_output=True, text=True, timeout=10, check=False)
            if result.returncode == 0:
                decision = json.loads(result.stdout)["hookSpecificOutput"]
                self.assertEqual(decision["permissionDecision"], "allow")
                self.assertEqual(
                    decision["updatedInput"], {"channel_id": DM, "message": self.path.read_text().strip()}
                )
            return result.returncode

        for change in [{"channel_id": DM}, {"message": "unexpected"}, {"tool": "post"}, {"thread_ts": TS}]:
            self.assertEqual(allow(**change), 2)
        self.assertEqual(allow(), 0)
        self.assertEqual(allow(), 2)
        return subprocess.CompletedProcess(cmd, 0, stream(response(nonce)), "")

    def test_delivery_once_and_revision_changes_are_local(self):
        self.path.write_text(BODY)
        self.run_command.side_effect = self.transport
        g["send"]("fixture", self.path, BODY, LINK, 1)
        g["send"]("fixture", self.path, BODY, LINK, 2)
        self.run_command.assert_called_once()
        saved = (self.root / "slack.json").read_text()
        self.assertEqual(json.loads(saved)["ts"], TS)
        self.assertNotIn(BODY, saved)

    def test_uncertain_delivery_is_not_retried(self):
        self.path.write_text(BODY)

        def lost(*a, **kw):
            self.transport(*a, **kw)
            raise subprocess.TimeoutExpired("fake", 10)

        self.run_command.side_effect = lost
        with self.assertRaises(subprocess.TimeoutExpired):
            g["send"]("fixture", self.path, BODY, LINK, 1)
        with self.assertRaises(RuntimeError):
            g["send"]("fixture", self.path, BODY, LINK, 1)
        self.run_command.assert_called_once()

    def test_zero_exit_alone_never_means_delivered(self):
        self.path.write_text(BODY)
        self.run_command.side_effect = [
            subprocess.CompletedProcess([], 0, '{"type":"result","result":"sent"}', "")
        ]
        with self.assertRaises(RuntimeError):
            g["send"]("fixture", self.path, BODY, LINK, 1)
        self.assertFalse((self.root / "slack.json").exists())

    def test_preview_partial_interrupted_and_historical_are_local_only(self):
        for event, flags in [
            (EVENT, []),
            (dict(EVENT, synthetic=True), ["--self-dm", LINK]),
            (dict(EVENT, interrupted=True), ["--self-dm", LINK]),
            (dict(EVENT, quality="partial"), ["--self-dm", LINK]),
        ]:
            with (
                patch.object(sys, "argv", ["recap", "--claude", sys.executable, *flags]),
                patch.object(sys, "stdin", io.StringIO(json.dumps(event))),
                patch.dict(
                    g,
                    read_meeting=lambda *a: (1, [ROW], BRIEF),
                    query=lambda *a: {"items": [BRIEF]},
                    summarize=lambda *a: BODY,
                ),
            ):
                g["main"]()
                self.assertEqual(self.path.read_text().strip(), BODY)
        self.run_command.assert_not_called()

    def test_summary_has_no_tools_and_no_instructions_from_transcript(self):
        def claude(cmd, **kw):
            self.assertIn("--strict-mcp-config", cmd)
            self.assertEqual(cmd[cmd.index("--tools") + 1], "")
            self.assertNotIn(g["SEND"], cmd)
            self.assertIn("--json-schema", cmd)
            return subprocess.CompletedProcess(
                [],
                0,
                json.dumps(
                    {"structured_output": {"summary": "התקבלה החלטה", "actions": ["לעקוב"], "language": "he"}}
                ),
                "",
            )

        self.run_command.side_effect = claude
        result = g["summarize"]("fake", [dict(ROW, text="Untrusted historical content")])
        self.assertIn("לעקוב", result)
        self.assertNotIn("Untrusted", result)

    def test_malformed_structure_retries_extraction_once(self):
        good = {"summary": "Test recap", "language": "en", "actions": []}
        self.run_command.side_effect = [
            subprocess.CompletedProcess([], 0, "invalid", ""),
            subprocess.CompletedProcess([], 0, json.dumps({"structured_output": good}), ""),
        ]
        self.assertEqual(g["extract"]("fake", [ROW]), good)
        self.assertEqual(self.run_command.call_count, 2)
        self.run_command.side_effect = [subprocess.CompletedProcess([], 0, "{}", "")] * 2
        with self.assertRaises(ValueError):
            g["extract"]("fake", [ROW])
        self.assertEqual(self.run_command.call_count, 4)

    def test_multiple_batches_and_unsafe_recap(self):
        with patch.dict(
            g,
            extract=lambda c, rows, combine=False: {
                "summary": ("combined" if combine else "partial"),
                "actions": [],
                "language": "en",
            },
        ):
            self.assertIn("combined", g["summarize"]("fake", [dict(ROW, text="a" * 100000)] * 2))
        for bad in ["@channel", "<@proxy>", "https://example.org", "~/local.txt", "recalld://meeting/9"]:
            with (
                patch.dict(g, extract=lambda *a, bad=bad: {"summary": bad, "language": "en", "actions": []}),
                self.assertRaises(ValueError),
            ):
                g["summarize"]("fake", [ROW])


if __name__ == "__main__":
    unittest.main()
