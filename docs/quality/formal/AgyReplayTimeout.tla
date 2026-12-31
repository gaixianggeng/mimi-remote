------------------------- MODULE AgyReplayTimeout -------------------------
EXTENDS Naturals

\* Each transport is shared by two sessions. A timed-out load may emit
\* history both before and after its late ACK. ACK and silence carry no
\* evidence that another historical frame cannot arrive.
CONSTANTS Quarantine, MaxGeneration
Sessions == {"recovering", "other"}
Idle == [s \in Sessions |-> "idle"]

VARIABLES transport, generation, operation, abandoned, lateAck, wrongDelivery
vars == <<transport, generation, operation, abandoned, lateAck, wrongDelivery>>

Init ==
    /\ transport = "open"
    /\ generation = 0
    /\ operation = Idle
    /\ abandoned = {}
    /\ lateAck = {}
    /\ wrongDelivery = FALSE

Start(s, method) ==
    /\ transport = "open"
    /\ operation[s] = "idle"
    /\ (~Quarantine \/ s \notin abandoned)
    /\ operation' = [operation EXCEPT ![s] = method]
    /\ UNCHANGED <<transport, generation, abandoned, lateAck, wrongDelivery>>

LoadAcknowledged(s) ==
    /\ operation[s] = "load"
    /\ operation' = [operation EXCEPT ![s] = "draining"]
    /\ UNCHANGED <<transport, generation, abandoned, lateAck, wrongDelivery>>

Finish(s) ==
    /\ operation[s] \in {"draining", "prompt", "read"}
    /\ operation' = [operation EXCEPT ![s] = "idle"]
    /\ UNCHANGED <<transport, generation, abandoned, lateAck, wrongDelivery>>

Timeout(s) ==
    /\ operation[s] = "load"
    /\ operation' = [operation EXCEPT ![s] = "idle"]
    /\ abandoned' = abandoned \cup {s}
    /\ UNCHANGED <<transport, generation, lateAck, wrongDelivery>>

LateResponse(s) ==
    /\ transport \in {"open", "exiting"}
    /\ s \in abandoned \ lateAck
    /\ lateAck' = lateAck \cup {s}
    /\ UNCHANGED <<transport, generation, operation, abandoned, wrongDelivery>>

LateHistory(s) ==
    /\ transport \in {"open", "exiting"}
    /\ s \in abandoned
    /\ wrongDelivery' = (wrongDelivery \/ ~Quarantine)
    /\ UNCHANGED <<transport, generation, operation, abandoned, lateAck>>

RetryWithReplacement(s) ==
    /\ transport = "open"
    /\ generation < MaxGeneration
    /\ Quarantine
    /\ s \in abandoned
    /\ operation = Idle
    /\ transport' = "exiting"
    /\ UNCHANGED <<generation, operation, abandoned, lateAck, wrongDelivery>>

ProcessExited ==
    /\ transport = "exiting"
    /\ transport' = "closed"
    /\ abandoned' = {}
    /\ lateAck' = {}
    /\ UNCHANGED <<generation, operation, wrongDelivery>>

OpenReplacement ==
    /\ transport = "closed"
    /\ transport' = "open"
    /\ generation' = generation + 1
    /\ UNCHANGED <<operation, abandoned, lateAck, wrongDelivery>>

Next ==
    \/ \E s \in Sessions :
          Start(s, "load") \/ Start(s, "prompt") \/ Start(s, "read") \/
          LoadAcknowledged(s) \/ Finish(s) \/ Timeout(s) \/
          LateResponse(s) \/ LateHistory(s) \/ RetryWithReplacement(s)
    \/ ProcessExited
    \/ OpenReplacement

Spec == Init /\ [][Next]_vars

TypeOK ==
    /\ transport \in {"open", "exiting", "closed"}
    /\ generation \in 0..MaxGeneration
    /\ operation \in [Sessions -> {"idle", "load", "draining", "prompt", "read"}]
    /\ abandoned \subseteq Sessions
    /\ lateAck \subseteq abandoned
    /\ wrongDelivery \in BOOLEAN

NoTimedOutHistoryIsAttributed == ~wrongDelivery

QuarantinedSessionDoesNotReuseTransport ==
    \A s \in abandoned : operation[s] \notin {"load", "draining", "prompt"}

RetirementPreservesBorrowers ==
    transport # "open" => operation = Idle

=============================================================================
