------------------------ MODULE BrokerQueueReservation ------------------------
EXTENDS Naturals, FiniteSets

CONSTANTS Legacy, Attempts, RequestIDs, Messages, Capacity
ASSUME /\ Legacy \in BOOLEAN
       /\ Capacity \in 1..Cardinality(Attempts)
       /\ RequestIDs # {}
       /\ Messages # {}

LogicalMessages == Messages \X (1..Cardinality(Attempts))
Association == [rpc: RequestIDs, msg: LogicalMessages]

VARIABLES held, accepted, started, inFlight, association, generation, latest,
          active, retired
vars == <<held, accepted, started, inFlight, association, generation, latest,
          active, retired>>

Init ==
    /\ held = {}
    /\ accepted = {}
    /\ started = {}
    /\ inFlight = {}
    /\ association = <<>>
    /\ generation = [m \in Messages |-> 0]
    /\ latest = {}
    /\ active = FALSE
    /\ retired = FALSE

Admit(attempt, request, message) ==
    LET known == <<message, generation[message]>> \in held
        nextGen == IF known THEN generation[message] ELSE generation[message] + 1
        logical == <<message, nextGen>>
    IN
    /\ ~retired
    /\ attempt \notin DOMAIN association
    /\ \A a \in inFlight : association[a].rpc # request
    /\ Cardinality(inFlight) < Capacity
    /\ (known \/ Cardinality(held) < Capacity)
    /\ held' = IF Legacy THEN {logical} ELSE held \cup {logical}
    /\ inFlight' = inFlight \cup {attempt}
    /\ association' = [a \in (DOMAIN association) \cup {attempt} |->
          IF a = attempt THEN [rpc |-> request, msg |-> logical] ELSE association[a]]
    /\ generation' = [generation EXCEPT ![message] = nextGen]
    /\ latest' = {attempt}
    /\ UNCHANGED <<accepted, started, active, retired>>

Acknowledge(attempt) ==
    LET logical == association[attempt].msg IN
    /\ ~retired
    /\ attempt \in inFlight
    /\ inFlight' = inFlight \ {attempt}
    /\ accepted' = IF logical \in started THEN accepted ELSE accepted \cup {logical}
    /\ UNCHANGED <<held, started, association, generation, latest, active, retired>>

RejectOrRollback(attempt) ==
    LET logical == association[attempt].msg
        remaining == inFlight \ {attempt}
        keep == logical \in accepted \/ (\E a \in remaining : association[a].msg = logical)
    IN
    /\ ~retired
    /\ attempt \in inFlight
    /\ inFlight' = remaining
    /\ held' = IF (IF Legacy THEN latest = {attempt} ELSE ~keep) THEN held \ {logical} ELSE held
    /\ UNCHANGED <<accepted, started, association, generation, latest, active, retired>>

Start(logical) ==
    /\ ~retired
    /\ ~active
    /\ logical \notin started
    /\ (logical \in accepted \/ (\E a \in inFlight : association[a].msg = logical))
    /\ active' = TRUE
    /\ started' = started \cup {logical}
    /\ held' = held \ {logical}
    /\ accepted' = accepted \ {logical}
    /\ UNCHANGED <<inFlight, association, generation, latest, retired>>

Finish ==
    /\ ~retired
    /\ active
    /\ active' = FALSE
    /\ UNCHANGED <<held, accepted, started, inFlight, association, generation, latest, retired>>

Retire ==
    /\ ~retired
    /\ held = {}
    /\ ~active
    /\ retired' = TRUE
    /\ UNCHANGED <<held, accepted, started, inFlight, association, generation, latest, active>>

Next ==
    \/ \E a \in Attempts, r \in RequestIDs, m \in Messages : Admit(a, r, m)
    \/ \E a \in Attempts : Acknowledge(a) \/ RejectOrRollback(a)
    \/ \E logical \in LogicalMessages : Start(logical)
    \/ Finish
    \/ Retire

Spec == Init /\ [][Next]_vars

TypeOK ==
    /\ held \subseteq LogicalMessages
    /\ accepted \subseteq LogicalMessages
    /\ started \subseteq LogicalMessages
    /\ inFlight \subseteq Attempts
    /\ association \in [(DOMAIN association) -> Association]
    /\ DOMAIN association \subseteq Attempts
    /\ generation \in [Messages -> 0..Cardinality(Attempts)]
    /\ latest \subseteq Attempts
    /\ Cardinality(latest) <= 1
    /\ active \in BOOLEAN
    /\ retired \in BOOLEAN

WithinBudget ==
    /\ Cardinality(inFlight) <= Capacity
    /\ Cardinality(held) <= Capacity

AcceptedWorkHeld == accepted \subseteq held

PendingWorkHeld ==
    \A a \in inFlight : association[a].msg \notin started => association[a].msg \in held

NoUnobservedAcceptedWork == retired => accepted = {}
NoDoublePendingRPC == \A a, b \in inFlight : a # b => association[a].rpc # association[b].rpc
=============================================================================
