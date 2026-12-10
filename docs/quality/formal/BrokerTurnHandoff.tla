------------------------- MODULE BrokerTurnHandoff --------------------------
EXTENDS FiniteSets

CONSTANTS Attempts, KeepOtherAttempts, CheckTerminalEvidence
ASSUME /\ Attempts # {}
       /\ KeepOtherAttempts \in BOOLEAN
       /\ CheckTerminalEvidence \in BOOLEAN

Phases == {"unused", "waiting", "running", "finished", "rejected"}
VARIABLES upstream, holds, started, ended, replies, active, attached, retired
vars == <<upstream, holds, started, ended, replies, active, attached, retired>>

Init ==
    /\ upstream = [r \in Attempts |-> "unused"]
    /\ holds = {}
    /\ started = {}
    /\ ended = {}
    /\ replies = {}
    /\ active = {}
    /\ attached = TRUE
    /\ retired = FALSE

Forward(r) ==
    /\ attached /\ ~retired /\ upstream[r] = "unused"
    /\ upstream' = [upstream EXCEPT ![r] = "waiting"]
    /\ holds' = holds \cup {r}
    /\ UNCHANGED <<started, ended, replies, active, attached, retired>>

Accept(r) ==
    /\ ~retired /\ upstream[r] = "waiting"
    /\ \A other \in Attempts : upstream[other] # "running"
    /\ upstream' = [upstream EXCEPT ![r] = "running"]
    /\ UNCHANGED <<holds, started, ended, replies, active, attached, retired>>

Reject(r) ==
    /\ ~retired /\ upstream[r] = "waiting"
    /\ upstream' = [upstream EXCEPT ![r] = "rejected"]
    /\ UNCHANGED <<holds, started, ended, replies, active, attached, retired>>

Complete(r) ==
    /\ ~retired /\ upstream[r] = "running"
    /\ upstream' = [upstream EXCEPT ![r] = "finished"]
    /\ UNCHANGED <<holds, started, ended, replies, active, attached, retired>>

ObserveStart(r) ==
    /\ ~retired /\ upstream[r] \in {"running", "finished"} /\ r \notin started
    /\ started' = started \cup {r}
    /\ holds' = IF KeepOtherAttempts THEN holds ELSE {}
    /\ active' = active \cup {r}
    /\ UNCHANGED <<upstream, ended, replies, attached, retired>>

ObserveEnd(r) ==
    /\ ~retired /\ upstream[r] = "finished" /\ r \in started /\ r \notin ended
    /\ ended' = ended \cup {r}
    /\ holds' = IF KeepOtherAttempts THEN holds ELSE {}
    /\ active' = IF KeepOtherAttempts THEN active \ {r} ELSE {}
    /\ UNCHANGED <<upstream, started, replies, attached, retired>>

ObserveReply(r) ==
    /\ ~retired /\ upstream[r] \in {"running", "finished", "rejected"} /\ r \notin replies
    /\ replies' = replies \cup {r}
    /\ holds' = holds \ {r}
    /\ active' = IF upstream[r] = "rejected" \/ (CheckTerminalEvidence /\ r \in ended)
                 THEN active
                 ELSE active \cup {r}
    /\ UNCHANGED <<upstream, started, ended, attached, retired>>

Detach ==
    /\ attached /\ ~retired
    /\ attached' = FALSE
    /\ retired' = ((active \cup holds) = {})
    /\ UNCHANGED <<upstream, holds, started, ended, replies, active>>

Sweep ==
    /\ ~attached /\ ~retired /\ active = {} /\ holds = {}
    /\ retired' = TRUE
    /\ UNCHANGED <<upstream, holds, started, ended, replies, active, attached>>

Next ==
    \/ \E r \in Attempts :
          Forward(r) \/ Accept(r) \/ Reject(r) \/ Complete(r) \/
          ObserveStart(r) \/ ObserveEnd(r) \/ ObserveReply(r)
    \/ Detach
    \/ Sweep

Spec == Init /\ [][Next]_vars
TypeOK ==
    /\ upstream \in [Attempts -> Phases]
    /\ holds \subseteq Attempts /\ started \subseteq Attempts /\ ended \subseteq started
    /\ replies \subseteq Attempts /\ active \subseteq Attempts
    /\ attached \in BOOLEAN /\ retired \in BOOLEAN

NoRetiredLiveWork ==
    retired => \A r \in Attempts : upstream[r] \notin {"waiting", "running"}
NoRevivedTurn == active \cap ended = {}
PendingRepliesKeepReservation ==
    holds = {r \in Attempts : upstream[r] # "unused" /\ r \notin replies}
=============================================================================
