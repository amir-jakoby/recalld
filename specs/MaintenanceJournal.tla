------------------------- MODULE MaintenanceJournal -------------------------
EXTENDS Checks
VARIABLE s

\* MaintenanceCoordinator grants one exclusive reservation. Each batch has
\* at most one of each contender. A new owner abstracts a new frame pair.
Journal == {"forget", "thin"}
Destructive == Journal \cup {"eviction"}
Kinds == Destructive \cup {"backup", "diarization"}
Rank(k) == CASE k = "eviction" -> 1 [] k = "forget" -> 2
             [] k = "thin" -> 3 [] OTHER -> 4
Phases == {"idle", "planned", "staging", "verified", "published", "cleaning",
           "complete", "rolled_back"}
Terminal(x) == x.phase \in {"complete", "rolled_back"}
BeforePublish(x) == x.phase \in {"planned", "staging", "verified"}

\* maintenance_jobs.state (phase), ref and victim are one recalld.db transaction.
\* stable* is the surviving synchronous=NORMAL WAL prefix. thumbs.db commits
\* independently. file and synced represent staged/live APFS data and the
\* directory entry durable after fsync. checked remembers a successful verify.
Initial(q) ==
    [event |-> "Init", pending |-> q, owner |-> "none", up |-> TRUE, crashes |-> 0,
     phase |-> "idle", ref |-> "old", victim |-> TRUE,
     stablePhase |-> "idle", stableRef |-> "old", stableVictim |-> TRUE,
     thumb |-> "old", victimThumb |-> TRUE, oldFile |-> TRUE,
     file |-> "none", synced |-> "none", checked |-> FALSE]
Queues == (SUBSET Kinds) \ {{}}
Init == \E q \in Queues : s = Initial(q)
Enqueue ==
    /\ s.pending = {}
    /\ \E q \in Queues : s' = [Initial(q) EXCEPT !.event = "Enqueue"]

Reserve ==
    /\ s.owner = "none"
    /\ \E k \in s.pending :
        /\ ~(\E other \in s.pending : Rank(other) < Rank(k))
        /\ s' = [s EXCEPT !.event = "Reserve", !.owner = k,
                          !.phase = "planned", !.stablePhase = "planned"]
FinishPeer ==
    /\ s.owner \in Kinds \ Destructive /\ s.phase = "planned"
    /\ s' = [s EXCEPT !.event = "FinishPeer", !.phase = "complete", !.stablePhase = "complete"]
Release ==
    /\ Terminal(s)
    /\ s' = [Initial(s.pending \ {s.owner}) EXCEPT !.event = "Release"]

\* RetentionWorker's existing tombstone is a shorter protocol. Readers
\* stop resolving an evicting row, but it still names the file for retry.
EvictMark ==
    /\ s.phase = "planned"
    /\ s' = [s EXCEPT !.event = "EvictMark", !.phase = "published", !.ref = "evicting"]
EvictThumbs ==
    /\ s.stableRef = "evicting" /\ s.victimThumb
    /\ s' = [s EXCEPT !.event = "EvictThumbs", !.thumb = "none", !.victimThumb = FALSE]
EvictUnlink ==
    /\ ~s.victimThumb /\ s.oldFile
    /\ s' = [s EXCEPT !.event = "EvictUnlink", !.oldFile = FALSE]
Prune ==
    /\ s.phase = "published" /\ ~s.oldFile
    /\ s' = [s EXCEPT !.event = "Prune", !.phase = "complete", !.stablePhase = "complete"]

Stage ==
    /\ s.phase = "planned"
    /\ \E f \in {"temp", "torn", "none"} :
        s' = [s EXCEPT !.event = CASE f = "temp" -> "Stage" [] f = "torn" -> "Torn" [] OTHER -> "ENOSPC",
                       !.phase = "staging", !.file = f]
Abort ==
    /\ s.phase = "staging" /\ s.file \in {"none", "torn"}
    /\ s' = [s EXCEPT !.event = "Abort", !.phase = "rolled_back", !.stablePhase = "rolled_back",
                      !.file = "none", !.synced = "none"]
Fsync ==
    /\ s.file = "temp" /\ s.synced = "none"
    /\ s' = [s EXCEPT !.event = "Fsync", !.synced = "temp"]
Verify ==
    /\ s.phase = "staging" /\ s.file = "temp" /\ s.synced = "temp"
    /\ s' = [s EXCEPT !.event = "Verify", !.phase = "verified", !.checked = TRUE]
