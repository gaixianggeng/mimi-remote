--------------------- MODULE NotificationResolutionOwnership ---------------------
EXTENDS Naturals

CONSTANTS MaxDeliveries, MaxUserCommits, RequireFeedbackOwner, RequireTerminationOwner

VARIABLES nextID, owner, selection, userRevision, pending, lease, staleFeedback, staleTermination

vars == <<nextID, owner, selection, userRevision, pending, lease, staleFeedback, staleTermination>>

IDs == 1..MaxDeliveries

Init ==
    /\ nextID = 1
    /\ owner = 0
    /\ selection = 0
    /\ userRevision = 0
    /\ pending = {}
    /\ lease = [id \in IDs |-> 0]
    /\ staleFeedback = FALSE
    /\ staleTermination = FALSE

Accept ==
    /\ nextID \in IDs
    /\ owner' = nextID
    /\ nextID' = nextID + 1
    /\ UNCHANGED <<selection, userRevision, pending, lease, staleFeedback, staleTermination>>

Begin ==
    /\ owner # 0
    /\ lease[owner] = 0
    /\ pending' = pending \cup {owner}
    /\ lease' = [lease EXCEPT ![owner] = userRevision + 1]
    /\ UNCHANGED <<nextID, owner, selection, userRevision, staleFeedback, staleTermination>>

UserOpens ==
    /\ userRevision < MaxUserCommits
    /\ userRevision' = userRevision + 1
    /\ owner' = 0
    /\ selection' = 0
    /\ UNCHANGED <<nextID, pending, lease, staleFeedback, staleTermination>>

Finish(id, outcome) ==
    /\ id \in pending
    /\ LET current == owner = id /\ lease[id] = userRevision + 1
           feedback == outcome \in {"missing", "transportError"}
                       /\ lease[id] = userRevision + 1
                       /\ (~RequireFeedbackOwner \/ current)
           invalidate == outcome = "credentialsInvalid" /\ (~RequireTerminationOwner \/ current)
       IN /\ selection' = IF current /\ outcome = "found" THEN id ELSE selection
          /\ staleFeedback' = (staleFeedback \/ (feedback /\ ~current))
          /\ staleTermination' = (staleTermination \/ (invalidate /\ ~current))
    /\ pending' = pending \ {id}
    /\ UNCHANGED <<nextID, owner, userRevision, lease>>

Next ==
    \/ Accept
    \/ Begin
    \/ UserOpens
    \/ \E id \in IDs, outcome \in {"found", "missing", "transportError", "credentialsInvalid"} :
         Finish(id, outcome)

Spec == Init /\ [][Next]_vars

FeedbackRequiresCurrentIntent == ~staleFeedback
CredentialTerminationRequiresCurrentIntent == ~staleTermination
================================================================================
