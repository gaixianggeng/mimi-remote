-------------------- MODULE ClaudeOwnershipObservation --------------------
CONSTANT CommitOnObservation

Holders == {"unowned", "terminal", "desktop"}
NoObservation == "no observation"

VARIABLES registry, candidate, known, published
vars == <<registry, candidate, known, published>>

Init ==
    /\ registry = "unowned"
    /\ candidate = NoObservation
    /\ known = "unowned"
    /\ published = "unowned"

ChangeHolder(holder) ==
    /\ holder # registry
    /\ registry' = holder
    /\ UNCHANGED <<candidate, known, published>>

Observe ==
    /\ candidate = NoObservation
    /\ registry # known
    /\ candidate' = registry
    /\ known' = IF CommitOnObservation THEN registry ELSE known
    /\ UNCHANGED <<registry, published>>

Acknowledge ==
    /\ candidate \in Holders
    /\ candidate = registry
    /\ candidate' = NoObservation
    /\ known' = candidate
    /\ published' = candidate
    /\ UNCHANGED registry

RetryLater ==
    /\ candidate \in Holders
    /\ candidate' = NoObservation
    /\ UNCHANGED <<registry, known, published>>

Next ==
    \/ \E holder \in Holders : ChangeHolder(holder)
    \/ Observe
    \/ Acknowledge
    \/ RetryLater

Spec == Init /\ [][Next]_vars

\* The watcher continues polling and eventually processes a repeatedly
\* observed holder once the underlying read and delivery stop failing.
FinishObservation == Acknowledge \/ RetryLater
FairSpec == Spec /\ WF_vars(Observe) /\ WF_vars(FinishObservation) /\ SF_vars(Acknowledge)

TypeOK ==
    /\ registry \in Holders
    /\ candidate \in Holders \cup {NoObservation}
    /\ known \in Holders
    /\ published \in Holders

FailedObservationDoesNotAdvanceCache ==
    candidate = NoObservation => known = published

StableHolderIsPublished ==
    \A holder \in Holders : <>[](registry = holder) => <>[](published = holder)

=============================================================================
