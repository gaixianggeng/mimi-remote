---------------------- MODULE HarnessFollowRetirement ------------------------
CONSTANTS LegacyEnd, LegacySlot
ASSUME /\ LegacyEnd \in BOOLEAN
       /\ LegacySlot \in BOOLEAN

VARIABLES registered, oldSocket, oldSlot, endSent, otherSocket, reopened, rejectedByOld
vars == <<registered, oldSocket, oldSlot, endSent, otherSocket, reopened, rejectedByOld>>

(* One global follow slot. The old socket is the local upstream connection;
   external processing after its local close is outside this model. *)
Init ==
    /\ registered = TRUE
    /\ oldSocket = TRUE
    /\ oldSlot = TRUE
    /\ endSent = FALSE
    /\ otherSocket = FALSE
    /\ reopened = FALSE
    /\ rejectedByOld = FALSE

Retire ==
    /\ registered
    /\ registered' = FALSE
    /\ oldSlot' = IF LegacySlot THEN FALSE ELSE oldSlot
    /\ UNCHANGED <<oldSocket, endSent, otherSocket, reopened, rejectedByOld>>

CloseUpstream ==
    /\ ~registered
    /\ oldSocket
    /\ oldSocket' = FALSE
    /\ oldSlot' = FALSE
    /\ UNCHANGED <<registered, endSent, otherSocket, reopened, rejectedByOld>>

SendEnd ==
    /\ ~endSent
    /\ (LegacyEnd \/ (~registered /\ ~oldSlot /\ ~oldSocket))
    /\ endSent' = TRUE
    /\ UNCHANGED <<registered, oldSocket, oldSlot, otherSocket, reopened, rejectedByOld>>

OpenAnotherPhone ==
    /\ ~oldSlot
    /\ ~otherSocket
    /\ ~reopened
    /\ otherSocket' = TRUE
    /\ UNCHANGED <<registered, oldSocket, oldSlot, endSent, reopened, rejectedByOld>>

ReopenSameID ==
    /\ endSent
    /\ ~otherSocket
    /\ ~reopened
    /\ ~rejectedByOld
    /\ reopened' = (~registered /\ ~oldSlot)
    /\ rejectedByOld' = (registered \/ oldSlot)
    /\ UNCHANGED <<registered, oldSocket, oldSlot, endSent, otherSocket>>

Next ==
    \/ Retire
    \/ CloseUpstream
    \/ SendEnd
    \/ OpenAnotherPhone
    \/ ReopenSameID

Spec == Init /\ [][Next]_vars

TypeOK == \A v \in {registered, oldSocket, oldSlot, endSent, otherSocket, reopened, rejectedByOld} : v \in BOOLEAN
EndAllowsImmediateReopen == ~rejectedByOld
PhysicalFollowCapacity == ~(oldSocket /\ (otherSocket \/ reopened))
=============================================================================
