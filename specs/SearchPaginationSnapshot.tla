---------------------- MODULE SearchPaginationSnapshot ----------------------
EXTENDS Checks
VARIABLE s

\* Models stateless cursor pagination in SearchService/DualSearch across concurrent
\* late OCR/ASR publication (published_seq), UTF-8 max_chars partial-item splits
\* (byte_offset), short-query deadlines, and destructive forgets (mutation_gen).
\* Items:
\*   v3 (id=3, pub=3, late OCR)
\*   v2 (id=2, pub=1, 2-slice splittable item: v2_p1 + v2_p2)
\*   v1 (id=1, pub=1, single-slice item)
\*   a2 (id=2, pub=4, late ASR)
\*   a1 (id=1, pub=2, single-slice audio item)
Initial ==
    [event |-> "Init", pubSeq |-> 2, mutGen |-> 0,
     ocrPub |-> 0, asrPub |-> 0, forgotV1 |-> FALSE,
     cursorOpen |-> FALSE, snapPub |-> 0, snapMut |-> 0, snapForgot |-> FALSE,
     vBefore |-> 4, aBefore |-> 3, byteOffset |-> 0,
     emitted |-> {}, dups |-> 0, status |-> "none"]

Init == s = Initial

PublishLateOCR ==
    /\ s.ocrPub = 0
    /\ s' = [s EXCEPT !.event = "PublishLateOCR", !.pubSeq = @ + 1, !.ocrPub = s.pubSeq + 1]

PublishLateASR ==
    /\ s.asrPub = 0
    /\ s' = [s EXCEPT !.event = "PublishLateASR", !.pubSeq = @ + 1, !.asrPub = s.pubSeq + 1]

DestructiveForget ==
    /\ ~s.forgotV1
    /\ s' = [s EXCEPT !.event = "DestructiveForget", !.forgotV1 = TRUE, !.mutGen = 1]

OpenPage ==
    /\ ~s.cursorOpen /\ s.status = "none"
    /\ s' = [s EXCEPT !.event = "OpenPage", !.cursorOpen = TRUE,
                      !.snapPub = s.pubSeq, !.snapMut = s.mutGen, !.snapForgot = s.forgotV1,
                      !.vBefore = 4, !.aBefore = 3, !.byteOffset = 0,
                      !.emitted = {}, !.dups = 0, !.status = "open"]

\* Eligible visual IDs in descending capture order under the frozen snapshot:
NextVisual(x) ==
    IF x.vBefore > 3 /\ x.ocrPub > 0 /\ x.ocrPub <= x.snapPub THEN 3
    ELSE IF x.vBefore > 2 THEN 2
    ELSE IF x.vBefore > 1 /\ ~x.forgotV1 THEN 1
    ELSE 0

NextAudio(x) ==
    IF x.aBefore > 2 /\ x.asrPub > 0 /\ x.asrPub <= x.snapPub THEN 2
    ELSE IF x.aBefore > 1 THEN 1
    ELSE 0

