#!/usr/bin/env python3
"""
Generic, open-source companion runner for Recalld meeting notifications.

Keeps Recalld 100% offline and read-only while giving any local AI agent
(Claude, Codex, Antigravity, local LLM, or custom script):
  - Atomic SQLite checkpoint + (meeting_id, revision) deduplication
  - Noise filtering (speech_ms, quality, interrupted)
  - Deterministic attendee-draft code linting (blocks recalld:// links,
    local filesystem paths, and unverified recipient addresses)
  - One-command debugging: `explain`, `preview`, `retry`, `lint-draft`,
    and `print-launchd`
"""

from __future__ import annotations

import argparse
import hashlib
import json
import os
import plistlib
import re
import shlex
import shutil
import sqlite3
import subprocess
import sys
import time
from contextlib import closing
from pathlib import Path
from typing import Any

DEFAULT_STATE_DIR = Path.home() / ".local" / "state" / "recalld-followup"
FORBIDDEN_PATTERNS = [
    (re.compile(r"recalld(?:-dev)?://", re.IGNORECASE), "contains private recalld:// deep link"),
    (re.compile(r"(?:^|\s)/(?:Users|private|var|tmp)/"), "contains local filesystem path"),
    (re.compile(r"(?:^|\s)~/[^\s]+"), "contains home-relative local path"),
]


def default_recalld_bin() -> str:
    env_bin = os.environ.get("RECALLD_BIN")
    if env_bin:
        return env_bin
    for candidate in (
        "/Applications/Recalld.app/Contents/Helpers/recalld",
        shutil.which("recalld"),
    ):
        if candidate and Path(candidate).exists():
            return candidate
    return "recalld"


def open_state_db(state_dir: Path) -> sqlite3.Connection:
    state_dir.mkdir(parents=True, exist_ok=True)
    os.chmod(state_dir, 0o700)
    db_path = state_dir / "state.db"
    conn = sqlite3.connect(db_path)
    conn.row_factory = sqlite3.Row
    conn.execute("PRAGMA journal_mode = WAL")
    conn.execute("PRAGMA foreign_keys = ON")
    conn.executescript(
        """
        CREATE TABLE IF NOT EXISTS feed_state (
            id              INTEGER PRIMARY KEY CHECK (id = 1),
            filter_key      TEXT NOT NULL,
            checkpoint      TEXT NOT NULL,
            updated_at      INTEGER NOT NULL
        );
        CREATE TABLE IF NOT EXISTS jobs (
            meeting_id      INTEGER NOT NULL,
            revision        INTEGER NOT NULL,
            seq             INTEGER NOT NULL,
            event_json      TEXT NOT NULL,
            status          TEXT NOT NULL CHECK (status IN ('queued', 'running', 'done', 'skipped', 'failed')),
            reason          TEXT NOT NULL DEFAULT '',
            attempts        INTEGER NOT NULL DEFAULT 0,
            updated_at      INTEGER NOT NULL,
            PRIMARY KEY (meeting_id, revision)
        );
        CREATE TABLE IF NOT EXISTS recaps (
            meeting_id      INTEGER PRIMARY KEY,
            revision        INTEGER NOT NULL,
            recap_path      TEXT NOT NULL,
            draft_path      TEXT NOT NULL,
            suggested_channel TEXT NOT NULL DEFAULT '',
            status          TEXT NOT NULL DEFAULT 'pending_review',
            updated_at      INTEGER NOT NULL
        );
        """
    )
    return conn


def lint_attendee_draft(
    draft: dict[str, Any], allowed_emails: set[str] | None = None
) -> list[str]:
    """Deterministic code linter for attendee-facing drafts (never rely on prompts alone)."""
    errors: list[str] = []
    for field in ("subject", "body", "summary"):
        text = draft.get(field)
        if not isinstance(text, str):
            continue
        for pattern, message in FORBIDDEN_PATTERNS:
            if pattern.search(text):
                errors.append(f"{field}: {message}")
    recipients = draft.get("suggested_recipients") or draft.get("recipients") or []
    if not isinstance(recipients, list):
        errors.append("suggested_recipients must be a list")
    else:
        for entry in recipients:
            email = entry.get("email") if isinstance(entry, dict) else entry
            if email is None:
                continue
            if not isinstance(email, str) or "@" not in email or any(ch.isspace() for ch in email):
                errors.append(f"invalid recipient email: {email!r}")
                continue
            if allowed_emails is not None and email.lower() not in allowed_emails:
                errors.append(f"unverified recipient not in Recalld meeting people: {email}")
    return errors


