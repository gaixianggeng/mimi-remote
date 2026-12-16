----------------------- MODULE BridgeSessionRetention -----------------------
EXTENDS Naturals

CONSTANTS RetainPending, GuardAdmission, MaxGeneration
Generations == 1..MaxGeneration

VARIABLES mode, generation, attached, pending, expired, cleaned, reaped, subscribed, staleAdmission
vars == <<mode, generation, attached, pending, expired, cleaned, reaped, subscribed, staleAdmission>>

Init ==
    /\ mode \in {"anonymous", "named"}
    /\ generation = 1
    /\ attached = TRUE
    /\ pending = {}
    /\ expired = FALSE
    /\ cleaned = FALSE
    /\ reaped = FALSE
    /\ subscribed = FALSE
    /\ staleAdmission = FALSE

Admit(connection) ==
    /\ attached
    /\ connection <= generation
    /\ connection \notin pending
    /\ (~GuardAdmission \/ connection = generation)
    /\ pending' = pending \cup {connection}
    /\ staleAdmission' = (staleAdmission \/ connection # generation)
    /\ UNCHANGED <<mode, generation, attached, expired, cleaned, reaped, subscribed>>

Reconnect ==
    /\ mode = "named"
    /\ ~reaped
    /\ generation < MaxGeneration
    /\ generation' = generation + 1
    /\ attached' = TRUE
    /\ expired' = FALSE
    /\ UNCHANGED <<mode, pending, cleaned, reaped, subscribed, staleAdmission>>

Detach(connection) ==
    /\ connection <= generation
    /\ attached' = (attached /\ connection # generation)
    /\ UNCHANGED <<mode, generation, pending, expired, cleaned, reaped, subscribed, staleAdmission>>

Finish(connection) ==
    /\ connection \in pending
    /\ pending' = pending \ {connection}
    /\ subscribed' = TRUE
    /\ UNCHANGED <<mode, generation, attached, expired, cleaned, reaped, staleAdmission>>

CleanupAnonymous ==
    /\ mode = "anonymous"
    /\ ~attached
    /\ ~cleaned
    /\ (~RetainPending \/ pending = {})
    /\ cleaned' = TRUE
    /\ subscribed' = FALSE
    /\ UNCHANGED <<mode, generation, attached, pending, expired, reaped, staleAdmission>>

IdleTTL ==
    /\ mode = "named"
    /\ ~attached
    /\ expired' = TRUE
    /\ UNCHANGED <<mode, generation, attached, pending, cleaned, reaped, subscribed, staleAdmission>>

ReapNamed ==
    /\ mode = "named"
    /\ ~attached
    /\ expired
    /\ ~reaped
    /\ (~RetainPending \/ pending = {})
    /\ reaped' = TRUE
    /\ subscribed' = FALSE
    /\ UNCHANGED <<mode, generation, attached, pending, expired, cleaned, staleAdmission>>

Next ==
    \/ Reconnect
    \/ \E connection \in Generations : Admit(connection) \/ Detach(connection) \/ Finish(connection)
    \/ CleanupAnonymous
    \/ IdleTTL
    \/ ReapNamed

Spec == Init /\ [][Next]_vars

TypeOK ==
    /\ mode \in {"named", "anonymous"}
    /\ generation \in Generations
    /\ pending \subseteq 1..generation
    /\ <<attached, expired, cleaned, reaped, subscribed, staleAdmission>> \in BOOLEAN \X BOOLEAN \X BOOLEAN \X BOOLEAN \X BOOLEAN \X BOOLEAN

AnonymousCleanupIsFinal ==
    cleaned => ~subscribed

NamedReaperPreservesInFlightRequests ==
    reaped => pending = {}

OnlyCurrentConnectionStartsNewRequests == ~staleAdmission

=============================================================================
