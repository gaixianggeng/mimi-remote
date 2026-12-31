---------------------- MODULE TailcatActivationOwnership --------------------
CONSTANTS Legacy, LegacyProjection
ASSUME /\ Legacy \in BOOLEAN
       /\ LegacyProjection \in BOOLEAN

Disabled == [mode |-> "free", enabled |-> FALSE, identity |-> "original"]
Activated == [mode |-> "managed", enabled |-> TRUE, identity |-> "activation"]
NewFree == [mode |-> "free", enabled |-> TRUE, identity |-> "newLocal"]
NewPair == [mode |-> "managed", enabled |-> TRUE, identity |-> "newPair"]
PartialState == [mode |-> "free", enabled |-> TRUE, identity |-> "activation"]
Routes == {Disabled, Activated, NewFree, NewPair, PartialState}

VARIABLES phase, current, owned, cancelRequested, hasLink, overwritten,
          rollbackOrigin, restoring, exposed
vars == <<phase, current, owned, cancelRequested, hasLink, overwritten,
          rollbackOrigin, restoring, exposed>>

Init ==
    /\ phase = "idle"
    /\ current = Disabled
    /\ owned = Disabled
    /\ cancelRequested = FALSE
    /\ hasLink = FALSE
    /\ overwritten = FALSE
    /\ rollbackOrigin = "idle"
    /\ restoring = FALSE
    /\ exposed = FALSE

Start ==
    /\ phase = "idle"
    /\ phase' = "pending"
    /\ UNCHANGED <<current, owned, cancelRequested, hasLink, overwritten, rollbackOrigin, restoring, exposed>>

RequestCancel ==
    /\ phase = "pending"
    /\ ~cancelRequested
    /\ cancelRequested' = TRUE
    /\ UNCHANGED <<phase, current, owned, hasLink, overwritten, rollbackOrigin, restoring, exposed>>

FinishActivation ==
    /\ phase = "pending"
    /\ phase' = IF cancelRequested THEN "rolledBack" ELSE "completed"
    /\ current' = IF cancelRequested THEN Disabled ELSE Activated
    /\ owned' = current'
    /\ hasLink' = ~cancelRequested
    /\ UNCHANGED <<cancelRequested, overwritten, rollbackOrigin, restoring, exposed>>

ChangeRoute(route) ==
    /\ phase \in {"completed", "partial"}
    /\ current # route
    /\ current' = route
    /\ UNCHANGED <<phase, owned, cancelRequested, hasLink, overwritten, rollbackOrigin, restoring, exposed>>

BeginRollback ==
    /\ phase \in {"completed", "partial"}
    /\ phase' = "rollingBack"
    /\ rollbackOrigin' = phase
    /\ UNCHANGED <<current, owned, cancelRequested, hasLink, overwritten, restoring, exposed>>

OwnsRoute ==
    IF Legacy THEN (current.mode # "managed" \/ current.identity = owned.identity)
              ELSE current = owned

RejectRollback ==
    /\ phase = "rollingBack"
    /\ ~restoring
    /\ ~OwnsRoute
    /\ phase' = rollbackOrigin
    /\ rollbackOrigin' = "idle"
    /\ UNCHANGED <<current, owned, cancelRequested, hasLink, overwritten, restoring, exposed>>

StartRestoring ==
    /\ phase = "rollingBack"
    /\ ~restoring
    /\ OwnsRoute
    /\ current' = PartialState
    /\ restoring' = TRUE
    /\ overwritten' = (overwritten \/ (current # owned /\ current # PartialState))
    /\ UNCHANGED <<phase, owned, cancelRequested, hasLink, rollbackOrigin, exposed>>

PublicHasLink == hasLink /\ (LegacyProjection \/ phase # "rollingBack")

ReadDuringRestoration ==
    /\ phase = "rollingBack"
    /\ restoring
    /\ exposed' = (exposed \/ PublicHasLink)
    /\ UNCHANGED <<phase, current, owned, cancelRequested, hasLink, overwritten, rollbackOrigin, restoring>>

Rollback ==
    /\ phase = "rollingBack"
    /\ restoring
    /\ phase' = "rolledBack"
    /\ current' = Disabled
    /\ hasLink' = FALSE
    /\ rollbackOrigin' = "idle"
    /\ restoring' = FALSE
    /\ UNCHANGED <<owned, cancelRequested, overwritten, exposed>>

RollbackFailure ==
    /\ phase = "rollingBack"
    /\ restoring
    /\ phase' = "partial"
    /\ owned' = IF Legacy THEN owned ELSE current
    /\ hasLink' = (Legacy /\ hasLink)
    /\ rollbackOrigin' = "idle"
    /\ restoring' = FALSE
    /\ UNCHANGED <<current, cancelRequested, overwritten, exposed>>

Expire ==
    /\ phase \in {"completed", "partial", "rolledBack"}
    /\ phase' = "expired"
    /\ hasLink' = FALSE
    /\ UNCHANGED <<current, owned, cancelRequested, overwritten, rollbackOrigin, restoring, exposed>>

Next ==
    \/ Start
    \/ RequestCancel
    \/ FinishActivation
    \/ \E route \in {NewFree, NewPair}: ChangeRoute(route)
    \/ BeginRollback
    \/ RejectRollback
    \/ StartRestoring
    \/ ReadDuringRestoration
    \/ Rollback
    \/ RollbackFailure
    \/ Expire

Spec == Init /\ [][Next]_vars

TypeOK ==
    /\ phase \in {"idle", "pending", "completed", "rollingBack", "partial", "rolledBack", "expired"}
    /\ current \in Routes
    /\ owned \in Routes
    /\ cancelRequested \in BOOLEAN
    /\ hasLink \in BOOLEAN
    /\ overwritten \in BOOLEAN
    /\ rollbackOrigin \in {"idle", "completed", "partial"}
    /\ restoring \in BOOLEAN
    /\ exposed \in BOOLEAN

RollbackPreservesNewerRoute == ~overwritten
NoLinkAfterPartialRollback == phase = "partial" => ~hasLink
NoLinkDuringRestoration == ~exposed
=============================================================================
