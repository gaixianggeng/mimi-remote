-------------------------- MODULE WorktreeCleanupLease ------------------------
EXTENDS FiniteSets

CONSTANTS Paths, NoPath, GuardInstance, GuardListCommit
ASSUME /\ Cardinality(Paths) = 2 /\ NoPath \notin Paths
       /\ GuardInstance \in BOOLEAN /\ GuardListCommit \in BOOLEAN

VARIABLES generation, checkout, used, recent, plan, phase, remaining, deleted,
          failed, listPath, badRemoval, staleList
vars == <<generation, checkout, used, recent, plan, phase, remaining, deleted,
          failed, listPath, badRemoval, staleList>>

Generation == {1, 2}
Checkout == {"registered", "deleting", "registryPending", "gone"}
Use == {"idle", "pending", "live"}
Phases == {"empty", "preview", "executing", "published"}

TypeOK ==
    /\ generation \in [Paths -> Generation]
    /\ checkout \in [Paths -> Checkout]
    /\ used \in [Paths -> Use]
    /\ recent \subseteq Paths
    /\ plan \in [Paths -> Generation \cup {0}]
    /\ phase \in Phases
    /\ remaining \subseteq Paths /\ deleted \subseteq Paths
    /\ failed \in Paths \cup {NoPath}
    /\ listPath \in Paths \cup {NoPath}
    /\ badRemoval \in BOOLEAN /\ staleList \in BOOLEAN

Init ==
    /\ generation = [p \in Paths |-> 1]
    /\ checkout = [p \in Paths |-> "registered"]
    /\ used = [p \in Paths |-> "idle"] /\ recent = {}
    /\ plan = [p \in Paths |-> 0] /\ phase = "empty"
    /\ remaining = {} /\ deleted = {} /\ failed = NoPath
    /\ listPath = NoPath
    /\ badRemoval = FALSE /\ staleList = FALSE

Eligible(p) == checkout[p] = "registered" /\ used[p] = "idle" /\ p \notin recent

Preview ==
    /\ phase \in {"empty", "published"}
    /\ plan' = [p \in Paths |-> IF Eligible(p) THEN generation[p] ELSE 0]
    /\ phase' = "preview" /\ remaining' = {} /\ deleted' = {} /\ failed' = NoPath
    /\ UNCHANGED <<generation, checkout, used, recent, listPath,
                   badRemoval, staleList>>

Expire ==
    /\ phase = "preview"
    /\ phase' = "empty"
    /\ UNCHANGED <<generation, checkout, used, recent, plan, remaining, deleted,
                   failed, listPath, badRemoval, staleList>>

Admit(selected) ==
    /\ phase = "preview" /\ selected # {}
    /\ \A p \in selected : plan[p] # 0 /\ plan[p] = generation[p] /\ Eligible(p)
    /\ phase' = "executing" /\ remaining' = selected
    /\ UNCHANGED <<generation, checkout, used, recent, plan, deleted, failed,
                   listPath, badRemoval, staleList>>

AcquireUse(p) ==
    /\ phase # "executing" /\ checkout[p] = "registered" /\ used[p] = "idle"
    /\ used' = [used EXCEPT ![p] = "pending"] /\ recent' = recent \cup {p}
    /\ UNCHANGED <<generation, checkout, plan, phase, remaining, deleted,
                   failed, listPath, badRemoval, staleList>>

SettleUse(p, accepted) ==
    /\ phase # "executing" /\ used[p] = "pending"
    /\ used' = [used EXCEPT ![p] = IF accepted THEN "live" ELSE "idle"]
    /\ UNCHANGED <<generation, checkout, recent, plan, phase, remaining, deleted,
                   failed, listPath, badRemoval, staleList>>

StageList(p) ==
    /\ listPath = NoPath /\ checkout[p] = "registered"
    /\ listPath' = p
    /\ UNCHANGED <<generation, checkout, used, recent, plan, phase, remaining,
                   deleted, failed, badRemoval, staleList>>

