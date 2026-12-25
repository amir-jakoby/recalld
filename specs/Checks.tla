----------------------------- MODULE Checks ---------------------------------
EXTENDS Naturals, Sequences, FiniteSets, TLC

\* Instrumentation only. Never use the observations to enable a transition.
\* Keep witness sets outside the state fingerprint (one set per TLC worker).
ASSUME TLCSet(1, {})

Witness(key) ==
    IF key \in TLCGet(1) THEN TRUE ELSE TLCSet(1, TLCGet(1) \cup {key})

RequireCoverage(expected) ==
    LET workers == TLCGet("all")[1]
        seen == UNION {workers[i] : i \in DOMAIN workers}
    IN  /\ Assert(expected \subseteq seen, <<"Unreachable", expected \ seen>>)
        /\ PrintT(<<"Reachability witnesses", Cardinality(expected)>>)

\* A safety predicate must reject its own concrete counterexample even when
\* there is no bad state in the reachable graph.
Rejects(predicate(_), bad, name) ==
    Assert(~predicate(bad), <<"Vacuous safety check", name, bad>>)
=============================================================================
