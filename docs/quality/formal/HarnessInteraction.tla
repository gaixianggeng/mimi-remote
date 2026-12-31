------------------------- MODULE HarnessInteraction --------------------------
EXTENDS Naturals

CONSTANTS LegacySubmit, LegacySettlement, MaxDelivery
ASSUME /\ LegacySubmit \in BOOLEAN
       /\ LegacySettlement \in BOOLEAN
       /\ MaxDelivery \in Nat \ {0}

VARIABLES binding, entry, generation, attempt, claimed, authorized, sentAfterCancel, erasedReplacement
vars == <<binding, entry, generation, attempt, claimed, authorized, sentAfterCancel, erasedReplacement>>

Init ==
    /\ binding = "open"
    /\ entry = "absent"
    /\ generation = 0
    /\ attempt = "idle"
    /\ claimed = 0
    /\ authorized = FALSE
    /\ sentAfterCancel = FALSE
    /\ erasedReplacement = FALSE

Deliver ==
    /\ binding = "open"
    /\ entry = "absent"
    /\ generation < MaxDelivery
    /\ entry' = "pending"
    /\ generation' = generation + 1
    /\ UNCHANGED <<binding, attempt, claimed, authorized, sentAfterCancel, erasedReplacement>>

Claim ==
    /\ binding = "open"
    /\ entry = "pending"
    /\ attempt = "idle"
    /\ attempt' = "preparing"
    /\ claimed' = generation
    /\ authorized' = FALSE
    /\ UNCHANGED <<binding, entry, generation, sentAfterCancel, erasedReplacement>>

Authorize ==
    /\ attempt = "preparing"
    /\ ~authorized
    /\ authorized' = TRUE
    /\ UNCHANGED <<binding, entry, generation, attempt, claimed, sentAfterCancel, erasedReplacement>>

CurrentClaim == binding = "open" /\ entry = "pending" /\ generation = claimed

Submit ==
    /\ attempt = "preparing"
    /\ authorized
    /\ IF LegacySubmit THEN binding = "open" ELSE CurrentClaim
    /\ attempt' = "submitted"
    /\ sentAfterCancel' = (sentAfterCancel \/ ~CurrentClaim)
    /\ UNCHANGED <<binding, entry, generation, claimed, authorized, erasedReplacement>>

AbortPreparation ==
    /\ attempt = "preparing"
    /\ (binding = "closed" \/ (~LegacySubmit /\ authorized /\ ~CurrentClaim))
    /\ attempt' = "idle"
    /\ UNCHANGED <<binding, entry, generation, claimed, authorized, sentAfterCancel, erasedReplacement>>

Cancel ==
    /\ binding = "open"
    /\ entry = "pending"
    /\ entry' = "terminal"
    /\ UNCHANGED <<binding, generation, attempt, claimed, authorized, sentAfterCancel, erasedReplacement>>

Expire ==
    /\ entry = "terminal"
    /\ entry' = "absent"
    /\ UNCHANGED <<binding, generation, attempt, claimed, authorized, sentAfterCancel, erasedReplacement>>

Accept ==
    /\ attempt = "submitted"
    /\ attempt' = "idle"
    /\ entry' = IF LegacySettlement \/ (entry = "pending" /\ generation = claimed)
                THEN "terminal" ELSE entry
    /\ erasedReplacement' = (erasedReplacement \/ (LegacySettlement /\ entry = "pending" /\ generation # claimed))
    /\ UNCHANGED <<binding, generation, claimed, authorized, sentAfterCancel>>

Reject ==
    /\ attempt = "submitted"
    /\ attempt' = "idle"
    /\ UNCHANGED <<binding, entry, generation, claimed, authorized, sentAfterCancel, erasedReplacement>>

Shutdown ==
    /\ binding = "open"
    /\ binding' = "closed"
    /\ UNCHANGED <<entry, generation, attempt, claimed, authorized, sentAfterCancel, erasedReplacement>>

Next ==
    \/ Deliver
    \/ Claim
    \/ Authorize
    \/ Cancel
    \/ Expire
    \/ Submit
    \/ AbortPreparation
    \/ Accept
    \/ Reject
    \/ Shutdown

Spec == Init /\ [][Next]_vars

TypeOK ==
    /\ binding \in {"open", "closed"}
    /\ entry \in {"absent", "pending", "terminal"}
    /\ generation \in 0..MaxDelivery
    /\ attempt \in {"idle", "preparing", "submitted"}
    /\ claimed \in 0..generation
    /\ authorized \in BOOLEAN
    /\ sentAfterCancel \in BOOLEAN
    /\ erasedReplacement \in BOOLEAN

NoSubmitAfterKnownCancellation == ~sentAfterCancel
NoOldSettlementErasesReplacement == ~erasedReplacement
=============================================================================
