--------------------------- MODULE HarnessRelay ------------------------------
EXTENDS Naturals

CONSTANTS Legacy, MaxStream
ASSUME /\ Legacy \in BOOLEAN
       /\ MaxStream \in Nat \ {0}

VARIABLES current, generation, prepared, writer, terminalPending, ended, staleWrite
vars == <<current, generation, prepared, writer, terminalPending, ended, staleWrite>>

(* One reusable downstream streamId. The generation denotes the Go stream
   object. Only one writer can own writeMu at a time. *)
Init ==
    /\ current = 0
    /\ generation = 0
    /\ prepared = 0
    /\ writer = 0
    /\ terminalPending = 0
    /\ ended = {}
    /\ staleWrite = FALSE

Open ==
    /\ current = 0
    /\ terminalPending = 0
    /\ generation < MaxStream
    /\ generation' = generation + 1
    /\ current' = generation'
    /\ UNCHANGED <<prepared, writer, terminalPending, ended, staleWrite>>

Prepare ==
    /\ current # 0
    /\ prepared = 0
    /\ prepared' = current
    /\ UNCHANGED <<current, generation, writer, terminalPending, ended, staleWrite>>

AcquireWriter ==
    /\ prepared # 0
    /\ writer = 0
    /\ (Legacy \/ prepared = current)
    /\ writer' = prepared
    /\ prepared' = 0
    /\ UNCHANGED <<current, generation, terminalPending, ended, staleWrite>>

DropRetired ==
    /\ ~Legacy
    /\ prepared # 0
    /\ prepared # current
    /\ writer = 0
    /\ prepared' = 0
    /\ UNCHANGED <<current, generation, writer, terminalPending, ended, staleWrite>>

Cancel ==
    /\ current # 0
    /\ terminalPending = 0
    /\ current' = 0
    /\ terminalPending' = current
    /\ UNCHANGED <<generation, prepared, writer, ended, staleWrite>>

Write ==
    /\ writer # 0
    /\ staleWrite' = (staleWrite \/ writer \in ended)
    /\ writer' = 0
    /\ UNCHANGED <<current, generation, prepared, terminalPending, ended>>

End ==
    /\ terminalPending # 0
    /\ writer = 0
    /\ ended' = ended \cup {terminalPending}
    /\ terminalPending' = 0
    /\ UNCHANGED <<current, generation, prepared, writer, staleWrite>>

Next ==
    \/ Open
    \/ Prepare
    \/ AcquireWriter
    \/ DropRetired
    \/ Cancel
    \/ Write
    \/ End

Spec == Init /\ [][Next]_vars

TypeOK ==
    /\ current \in 0..generation
    /\ generation \in 0..MaxStream
    /\ prepared \in 0..generation
    /\ writer \in 0..generation
    /\ terminalPending \in 0..generation
    /\ ended \subseteq 1..generation
    /\ staleWrite \in BOOLEAN

NoWriteAfterStreamEnd == ~staleWrite
=============================================================================