def evaluate_event_policy(
    event: dict[str, Any], *, min_speech_ms: int, allow_partial: bool, allow_interrupted: bool
) -> tuple[bool, str]:
    if event.get("event") != "transcript_ready":
        return False, f"ignored event type {event.get('event')!r}"
    speech_ms = int(event.get("speech_ms") or 0)
    if speech_ms < min_speech_ms:
        return False, f"speech_ms ({speech_ms}) below threshold ({min_speech_ms})"
    quality = event.get("quality") or "complete"
    if quality != "complete" and not allow_partial:
        return False, f"quality is {quality!r} (pass --allow-partial to process)"
    if bool(event.get("interrupted")) and not allow_interrupted:
        return False, "meeting ended via interruption (pass --allow-interrupted to process)"
    return True, "eligible"


def ingest_event(
    conn: sqlite3.Connection,
    event: dict[str, Any],
    *,
    filter_key: str,
    min_speech_ms: int,
    allow_partial: bool,
    allow_interrupted: bool,
) -> tuple[str, str]:
    """Atomically stores checkpoint + job row in one SQLite transaction."""
    meeting_id = int(event["meeting_id"])
    revision = int(event["revision"])
    seq = int(event.get("seq") or 0)
    checkpoint = event.get("checkpoint")
    now = int(time.time())
    eligible, reason = evaluate_event_policy(
        event,
        min_speech_ms=min_speech_ms,
        allow_partial=allow_partial,
        allow_interrupted=allow_interrupted,
    )
    status = "queued" if eligible else "skipped"
    with conn:
        if checkpoint:
            conn.execute(
                """
                INSERT INTO feed_state(id, filter_key, checkpoint, updated_at)
                VALUES (1, ?, ?, ?)
                ON CONFLICT(id) DO UPDATE SET
                    filter_key = excluded.filter_key,
                    checkpoint = excluded.checkpoint,
                    updated_at = excluded.updated_at
                """,
                (filter_key, checkpoint, now),
            )
        conn.execute(
            """
            INSERT INTO jobs(meeting_id, revision, seq, event_json, status, reason, attempts, updated_at)
            VALUES (?, ?, ?, ?, ?, ?, 0, ?)
            ON CONFLICT(meeting_id, revision) DO NOTHING
            """,
            (meeting_id, revision, seq, json.dumps(event, sort_keys=True), status, reason, now),
        )
    return status, reason


