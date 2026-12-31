------------------------ MODULE ManagedProcessShutdown ------------------------
CONSTANTS Callers, Legacy
ASSUME /\ Callers # {}
       /\ Legacy \in BOOLEAN

VARIABLES reaped, stopRequested, caller
vars == <<reaped, stopRequested, caller>>
CallStates == {"idle", "waiting", "canceled", "success"}

Init ==
    /\ reaped = FALSE
    /\ stopRequested = FALSE
    /\ caller = [c \in Callers |-> "idle"]

Range == {caller[c] : c \in Callers}

Shutdown(c) ==
    /\ caller[c] = "idle"
    /\ caller' = [caller EXCEPT ![c] =
         IF reaped \/ (Legacy /\ stopRequested /\ "canceled" \in Range)
         THEN "success" ELSE "waiting"]
    /\ stopRequested' = (stopRequested \/ ~reaped)
    /\ UNCHANGED reaped

Cancel(c) ==
    /\ caller[c] = "waiting"
    /\ caller' = [caller EXCEPT ![c] = "canceled"]
    /\ UNCHANGED <<reaped, stopRequested>>

Exit ==
    /\ ~reaped
    /\ reaped' = TRUE
    /\ UNCHANGED <<stopRequested, caller>>

ObserveExit(c) ==
    /\ reaped /\ caller[c] = "waiting"
    /\ caller' = [caller EXCEPT ![c] = "success"]
    /\ UNCHANGED <<reaped, stopRequested>>

Next ==
    \/ Exit
    \/ \E c \in Callers : Shutdown(c) \/ Cancel(c) \/ ObserveExit(c)

Spec == Init /\ [][Next]_vars
FairSpec == Spec /\ \A c \in Callers : WF_vars(ObserveExit(c))

TypeOK ==
    /\ reaped \in BOOLEAN
    /\ stopRequested \in BOOLEAN
    /\ caller \in [Callers -> CallStates]

SuccessMeansReaped == "success" \in Range => reaped
WaitersObserveExit == \A c \in Callers :
    (reaped /\ caller[c] = "waiting") ~> (caller[c] # "waiting")
=============================================================================
