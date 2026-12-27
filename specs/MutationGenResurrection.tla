---------------------- MODULE MutationGenResurrection -----------------------
EXTENDS Checks
VARIABLE s

\* Two frame IDs (victim 1, survivor 2) and one intersecting audio segment
\* (3, replaced by fresh slice 4). ArchiveIndexer, get_screenshot and
\* clipboard reads retain their mutation_gen across asynchronous work.
Writers == {"OCR", "ASR", "Diarization", "Neural"}
Readers == {"Screenshot", "Clipboard"}
Lanes == Writers \cup Readers
Empty == [state |-> "idle", id |-> 0, readGen |-> 0, endGen |-> 0]
Initial == [gen |-> 0, frames |-> {1, 2}, audio |-> 3, jobs |-> [w \in Lanes |-> Empty]]
Init == s = Initial
Targets(x, w) == IF w \in {"ASR", "Diarization"} THEN {x.audio} ELSE x.frames

Begin(w) ==
    /\ s.jobs[w].state \in {"idle", "discarded"}
    /\ \E id \in Targets(s, w) :
        s' = [s EXCEPT !.jobs[w] = [state |-> "reading", id |-> id, readGen |-> s.gen, endGen |-> 0]]
Decode ==
    /\ s.jobs["Screenshot"].state = "reading"
    /\ s' = [s EXCEPT !.jobs["Screenshot"].state = "decoded"]
Ready(w) == s.jobs[w].state = (IF w = "Screenshot" THEN "decoded" ELSE "reading")
Current(w) == s.jobs[w].readGen = s.gen /\ s.jobs[w].id \in Targets(s, w)
Finish(w, result) ==
    s' = [s EXCEPT !.jobs[w].state = result, !.jobs[w].endGen = s.gen]
Publish(w) == w \in Writers /\ Ready(w) /\ Current(w) /\ Finish(w, "published")
Disclose(w) == w \in Readers /\ Ready(w) /\ Current(w) /\ Finish(w, "disclosed")
MediaFailure ==
    /\ Ready("OCR") /\ Current("OCR")
    /\ Finish("OCR", "failed")
Discard(w) == Ready(w) /\ ~Current(w) /\ Finish(w, "discarded")

\* Already disclosed bytes are outside the deletion boundary. Clear old
\* disclosures and deleted outputs. Keep legitimate survivor status and
\* outstanding reads, even a screenshot decoded just before the commit.
AfterForget(j) ==
    IF j.state \in {"reading", "decoded"} \/ (j.state \in {"published", "failed"} /\ j.id = 2)
    THEN j ELSE Empty
ForgetRange ==
    /\ s.gen = 0
    /\ s' = [s EXCEPT !.gen = @ + 1, !.frames = @ \ {1}, !.audio = 4,
                      !.jobs = [w \in Lanes |-> AfterForget(s.jobs[w])]]

Run(w) == Begin(w) \/ Publish(w) \/ Disclose(w) \/ Discard(w)
Done == s.gen = 1 /\ \A w \in Lanes : s.jobs[w].state \in {"published", "failed", "disclosed"}
Next == ForgetRange \/ Decode \/ MediaFailure \/ (\E w \in Lanes : Run(w))
        \/ (Done /\ UNCHANGED s)
Spec == Init /\ [][Next]_s /\ WF_s(Next)
Drains == <>Done

FreshIDs(x) ==
    /\ x.gen \in 0..1
    /\ x.frames = (IF x.gen = 0 THEN {1, 2} ELSE {2})
    /\ x.audio = (IF x.gen = 0 THEN 3 ELSE 4)
NoResurrection(x) ==
    \A w \in Writers :
        LET j == x.jobs[w] IN j.state = "published" =>
            (j.id \in Targets(x, w) /\ j.readGen = j.endGen)
NoStaleFailure(x) ==
    LET j == x.jobs["OCR"] IN j.state = "failed" =>
        (j.id \in x.frames /\ j.readGen = j.endGen)
NoDisclosure(x) ==
    \A w \in Readers :
        LET j == x.jobs[w] IN j.state = "disclosed" =>
            (j.id \in x.frames /\ j.readGen = x.gen /\ j.endGen = x.gen)
Safety == FreshIDs(s) /\ NoResurrection(s) /\ NoStaleFailure(s) /\ NoDisclosure(s)

ASSUME LET a == [Initial EXCEPT !.frames = {2}, !.audio = 4, !.gen = 1]
           stale == [state |-> "published", id |-> 2, readGen |-> 0, endGen |-> 1]
       IN  /\ Rejects(FreshIDs, [a EXCEPT !.audio = 3], "reused audio")
           /\ Rejects(NoResurrection, [a EXCEPT !.jobs["OCR"] = stale], "late OCR")
           /\ Rejects(NoResurrection, [a EXCEPT !.jobs["ASR"] = [stale EXCEPT !.id = 3]], "old ASR")
           /\ Rejects(NoResurrection, [a EXCEPT !.jobs["Neural"] = stale], "late Neural")
           /\ Rejects(NoStaleFailure,
                       [a EXCEPT !.jobs["OCR"] = [stale EXCEPT !.state = "failed"]], "stale failure")
           /\ \A w \in Readers :
                Rejects(NoDisclosure,
                        [a EXCEPT !.jobs[w] = [stale EXCEPT !.state = "disclosed"]], w)

Key(w, status) == ToString(<<w, status>>)
Coverage ==
    /\ \A w \in Lanes : Witness(Key(w, s.jobs[w].state))
    /\ (s.gen = 1 /\ s.jobs["ASR"].state = "published" => Witness("fresh ASR"))
    /\ (s.gen = 1 /\ s.jobs["OCR"].id = 2 /\ s.jobs["OCR"].state = "discarded" =>
        Witness("surviving stale OCR"))
    /\ (s.gen = 1 /\ s.jobs["Screenshot"].state = "decoded"
        /\ s.jobs["Screenshot"].readGen = 0 => Witness("stale pixels"))
    /\ ((\A w \in Lanes : Ready(w) /\ s.jobs[w].readGen # s.gen) => Witness("all in flight"))
    /\ (Done => Witness("drained"))
Covered ==
    RequireCoverage({Key(w, st) : w \in Lanes, st \in {"reading", "discarded"}} \cup
        {Key(w, "published") : w \in Writers} \cup {Key(w, "disclosed") : w \in Readers} \cup
        {Key("OCR", "failed"), Key("Screenshot", "decoded"), "fresh ASR",
         "surviving stale OCR", "stale pixels", "all in flight", "drained"})
=============================================================================
