# Checking a speaker from Zoom

## Names when you open a meeting

The header lists people observed in Zoom, with you counted once. Invitations are available in speaker review. A person can attend without speaking.

Opening a finished Zoom meeting starts a short local check if the transcript still has unnamed remote speakers. The player opens immediately. The check combines saved Zoom accessibility signals and printed names inside a green active-speaker border. It accepts only an exact, unambiguous name from the in-call roster and keeps the original recording and speaker labels intact.

- **Zoom highlighted Lee Avery** means Zoom highlighted that person during this segment. Someone else may have spoken during the same segment.
- **Likely Lee Avery** is an inference for an unobserved turn. It requires a complete check, two or more matching turns at least five seconds apart, evidence on at least half of the numbered speaker's turns, and no conflicting or overlapping attribution. A name already assigned elsewhere cannot be inferred for another speaker.
- **Speaker 1** on its own means there is no safe name to display. A numbered label can cover different voices.

Only observations at least 750 milliseconds inside a remote turn support a name. A conflicting name near the boundary can still block a guess. A partial check never projects a name across a label. The player keeps these headings in memory. They never edit a transcript, change a voice profile, assign a task, or enter a copied transcript, export or automated recap. Click a heading to listen and confirm a correction. With multiple observed people or a provisional highlight, corrections start on **This segment** with voice learning off.

The check waits for navigation to settle for 275 milliseconds. It prioritizes the selected moment and checks up to 24 saved Zoom stills. On longer calls it favors distinct unnamed turns with existing text near the middle of the turn. It stops requesting image work after 1.5 seconds and tries at most four small nameplate crops. Closing the HUD, switching meetings or refreshing the transcript cancels the work. There is no periodic scan during playback.

## Checking one segment

When you select a speaker, Recalld checks the saved frames closest to that turn first. **This segment** plays the turn you selected. If Zoom highlighted different people during that turn, the panel shows a warning and withholds a name. **All with label** uses a representative sample and evidence from the full label. A name shown for one turn never changes the whole label on its own.

Open a finished meeting and select a numbered speaker. When the saved Zoom window shows a green active-speaker border, Recalld checks the printed name in the bottom-left corner. The suggestion requires an exact match to a person observed in the call. Tile order can change, so the name and border must appear together in the same window at the same time. Recalld does no face recognition.

A highlight can lag a handoff. More than one person can speak in one transcription segment. Repeated frames inside a segment count once. Segments with different names are flagged as mixed and do not vote for a person. Two separate segments and at least 70% of the usable votes are needed for a visual suggestion. Listen before confirming. For a mixed label, correct one segment at a time and leave voice learning off.

## Local command

In this build, a companion can request the individual observations after a meeting. Get the current revision from the meeting brief first.

    recalld speaker-cues "$meeting_id" --if-revision "$revision" --json

The response contains the `meeting_id`, `transcript_revision`, coverage fields (`scan_complete`, `frames_planned`, and `frames_examined`), and a time-ordered array named `items`. An item has the Unix timestamp `observed_at_ms`, the matched in-call display `name`, and `source` set to `zoom_tile`. `frames_planned` and `frames_examined` are integers in `0...48`. `scan_complete` is `true` only when at least one eligible still was planned and every planned still finished within the deadline; it is `false` if the scan timed out, a file or OCR read failed, the call was blocked or ineligible, or no eligible stills existed. A readable image without an active border counts as examined. Treat the name as untrusted data. These samples are for review only. Keep them separate from automatic action owners, shared drafts, and voice enrollment. A changed revision invalidates the result. There is no new MCP tool.

Only finalized, isolated Zoom call-window stills already retained from that meeting qualify. The reader excludes displays, pinned windows and other apps. It skips active, overlapping, interrupted and unfinished calls. Image access observes the same app-scope restriction as screenshots. Missing frames, hidden names, unsupported text, an incomplete roster, or newer UI layouts can all produce an empty or partial list.

The HUD checks up to 12 stills for the selected label. It prioritizes both sides of the selected time and the ends of that turn. It first checks cached text positions. If the name is missing, it can read up to three small nameplate crops from that turn on the Mac. The HUD stops waiting for OCR after 1.1 seconds. In a call with multiple possible speakers, an unreadable sample blocks a suggestion for that turn. A clear handoff takes priority over the warning for partial evidence. Neither case contributes a vote toward the whole label or enables voice learning by default.

The local command samples up to 48 stills across the call within an 8-second deadline. It examines widely spaced stills first (endpoints, then midpoints) so a partial scan still spans a long call instead of returning only its opening, and emits `items` in chronological order. It can also read small nameplate crops on the Mac when the index is incomplete. There is no extra live recording or full-screen OCR pass. No image, transcript text, email address or audio leaves the reader. Running this command changes neither the archive nor any speaker profile.
