---------------------------- MODULE MacPairingEnable ----------------------------
CONSTANT Legacy

VARIABLES window, owner, busy, assessment, errorOwner
vars == <<window, owner, busy, assessment, errorOwner>>

Init ==
    /\ window = "original"
    /\ owner = "none"
    /\ busy = FALSE
    /\ assessment = "unready"
    /\ errorOwner = "none"

Enable ==
    /\ window = "original" /\ owner = "none"
    /\ owner' = window /\ busy' = TRUE
    /\ UNCHANGED <<window, assessment, errorOwner>>

Leave ==
    /\ window = "original"
    /\ window' = "closed"
    /\ assessment' = "unready" /\ errorOwner' = "none"
    /\ UNCHANGED <<owner, busy>>

Reopen ==
    /\ window = "closed"
    /\ window' = "replacement" /\ assessment' = "needsCheck"
    /\ UNCHANGED <<owner, busy, errorOwner>>

Preflight ==
    /\ window = "replacement" /\ assessment = "needsCheck"
    /\ assessment' = IF busy THEN "readyDuringEnable" ELSE "canIssue"
    /\ UNCHANGED <<window, owner, busy, errorOwner>>

FinishEnable(failed) ==
    /\ busy
    /\ busy' = FALSE
    /\ errorOwner' = IF failed /\ (Legacy \/ owner = window) THEN owner ELSE errorOwner
    /\ assessment' = IF window = "replacement" /\ (~Legacy \/ ~failed)
                      THEN "needsCheck"
                      ELSE assessment
    /\ UNCHANGED <<window, owner>>

Next ==
    Enable \/ Leave \/ Reopen \/ Preflight \/ FinishEnable(TRUE) \/ FinishEnable(FALSE)

Spec == Init /\ [][Next]_vars
NoRetiredEnableError == window = "replacement" => errorOwner = "none"
SettledEnableAllowsNewCheck ==
    (window = "replacement" /\ ~busy) => assessment \in {"needsCheck", "canIssue"}
=============================================================================
