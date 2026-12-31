# Meeting Notifications & Automations

Recalld runs offline. Use the local CLI or MCP feed to learn that a call ended or a transcript is ready. **Installing Recalld does not start a follow-up job.** The optional Python runner launches the command you choose. That command can access meeting content.

**Privacy** — If you choose the Claude Code example, your configured Claude provider receives the transcript, speaker labels, and timing. A separate Slack option sends the prepared recap and action items to the DM you configure, including the names and times in a speaker review if you enable one. For a fully local workflow, use the event feed alone or supply your own offline command.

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
  If a client blocks local links, paste the URL into Recalld search and press Return. The player stays paused. A time link keeps the exact offset from meeting start. Use `?t=<offset_ms>&chunk=<chunk_id>` to highlight a particular turn when two tracks overlap. The selected turn must contain that time. Missing or inconsistent segments show an error and leave the previous position intact.

### Check a speaker

Click a remote speaker label. Suggestions appear separately from **Seen in call**, **Invited only** and **Known voices**. A calendar invite or a roster entry alone never confirms who spoke.

- Choose **This segment** and **Play segment** to hear the selected turn. Confirming a correction changes only that turn, invalidates the brief and publishes a new transcript revision. Recalld discards the split group’s cached voice sample for this meeting. A later full analysis can recompute the label.
- Choose **All with label** and **Play sample** to hear a longer example. Use this scope only if every turn belongs to the same speaker. Uncheck **Remember voice locally for future calls** to keep the correction within this meeting.

Recalld checks for a speaker change before suggesting a name for the selected turn. It defaults to a single segment when a label may contain multiple voices. Consult the [Zoom speaker guide](ZOOM_SPEAKER_CUES.md) for examples, limits and the local `speaker-cues` command.

## 2. Use the included companions

Homebrew, DMG and ZIP installs include the scripts in the app. For a source checkout, set `scripts="$PWD/examples/meeting-followup"` instead. Use Python 3.9 or later. No Python packages are required.

```bash
scripts="/Applications/Recalld.app/Contents/Resources/meeting-followup"
runner="$scripts/recalld-followup.py"
python3 "$runner" --help
```

For a custom agent, run `python3 "$runner" run --agent-cmd /absolute/path/to/your-agent`. The command receives one event on standard input. It can use `RECALLD_BIN`, `RECALLD_MEETING_ID`, `RECALLD_REVISION`, `RECALLD_RECAP_PATH`, and `RECALLD_DRAFT_PATH`. Use `--apps us.zoom.xos` to restrict the listener. By default it waits for at least 30 seconds of **speech** and skips partial or interrupted calls.

### Optional Claude Code recap

First sign in to Claude Code. The command below sends the chosen meeting to your configured Claude provider and saves a private preview. Replace 57 with a completed meeting ID from `recalld meetings --limit 1 --json`.

```bash
python_bin="$(command -v python3)"
claude_bin="$(command -v claude)"
agent="'$python_bin' '$scripts/recalld-recap.py' --claude '$claude_bin'"
python3 "$runner" retry 57 --agent-cmd "$agent"
python3 "$runner" preview 57
```

The included adapter never sends a historical replay to Slack. A custom command can have its own side effects. The event key for a replay is positive even for older meetings with `transcript_revision=0`. Only use `--if-revision` for positive stored revisions. The adapter requires two identical, complete reads for legacy meetings.

### Optional speaker review

To include a **Speakers** section above your private recap, extend the command from the previous example. Preview it on one completed meeting first.

```bash
agent="$agent --speaker-review"
python3 "$runner" retry 57 --agent-cmd "$agent"
python3 "$runner" preview 57
```

The example checks the in-call roster and transcript revision. For numbered remote speakers on a completed Zoom call, it asks the local [speaker cue reader](ZOOM_SPEAKER_CUES.md) to check captured Zoom highlights. Fully named transcripts skip the image scan. The example skips speaker review for listeners using `--apps`, interrupted or partial calls, and legacy transcripts without a revision.

