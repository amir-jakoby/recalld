----------------------- MODULE MeetingGraceAndIndexing ----------------------
EXTENDS Checks
VARIABLE s

\* Models MeetingRecorder's two-phase async grace-window observation alongside
\* CaptureCoordinator's call-window poller and ArchiveIndexer's OCR/ASR gates
\* (including indexWhilePaused, autoTranscribeDuringCalls, and one-shot Index Now).
Bundles == {"zoom", "teams"}
InLiveCall(x) == x.meeting # "none" \/ x.extCall
CanIndex(x) == ~x.guardBlocked /\ (x.active \/ x.indexWhilePaused)

Reconcile(x) ==
    LET pic == CanIndex(x) /\ ~InLiveCall(x)
        aud == CanIndex(x) /\ (~InLiveCall(x) \/ x.autoTranscribe)
        poller == IF x.active /\ x.meeting \in Bundles THEN x.meeting ELSE "off"
    IN  [x EXCEPT !.picEnabled = pic, !.audEnabled = aud, !.callPoller = poller]

Initial ==
    [event |-> "Init", active |-> FALSE, guardBlocked |-> FALSE, extCall |-> FALSE,
     indexWhilePaused |-> FALSE, autoTranscribe |-> TRUE, manual |-> FALSE,
     signal |-> "idle", meeting |-> "none", meetingGen |-> 0,
     grace |-> "idle", graceGen |-> 0, callPoller |-> "off",
     picEnabled |-> FALSE, audEnabled |-> FALSE, forceAud |-> FALSE,
     pendingAud |-> 0, audRunning |-> FALSE, picRunning |-> FALSE]

Init == s = Initial

StartCapture ==
    /\ ~s.active
    /\ s' = Reconcile([s EXCEPT !.event = "StartCapture", !.active = TRUE])

PauseCapture ==
    /\ s.active
    /\ s' = Reconcile([s EXCEPT !.event = "PauseCapture", !.active = FALSE,
                                !.signal = "idle", !.manual = FALSE,
                                !.meeting = "none",
                                !.grace = IF @ = "armed" THEN "idle" ELSE @,
                                !.picRunning = FALSE])

ToggleGuard ==
    /\ s' = Reconcile([s EXCEPT !.event = IF s.guardBlocked THEN "ClearGuard" ELSE "SetGuard",
                                !.guardBlocked = ~@])

ToggleExtCall ==
    /\ s' = Reconcile([s EXCEPT !.event = IF s.extCall THEN "EndExtCall" ELSE "StartExtCall",
                                !.extCall = ~@])

ToggleIndexWhilePaused ==
    /\ s' = Reconcile([s EXCEPT !.event = "ToggleIndexWhilePaused", !.indexWhilePaused = ~@])

ToggleAutoTranscribe ==
    /\ s' = Reconcile([s EXCEPT !.event = "ToggleAutoTranscribe", !.autoTranscribe = ~@])

SetManual ==
    /\ s.active
    /\ LET next == ~s.manual
           newGen == IF next /\ s.meeting = "none" /\ s.meetingGen < 2 THEN s.meetingGen + 1 ELSE s.meetingGen
           nextMeeting ==
               IF next THEN (IF s.meeting = "none" THEN "manual" ELSE s.meeting)
               ELSE IF s.signal \in Bundles THEN s.signal ELSE "none"
       IN  s' = Reconcile([s EXCEPT !.event = IF next THEN "ManualOn" ELSE "ManualOff",
                                    !.manual = next, !.meeting = nextMeeting,
                                    !.meetingGen = newGen,
                                    !.grace = IF @ = "armed" THEN "idle" ELSE @])

DetectInput ==
    /\ s.active
    /\ \E b \in Bundles :
        LET keepSame == s.meeting = b \/ s.manual
            newGen == IF keepSame THEN s.meetingGen ELSE IF s.meetingGen < 2 THEN s.meetingGen + 1 ELSE s.meetingGen
            nextMeeting == IF s.manual /\ s.meeting # "none" THEN s.meeting ELSE b
        IN  s' = Reconcile([s EXCEPT !.event = "DetectInput", !.signal = b,
                                     !.meeting = nextMeeting, !.meetingGen = newGen,
                                     !.grace = IF @ = "armed" THEN "idle" ELSE @])

DetectIdle ==
    /\ s.active /\ s.signal # "idle"
    /\ LET nextGrace == IF ~s.manual /\ s.meeting # "none" THEN "armed" ELSE "idle"
       IN  s' = Reconcile([s EXCEPT !.event = "DetectIdle", !.signal = "idle",
                                    !.grace = nextGrace, !.graceGen = s.meetingGen])

\* Split async contextObserver.observe() into Begin/Finish so TLC explores actor reentrancy!
BeginGraceObserve ==
    /\ s.active /\ s.grace = "armed"
    /\ s' = [s EXCEPT !.event = "BeginGraceObserve", !.grace = "observing", !.graceGen = s.meetingGen]

FinishGraceObserve ==
    /\ s.grace = "observing"
    /\ \E open \in BOOLEAN :
        LET stillValid == s.active /\ ~s.manual /\ s.signal = "idle"
                          /\ s.meeting # "none" /\ s.graceGen = s.meetingGen
        IN  IF ~stillValid THEN
                \* Stale observation after interleaved input/manual/pause must be discarded.
                s' = [s EXCEPT !.event = "FinishGraceDiscard", !.grace = "idle"]
            ELSE IF open THEN
                s' = [s EXCEPT !.event = "FinishGraceRearm", !.grace = "armed"]
            ELSE
                s' = Reconcile([s EXCEPT !.event = "FinishGraceClose", !.grace = "idle",
                                         !.meeting = "none"])