def run_agent_for_job(
    conn: sqlite3.Connection,
    state_dir: Path,
    meeting_id: int,
    revision: int,
    event: dict[str, Any],
    agent_cmd: list[str],
    recalld_bin: str,
    *,
    scoped: bool = False,
) -> int:
    out_dir = state_dir / "followups" / str(meeting_id)
    out_dir.mkdir(parents=True, exist_ok=True)
    os.chmod(out_dir, 0o700)
    recap_path = out_dir / "recap.md"
    draft_path = out_dir / "draft.json"
    now = int(time.time())

    # A manual preview has no live feed sequence and must not consume a future revision.
    synthetic = event.get("synthetic") is True
    if not synthetic:
        with conn:
            updated = conn.execute(
                """UPDATE jobs SET status='running', attempts=attempts+1, updated_at=?
                   WHERE meeting_id=? AND revision=? AND status='queued'""",
                (now, meeting_id, revision),
            )
            if not updated.rowcount:
                return 0

    env = os.environ.copy()
    if scoped:
        # The visual reader intentionally rejects app-scoped access.
        env["RECALLD_FOLLOWUP_APP_SCOPED"] = "1"
    env.update(
        {
            "RECALLD_BIN": recalld_bin,
            "RECALLD_MEETING_ID": str(meeting_id),
            "RECALLD_REVISION": str(revision),
            "RECALLD_MEETING_URL": str(event.get("meeting_url") or f"recalld://meeting/{meeting_id}"),
            "RECALLD_OUTPUT_DIR": str(out_dir),
            "RECALLD_RECAP_PATH": str(recap_path),
            "RECALLD_DRAFT_PATH": str(draft_path),
        }
    )

    try:
        result = subprocess.run(
            agent_cmd,
            input=(json.dumps(event, sort_keys=True) + "\n").encode("utf-8"),
            env=env,
            check=False,
        ).returncode
    except OSError:
        result = 127
    if result:
        if not synthetic:
            with conn:
                conn.execute(
                    "UPDATE jobs SET status='failed', reason=?, updated_at=? WHERE meeting_id=? AND revision=?",
                    (f"agent command exited {result}", int(time.time()), meeting_id, revision),
                )
        return result

    suggested_channel = ""
    if draft_path.exists():
        try:
            draft = json.loads(draft_path.read_text(encoding="utf-8"))
        except json.JSONDecodeError as exc:
            if synthetic:
                return 1
            with conn:
                conn.execute(
                    "UPDATE jobs SET status='failed', reason=?, updated_at=? WHERE meeting_id=? AND revision=?",
                    (f"invalid draft.json: {exc}", int(time.time()), meeting_id, revision),
                )
            return 1
        lint_errors = lint_attendee_draft(draft)
        if lint_errors:
            if synthetic:
                return 1
            with conn:
                conn.execute(
                    "UPDATE jobs SET status='failed', reason=?, updated_at=? WHERE meeting_id=? AND revision=?",
                    ("draft lint failed: " + "; ".join(lint_errors), int(time.time()), meeting_id, revision),
                )
            print(f"[recalld-followup] draft lint failed for meeting {meeting_id}: {lint_errors}", file=sys.stderr)
            return 1
        channel_obj = draft.get("suggested_channel")
        if isinstance(channel_obj, dict):
            suggested_channel = str(channel_obj.get("channel") or "")
        elif isinstance(channel_obj, str):
            suggested_channel = channel_obj

    done_at = int(time.time())
    with conn:
        if not synthetic:
            conn.execute(
                "UPDATE jobs SET status='done', reason='completed', updated_at=? WHERE meeting_id=? AND revision=?",
                (done_at, meeting_id, revision),
            )
        conn.execute(
            """
            INSERT INTO recaps(meeting_id, revision, recap_path, draft_path, suggested_channel, status, updated_at)
            VALUES (?, ?, ?, ?, ?, 'pending_review', ?)
            ON CONFLICT(meeting_id) DO UPDATE SET
                revision = excluded.revision,
                recap_path = excluded.recap_path,
                draft_path = excluded.draft_path,
                suggested_channel = excluded.suggested_channel,
                updated_at = excluded.updated_at
            """,
            (meeting_id, revision, str(recap_path), str(draft_path), suggested_channel, done_at),
        )
    return 0


def drain_queued_jobs(
    conn: sqlite3.Connection, state_dir: Path, agent_cmd: list[str], recalld_bin: str, *, scoped: bool = False
) -> None:
    """Coalesces multiple queued revisions for the same meeting and runs only the newest."""
    rows = conn.execute(
        "SELECT meeting_id, max(revision) AS rev FROM jobs WHERE status='queued' GROUP BY meeting_id ORDER BY meeting_id"
    ).fetchall()
    for row in rows:
        meeting_id = int(row["meeting_id"])
        latest_rev = int(row["rev"])
        with conn:
            conn.execute(
                """
                UPDATE jobs SET status='skipped', reason='superseded by newer revision', updated_at=?
                WHERE meeting_id=? AND status='queued' AND revision < ?
                """,
                (int(time.time()), meeting_id, latest_rev),
            )
        job = conn.execute(
            "SELECT event_json FROM jobs WHERE meeting_id=? AND revision=?", (meeting_id, latest_rev)
        ).fetchone()
        if not job:
            continue
        event = json.loads(job["event_json"])
        run_agent_for_job(conn, state_dir, meeting_id, latest_rev, event, agent_cmd, recalld_bin, scoped=scoped)


def cmd_run(args: argparse.Namespace) -> int:
    state_dir = Path(args.state_dir).expanduser()
    with closing(open_state_db(state_dir)) as conn:
        return run_watch(args, state_dir, conn)