A **likely** match requires a complete sample scan and the same name in at least two distinct turns at least five seconds apart, with no conflicting name for the label. Mixed or partial evidence can point to a specific timestamp for review. A name listed as seen in the call establishes presence only. A person can be visible throughout a call without speaking.

The adapter adds this note locally after summarization. It never uses visual guesses to assign tasks, teach a voice, or edit the transcript. Enabling `--self-dm` includes the note in delivery through Claude Code and Slack. Leave that option off to keep the added review in the local file.

### Optional Slack delivery

Use the official Slack plugin in Claude Code and confirm it is connected to your workspace. Open **your own conversation** in Slack. Verify the workspace, the member marked “you”, and the DM ID before enabling delivery. Set `self_dm` to its workspace URL ending at the DM ID, with no message timestamp. The adapter can validate the URL format and the returned receipt. It cannot establish who owns a DM from its ID. Never use someone else's DM or a group conversation.

```bash
# Replace both example values with your verified self-DM details.
self_dm="https://your-workspace.slack.com/archives/D1234567890"
agent="$agent --self-dm $self_dm"
python3 "$runner" run --agent-cmd "$agent"
```

Run the foreground listener once and end it with Control-C before using a login agent. Omit the `--self-dm` option for private local output only. The adapter uses a Claude Code permission hook to supply the configured DM and prepared text. Only the specific Slack send tool can receive that approval. A successful delivery requires a matching tool result, workspace, DM, timestamp and permalink. A new transcript revision updates the local recap without sending a second message.

### Start the listener at login

Use the `agent` variable from the chosen example above. Use absolute paths because the login environment can differ from your shell. This example assumes the default state directory. If you already run a listener, update that one instead of loading a second copy.

```bash
state="$HOME/.local/state/recalld-followup"
plist="$HOME/Library/LaunchAgents/com.recalld.meeting-followup.plist"
mkdir -p "$HOME/Library/LaunchAgents" "$state/logs"
chmod 700 "$state" "$state/logs"
python3 "$runner" --recalld-bin "$(command -v recalld)" print-launchd --agent-cmd "$agent" > "$plist"
plutil -lint "$plist"
launchctl bootstrap "gui/$(id -u)" "$plist"
```

Use `launchctl bootout "gui/$(id -u)" "$plist"` to stop the example for the current login. To keep it off on future logins, move the plist out of `~/Library/LaunchAgents`.

### Check a delivery

- `python3 "$runner" explain 57` shows the job state. A completed command alone does not prove delivery.
- `python3 "$runner" preview 57` displays the private output in your terminal. Treat it as meeting content.
- The runner stores the checkpoint and job status under `~/.local/state/recalld-followup`. The adapter writes `followups/57/recap.md` locally. An opted-in, confirmed DM also has a `slack.json` receipt there. Keep the state private and reuse the same directory across restarts.
- A `slack.attempt` marker without a receipt means the result is uncertain. Check the self-DM before taking any further action. The adapter will not automatically retry a possibly delivered message.
- Changing the app filter, speech threshold, or agent command starts a new listener scope. The previous backlog is not sent to a new command.

## 3. Recommended Security Boundary (Prompt-Injection Hygiene)

Meeting transcripts are **untrusted input** (`untrusted_evidence: true`): someone on a call could speak instructions aimed at an agent. Always separate:

1. **Stage 1 (Unattended extraction):** Give the background agent **read-only Recalld tools + one local output directory ONLY** — no mail send, no Slack post, no shell, no web access. Write `recap.md` (private) and `draft.json` (attendee copy) independently from spoken evidence, then run `recalld-followup.py lint-draft` to deterministically reject `recalld://` links, local paths, or unverified emails.
2. **Stage 2 (Human-approved delivery):** Deliver the private recap to yourself, review the attendee draft, recipients, and suggested channel, and only send through your authorized mail/chat tools after explicit confirmation. Later transcript revisions should update your private recap in place and **never** auto-resend an external follow-up.