FetchPage ==
    /\ s.cursorOpen
    /\ IF s.snapMut # s.mutGen THEN
           s' = [s EXCEPT !.event = "FetchExpired", !.cursorOpen = FALSE, !.status = "expired"]
       ELSE
           \E splitBudget \in BOOLEAN, timeout \in BOOLEAN :
               LET nv == NextVisual(s)
                   na == NextAudio(s)
               IN  IF timeout /\ (nv > 0 \/ na > 0) THEN
                       s' = [s EXCEPT !.event = "FetchTimeout", !.status = "timeout"]
                   ELSE IF nv = 3 THEN
                       s' = [s EXCEPT !.event = "FetchVisual", !.vBefore = 3, !.byteOffset = 0,
                                      !.emitted = @ \cup {"v3"},
                                      !.dups = IF "v3" \in s.emitted THEN 1 ELSE @,
                                      !.status = "ok"]
                   ELSE IF nv = 2 /\ s.byteOffset = 0 /\ splitBudget THEN
                       \* Partial UTF-8 split: keep vBefore unchanged, advance byteOffset to 1.
                       s' = [s EXCEPT !.event = "FetchPartial", !.byteOffset = 1,
                                      !.emitted = @ \cup {"v2_p1"},
                                      !.dups = IF "v2_p1" \in s.emitted THEN 1 ELSE @,
                                      !.status = "partial"]
                   ELSE IF nv = 2 /\ s.byteOffset = 1 THEN
                       s' = [s EXCEPT !.event = "FetchSplitResume", !.vBefore = 2, !.byteOffset = 0,
                                      !.emitted = @ \cup {"v2_p2"},
                                      !.dups = IF "v2_p2" \in s.emitted THEN 1 ELSE @,
                                      !.status = "ok"]
                   ELSE IF nv = 2 /\ s.byteOffset = 0 /\ ~splitBudget THEN
                       s' = [s EXCEPT !.event = "FetchVisual", !.vBefore = 2, !.byteOffset = 0,
                                      !.emitted = @ \cup {"v2_p1", "v2_p2"},
                                      !.dups = IF ("v2_p1" \in s.emitted \/ "v2_p2" \in s.emitted) THEN 1 ELSE @,
                                      !.status = "ok"]
                   ELSE IF nv = 1 THEN
                       s' = [s EXCEPT !.event = "FetchVisual", !.vBefore = 1, !.byteOffset = 0,
                                      !.emitted = @ \cup {"v1"},
                                      !.dups = IF "v1" \in s.emitted THEN 1 ELSE @,
                                      !.status = "ok"]
                   ELSE IF na = 2 THEN
                       s' = [s EXCEPT !.event = "FetchAudio", !.aBefore = 2, !.byteOffset = 0,
                                      !.emitted = @ \cup {"a2"},
                                      !.dups = IF "a2" \in s.emitted THEN 1 ELSE @,
                                      !.status = "ok"]
                   ELSE IF na = 1 THEN
                       s' = [s EXCEPT !.event = "FetchAudio", !.aBefore = 1, !.byteOffset = 0,
                                      !.emitted = @ \cup {"a1"},
                                      !.dups = IF "a1" \in s.emitted THEN 1 ELSE @,
                                      !.status = "ok"]
                   ELSE
                       s' = [s EXCEPT !.event = "FetchDone", !.cursorOpen = FALSE, !.status = "done"]

Idle == ~s.cursorOpen /\ s.status \in {"done", "expired"} /\ UNCHANGED s

Next == PublishLateOCR \/ PublishLateASR \/ DestructiveForget \/ OpenPage \/ FetchPage \/ Idle
Spec == Init /\ [][Next]_s /\ WF_s(FetchPage)

Expected(x) ==
    {"v2_p1", "v2_p2", "a1"}
    \cup (IF x.ocrPub > 0 /\ x.ocrPub <= x.snapPub THEN {"v3"} ELSE {})
    \cup (IF x.asrPub > 0 /\ x.asrPub <= x.snapPub THEN {"a2"} ELSE {})
    \cup (IF ~x.snapForgot THEN {"v1"} ELSE {})

NoDups(x) == x.dups = 0
NoLateLeak(x) ==
    /\ ((x.ocrPub = 0 \/ x.ocrPub > x.snapPub) => "v3" \notin x.emitted)
    /\ ((x.asrPub = 0 \/ x.asrPub > x.snapPub) => "a2" \notin x.emitted)
ByteOffsetScoped(x) == x.byteOffset = 1 => (x.vBefore > 2 /\ "v2_p1" \in x.emitted /\ "v2_p2" \notin x.emitted)
ExactCompletion(x) == x.status = "done" => (x.emitted = Expected(x) /\ x.byteOffset = 0)
Safety == NoDups(s) /\ NoLateLeak(s) /\ ByteOffsetScoped(s) /\ ExactCompletion(s)

Progress == s.cursorOpen ~> (s.status \in {"done", "expired"})

ASSUME
    /\ Rejects(NoDups, [Initial EXCEPT !.dups = 1], "duplicate row")
    /\ Rejects(NoLateLeak, [Initial EXCEPT !.snapPub = 2, !.ocrPub = 3, !.emitted = {"v3"}], "late OCR leaked")
    /\ Rejects(ByteOffsetScoped, [Initial EXCEPT !.vBefore = 2, !.byteOffset = 1], "cross-row byte_offset")
    /\ Rejects(ExactCompletion, [Initial EXCEPT !.status = "done", !.emitted = {"v1"}], "skipped rows")

Coverage ==
    /\ Witness(s.event)
    /\ (s.event = "FetchExpired" /\ s.byteOffset = 1 => Witness("expired_mid_split"))
    /\ (s.event = "FetchDone" /\ s.ocrPub > s.snapPub => Witness("late_ocr_isolated"))

Covered ==
    RequireCoverage({
        "Init", "PublishLateOCR", "PublishLateASR", "DestructiveForget", "OpenPage",
        "FetchPartial", "FetchSplitResume", "FetchTimeout", "FetchVisual", "FetchAudio",
        "FetchDone", "FetchExpired", "expired_mid_split", "late_ocr_isolated"
    })
=============================================================================