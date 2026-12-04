---------------------- MODULE ActivityTurnIdentity -------------------------
EXTENDS Naturals

\* One runtime/thread with three possible turn IDs, fewer than the per-thread
\* retention limit. Commands without a turn ID are checked in Go tests.
CONSTANTS Turns, GuardTurnIdentity
ASSUME /\ Turns # {}
       /\ 0 \notin Turns
       /\ GuardTurnIdentity \in BOOLEAN

VARIABLES phase, current, retired, waiting
vars == <<phase, current, retired, waiting>>

Init ==
    /\ phase = "unknown"
    /\ current = 0
    /\ retired = {}
    /\ waiting = FALSE

Retire(turn) == IF turn = 0 THEN retired ELSE retired \cup {turn}

Start(turn) ==
    IF (GuardTurnIdentity /\ turn \in retired) \/
       (phase = "active" /\ (~GuardTurnIdentity \/ turn = current))
    THEN UNCHANGED vars
    ELSE /\ phase' = "active"
         /\ current' = turn
         /\ retired' = IF phase = "active" THEN Retire(current) ELSE retired
         /\ waiting' = FALSE

OtherThanActive(turn) ==
    phase = "active" /\ current # turn

Complete(turn) ==
    IF GuardTurnIdentity /\ turn # current /\
       (turn \in retired \/ OtherThanActive(turn))
    THEN /\ retired' = Retire(turn)
         /\ UNCHANGED <<phase, current, waiting>>
    ELSE /\ phase' = "terminal"
         /\ current' = turn
         /\ retired' = Retire(turn)
         /\ waiting' = FALSE

AwaitUser ==
    /\ phase = "active"
    /\ waiting' = TRUE
    /\ UNCHANGED <<phase, current, retired>>

Next ==
    \/ \E turn \in Turns : Start(turn) \/ Complete(turn)
    \/ AwaitUser

Spec == Init /\ [][Next]_vars

TypeOK ==
    /\ phase \in {"unknown", "active", "terminal"}
    /\ current \in Turns \cup {0}
    /\ retired \subseteq Turns
    /\ waiting \in BOOLEAN

RetiredTurnNeverRestarts ==
    phase = "active" => current \notin retired

MatchingTerminalEventsOnly ==
    \A turn \in Turns :
        (OtherThanActive(turn) /\ Complete(turn)) =>
            UNCHANGED <<phase, current, waiting>>

OtherTurnCannotEndActiveTurn == [][MatchingTerminalEventsOnly]_vars

=============================================================================
