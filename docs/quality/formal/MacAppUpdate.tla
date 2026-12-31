----------------------------- MODULE MacAppUpdate -----------------------------
EXTENDS Naturals, FiniteSets

CONSTANTS SingleFlight, RateLimitAutomatic, MatchDeferredVersion
Slots == {1, 2}
Modes == {"automatic", "manual"}
Version == 1
ReleaseVersions == 1..3

VARIABLES requests, intervalOpen, available, deferred, feedback, restarted, earlyAutomatic
vars == <<requests, intervalOpen, available, deferred, feedback, restarted, earlyAutomatic>>

Pending == {slot \in Slots : requests[slot] \in Modes}
Notice == available # 0 /\
          IF MatchDeferredVersion THEN available # deferred ELSE deferred = 0

Init ==
    /\ requests = [slot \in Slots |-> "unused"]
    /\ intervalOpen = TRUE
    /\ available = 0 /\ deferred = 0 /\ feedback = "none"
    /\ restarted = FALSE /\ earlyAutomatic = FALSE

Start(slot, mode) ==
    /\ requests[slot] = "unused"
    /\ (~SingleFlight \/ Pending = {})
    /\ (mode = "manual" \/ ~RateLimitAutomatic \/ intervalOpen)
    /\ requests' = [requests EXCEPT ![slot] = mode]
    /\ intervalOpen' = FALSE
    /\ feedback' = IF mode = "manual" THEN "none" ELSE feedback
    /\ earlyAutomatic' = (earlyAutomatic \/ (mode = "automatic" /\ ~intervalOpen))
    /\ UNCHANGED <<available, deferred, restarted>>

Elapsed ==
    /\ ~intervalOpen
    /\ intervalOpen' = TRUE
    /\ UNCHANGED <<requests, available, deferred, feedback, restarted, earlyAutomatic>>

Complete(slot, version) ==
    /\ slot \in Pending
    /\ requests' = [requests EXCEPT ![slot] = "finished"]
    /\ available' = IF version > Version THEN version ELSE 0
    /\ feedback' = IF requests[slot] = "manual" /\ version <= Version THEN "current" ELSE "none"
    /\ UNCHANGED <<intervalOpen, deferred, restarted, earlyAutomatic>>

Fail(slot, cancelled) ==
    /\ slot \in Pending
    /\ requests' = [requests EXCEPT ![slot] = "finished"]
    /\ feedback' = IF requests[slot] = "manual" /\ ~cancelled THEN "error" ELSE feedback
    /\ UNCHANGED <<intervalOpen, available, deferred, restarted, earlyAutomatic>>

Defer ==
    /\ available # 0 /\ deferred # available
    /\ deferred' = available
    /\ UNCHANGED <<requests, intervalOpen, available, feedback, restarted, earlyAutomatic>>

Restart ==
    /\ ~restarted /\ Pending = {}
    /\ restarted' = TRUE
    /\ available' = 0 /\ intervalOpen' = TRUE /\ feedback' = "none"
    /\ UNCHANGED <<requests, deferred, earlyAutomatic>>

Next ==
    \/ \E slot \in Slots:
          \/ \E mode \in Modes: Start(slot, mode)
          \/ \E version \in ReleaseVersions: Complete(slot, version)
          \/ Fail(slot, FALSE) \/ Fail(slot, TRUE)
    \/ Elapsed \/ Defer \/ Restart

Spec == Init /\ [][Next]_vars
TypeOK ==
    /\ requests \in [Slots -> Modes \cup {"unused", "finished"}]
    /\ intervalOpen \in BOOLEAN /\ restarted \in BOOLEAN /\ earlyAutomatic \in BOOLEAN
    /\ available \in ReleaseVersions \cup {0} /\ deferred \in ReleaseVersions \cup {0}
    /\ feedback \in {"none", "current", "error"}
OneReadAtATime == Cardinality(Pending) <= 1
AutomaticWaitsForInterval == ~earlyAutomatic
DeferralOnlyHidesMatchingVersion == Notice = (available # 0 /\ available # deferred)
NoDowngrade == available = 0 \/ available > Version
=============================================================================
