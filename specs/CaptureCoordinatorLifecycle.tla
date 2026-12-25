---------------------- MODULE CaptureCoordinatorLifecycle -------------------
EXTENDS Checks
VARIABLE s

\* One display, one lifecycle gate. Count gap starts and ends modulo two
\* independently of the number of open all-pipeline rows.
Reasons == {"user_paused", "locked", "sleep", "low_disk", "thermal_critical", "low_battery"}
Reason(x) ==
    IF ~x.requested THEN "user_paused" ELSE
    IF x.locked THEN "locked" ELSE
    IF x.sleeping \/ x.displayAsleep THEN "sleep" ELSE
    IF x.lowDisk THEN "low_disk" ELSE
    IF x.thermalCritical THEN "thermal_critical" ELSE
    IF x.lowBattery THEN "low_battery" ELSE "none"
Normal(x) == x.ready /\ Reason(x) = "none"
Initial ==
    [event |-> "Init", ready |-> FALSE, requested |-> FALSE, locked |-> FALSE,
     sleeping |-> FALSE, displayAsleep |-> FALSE, lowDisk |-> FALSE,
     thermalCritical |-> FALSE, lowBattery |-> FALSE, encoderAvailable |-> TRUE,
     running |-> FALSE, audio |-> FALSE, open |-> 0, gap |-> "none", gaps |-> 0,
     opened |-> 0, closed |-> 0]
Init ==
    \E n \in 0..1, r \in Reasons \cup {"none"} :
        LET count == IF r = "none" THEN 0 ELSE 1 IN
        s = [Initial EXCEPT !.open = n, !.gap = r, !.gaps = count, !.opened = count]

Close(x) ==
    IF x.gap = "none" THEN x ELSE
        [x EXCEPT !.gap = "none", !.gaps = @ - 1, !.closed = (@ + 1) % 2]
Pair(x, r) ==
    IF x.gap = r THEN x ELSE IF r = "none" THEN Close(x) ELSE
        [Close(x) EXCEPT !.gap = r, !.gaps = @ + 1, !.opened = (@ + 1) % 2]
Evaluate(x, run) ==
    [Pair(x, Reason(x)) EXCEPT !.running = run, !.audio = run,
                              !.open = IF run THEN @ ELSE 0]

\* Reconcile abandoned chunks and end all inherited gaps before admitting
\* a producer. An unclean shutdown can leave both kinds of durable row.
Prepare ==
    /\ ~s.ready
    /\ s' = Evaluate([Close(s) EXCEPT !.event = "Prepare", !.ready = TRUE, !.open = 0], FALSE)
Crash ==
    /\ s.ready
    /\ s' = [Initial EXCEPT !.event = "Crash", !.open = s.open, !.gap = s.gap,
                            !.gaps = s.gaps, !.opened = s.opened, !.closed = s.closed]
Stop ==
    /\ s.ready
    /\ s' = [Initial EXCEPT !.event = "Stop", !.opened = s.opened, !.closed = Close(s).closed,
                            !.encoderAvailable = s.encoderAvailable]

Events == [requested |-> <<"Pause", "Start">>, locked |-> <<"Unlock", "Lock">>,
           sleeping |-> <<"Wake", "Sleep">>, displayAsleep |-> <<"DisplayWake", "DisplaySleep">>,
           lowDisk |-> <<"DiskOK", "LowDisk">>, thermalCritical |-> <<"Cooled", "Critical">>,
           lowBattery |-> <<"Charged", "LowBattery">>]
Change ==
    /\ s.ready
    /\ \E field \in DOMAIN Events :
        LET x == [s EXCEPT ![field] = ~@, !.event = Events[field][IF s[field] THEN 1 ELSE 2]]
        IN  \/ s' = Evaluate(x, Normal(x))
            \* Boundaries between stopping and async startup are observable.
            \/ /\ Normal(x) /\ ~s.running
               /\ s' = Evaluate(x, FALSE)
Resume ==
    /\ Normal(s) /\ ~s.running
    /\ s' = Evaluate([s EXCEPT !.event = "Resume"], TRUE)
Heartbeat ==
    /\ s.ready
    /\ s' = Evaluate([s EXCEPT !.event = "Heartbeat"], Normal(s))
OpenMovie ==
    /\ s.running /\ s.encoderAvailable /\ s.open = 0
    /\ s' = [s EXCEPT !.event = "OpenMovie", !.open = @ + 1]
Seal ==
    /\ s.running /\ s.open > 0
    /\ s' = [s EXCEPT !.event = "Seal", !.open = @ - 1]
Fallback ==
    /\ s.running /\ s.encoderAvailable
    /\ s' = [s EXCEPT !.event = "Fallback", !.encoderAvailable = FALSE, !.open = 0]
RetryEncoder ==
    /\ s.running /\ ~s.encoderAvailable
    /\ s' = [s EXCEPT !.event = "RetryEncoder", !.encoderAvailable = TRUE]

Next == Prepare \/ Crash \/ Stop \/ Change \/ Resume \/ Heartbeat
        \/ OpenMovie \/ Seal \/ Fallback \/ RetryEncoder
Spec == Init /\ [][Next]_s /\ WF_s(Prepare) /\ WF_s(Resume)
Progress ==
    /\ (Normal(s) /\ ~s.running) ~> (s.running \/ ~Normal(s))
    /\ (~s.ready /\ s.open = 1) ~> (s.ready /\ s.open = 0)

OneChunk(x) ==
    /\ x.open \in 0..1
    /\ (x.ready /\ x.open > 0) => (x.running /\ x.encoderAvailable)
SourcesStopped(x) ==
    /\ x.audio = x.running
    /\ (x.running \/ x.audio) =>
        (x.ready /\ x.requested /\ ~x.locked /\ ~x.sleeping /\ ~x.displayAsleep
         /\ ~x.lowDisk /\ ~x.thermalCritical /\ ~x.lowBattery)
GapsPaired(x) ==
    /\ x.opened \in 0..1 /\ x.closed \in 0..1
    /\ x.opened = (x.closed + x.gaps) % 2
    /\ x.gaps = (IF x.gap = "none" THEN 0 ELSE 1)
    /\ x.ready => x.gap = Reason(x)
Safety == OneChunk(s) /\ SourcesStopped(s) /\ GapsPaired(s)

ASSUME
    /\ Rejects(OneChunk, [Initial EXCEPT !.open = 2], "duplicate chunk")
    /\ Rejects(SourcesStopped, [Initial EXCEPT !.running = TRUE, !.audio = TRUE], "live while paused")
    /\ Rejects(GapsPaired, [Initial EXCEPT !.gaps = 2, !.gap = "sleep"], "duplicate gap")
    /\ Rejects(GapsPaired, [Initial EXCEPT !.opened = 1], "missing end")

Coverage ==
    /\ Witness(s.event)
    /\ (s.ready => Witness(s.gap))
    /\ (s.event = "Crash" /\ s.open = 1 => Witness("abandoned"))
    /\ (s.event = "Fallback" /\ s.running /\ s.open = 0 => Witness("still"))
    /\ (s.event = "Prepare" /\ s.closed = 1 => Witness("closed inherited gap"))
    /\ (s.event = "Resume" /\ s.running => Witness("resumed"))
Covered ==
    RequireCoverage(Reasons \cup {Events[f][i] : f \in DOMAIN Events, i \in 1..2} \cup
        {"Prepare", "Crash", "Stop", "Resume", "Heartbeat", "OpenMovie", "Seal", "Fallback",
         "RetryEncoder", "abandoned", "still", "closed inherited gap", "resumed"})
=============================================================================
