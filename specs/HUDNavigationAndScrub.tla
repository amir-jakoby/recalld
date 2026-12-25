----------------------- MODULE HUDNavigationAndScrub ------------------------
EXTENDS Checks
VARIABLE s

\* Models HUDViewModel + ScrubEngine: monotonic generation cancellation, fidelity
\* lattice (none < approximate < preview < exact), source-tab timepoint preservation,
\* in-flight meeting cancellation on .screen, live-ring prefetch teardown, and
\* mutual exclusion between screen playback and meeting audio playback.
Rank(f) == CASE f = "none" -> 0 [] f = "approximate" -> 1 [] f = "preview" -> 2 [] f = "exact" -> 3

Initial ==
    [event |-> "Init", tab |-> "all", playhead |-> "m1",
     gen |-> 1, navTicket |-> 1, frameTicket |-> 1, meetingTicket |-> 1,
     meetingInFlight |-> 0, decodeGen |-> 1, prefetchActive |-> TRUE,
     shownFrame |-> "none", shownGen |-> 0, fidelity |-> "none",
     meetingAttached |-> FALSE, playbackAttached |-> FALSE, screenPlaying |-> FALSE]

Init == s = Initial

ScrubTo ==
    /\ s.gen < 4
    /\ \E target \in {"m1", "m2"} :
        LET g == s.gen + 1
            live == target = "m2"
        IN  s' = [s EXCEPT !.event = "ScrubTo", !.playhead = target,
                           !.gen = g, !.navTicket = g, !.frameTicket = g,
                           !.decodeGen = IF live THEN 0 ELSE g,
                           !.prefetchActive = ~live,
                           !.shownFrame = IF live THEN target ELSE "none",
                           !.shownGen = IF live THEN g ELSE 0,
                           !.fidelity = IF live THEN "exact" ELSE "none"]

SetSource ==
    /\ s.gen < 4
    /\ \E next \in {"all", "screen", "meetings"} :
        /\ next # s.tab
        /\ LET g == s.gen + 1
               dropMeeting == next = "screen"
               startMeeting == next = "meetings" /\ s.playhead = "m1" /\ ~s.meetingAttached
           IN  s' = [s EXCEPT !.event = "SetSource", !.tab = next,
                              !.gen = g, !.navTicket = g,
                              !.meetingTicket = IF dropMeeting \/ startMeeting THEN g ELSE @,
                              !.meetingInFlight = IF dropMeeting THEN 0 ELSE IF startMeeting THEN g ELSE @,
                              !.meetingAttached = IF dropMeeting THEN FALSE ELSE @,
                              !.playbackAttached = IF dropMeeting THEN FALSE ELSE @]

BeginOpenMeeting ==
    /\ s.tab # "screen" /\ s.playhead = "m1" /\ ~s.meetingAttached /\ s.meetingInFlight = 0 /\ s.gen < 4
    /\ LET g == s.gen + 1
       IN  s' = [s EXCEPT !.event = "BeginOpenMeeting", !.gen = g,
                          !.meetingTicket = g, !.meetingInFlight = g]

FinishOpenMeeting ==
    /\ s.meetingInFlight > 0
    /\ IF s.meetingInFlight = s.meetingTicket /\ s.tab # "screen" THEN
           s' = [s EXCEPT !.event = "FinishOpenMeeting", !.meetingInFlight = 0,
                          !.meetingAttached = TRUE, !.playbackAttached = TRUE,
                          !.screenPlaying = FALSE]
       ELSE
           s' = [s EXCEPT !.event = "DropStaleMeeting", !.meetingInFlight = 0]

DecodeThumb ==
    /\ s.decodeGen > 0
    /\ IF s.decodeGen = s.frameTicket /\ Rank(s.fidelity) < Rank("approximate") THEN
           s' = [s EXCEPT !.event = "DecodeThumb", !.shownFrame = s.playhead,
                          !.shownGen = s.decodeGen, !.fidelity = "approximate"]
       ELSE
           s' = [s EXCEPT !.event = "IgnoreThumb", !.decodeGen = IF s.decodeGen # s.frameTicket THEN 0 ELSE @]

DecodePreview ==
    /\ s.decodeGen > 0
    /\ IF s.decodeGen = s.frameTicket /\ Rank(s.fidelity) < Rank("preview") THEN
           s' = [s EXCEPT !.event = "DecodePreview", !.shownFrame = s.playhead,
                          !.shownGen = s.decodeGen, !.fidelity = "preview"]
       ELSE
           s' = [s EXCEPT !.event = "IgnorePreview", !.decodeGen = IF s.decodeGen # s.frameTicket THEN 0 ELSE @]

DecodeFull ==
    /\ s.decodeGen > 0
    /\ IF s.decodeGen = s.frameTicket THEN
           s' = [s EXCEPT !.event = "DecodeFull", !.decodeGen = 0,
                          !.shownFrame = s.playhead, !.shownGen = s.frameTicket,
                          !.fidelity = "exact"]
       ELSE
           s' = [s EXCEPT !.event = "DropStaleDecode", !.decodeGen = 0]

