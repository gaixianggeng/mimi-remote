------------------------------ MODULE RuntimeCapabilityProbe ------------------------------
EXTENDS Naturals, FiniteSets

CONSTANTS MaxRequests, MaxEpoch, RevokeTargetedGoal, KeepUnknownCurrent,
          RespectEvidenceOrder, CheckRetryScope

VARIABLES epoch, nextID, requests, received, projection, revisions, staleRecovery

vars == <<epoch, nextID, requests, received, projection, revisions, staleRecovery>>

RequestIDs == 1..MaxRequests
ProbeKinds == {"aggregate", "targeted"}
Fields == {"available", "goals", "steer"}
Decisions == {"enabled", "disabled", "unknown"}

DefaultProjection == [f \in Fields |-> f # "steer"]
NoDecision == [f \in Fields |-> "unknown"]
EmptyRequest == [kind |-> "none", epoch |-> 0, busy |-> FALSE, sampled |-> FALSE,
                 snapshot |-> DefaultProjection, result |-> NoDecision]
NoEvidence == [epoch |-> MaxEpoch + 1, result |-> NoDecision]

Samples ==
    {NoDecision, [f \in Fields |-> "disabled"]}
    \cup {[available |-> "enabled", goals |-> g, steer |-> s] : g \in Decisions, s \in Decisions}

Init ==
    /\ epoch = 0
    /\ nextID = 1
    /\ requests = [id \in RequestIDs |-> EmptyRequest]
    /\ received = [id \in RequestIDs |-> NoEvidence]
    /\ projection = DefaultProjection
    /\ revisions = [f \in Fields |-> 0]
    /\ staleRecovery = FALSE

Begin(kind) ==
    /\ nextID \in RequestIDs
    /\ requests' = [requests EXCEPT ![nextID] =
        [kind |-> kind, epoch |-> epoch, busy |-> TRUE, sampled |-> FALSE,
         snapshot |-> projection, result |-> NoDecision]]
    /\ nextID' = nextID + 1
    /\ UNCHANGED <<epoch, received, projection, revisions, staleRecovery>>

Sample(id, result) ==
    /\ requests[id].busy
    /\ ~requests[id].sampled
    /\ requests' = [requests EXCEPT ![id].sampled = TRUE, ![id].result = result]
    /\ UNCHANGED <<epoch, nextID, received, projection, revisions, staleRecovery>>

SwitchOrReset ==
    /\ epoch < MaxEpoch
    /\ epoch' = epoch + 1
    /\ projection' = DefaultProjection
    /\ revisions' = [f \in Fields |-> 0]
    /\ UNCHANGED <<nextID, requests, received, staleRecovery>>

Recognize(request, field) ==
    /\ request.result[field] # "unknown"
    /\ (RevokeTargetedGoal \/ request.kind # "targeted" \/ field # "goals"
        \/ request.result.available # "enabled" \/ request.result.goals # "disabled")

Finish(id) ==
    /\ requests[id].busy
    /\ requests[id].sampled
    /\ LET request == requests[id]
           current == request.epoch = epoch
           applied(field) == current /\ Recognize(request, field)
                             /\ (~RespectEvidenceOrder \/ id > revisions[field])
           mayReturnTrue == request.kind = "targeted" /\ request.result.available = "enabled"
                            /\ (~CheckRetryScope \/ (current /\ revisions'.available = id))
       IN /\ received' =
               IF current THEN [received EXCEPT ![id] = [epoch |-> epoch, result |-> request.result]]
               ELSE received
          /\ requests' = [requests EXCEPT ![id].busy = FALSE]
          /\ projection' = [f \in Fields |->
               IF applied(f) THEN request.result[f] = "enabled"
               ELSE IF current /\ request.kind = "aggregate" /\ request.result[f] = "unknown"
                       /\ ~KeepUnknownCurrent
                    THEN request.snapshot[f]
                    ELSE projection[f]]
          /\ revisions' = [f \in Fields |-> IF applied(f) THEN id ELSE revisions[f]]
          /\ staleRecovery' = (staleRecovery \/ (mayReturnTrue /\ ~current))
    /\ UNCHANGED <<epoch, nextID>>

Next ==
    \/ SwitchOrReset
    \/ \E kind \in ProbeKinds : Begin(kind)
    \/ \E id \in RequestIDs :
        \/ Finish(id)
        \/ \E observation \in Samples : Sample(id, observation)

Spec == Init /\ [][Next]_vars

LatestKnown(field) ==
    LET known == {id \in RequestIDs : received[id].epoch = epoch
                           /\ received[id].result[field] # "unknown"}
    IN IF known = {} THEN DefaultProjection[field]
       ELSE LET mostRecent == CHOOSE id \in known : \A other \in known : other <= id
            IN received[mostRecent].result[field] = "enabled"

ProjectionMatchesKnownEvidence == \A field \in Fields : projection[field] = LatestKnown(field)
NoForeignRecovery == ~staleRecovery
=============================================================================================