def run_watch(args: argparse.Namespace, state_dir: Path, conn: sqlite3.Connection) -> int:
    recalld_bin = args.recalld_bin or default_recalld_bin()
    agent_cmd = shlex.split(args.agent_cmd) if args.agent_cmd else None
    if args.agent_cmd and not agent_cmd:
        return 2
    filter_key = hashlib.sha256(
        json.dumps(
            {
                "apps": args.apps or "",
                "min_speech_ms": args.min_speech_ms,
                "allow_partial": args.allow_partial,
                "allow_interrupted": args.allow_interrupted,
                "agent": agent_cmd,
            },
            sort_keys=True,
        ).encode("utf-8")
    ).hexdigest()[:16]

    watch_cmd = [recalld_bin, "watch", "--events", "transcript_ready", "--json"]
    if args.apps:
        watch_cmd.extend(["--apps", args.apps])
    if args.min_speech_ms > 0:
        watch_cmd.extend(["--min-speech-ms", str(args.min_speech_ms)])

    saved = conn.execute("SELECT filter_key, checkpoint FROM feed_state WHERE id=1").fetchone()
    resume = saved is not None and saved["filter_key"] == filter_key
    if resume:
        watch_cmd.extend(["--after", saved["checkpoint"]])
    else:
        # Never deliver the previous listener's backlog to a different command or scope.
        with conn:
            conn.execute(
                "UPDATE jobs SET status='skipped', reason='listener changed', updated_at=? WHERE status='queued'",
                (int(time.time()),),
            )
        watch_cmd.extend(["--after", args.bootstrap])

    # Capture a durable starting cursor before the first event. Without it a restart
    # before the first job would skip meetings that finished while the agent was down.
    if watch_cmd[-1] == "now":
        snapshot = subprocess.run(
            [recalld_bin, "events", *watch_cmd[2:]], capture_output=True, text=True, check=False
        )
        if snapshot.returncode:
            return snapshot.returncode
        checkpoint = json.loads(snapshot.stdout)["checkpoint"]
        with conn:
            conn.execute(
                "INSERT OR REPLACE INTO feed_state(id, filter_key, checkpoint, updated_at) VALUES(1, ?, ?, ?)",
                (filter_key, checkpoint, int(time.time())),
            )
        watch_cmd[-1] = checkpoint
    if resume and agent_cmd:
        # A previous process may have committed a job just before it stopped.
        drain_queued_jobs(conn, state_dir, agent_cmd, recalld_bin, scoped=bool(args.apps))
    proc = subprocess.Popen(watch_cmd, stdout=subprocess.PIPE, text=True)
    assert proc.stdout is not None
    try:
        for line in proc.stdout:
            line = line.strip()
            if not line:
                continue
            event = json.loads(line)
            status, reason = ingest_event(
                conn,
                event,
                filter_key=filter_key,
                min_speech_ms=args.min_speech_ms,
                allow_partial=args.allow_partial,
                allow_interrupted=args.allow_interrupted,
            )
            print(
                f"[recalld-followup] meeting={event.get('meeting_id')} rev={event.get('revision')} -> {status} ({reason})",
                file=sys.stderr,
            )
            if agent_cmd and status == "queued":
                drain_queued_jobs(conn, state_dir, agent_cmd, recalld_bin, scoped=bool(args.apps))
    except KeyboardInterrupt:
        proc.terminate()
        proc.wait()
        return 0
    return proc.wait()


def cmd_explain(args: argparse.Namespace) -> int:
    with closing(open_state_db(Path(args.state_dir).expanduser())) as conn:
        rows = conn.execute(
            "SELECT meeting_id, revision, seq, status, reason, attempts, updated_at "
            "FROM jobs WHERE meeting_id=? ORDER BY revision ASC",
            (args.meeting_id,),
        ).fetchall()
    if not rows:
        print(f"No recorded events for meeting {args.meeting_id}.")
        return 0
    for row in rows:
        print(
            f"meeting={row['meeting_id']} rev={row['revision']} seq={row['seq']} "
            f"status={row['status']} attempts={row['attempts']} reason={row['reason']}"
        )
    return 0


def cmd_preview(args: argparse.Namespace) -> int:
    state_dir = Path(args.state_dir).expanduser()
    recap_path = state_dir / "followups" / str(args.meeting_id) / "recap.md"
    draft_path = state_dir / "followups" / str(args.meeting_id) / "draft.json"
    if recap_path.exists():
        print("=== PRIVATE RECAP ===")
        print(recap_path.read_text(encoding="utf-8"))
    if draft_path.exists():
        print("=== ATTENDEE DRAFT ===")
        print(draft_path.read_text(encoding="utf-8"))
    if not recap_path.exists() and not draft_path.exists():
        print(f"No recap or draft found for meeting {args.meeting_id} in {state_dir}.")
        return 1
    return 0


