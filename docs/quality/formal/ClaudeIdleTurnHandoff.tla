----------------------- MODULE ClaudeIdleTurnHandoff -----------------------
CONSTANTS WaitForDrain, HonorRevocation

VARIABLES process, turn, revoked, enqueued
vars == <<process, turn, revoked, enqueued>>

\* One warm query and one subsequent startTurn. The pump may finish later
\* than stopQuery closes the input. Reservation and selecting the existing
\* query or waiting for its stop are synchronous before ensureQuery yields.
Init ==
    /\ process = "warm"
    /\ turn = "none"
    /\ revoked = FALSE
    /\ enqueued = FALSE

IdleClose ==
    /\ process = "warm"
    /\ turn = "none"
    /\ process' = "draining"
    /\ UNCHANGED <<turn, revoked, enqueued>>

Reserve ==
    /\ turn = "none"
    /\ ~revoked
    /\ turn' =
        CASE process = "down" -> "needs-query"
          [] process = "draining" /\ WaitForDrain -> "waiting"
          [] OTHER -> "ready"
    /\ UNCHANGED <<process, revoked, enqueued>>

\* An explicit yield or close can supersede an outstanding idle close.
Revoke ==
    /\ process = "draining"
    /\ ~revoked
    /\ revoked' = TRUE
    /\ UNCHANGED <<process, turn, enqueued>>

PumpFinishes ==
    /\ process = "draining"
    /\ process' = "down"
    /\ UNCHANGED <<turn, revoked, enqueued>>

ContinueAfterDrain ==
    /\ process = "down"
    /\ turn = "waiting"
    /\ turn' = IF HonorRevocation /\ revoked THEN "refused" ELSE "needs-query"
    /\ UNCHANGED <<process, revoked, enqueued>>

OpenReplacement ==
    /\ process = "down"
    /\ turn = "needs-query"
    /\ process' = "replacement"
    /\ turn' = "ready"
    /\ UNCHANGED <<revoked, enqueued>>

Commit ==
    /\ turn = "ready"
    /\ turn' = IF process = "down" THEN "refused" ELSE "started"
    \* Legacy publication could precede an unsuccessful push to the closed
    \* queue. The fixed path has no ready reservation against draining input.
    /\ enqueued' = (process \in {"warm", "replacement"})
    /\ UNCHANGED <<process, revoked>>

Next ==
    \/ IdleClose
    \/ Reserve
    \/ Revoke
    \/ PumpFinishes
    \/ ContinueAfterDrain
    \/ OpenReplacement
    \/ Commit

Spec == Init /\ [][Next]_vars

\* A stopped SDK pump exits. Unblocked local continuation actions run.
FairSpec ==
    /\ Spec
    /\ WF_vars(PumpFinishes)
    /\ WF_vars(ContinueAfterDrain)
    /\ WF_vars(OpenReplacement)
    /\ WF_vars(Commit)

TypeOK ==
    /\ process \in {"warm", "draining", "down", "replacement"}
    /\ turn \in {"none", "ready", "waiting", "needs-query", "started", "refused"}
    /\ revoked \in BOOLEAN
    /\ enqueued \in BOOLEAN

StartedHasEnqueuedInput == turn = "started" => enqueued
RevokedIdleStopDoesNotReopen == revoked => process # "replacement"
ReservationSettles ==
    (turn \in {"ready", "waiting", "needs-query"}) ~> (turn \in {"started", "refused"})
UncontestedReservationStarts ==
    ([]~revoked /\ <>(turn # "none")) => <>(turn = "started")

=============================================================================
