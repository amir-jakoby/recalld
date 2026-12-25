------------------------------ MODULE ForgetPlanAuth ------------------------
EXTENDS Checks
VARIABLE s

\* One job, minute ticks from creation. Revision abstracts the digest of
\* archive identity, normalized arguments, scoped records and their versions.
TTL == 5
Initial ==
    [event |-> "Init", phase |-> "empty", minute |-> 0, revision |-> 0, bound |-> 0,
     job |-> 0, sheet |-> FALSE, approvedBy |-> "none", commits |-> 0,
     result |-> 0, reply |-> "none", returned |-> 0]
Init == s = Initial
Pending(x) == x.phase \in {"planned", "approved"}
Valid(x) == x.minute < TTL /\ x.revision = x.bound
Committed(x) == x.phase = "committed"

CreatePlan ==
    /\ s.phase = "empty"
    /\ \E id \in {1, 2} :
        s' = [s EXCEPT !.event = "CreatePlan", !.phase = "planned",
                       !.bound = s.revision, !.job = id]
Minute ==
    /\ s.phase # "empty" /\ s.minute < TTL
    /\ s' = [s EXCEPT !.event = "Minute", !.minute = @ + 1]
Drift ==
    /\ s.revision = 0
    /\ s' = [s EXCEPT !.event = "Drift", !.revision = @ + 1]
ShowSheet ==
    /\ s.phase = "planned" /\ ~s.sheet /\ Valid(s)
    /\ s' = [s EXCEPT !.event = "ShowSheet", !.sheet = TRUE]
AgentSelfApprove ==
    /\ s.phase = "planned"
    /\ s' = [s EXCEPT !.event = "AgentSelfApprove", !.reply = "CONFIRMATION_REQUIRED"]
HumanApproveInApp ==
    /\ s.phase = "planned" /\ s.sheet /\ Valid(s)
    /\ s' = [s EXCEPT !.event = "HumanApproveInApp", !.phase = "approved",
                      !.approvedBy = "human", !.sheet = FALSE, !.reply = "none"]

\* Recheck at the destructive transaction, even after the sheet has closed.
Reject ==
    /\ Pending(s) /\ ~Valid(s)
    /\ s' = [s EXCEPT !.event = "Reject", !.phase = "rejected", !.sheet = FALSE,
                      !.reply = IF s.minute >= TTL THEN "PLAN_EXPIRED" ELSE "PLAN_STALE"]
Commit ==
    /\ s.phase = "approved" /\ Valid(s)
    /\ s' = [s EXCEPT !.event = "Commit", !.phase = "committed", !.commits = @ + 1,
                      !.result = s.job, !.reply = "sending"]
Deliver ==
    /\ s.reply = "sending"
    /\ \/ s' = [s EXCEPT !.event = "Deliver", !.reply = "OK", !.returned = s.result]
       \/ s' = [s EXCEPT !.event = "DropResponse", !.reply = "lost"]
Retry ==
    /\ Committed(s) /\ s.reply \in {"lost", "OK", "ALREADY_COMMITTED"}
    /\ s' = [s EXCEPT !.event = "Retry", !.reply = "ALREADY_COMMITTED", !.returned = s.result]

Next == CreatePlan \/ Minute \/ Drift \/ ShowSheet \/ AgentSelfApprove \/ HumanApproveInApp
        \/ Reject \/ Commit \/ Deliver \/ Retry \/ (s.phase = "rejected" /\ UNCHANGED s)
Spec == Init /\ [][Next]_s /\ WF_s(CreatePlan) /\ WF_s(Minute) /\ WF_s(Reject)
        /\ WF_s(Deliver) /\ WF_s(Retry)
Resolves ==
    /\ <>(Committed(s) \/ s.phase = "rejected")
    /\ (s.reply = "lost") ~> (s.reply = "ALREADY_COMMITTED")

\* Check the actual approving transition as well as provenance in every
\* subsequent state. A forged approvedBy marker alone cannot satisfy this.
OnlyHuman == [][(s.phase # "approved" /\ s'.phase = "approved") => HumanApproveInApp]_s
Consent(x) == (x.phase = "approved" \/ Committed(x)) => x.approvedBy = "human"
Fresh(x) == x.event \in {"Commit", "HumanApproveInApp"} => Valid(x)
Errors(x) ==
    x.event = "Reject" =>
        (x.commits = 0 /\ IF x.minute >= TTL THEN x.reply = "PLAN_EXPIRED"
                           ELSE x.revision # x.bound /\ x.reply = "PLAN_STALE")
SingleUse(x) ==
    /\ x.commits = (IF Committed(x) THEN 1 ELSE 0)
    /\ Committed(x) => x.result = x.job
RetryResult(x) ==
    /\ (x.event = "Retry" => x.reply = "ALREADY_COMMITTED")
    /\ (x.reply \in {"OK", "ALREADY_COMMITTED"} => (Committed(x) /\ x.returned = x.result))
Safety == Consent(s) /\ Fresh(s) /\ Errors(s) /\ SingleUse(s) /\ RetryResult(s)

ASSUME LET a == [Initial EXCEPT !.phase = "approved", !.job = 1, !.approvedBy = "agent"] IN
    /\ Rejects(Consent, a, "agent consent")
    /\ Rejects(Fresh, [a EXCEPT !.event = "Commit", !.minute = TTL], "expired commit")
    /\ Rejects(Fresh, [a EXCEPT !.event = "Commit", !.revision = 1], "stale commit")
    /\ Rejects(Errors, [a EXCEPT !.event = "Reject", !.reply = "PLAN_STALE"], "spurious rejection")
    /\ Rejects(SingleUse, [a EXCEPT !.phase = "committed", !.commits = 2, !.result = 1], "double commit")
    /\ Rejects(RetryResult, [a EXCEPT !.event = "Retry", !.reply = "OK"], "wrong retry response")

Coverage ==
    /\ Witness(s.event)
    /\ Witness(s.reply)
    /\ (s.event = "AgentSelfApprove" /\ s.sheet => Witness("agent at sheet"))
    /\ (s.event = "Reject" /\ s.approvedBy = "human" => Witness(ToString(<<s.reply, "after consent">>)))
    /\ (s.reply = "lost" /\ s.minute = TTL => Witness("lost past TTL"))
    /\ (s.event = "Retry" /\ s.minute = TTL => Witness("retry past TTL"))
    /\ (s.event = "Commit" /\ s.minute = 4 => Witness("last valid minute"))
Covered ==
    RequireCoverage({"CreatePlan", "Minute", "Drift", "ShowSheet", "AgentSelfApprove", "HumanApproveInApp",
        "Reject", "Commit", "Deliver", "DropResponse", "Retry", "PLAN_EXPIRED", "PLAN_STALE",
        "ALREADY_COMMITTED", "agent at sheet", "lost past TTL", "retry past TTL", "last valid minute",
        ToString(<<"PLAN_EXPIRED", "after consent">>), ToString(<<"PLAN_STALE", "after consent">>)})
=============================================================================
