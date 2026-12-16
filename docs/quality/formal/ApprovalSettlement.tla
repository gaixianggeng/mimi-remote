-------------------------- MODULE ApprovalSettlement --------------------------
CONSTANT Legacy
ASSUME Legacy \in BOOLEAN

VARIABLES action, localWrite, receipt, badReceipt
vars == <<action, localWrite, receipt, badReceipt>>

Init ==
    /\ action = "pending"
    /\ localWrite = "idle"
    /\ receipt = "none"
    /\ badReceipt = FALSE

Begin ==
    /\ action = "pending"
    /\ localWrite = "idle"
    /\ action' = "executing"
    /\ localWrite' = "writing"
    /\ UNCHANGED <<receipt, badReceipt>>

WriteReturns ==
    /\ localWrite = "writing"
    /\ localWrite' = "written"
    /\ UNCHANGED <<action, receipt, badReceipt>>

Revoke ==
    /\ action \in {"pending", "executing"}
    /\ action' = "revoked"
    /\ UNCHANGED <<localWrite, receipt, badReceipt>>

Expire ==
    /\ action \in {"pending", "executing"}
    /\ action' = "expired"
    /\ UNCHANGED <<localWrite, receipt, badReceipt>>

Settle ==
    /\ localWrite = "written"
    /\ localWrite' = "done"
    /\ action' = IF action = "executing" THEN "recorded" ELSE action
    /\ receipt' = IF Legacy \/ action = "executing" THEN "proceed" ELSE "gone"
    /\ badReceipt' = (Legacy /\ action # "executing")

Next == Begin \/ WriteReturns \/ Revoke \/ Expire \/ Settle
Spec == Init /\ [][Next]_vars

TypeOK ==
    /\ action \in {"pending", "executing", "revoked", "expired", "recorded"}
    /\ localWrite \in {"idle", "writing", "written", "done"}
    /\ receipt \in {"none", "proceed", "gone"}
    /\ badReceipt \in BOOLEAN

ProceedRequiresSettlement == ~badReceipt
=============================================================================
