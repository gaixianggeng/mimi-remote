--------------------------- MODULE BrokerRetirement ---------------------------
EXTENDS Naturals

CONSTANTS Legacy, MaxGeneration
ASSUME /\ Legacy \in BOOLEAN
       /\ MaxGeneration \in Nat \ {0}

VARIABLES sink, arriving, generation, work, expired, retired, closedWithLiveSink
vars == <<sink, arriving, generation, work, expired, retired, closedWithLiveSink>>

(* sink and arriving use 0 as the absence of a published or pending sink. *)
Init ==
    /\ sink = 1
    /\ arriving = 0
    /\ generation = 1
    /\ work = FALSE
    /\ expired = FALSE
    /\ retired = "none"
    /\ closedWithLiveSink = FALSE

StartAttach ==
    /\ retired # "closed"
    /\ generation < MaxGeneration
    /\ generation' = generation + 1
    /\ arriving' = generation'
    /\ UNCHANGED <<sink, work, expired, retired, closedWithLiveSink>>

PublishAttach ==
    /\ retired # "closed"
    /\ arriving # 0
    /\ sink' = arriving
    /\ arriving' = 0
    /\ expired' = FALSE
    /\ UNCHANGED <<generation, work, retired, closedWithLiveSink>>

CloseDetached ==
    /\ sink' = 0
    /\ arriving' = 0
    /\ retired' = "closed"
    /\ closedWithLiveSink' = (sink # 0)
    /\ UNCHANGED <<generation, work, expired>>

(* detach marks an idle broker closed while holding the sink-state lock. The
   sink being detached is allowed to disappear. *)
Detach ==
    /\ retired # "closed"
    /\ sink # 0
    /\ arriving = 0
    /\ sink' = 0
    /\ retired' = IF work THEN retired
                   ELSE IF Legacy THEN "decided" ELSE "closed"
    /\ UNCHANGED <<arriving, generation, work, expired, closedWithLiveSink>>

StartWork ==
    /\ retired # "closed"
    /\ ~work
    /\ work' = TRUE
    /\ UNCHANGED <<sink, arriving, generation, expired, retired, closedWithLiveSink>>

FinishWork ==
    /\ retired # "closed"
    /\ work
    /\ work' = FALSE
    /\ UNCHANGED <<sink, arriving, generation, expired, retired, closedWithLiveSink>>

Expire ==
    /\ retired # "closed"
    /\ sink = 0
    /\ ~expired
    /\ expired' = TRUE
    /\ UNCHANGED <<sink, arriving, generation, work, retired, closedWithLiveSink>>

Sweep ==
    /\ retired = "none"
    /\ sink = 0
    /\ (expired \/ ~work)
    /\ IF Legacy THEN
            /\ retired' = "decided"
            /\ UNCHANGED <<sink, arriving, generation, work, expired, closedWithLiveSink>>
        ELSE
            /\ arriving = 0
            /\ CloseDetached

FinishLegacyRetirement ==
    /\ Legacy
    /\ retired = "decided"
    /\ CloseDetached

Next ==
    \/ StartAttach
    \/ PublishAttach
    \/ Detach
    \/ StartWork
    \/ FinishWork
    \/ Expire
    \/ Sweep
    \/ FinishLegacyRetirement

Spec == Init /\ [][Next]_vars

TypeOK ==
    /\ sink \in 0..MaxGeneration
    /\ arriving \in 0..MaxGeneration
    /\ generation \in 1..MaxGeneration
    /\ work \in BOOLEAN
    /\ expired \in BOOLEAN
    /\ retired \in {"none", "decided", "closed"}
    /\ closedWithLiveSink \in BOOLEAN

NoStaleRetirement == ~closedWithLiveSink
=============================================================================
