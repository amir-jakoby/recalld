-------------------- MODULE TraceMeetingGraceAndIndexing --------------------
EXTENDS MeetingGraceAndIndexing, TraceData
VARIABLE i

TraceInit == /\ Len(Trace) > 1 /\ i = 1 /\ s = Trace[1] /\ Init
TraceNext ==
    IF i < Len(Trace)
    THEN /\ i' = i + 1 /\ s' = Trace[i'] /\ Next
    ELSE UNCHANGED <<i, s>>
Finished ==
    /\ Assert(TLCGet("distinct") = Len(Trace), "Incomplete trace")
    /\ Assert({"StartCapture", "DetectInput", "DetectIdle", "BeginGraceObserve",
               "FinishGraceDiscard", "FinishGraceClose", "ForceIndexNow", "FinishAud"}
               \subseteq {Trace[j].event : j \in DOMAIN Trace},
              "Missing meeting/grace/indexing scenario")
    /\ Assert(Trace[Len(Trace)].callPoller = "off", "Poller leaked at end")
=============================================================================