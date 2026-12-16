------------------------------ MODULE PushDrain ------------------------------
CONSTANTS Legacy, Jobs
ASSUME /\ Legacy \in BOOLEAN
       /\ Jobs # {}

VARIABLES phase, pending, untracked, completed
vars == <<phase, pending, untracked, completed>>

Init ==
    /\ phase = "open"
    /\ pending = {}
    /\ untracked = {}
    /\ completed = {}

Unused(job) == job \notin pending \cup untracked \cup completed

Dispatch(job) ==
    /\ phase = "open"
    /\ Unused(job)
    /\ pending' = pending \cup {job}
    /\ UNCHANGED <<phase, untracked, completed>>

ApprovalResolved(job) ==
    IF Legacy THEN
        /\ Unused(job)
        /\ untracked' = untracked \cup {job}
        /\ UNCHANGED <<phase, pending, completed>>
    ELSE Dispatch(job)

FinishDelivery(job) ==
    /\ job \in pending \cup untracked
    /\ pending' = pending \ {job}
    /\ untracked' = untracked \ {job}
    /\ completed' = completed \cup {job}
    /\ UNCHANGED phase

BeginClose ==
    /\ phase = "open"
    /\ phase' = "draining"
    /\ UNCHANGED <<pending, untracked, completed>>

CompleteClose ==
    /\ phase = "draining"
    /\ pending = {}
    /\ phase' = "closed"
    /\ UNCHANGED <<pending, untracked, completed>>

Next ==
    \/ \E job \in Jobs:
        \/ Dispatch(job)
        \/ ApprovalResolved(job)
        \/ FinishDelivery(job)
    \/ BeginClose
    \/ CompleteClose

Spec == Init /\ [][Next]_vars

TypeOK ==
    /\ phase \in {"open", "draining", "closed"}
    /\ pending \subseteq Jobs
    /\ untracked \subseteq Jobs
    /\ completed \subseteq Jobs
    /\ pending \cap untracked = {}
    /\ (pending \cup untracked) \cap completed = {}

QuiescentAfterClose == phase = "closed" => pending \cup untracked = {}
=============================================================================
