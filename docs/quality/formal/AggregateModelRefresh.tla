-------------------------- MODULE AggregateModelRefresh --------------------------
EXTENDS Naturals

CONSTANTS MaxRequests, MaxEpoch, RetireOnRecommit, CheckOwner

VARIABLES hostGeneration, epoch, nextID, pending, owner, catalog, publishedRetiredResult

vars == <<hostGeneration, epoch, nextID, pending, owner, catalog, publishedRetiredResult>>

IDs == 1..MaxRequests
Lease(host, local) == [host |-> host, epoch |-> local]
NoLease == Lease(MaxEpoch + 1, MaxEpoch + 1)
CurrentLease == Lease(hostGeneration, epoch)
Results == {"models", "error"}

Init ==
    /\ hostGeneration = 0
    /\ epoch = 0
    /\ nextID = 1
    /\ pending = [id \in IDs |-> NoLease]
    /\ owner = 0
    /\ catalog = "empty"
    /\ publishedRetiredResult = FALSE

Begin ==
    /\ nextID \in IDs
    /\ owner = 0
    /\ pending' = [pending EXCEPT ![nextID] = CurrentLease]
    /\ nextID' = nextID + 1
    /\ owner' = nextID
    /\ UNCHANGED <<hostGeneration, epoch, catalog, publishedRetiredResult>>

RecommitIdenticalSettings ==
    /\ epoch < MaxEpoch
    /\ hostGeneration' = hostGeneration + 1
    /\ epoch' = epoch + 1
    /\ owner' = IF RetireOnRecommit THEN 0 ELSE owner
    /\ UNCHANGED <<nextID, pending, catalog, publishedRetiredResult>>

ResetLocalState ==
    /\ epoch < MaxEpoch
    /\ epoch' = epoch + 1
    /\ owner' = 0
    /\ catalog' = "empty"
    /\ UNCHANGED <<hostGeneration, nextID, pending, publishedRetiredResult>>

Complete(id, result) ==
    /\ pending[id] # NoLease
    /\ LET sameHost == pending[id].host = hostGeneration
           owns == sameHost /\ (~CheckOwner \/ owner = id)
       IN /\ pending' = [pending EXCEPT ![id] = NoLease]
          /\ owner' = IF owns THEN 0 ELSE owner
          /\ catalog' = IF owns THEN result ELSE catalog
          /\ publishedRetiredResult' = (publishedRetiredResult
                                            \/ (owns /\ pending[id] # CurrentLease))
    /\ UNCHANGED <<hostGeneration, epoch, nextID>>

Next ==
    \/ Begin
    \/ RecommitIdenticalSettings
    \/ ResetLocalState
    \/ \E id \in IDs, result \in Results : Complete(id, result)

Spec == Init /\ [][Next]_vars

LoadingMatchesActiveWork ==
    LET active == {id \in IDs : pending[id] = CurrentLease}
    IN IF active = {} THEN owner = 0 ELSE active = {owner}

NoRetiredPublication == ~publishedRetiredResult
===================================================================================
