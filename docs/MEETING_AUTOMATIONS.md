# Meeting Notifications & Automations

Recalld stays **100% offline**: it records meetings, finishes bilingual EN/HE transcription and speaker cleanup, and emits tiny local lifecycle signals with zero transcript content. Any agent, script, or tool you choose (Claude, Codex, Antigravity, Obsidian, Slack, Superhuman, Notion, or a local model) can subscribe to those signals and run your own follow-up workflow.

## 1. The Offline Primitives Inside Recalld

### Three Durable Lifecycle Events (`meeting_events`)
| Event | Revision | When it fires |
|---|---:|---|
| `meeting_started` | `0` | Call opens in `recalld.db` |
| `meeting_ended` | `0` | Call actually closes (after the 20 s grace window and call-window check; screen locks/sleep within 10 min reopen the same meeting instead of splitting it) |
| `transcript_ready` | `1+` | All audio for the meeting finished ASR, bounded EN/HE repair, and available diarization, and the material transcript digest changed |

Payloads carry **IDs, timestamps, speech duration, quality, and a durable checkpoint — never titles, names, or transcript text**, so they are safe in `launchd` logs:

```json
{
  "seq": 1842,
  "event": "transcript_ready",
  "meeting_id": 57,
  "revision": 1,
  "at_iso": "2026-12-28T09:31:14.203Z",
  "duration_ms": 1834000,
  "speech_ms": 1254000,
  "chunk_count": 412,
  "quality": "complete",
  "interrupted": false,
  "meeting_url": "recalld://meeting/57",
  "checkpoint": "me1...."
}
```

### Zero-Poll CLI (`recalld events` & `recalld watch`)
`Recalld.app` updates `$RECALLD_HOME/meetings.signal` in place after every event commit, and `recalld watch` listens via kqueue (`DispatchSource`) with zero steady-state SQLite polling:

```bash
# List recent events and obtain a durable checkpoint (even when empty)
recalld events --events transcript_ready --min-speech-ms 30000 --json

# Stream future events as NDJSON (1 JSON object per line)
recalld watch --events transcript_ready --min-speech-ms 30000 --json

# Test any downstream hook immediately against an existing meeting (zero DB writes)
recalld watch --meeting 57 --json | ./my-followup-hook

# Wait for the next single event (great for background tasks inside an open agent)
recalld watch --events transcript_ready --once --timeout 2h --json
```

Exit codes for `events` / `watch`: `0` ok, `2` invalid argument, `3` expired/incompatible checkpoint (`CURSOR_EXPIRED`), `4` scope denied, `75` temporary DB unavailable, `124` watch timeout.

### Revision-Safe MCP Reads & Deep Links
- **`list_meeting_events`**: Audited, scoped MCP equivalent of `recalld events` returning `checkpoint`.
- **`get_meeting_transcript(meeting_id, if_revision=N)`**: Pins pagination to revision `N` (returning `REVISION_CHANGED` if a repair or speaker rename lands mid-read) and returns ready-made `moment_url` (`recalld://meeting/<id>?t=<offset_ms>`) on every utterance so agents never do timestamp math.
- **`get_meeting_brief(meeting_id)`**: Exposes structured `people` (`name`, `email`, `invited`, `in_call`) and `calendar_event_id` alongside `meeting_url`.
- **Deep links**: `recalld://meeting/<id>`, `recalld://meeting/<id>?t=<offset_ms>`, `recalld://meeting/<id>?chunk=<chunk_id>`, and `recalld://frame/<id>` jump straight into the HUD without autoplaying audio or starting capture (dev builds register `recalld-dev://`).

## 2. Pluggable Open-Source Companion Runner

[`examples/meeting-followup/recalld-followup.py`](../examples/meeting-followup/recalld-followup.py) is a zero-dependency Python 3 reference runner you can pair with any agent or delivery channel:

```bash
# 1. Test your agent script on a past meeting
python3 examples/meeting-followup/recalld-followup.py retry 57 --agent-cmd ./my-agent.sh

# 2. Run in the foreground
python3 examples/meeting-followup/recalld-followup.py run \
  --apps us.zoom.xos \
  --min-speech-ms 30000 \
  --agent-cmd ./my-agent.sh

# 3. Generate a macOS LaunchAgent plist for automatic wake-up after login
python3 examples/meeting-followup/recalld-followup.py print-launchd \
  --apps us.zoom.xos \
  --agent-cmd ./my-agent.sh > ~/Library/LaunchAgents/com.recalld.meeting-followup.plist
launchctl bootstrap "gui/$(id -u)" ~/Library/LaunchAgents/com.recalld.meeting-followup.plist
```

## 3. Recommended Security Boundary (Prompt-Injection Hygiene)

Meeting transcripts are **untrusted input** (`untrusted_evidence: true`): someone on a call could speak instructions aimed at an agent. Always separate:

1. **Stage 1 (Unattended extraction):** Give the background agent **read-only Recalld tools + one local output directory ONLY** — no mail send, no Slack post, no shell, no web access. Write `recap.md` (private) and `draft.json` (attendee copy) independently from spoken evidence, then run `recalld-followup.py lint-draft` to deterministically reject `recalld://` links, local paths, or unverified emails.
2. **Stage 2 (Human-approved delivery):** Deliver the private recap to yourself, review the attendee draft, recipients, and suggested channel, and only send through your authorized mail/chat tools after explicit confirmation. Later transcript revisions should update your private recap in place and **never** auto-resend an external follow-up.
