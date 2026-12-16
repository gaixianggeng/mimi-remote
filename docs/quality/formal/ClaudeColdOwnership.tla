------------------------- MODULE ClaudeColdOwnership -------------------------
CONSTANT RecheckLocal
VARIABLES external, known, local, scan
vars == <<external, known, local, scan>>

Init ==
    /\ external = FALSE
    /\ known = FALSE
    /\ local = "starting"
    /\ scan = "idle"

ChangeRegistry ==
    /\ external' = ~external
    /\ UNCHANGED <<known, local, scan>>

ProcessReady ==
    /\ local = "starting"
    /\ local' = "live"
    /\ UNCHANGED <<external, known, scan>>

\* The callback can still be publishing a holder when local startup finishes.
Observe ==
    /\ scan = "idle"
    /\ external # known \/ (RecheckLocal /\ external /\ local = "live")
    /\ scan' = IF ~external THEN "release"
               ELSE IF local = "live" THEN "confirm" ELSE "publish"
    /\ UNCHANGED <<external, known, local>>

Finish ==
    /\ scan # "idle"
    /\ scan' = "idle"
    /\ known' = CASE scan = "release" -> FALSE
                  [] scan = "confirm" /\ ~external -> known
                  [] OTHER -> TRUE
    /\ local' = IF scan = "confirm" /\ external THEN "yielded" ELSE local
    /\ UNCHANGED external

Next == ChangeRegistry \/ ProcessReady \/ Observe \/ Finish
Spec == Init /\ [][Next]_vars /\ WF_vars(Observe) /\ WF_vars(Finish)

YieldOnlyToCurrent == [][(local # "yielded" /\ local' = "yielded") => external]_vars
StableHolderExcludesLocal == <>[]external => <>[](local # "live")
=============================================================================
