------------------------- MODULE ActivityDelivery -------------------------
EXTENDS Naturals

\* One installation ID with two distinct in-memory registration lifetimes.
\* A removed registration can still have a provider call in progress.
CONSTANTS MaxGeneration, OwnerGuard

ASSUME /\ MaxGeneration \in Nat \ {0}
       /\ OwnerGuard \in BOOLEAN

VARIABLES generation, registered, inFlight, providerCalls, backoff
vars == <<generation, registered, inFlight, providerCalls, backoff>>

Init ==
    /\ generation = 0
    /\ registered = FALSE
    /\ inFlight = FALSE
    /\ providerCalls = [g \in 1..MaxGeneration |-> 0]
    /\ backoff = FALSE

Register ==
    /\ ~registered
    /\ generation < MaxGeneration
    /\ generation' = generation + 1
    /\ registered' = TRUE
    /\ UNCHANGED <<inFlight, providerCalls, backoff>>

Remove ==
    /\ registered
    /\ registered' = FALSE
    /\ inFlight' = FALSE
    /\ backoff' = FALSE
    /\ UNCHANGED <<generation, providerCalls>>

Emit ==
    /\ registered
    /\ ~inFlight
    /\ ~backoff
    /\ providerCalls[generation] < 2
    /\ providerCalls' = [providerCalls EXCEPT ![generation] = @ + 1]
    /\ inFlight' = TRUE
    /\ UNCHANGED <<generation, registered, backoff>>

Complete(owner, retryable) ==
    /\ providerCalls[owner] > 0
    /\ providerCalls' = [providerCalls EXCEPT ![owner] = @ - 1]
    /\ IF registered /\ (~OwnerGuard \/ owner = generation)
          THEN /\ inFlight' = FALSE
               /\ backoff' = retryable
          ELSE UNCHANGED <<inFlight, backoff>>
    /\ UNCHANGED <<generation, registered>>

BackoffElapsed ==
    /\ registered
    /\ backoff
    /\ backoff' = FALSE
    /\ UNCHANGED <<generation, registered, inFlight, providerCalls>>

Next ==
    \/ Register
    \/ Remove
    \/ Emit
    \/ \E owner \in 1..MaxGeneration, outcome \in BOOLEAN : Complete(owner, outcome)
    \/ BackoffElapsed

Spec == Init /\ [][Next]_vars

TypeOK ==
    /\ generation \in 0..MaxGeneration
    /\ registered \in BOOLEAN
    /\ inFlight \in BOOLEAN
    /\ providerCalls \in [1..MaxGeneration -> 0..2]
    /\ backoff \in BOOLEAN

CurrentFlightMatchesProvider ==
    IF registered THEN inFlight = (providerCalls[generation] > 0)
                  ELSE ~inFlight

CurrentDeliveryIsSerialized ==
    IF registered THEN providerCalls[generation] <= 1 ELSE TRUE

ValidRetryChange ==
    (registered /\ generation' = generation /\ ~backoff /\ backoff') =>
        providerCalls'[generation] < providerCalls[generation]

RetryBelongsToCurrentRegistration == [][ValidRetryChange]_vars

=============================================================================
