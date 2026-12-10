----------------------- MODULE ApprovalDeviceSnapshot ------------------------
CONSTANT Legacy
ASSUME Legacy \in BOOLEAN

VARIABLES devices, returned, captured
vars == <<devices, returned, captured>>

Init ==
    /\ devices = <<"first", "second">>
    /\ returned = <<>>
    /\ captured = <<>>

Read ==
    /\ captured = <<>>
    /\ returned' = devices
    /\ captured' = devices
    /\ UNCHANGED devices

RevokeFirst ==
    /\ devices = <<"first", "second">>
    /\ devices' = <<"second">>
    /\ returned' = IF Legacy /\ returned = <<"first", "second">>
                   THEN <<"second", "second">> ELSE returned
    /\ UNCHANGED captured

Next == Read \/ RevokeFirst
Spec == Init /\ [][Next]_vars

ReturnedSnapshotIsImmutable == returned = captured
=============================================================================
