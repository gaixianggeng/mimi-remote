------------------------- MODULE AgyReplayCapture -------------------------
EXTENDS Naturals, FiniteSets

CONSTANTS History, SameScope, OtherScope, ExclusiveReplay
Requests == {History, SameScope, OtherScope}
NoOwner == "none"
Scope(request) == IF request = OtherScope THEN "other" ELSE "same"

VARIABLES phase, owner, previousOwner, closed
vars == <<phase, owner, previousOwner, closed>>

Init ==
    /\ phase = [request \in Requests |-> "new"]
    /\ owner = NoOwner
    /\ previousOwner = [request \in Requests |-> NoOwner]
    /\ closed = FALSE

Request(request) ==
    /\ ~closed
    /\ phase[request] = "new"
    /\ IF ~ExclusiveReplay \/ owner = NoOwner
          THEN /\ owner' = request
               /\ previousOwner' = [previousOwner EXCEPT ![request] = owner]
               /\ phase' = [phase EXCEPT ![request] = "loading"]
          ELSE /\ UNCHANGED <<owner, previousOwner>>
               /\ phase' = [phase EXCEPT ![request] =
                    IF phase[owner] = "loading" /\ Scope(request) = Scope(owner)
                    THEN "joined"
                    ELSE "queued"]
    /\ UNCHANGED closed

Promote(request) ==
    /\ ~closed
    /\ owner = NoOwner
    /\ phase[request] = "queued"
    /\ owner' = request
    /\ phase' = [phase EXCEPT ![request] = "loading"]
    /\ UNCHANGED <<previousOwner, closed>>

BeginCleanup ==
    /\ owner = History
    /\ phase[History] = "loading"
    /\ \A request \in Requests : phase[request] # "joined"
    /\ phase' = [phase EXCEPT ![History] = "cleaning"]
    /\ UNCHANGED <<owner, previousOwner, closed>>

Finish(request) ==
    /\ phase[request] \in {"loading", "cleaning"}
    /\ phase' = [entry \in Requests |->
         IF entry = request \/ (owner = request /\ phase[entry] = "joined")
         THEN "finished"
         ELSE phase[entry]]
    /\ owner' = IF request # owner THEN owner ELSE
         IF ExclusiveReplay THEN NoOwner ELSE previousOwner[request]
    /\ UNCHANGED <<previousOwner, closed>>

Timeout(request) ==
    /\ phase[request] \in {"queued", "joined"}
    /\ phase' = [phase EXCEPT ![request] = "cancelled"]
    /\ UNCHANGED <<owner, previousOwner, closed>>

Close ==
    /\ ~closed
    /\ closed' = TRUE
    /\ owner' = NoOwner
    /\ phase' = [request \in Requests |->
         IF phase[request] \in {"queued", "joined", "loading", "cleaning"}
         THEN "cancelled"
         ELSE phase[request]]
    /\ UNCHANGED previousOwner

Next ==
    \/ \E request \in Requests : Request(request) \/ Promote(request) \/ Finish(request) \/ Timeout(request)
    \/ BeginCleanup
    \/ Close

Spec == Init /\ [][Next]_vars

TypeOK ==
    /\ phase \in [Requests -> {"new", "queued", "joined", "loading", "cleaning", "finished", "cancelled"}]
    /\ owner \in Requests \cup {NoOwner}
    /\ previousOwner \in [Requests -> Requests \cup {NoOwner}]
    /\ closed \in BOOLEAN

CaptureHasLiveOwner ==
    IF owner = NoOwner THEN TRUE ELSE phase[owner] \in {"loading", "cleaning"}

OneActiveReplayPerSession ==
    Cardinality({request \in Requests : phase[request] \in {"loading", "cleaning"}}) <= 1

ClosedTransportHasNoWaitingReplay ==
    closed => \A request \in Requests : phase[request] \notin {"queued", "joined", "loading", "cleaning"}

=============================================================================
