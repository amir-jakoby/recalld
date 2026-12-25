------------------------ MODULE TraceMaintenanceJournal ------------------------
EXTENDS MaintenanceJournal, TraceData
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
    /\ Assert({"SIGKILL", "Torn", "ENOSPC", "PowerLoss", "LosePublish", "Resume", "Rollback",
               "Repair", "Purge", "Complete"} \subseteq {Trace[j].event : j \in DOMAIN Trace},
              "Missing maintenance scenario")
    /\ Assert(Trace[Len(Trace)].pending = {}, "Missing terminal observation")
=============================================================================