Rename ==
    /\ s.phase = "verified" /\ s.file = "temp"
    /\ s' = [s EXCEPT !.event = "Rename", !.file = "live"]
SyncRename ==
    /\ s.file = "live" /\ s.synced = "temp"
    /\ s' = [s EXCEPT !.event = "SyncRename", !.synced = "live"]
Publish ==
    /\ s.phase = "verified" /\ s.file = "live" /\ s.synced = "live"
    /\ s' = [s EXCEPT !.event = "Publish", !.phase = "published",
                      !.ref = "new", !.victim = (s.owner # "forget")]

\* NORMAL commits may become durable at any of these boundaries. A forced
\* barrier after publication is required before either independent cleanup.
Checkpoint ==
    /\ s.phase # s.stablePhase
    /\ s' = [s EXCEPT !.event = "Checkpoint", !.stablePhase = s.phase,
                      !.stableRef = s.ref, !.stableVictim = s.victim]
Clean ==
    /\ s.phase = "published" /\ s.stablePhase = "published"
    /\ s' = [s EXCEPT !.event = "Clean", !.phase = "cleaning"]
Repair ==
    /\ s.phase = "cleaning" /\ s.thumb = "old"
    /\ s' = [s EXCEPT !.event = "Repair", !.thumb = "new"]
Purge ==
    /\ s.phase = "cleaning" /\ s.thumb = "new" /\ s.victimThumb
    \* DELETE WHERE chunk_id=old would also delete an unrepaired survivor.
    /\ s' = [s EXCEPT !.event = "Purge", !.victimThumb = FALSE,
                      !.thumb = IF s.thumb = "old" THEN "none" ELSE s.thumb]
Unlink ==
    /\ s.phase = "cleaning" /\ ~s.victimThumb /\ s.oldFile
    /\ s' = [s EXCEPT !.event = "Unlink", !.oldFile = FALSE]
Complete ==
    /\ s.phase = "cleaning" /\ ~s.oldFile
    /\ s' = [s EXCEPT !.event = "Complete", !.phase = "complete", !.stablePhase = "complete"]

\* Two interruptions per reservation include a second crash during recovery.
Kill == s' = [s EXCEPT !.event = "SIGKILL", !.up = FALSE, !.crashes = @ + 1]
PowerLoss ==
    s' = [s EXCEPT !.event = IF s.ref # s.stableRef THEN "LosePublish" ELSE "PowerLoss",
                   !.up = FALSE, !.crashes = @ + 1,
                   !.phase = s.stablePhase, !.ref = s.stableRef,
                   !.victim = s.stableVictim, !.file = s.synced]
Crash ==
    /\ s.owner \in Destructive /\ s.up /\ ~Terminal(s) /\ s.crashes < 2
    /\ (Kill \/ PowerLoss)
Restart ==
    /\ ~s.up
    /\ IF BeforePublish(s)
       THEN s' = [s EXCEPT !.event = "Rollback", !.up = TRUE, !.phase = "rolled_back",
                           !.stablePhase = "rolled_back", !.file = "none", !.synced = "none"]
       ELSE s' = [s EXCEPT !.event = "Resume", !.up = TRUE]

Work ==
    /\ s.up
    /\ \/ Reserve \/ FinishPeer \/ Release
       \/ /\ s.owner = "eviction"
          /\ (EvictMark \/ Checkpoint \/ EvictThumbs \/ EvictUnlink \/ Prune)
       \/ /\ s.owner \in Journal
          /\ (Stage \/ Abort \/ Fsync \/ Verify \/ Rename \/ SyncRename \/ Publish
              \/ Checkpoint \/ Clean \/ Repair \/ Purge \/ Unlink \/ Complete)
Next == Work \/ Crash \/ Restart \/ Enqueue \/ (s.pending = {} /\ UNCHANGED s)
Spec == Init /\ [][Next]_s /\ WF_s(Work) /\ WF_s(Restart)
Settles ==
    /\ []<>(s.pending = {})
    /\ \A k \in Kinds : (s.owner = k) ~> (s.owner = k /\ Terminal(s))

Bounded(x) ==
    /\ x.phase \in Phases /\ x.stablePhase \in Phases /\ x.crashes \in 0..2
    /\ x.pending \subseteq Kinds /\ x.owner \in x.pending \cup {"none"}
    /\ {x.ref, x.stableRef} \subseteq {"old", "new", "evicting"}
    /\ x.thumb \in {"old", "new", "none"}
    /\ x.file \in {"none", "torn", "temp", "live"} /\ x.synced \in {"none", "temp", "live"}