DecodeFullFail ==
    /\ s.decodeGen > 0 /\ s.decodeGen = s.frameTicket
    /\ s' = [s EXCEPT !.event = "DecodeFullFail", !.decodeGen = 0,
                      !.fidelity = IF Rank(s.fidelity) >= Rank("preview") THEN s.fidelity ELSE "approximate"]

TogglePlay ==
    /\ IF s.playbackAttached THEN
           s' = [s EXCEPT !.event = "ToggleAudio", !.playbackAttached = FALSE]
       ELSE IF s.screenPlaying THEN
           s' = [s EXCEPT !.event = "StopScreenPlay", !.screenPlaying = FALSE]
       ELSE IF s.tab # "screen" /\ s.playhead = "m1" /\ s.meetingAttached THEN
           s' = [s EXCEPT !.event = "ToggleAudio", !.playbackAttached = TRUE]
       ELSE
           s' = [s EXCEPT !.event = "StartScreenPlay", !.screenPlaying = TRUE]

Deactivate ==
    /\ s.decodeGen > 0 \/ s.meetingInFlight > 0 \/ s.meetingAttached \/ s.screenPlaying \/ s.prefetchActive
    /\ s' = [s EXCEPT !.event = "Deactivate", !.decodeGen = 0, !.meetingInFlight = 0,
                      !.prefetchActive = FALSE, !.meetingAttached = FALSE,
                      !.playbackAttached = FALSE, !.screenPlaying = FALSE]

Next ==
    ScrubTo \/ SetSource \/ BeginOpenMeeting \/ FinishOpenMeeting
    \/ DecodeThumb \/ DecodePreview \/ DecodeFull \/ DecodeFullFail
    \/ TogglePlay \/ Deactivate

Spec == Init /\ [][Next]_s /\ WF_s(DecodeFull) /\ WF_s(FinishOpenMeeting)

NoStaleFrame(x) == x.shownFrame # "none" => (x.shownFrame = x.playhead /\ x.shownGen = x.frameTicket)
NoMeetingOnScreenTab(x) == x.tab = "screen" => (~x.meetingAttached /\ ~x.playbackAttached /\ x.meetingInFlight = 0)
LiveRingCancelsPrefetch(x) == (x.playhead = "m2" /\ x.fidelity = "exact") => ~x.prefetchActive
PlaybackExclusive(x) == ~(x.screenPlaying /\ x.playbackAttached)
Safety ==
    /\ NoStaleFrame(s)
    /\ NoMeetingOnScreenTab(s)
    /\ LiveRingCancelsPrefetch(s)
    /\ PlaybackExclusive(s)

FidelityNeverRegresses ==
    [][((s'.frameTicket = s.frameTicket) /\ (s'.shownFrame = s.shownFrame) /\ (s.shownFrame # "none"))
        => Rank(s'.fidelity) >= Rank(s.fidelity)]_s
SetSourcePreservesTimepoint ==
    [][(s'.event = "SetSource") => (s'.playhead = s.playhead)]_s

Progress ==
    /\ (s.decodeGen = s.frameTicket /\ s.decodeGen > 0) ~> (s.fidelity = "exact" \/ s.decodeGen # s.frameTicket)
    /\ (s.meetingInFlight > 0) ~> (s.meetingInFlight = 0)

ASSUME
    /\ Rejects(NoStaleFrame, [Initial EXCEPT !.shownFrame = "m2", !.shownGen = 1], "stale frame shown")
    /\ Rejects(NoMeetingOnScreenTab, [Initial EXCEPT !.tab = "screen", !.meetingAttached = TRUE], "meeting on screen tab")
    /\ Rejects(LiveRingCancelsPrefetch, [Initial EXCEPT !.playhead = "m2", !.fidelity = "exact", !.prefetchActive = TRUE], "live prefetch leak")
    /\ Rejects(PlaybackExclusive, [Initial EXCEPT !.screenPlaying = TRUE, !.playbackAttached = TRUE], "dual playback")

Coverage ==
    /\ Witness(s.event)
    /\ (s.event = "IgnoreThumb" /\ s.fidelity = "preview" => Witness("preview_beats_thumb"))
    /\ (s.event = "DecodeFullFail" /\ s.fidelity = "preview" => Witness("preview_kept_on_fail"))

Covered ==
    RequireCoverage({
        "Init", "ScrubTo", "SetSource", "BeginOpenMeeting", "FinishOpenMeeting",
        "DecodeThumb", "DecodePreview", "DecodeFull", "DecodeFullFail",
        "ToggleAudio", "StartScreenPlay", "StopScreenPlay", "Deactivate",
        "preview_beats_thumb", "preview_kept_on_fail"
    })
=============================================================================