ArriveAudio ==
    /\ s.pendingAud = 0
    /\ s' = [s EXCEPT !.event = "ArriveAudio", !.pendingAud = 1]

TriggerForceIndexNow ==
    /\ s.pendingAud = 1 /\ ~s.forceAud
    /\ s' = [s EXCEPT !.event = "ForceIndexNow", !.forceAud = TRUE]

StartPic ==
    /\ s.picEnabled /\ ~s.picRunning /\ ~s.audRunning /\ ~s.forceAud
    /\ s' = [s EXCEPT !.event = "StartPic", !.picRunning = TRUE]

FinishPic ==
    /\ s.picRunning
    /\ s' = [s EXCEPT !.event = "FinishPic", !.picRunning = FALSE]

StartAud ==
    /\ (s.audEnabled \/ s.forceAud) /\ s.pendingAud = 1 /\ ~s.audRunning /\ ~s.picRunning
    /\ s' = [s EXCEPT !.event = "StartAud", !.audRunning = TRUE]

FinishAud ==
    /\ s.audRunning
    /\ s' = [s EXCEPT !.event = "FinishAud", !.audRunning = FALSE,
                      !.pendingAud = 0, !.forceAud = FALSE]

Next ==
    StartCapture \/ PauseCapture \/ ToggleGuard \/ ToggleExtCall
    \/ ToggleIndexWhilePaused \/ ToggleAutoTranscribe \/ SetManual
    \/ DetectInput \/ DetectIdle \/ BeginGraceObserve \/ FinishGraceObserve
    \/ ArriveAudio \/ TriggerForceIndexNow
    \/ StartPic \/ FinishPic \/ StartAud \/ FinishAud

Spec == Init /\ [][Next]_s
        /\ WF_s(FinishGraceObserve) /\ WF_s(StartAud) /\ WF_s(FinishAud) /\ WF_s(FinishPic)

\* Safety invariants
NoOCRDuringCall(x) == x.picEnabled => (~InLiveCall(x) /\ ~x.guardBlocked)
AudioGateHonored(x) == x.audEnabled => (~x.guardBlocked /\ (x.active \/ x.indexWhilePaused)
                                        /\ (~InLiveCall(x) \/ x.autoTranscribe))
PollerBoundToLiveMeeting(x) ==
    /\ (~x.active => x.callPoller = "off")
    /\ (x.callPoller # "off" => (x.active /\ x.meeting = x.callPoller))
InferenceMutex(x) == ~(x.picRunning /\ x.audRunning)
GraceNeverKillsActive(x) ==
    (x.event = "FinishGraceClose") => (~x.manual /\ x.signal = "idle" /\ x.meeting = "none")

Safety ==
    /\ NoOCRDuringCall(s)
    /\ AudioGateHonored(s)
    /\ PollerBoundToLiveMeeting(s)
    /\ InferenceMutex(s)
    /\ GraceNeverKillsActive(s)

Progress ==
    /\ (s.forceAud /\ s.pendingAud = 1) ~> (s.pendingAud = 0 /\ ~s.forceAud)
    /\ (s.grace = "observing") ~> (s.grace # "observing")

ASSUME
    /\ Rejects(NoOCRDuringCall, [Initial EXCEPT !.extCall = TRUE, !.picEnabled = TRUE], "ocr during extCall")
    /\ Rejects(AudioGateHonored, [Initial EXCEPT !.guardBlocked = TRUE, !.audEnabled = TRUE], "aud under guard")
    /\ Rejects(PollerBoundToLiveMeeting, [Initial EXCEPT !.active = FALSE, !.callPoller = "zoom"], "poller while paused")
    /\ Rejects(InferenceMutex, [Initial EXCEPT !.picRunning = TRUE, !.audRunning = TRUE], "dual inference")

Coverage ==
    /\ Witness(s.event)
    /\ (s.event = "FinishGraceDiscard" /\ s.meeting # "none" => Witness("reentrant_grace_discarded"))
    /\ (~s.active /\ s.audEnabled /\ s.indexWhilePaused => Witness("index_while_paused"))
    /\ (s.active /\ s.meeting # "none" /\ s.audEnabled /\ ~s.picEnabled => Witness("auto_transcribe_call"))
    /\ (~s.active /\ s.forceAud /\ s.audRunning => Witness("force_drain_while_paused"))

Covered ==
    RequireCoverage({
        "Init", "StartCapture", "PauseCapture", "SetGuard", "ClearGuard",
        "StartExtCall", "EndExtCall", "ToggleIndexWhilePaused", "ToggleAutoTranscribe",
        "ManualOn", "ManualOff", "DetectInput", "DetectIdle",
        "BeginGraceObserve", "FinishGraceDiscard", "FinishGraceRearm", "FinishGraceClose",
        "ArriveAudio", "ForceIndexNow", "StartPic", "FinishPic", "StartAud", "FinishAud",
        "reentrant_grace_discarded", "index_while_paused", "auto_transcribe_call",
        "force_drain_while_paused"
    })
=============================================================================