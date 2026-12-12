---------------------- MODULE AgyConflictCancellation ----------------------
CONSTANT ArmTimeout
VARIABLES phase, timer, leased, pending, retired, output
vars == <<phase, timer, leased, pending, retired, output>>

Init ==
    /\ phase = "running"
    /\ timer = FALSE
    /\ leased = TRUE
    /\ pending = TRUE
    /\ retired = FALSE
    /\ output = FALSE

Conflict ==
    /\ phase = "running"
    /\ phase' = "cancelling"
    /\ timer' = ArmTimeout
    /\ UNCHANGED <<leased, pending, retired, output>>

\* The old ACP may keep streaming and never acknowledge session/cancel.
Stream ==
    /\ pending
    /\ output' = ~output
    /\ UNCHANGED <<phase, timer, leased, pending, retired>>

Settle ==
    /\ phase' = "failed"
    /\ timer' = FALSE
    /\ leased' = FALSE
    /\ UNCHANGED output

Timeout ==
    /\ phase = "cancelling" /\ timer
    /\ Settle
    /\ retired' = TRUE
    /\ UNCHANGED pending

Reply ==
    /\ pending /\ phase # "running"
    /\ pending' = FALSE
    /\ IF phase = "cancelling" THEN Settle ELSE UNCHANGED <<phase, timer, leased, output>>
    /\ UNCHANGED retired

Restart ==
    /\ phase = "failed"
    /\ phase' = "replacement"
    /\ UNCHANGED <<timer, leased, pending, retired, output>>

Next == Conflict \/ Stream \/ Timeout \/ Reply \/ Restart
Spec == Init /\ [][Next]_vars /\ WF_vars(Timeout)

SettledReleasesLease == phase \in {"failed", "replacement"} => ~leased /\ ~timer
NoLateSettlement == [][phase = "replacement" => phase' = "replacement"]_vars
ConflictSettles == phase = "cancelling" ~> phase = "failed"
=============================================================================
