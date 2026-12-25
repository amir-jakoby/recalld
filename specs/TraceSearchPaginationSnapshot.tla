-------------------- MODULE TraceSearchPaginationSnapshot -------------------
EXTENDS SearchPaginationSnapshot, TraceData
VARIABLE i

TraceInit == /\ Len(Trace) > 1 /\ i = 1 /\ s = Trace[1] /\ Init
TraceNext ==
    IF i < Len(Trace)
    THEN /\ i' = i + 1 /\ s' = Trace[i'] /\ Next
    ELSE UNCHANGED <<i, s>>
Finished ==
    /\ Assert(TLCGet("distinct") = Len(Trace), "Incomplete trace")
    /\ Assert({"OpenPage", "FetchPartial", "FetchSplitResume", "PublishLateOCR", "FetchDone"}
               \subseteq {Trace[j].event : j \in DOMAIN Trace},
              "Missing pagination scenario")
=============================================================================