Priority(x) ==
    x.owner # "none" =>
        IF "eviction" \in x.pending THEN x.owner = "eviction" ELSE
        IF "forget" \in x.pending THEN x.owner = "forget" ELSE
        IF "thin" \in x.pending THEN x.owner = "thin" ELSE x.owner \in {"backup", "diarization"}
FilesIntact(x) ==
    /\ x.stableRef = "old" => x.oldFile
    /\ x.ref = "old" => x.oldFile
    /\ x.stableRef = "new" => x.synced = "live"
    /\ x.ref = "new" => x.file = "live"
VerifiedOnly(x) ==
    (x.ref = "new" \/ x.stableRef = "new") => (x.checked /\ x.synced = "live")
Survivor(x) ==
    /\ x.thumb = "none" => (x.owner = "eviction" /\ x.stableRef = "evicting")
    /\ x.thumb = "new" => x.stableRef = "new"
    /\ ~x.oldFile => (x.thumb = "new" \/ x.stableRef = "evicting")
Forgotten(x) ==
    (x.owner = "forget" /\ x.phase = "complete") =>
        (~x.victim /\ ~x.stableVictim /\ ~x.victimThumb /\ ~x.oldFile)
ThinKeepsText(x) == x.owner = "thin" => (x.victim /\ x.stableVictim)
RollbackIntact(x) ==
    x.phase = "rolled_back" =>
        (x.ref = "old" /\ x.stableRef = "old" /\ x.victim /\ x.stableVictim
         /\ x.thumb = "old" /\ x.victimThumb /\ x.file = "none" /\ x.synced = "none")
Safety == Bounded(s) /\ Priority(s) /\ FilesIntact(s) /\ VerifiedOnly(s)
          /\ Survivor(s) /\ Forgotten(s) /\ ThinKeepsText(s) /\ RollbackIntact(s)

ASSUME LET a == Initial(Kinds) IN
    /\ Rejects(Bounded, [a EXCEPT !.crashes = 3], "crash bound")
    /\ Rejects(Priority, [a EXCEPT !.owner = "thin"], "priority inversion")
    /\ Rejects(FilesIntact, [a EXCEPT !.ref = "new", !.file = "live", !.oldFile = FALSE], "lost WAL")
    /\ Rejects(VerifiedOnly, [a EXCEPT !.ref = "new", !.synced = "live"], "unverified publication")
    /\ Rejects(Survivor, [a EXCEPT !.thumb = "none"], "evicted survivor")
    /\ Rejects(Forgotten, [a EXCEPT !.owner = "forget", !.phase = "complete"], "reachable victim")
    /\ Rejects(ThinKeepsText, [a EXCEPT !.owner = "thin", !.victim = FALSE], "lost logical frame")
    /\ Rejects(RollbackIntact, [a EXCEPT !.phase = "rolled_back", !.file = "temp"], "orphan")

Coverage ==
    /\ Witness(s.event)
    /\ (s.event = "Reserve" => Witness(s.owner))
    /\ (s.phase = "complete" => Witness(ToString(<<"complete", s.owner>>)))
    /\ (s.event = "Publish" /\ s.ref # s.stableRef => Witness("WAL tail"))
    /\ (s.event = "LosePublish" /\ s.ref = "old" /\ s.file = "live" => Witness("orphan"))
    /\ (s.event = "Resume" /\ s.owner = "eviction" /\ ~s.oldFile => Witness("retry prune"))
    /\ (s.event = "Resume" /\ s.crashes = 2 /\ s.thumb = "new" => Witness("retry repair"))
Covered ==
    RequireCoverage(Kinds \cup {ToString(<<"complete", k>>) : k \in Kinds} \cup
        {"Enqueue", "Reserve", "FinishPeer", "Release", "Stage", "Torn", "ENOSPC", "Abort", "Fsync",
         "Verify", "Rename", "SyncRename", "Publish", "Checkpoint", "Clean", "Repair",
         "Purge", "Unlink", "Complete", "SIGKILL", "PowerLoss", "Rollback", "Resume",
         "EvictMark", "EvictThumbs", "EvictUnlink", "Prune", "retry prune",
         "WAL tail", "orphan", "retry repair"})
=============================================================================
