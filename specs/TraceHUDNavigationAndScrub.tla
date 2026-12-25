--------------------- MODULE TraceHUDNavigationAndScrub ---------------------
EXTENDS HUDNavigationAndScrub, TraceData
VARIABLE i

TraceInit == /\ Len(Trace) > 1 /\ i = 1 /\ s = Trace[1] /\ Init
TraceNext ==
    IF i < Len(Trace)
    THEN /\ i' = i + 1 /\ s' = Trace[i'] /\ Next
    ELSE UNCHANGED <<i, s>>
Finished ==
    /\ Assert(TLCGet("distinct") = Len(Trace), "Incomplete trace")
    /\ Assert({"ScrubTo", "SetSource", "BeginOpenMeeting", "FinishOpenMeeting",
               "DecodePreview", "DecodeFull", "Deactivate"}
               \subseteq {Trace[j].event : j \in DOMAIN Trace},
              "Missing HUD/scrub scenario")
=============================================================================