def cmd_retry(args: argparse.Namespace) -> int:
    state_dir = Path(args.state_dir).expanduser()
    recalld_bin = args.recalld_bin or default_recalld_bin()
    agent_cmd = shlex.split(args.agent_cmd)
    if not agent_cmd:
        return 2
    out = subprocess.check_output(
        [recalld_bin, "watch", "--meeting", str(args.meeting_id), "--json"], text=True
    ).strip()
    event = json.loads(out)
    if event.get("synthetic") is not True or event.get("meeting_id") != args.meeting_id:
        return 1
    with closing(open_state_db(state_dir)) as conn:
        return run_agent_for_job(
            conn, state_dir, int(event["meeting_id"]), int(event["revision"]), event, agent_cmd, recalld_bin
        )


def cmd_lint_draft(args: argparse.Namespace) -> int:
    draft = json.loads(Path(args.draft_path).read_text(encoding="utf-8"))
    allowed = (
        {e.strip().lower() for e in args.allowed_emails.split(",") if e.strip()}
        if args.allowed_emails
        else None
    )
    errors = lint_attendee_draft(draft, allowed_emails=allowed)
    if errors:
        for err in errors:
            print(f"LINT ERROR: {err}", file=sys.stderr)
        return 1
    print("OK")
    return 0


def cmd_print_launchd(args: argparse.Namespace) -> int:
    script_path = Path(__file__).resolve()
    state_dir = Path(args.state_dir).expanduser()
    program_args = [
        sys.executable,
        str(script_path),
        "--state-dir",
        str(state_dir),
    ]
    if args.recalld_bin:
        program_args.extend(["--recalld-bin", args.recalld_bin])
    program_args.extend(
        [
            "run",
            "--min-speech-ms",
            str(args.min_speech_ms),
        ]
    )
    if args.apps:
        program_args.extend(["--apps", args.apps])
    if args.agent_cmd:
        program_args.extend(["--agent-cmd", args.agent_cmd])

    log_dir = state_dir / "logs"
    plist = {
        "Label": args.label,
        "ProgramArguments": program_args,
        "RunAtLoad": True,
        "KeepAlive": True,
        "StandardOutPath": str(log_dir / "stdout.log"),
        "StandardErrorPath": str(log_dir / "stderr.log"),
    }
    print(plistlib.dumps(plist).decode("utf-8"), end="")
    return 0


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description="Generic local meeting follow-up runner for Recalld")
    parser.add_argument("--state-dir", default=str(DEFAULT_STATE_DIR))
    parser.add_argument("--recalld-bin", default=None)
    sub = parser.add_subparsers(dest="cmd", required=True)

    p_run = sub.add_parser("run", help="Watch Recalld meeting events and invoke an agent command")
    p_run.add_argument("--agent-cmd", default=None, help="Command to run for each eligible meeting")
    p_run.add_argument("--apps", default=None, help="Comma-separated bundle IDs (e.g. us.zoom.xos)")
    p_run.add_argument("--min-speech-ms", type=int, default=30_000)
    p_run.add_argument("--bootstrap", choices=["now", "beginning"], default="now")
    p_run.add_argument("--allow-partial", action="store_true")
    p_run.add_argument("--allow-interrupted", action="store_true")
    p_run.set_defaults(func=cmd_run)

    p_explain = sub.add_parser("explain", help="Show why a meeting was processed, skipped, or failed")
    p_explain.add_argument("meeting_id", type=int)
    p_explain.set_defaults(func=cmd_explain)

    p_preview = sub.add_parser("preview", help="Print private recap and attendee draft for a meeting")
    p_preview.add_argument("meeting_id", type=int)
    p_preview.set_defaults(func=cmd_preview)

    p_retry = sub.add_parser("retry", help="Re-run the agent command for a historical meeting")
    p_retry.add_argument("meeting_id", type=int)
    p_retry.add_argument("--agent-cmd", required=True)
    p_retry.set_defaults(func=cmd_retry)

    p_lint = sub.add_parser("lint-draft", help="Deterministically lint an attendee draft JSON file")
    p_lint.add_argument("draft_path")
    p_lint.add_argument("--allowed-emails", default=None)
    p_lint.set_defaults(func=cmd_lint_draft)

    p_plist = sub.add_parser("print-launchd", help="Print a LaunchAgent plist for background watching")
    p_plist.add_argument("--label", default="com.recalld.meeting-followup")
    p_plist.add_argument("--agent-cmd", required=True)
    p_plist.add_argument("--apps", default=None)
    p_plist.add_argument("--min-speech-ms", type=int, default=30_000)
    p_plist.set_defaults(func=cmd_print_launchd)

    args = parser.parse_args(argv)
    return int(args.func(args))


if __name__ == "__main__":
    os.umask(0o077)
    raise SystemExit(main())