CommitList ==
    /\ listPath \in Paths
    /\ listPath' = NoPath
    /\ LET valid == checkout[listPath] = "registered"
           admitted == (valid \/ ~GuardListCommit) /\ used[listPath] = "idle"
       IN /\ used' = IF admitted THEN [used EXCEPT ![listPath] = "live"] ELSE used
          /\ staleList' = (staleList \/ (admitted /\ ~valid))
    /\ UNCHANGED <<generation, checkout, recent, plan, phase, remaining, deleted,
                   failed, badRemoval>>

ReplaceBeforeCheck(p) ==
    /\ generation[p] = 1 /\ checkout[p] = "registered" /\ used[p] = "idle"
    /\ generation' = [generation EXCEPT ![p] = 2]
    /\ UNCHANGED <<checkout, used, recent, plan, phase, remaining, deleted,
                   failed, listPath, badRemoval, staleList>>

BusyOrChanged(p) ==
    \/ used[p] # "idle"
    \/ checkout[p] # "registered"
    \/ GuardInstance /\ plan[p] # generation[p]

BeginDelete(p) ==
    /\ phase = "executing" /\ p \in remaining
    /\ \A q \in Paths : checkout[q] # "deleting"
    /\ ~BusyOrChanged(p)
    /\ checkout' = [checkout EXCEPT ![p] = "deleting"]
    /\ badRemoval' = (badRemoval \/ (plan[p] # generation[p]))
    /\ UNCHANGED <<generation, used, recent, plan, phase, remaining, deleted,
                   failed, listPath, staleList>>

RejectPath(p) ==
    /\ phase = "executing" /\ p \in remaining
    /\ \A q \in Paths : checkout[q] # "deleting"
    /\ BusyOrChanged(p)
    /\ phase' = "published" /\ remaining' = {} /\ failed' = p
    /\ UNCHANGED <<generation, checkout, used, recent, plan, deleted, listPath,
                   badRemoval, staleList>>

FinishDelete(p, outcome) ==
    /\ phase = "executing" /\ p \in remaining /\ checkout[p] = "deleting"
    /\ checkout' = [checkout EXCEPT ![p] = CASE outcome = "gitError" -> "registered"
                                             [] outcome = "registryError" -> "registryPending"
                                             [] OTHER -> "gone"]
    /\ deleted' = IF outcome = "gitError" THEN deleted ELSE deleted \cup {p}
    /\ IF outcome = "ok"
          THEN /\ remaining' = remaining \ {p}
               /\ phase' = IF remaining' = {} THEN "published" ELSE "executing"
               /\ failed' = failed
          ELSE /\ phase' = "published" /\ remaining' = {} /\ failed' = p
    /\ UNCHANGED <<generation, used, recent, plan, listPath,
                   badRemoval, staleList>>

RetryRegistryRemoval(p) ==
    /\ phase # "executing" /\ checkout[p] = "registryPending"
    /\ checkout' = [checkout EXCEPT ![p] = "gone"]
    /\ UNCHANGED <<generation, used, recent, plan, phase, remaining, deleted,
                   failed, listPath, badRemoval, staleList>>

Next ==
    \/ Preview \/ Expire \/ CommitList
    \/ \E selected \in SUBSET Paths : Admit(selected)
    \/ \E p \in Paths :
         \/ AcquireUse(p) \/ SettleUse(p, TRUE) \/ SettleUse(p, FALSE)
         \/ StageList(p) \/ ReplaceBeforeCheck(p) \/ BeginDelete(p)
         \/ RejectPath(p) \/ RetryRegistryRemoval(p)
         \/ \E outcome \in {"ok", "gitError", "registryError"} : FinishDelete(p, outcome)

Spec == Init /\ [][Next]_vars

PlanDoesNotRemoveReplacement == ~badRemoval
StageBDoesNotPublishStaleScope == ~staleList
DeletionExcludesActiveUse ==
    \A p \in Paths : checkout[p] # "registered" => used[p] = "idle"
ReportsPhysicalDeletion ==
    /\ \A p \in deleted : checkout[p] \in {"gone", "registryPending"}
    /\ \A p \in Paths : checkout[p] = "registryPending" /\ phase = "published" /\
                               failed = p => p \in deleted
=============================================================================
