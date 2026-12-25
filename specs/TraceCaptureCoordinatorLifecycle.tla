------------------------ MODULE TraceCaptureCoordinatorLifecycle ------------------------
EXTENDS CaptureCoordinatorLifecycle, TraceData
VARIABLE i

\* Bind both states before invoking the model. An invalid transition has
\* no successor, so it deadlocks at the precise offending trace index.
TraceInit == /\ Len(Trace) > 1 /\ i = 1 /\ s = Trace[1] /\ Init
TraceNext ==
    IF i < Len(Trace)
    THEN /\ i' = i + 1 /\ s' = Trace[i'] /\ Next
    ELSE UNCHANGED <<i, s>>
Finished ==
    /\ Assert(TLCGet("distinct") = Len(Trace), "Incomplete trace")
    /\ Assert({"Prepare", "Start", "Sleep", "Lock", "DisplaySleep", "Critical", "LowBattery",
               "LowDisk", "Fallback", "Pause"} \subseteq {Trace[j].event : j \in DOMAIN Trace},
              "Missing lifecycle scenario")
    /\ Assert(Trace[Len(Trace)].event = "Stop", "Missing terminal observation")
=============================================================================
