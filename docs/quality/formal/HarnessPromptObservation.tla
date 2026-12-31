---------------------- MODULE HarnessPromptObservation -----------------------
EXTENDS Naturals, FiniteSets

CONSTANTS Legacy, Attempts
ASSUME /\ Legacy \in BOOLEAN
       /\ Cardinality(Attempts) >= 2

VARIABLES outcome, watching, journaled, armed, ended, notified
vars == <<outcome, watching, journaled, armed, ended, notified>>

Outcomes == {"unused", "waiting", "possible", "rejected"}

Init ==
    /\ outcome = [attempt \in Attempts |-> "unused"]
    /\ watching = FALSE
    /\ journaled = FALSE
    /\ armed = FALSE
    /\ ended = FALSE
    /\ notified = FALSE

NeedsObservation(result) == \E attempt \in Attempts : result[attempt] \in {"waiting", "possible"}

Begin(attempt) ==
    /\ ~journaled
    /\ outcome[attempt] = "unused"
    /\ outcome' = [outcome EXCEPT ![attempt] = "waiting"]
    /\ watching' = TRUE
    /\ UNCHANGED <<journaled, armed, ended, notified>>

PossibleAcceptance(attempt) ==
    /\ outcome[attempt] = "waiting"
    /\ outcome' = [outcome EXCEPT ![attempt] = "possible"]
    /\ UNCHANGED <<watching, journaled, armed, ended, notified>>

Reject(attempt) ==
    /\ outcome[attempt] = "waiting"
    /\ outcome' = [outcome EXCEPT ![attempt] = "rejected"]
    /\ watching' = IF journaled THEN watching ELSE (~Legacy /\ NeedsObservation(outcome'))
    /\ UNCHANGED <<journaled, armed, ended, notified>>

ObserveMessage ==
    /\ ~journaled
    /\ NeedsObservation(outcome)
    /\ journaled' = TRUE
    /\ armed' = watching
    /\ UNCHANGED <<outcome, watching, ended, notified>>

TurnEnds ==
    /\ journaled
    /\ ~ended
    /\ ended' = TRUE
    /\ notified' = armed
    /\ armed' = FALSE
    /\ watching' = FALSE
    /\ UNCHANGED <<outcome, journaled>>

Next ==
    \/ \E a \in Attempts : Begin(a) \/ PossibleAcceptance(a) \/ Reject(a)
    \/ ObserveMessage
    \/ TurnEnds

Spec == Init /\ [][Next]_vars

TypeOK ==
    /\ outcome \in [Attempts -> Outcomes]
    /\ watching \in BOOLEAN
    /\ journaled \in BOOLEAN
    /\ armed \in BOOLEAN
    /\ ended \in BOOLEAN
    /\ notified \in BOOLEAN

ActiveWorkKeepsObserver == (~journaled /\ NeedsObservation(outcome)) => watching
ObservedTurnCompletionNotified == ended => notified
=============================================================================
