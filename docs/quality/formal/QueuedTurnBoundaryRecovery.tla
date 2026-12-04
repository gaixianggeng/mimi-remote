--------------------- MODULE QueuedTurnBoundaryRecovery ---------------------
EXTENDS Naturals, Sequences

CONSTANTS ScanBarrierProofs, PreserveProofsBetweenPages, CheckHostScope

VARIABLES host, scanScope, pages, phase, cursor, earlierFence, laterFence, acceptedFence,
          evidence, changedRetiredQueue

vars == <<host, scanScope, pages, phase, cursor, earlierFence, laterFence, acceptedFence,
          evidence, changedRetiredQueue>>

Proofs == {"earlier", "later", "accepted"}

Init ==
    /\ host = 0
    /\ scanScope = 0
    /\ pages \in [1..2 -> SUBSET Proofs]
    /\ phase = "idle"
    /\ cursor = 1
    /\ earlierFence = TRUE
    /\ laterFence = TRUE
    /\ acceptedFence = TRUE
    /\ evidence = {}
    /\ changedRetiredQueue = FALSE

BeginScan ==
    /\ phase = "idle"
    /\ phase' = "reading"
    /\ scanScope' = host
    /\ UNCHANGED <<host, pages, cursor, earlierFence, laterFence, acceptedFence,
                   evidence, changedRetiredQueue>>

SwitchHost ==
    /\ host = 0
    /\ host' = 1
    /\ earlierFence' = TRUE
    /\ laterFence' = TRUE
    /\ acceptedFence' = TRUE
    /\ UNCHANGED <<scanScope, pages, phase, cursor, evidence, changedRetiredQueue>>

ReceivePage ==
    /\ phase = "reading"
    /\ LET mayApply == (~CheckHostScope \/ host = scanScope)
           page == pages[cursor]
           known == IF PreserveProofsBetweenPages THEN evidence \cup page ELSE page
           keepEarlier == earlierFence /\ "earlier" \notin known
           keepLater == laterFence /\ (keepEarlier \/ "later" \notin known)
           keepAccepted == acceptedFence /\ "accepted" \notin known
           needOlder == ScanBarrierProofs /\ (keepEarlier \/ keepLater \/ keepAccepted)
                        /\ cursor < 2
       IN /\ earlierFence' = IF mayApply THEN keepEarlier ELSE earlierFence
          /\ laterFence' = IF mayApply THEN keepLater ELSE laterFence
          /\ acceptedFence' = IF mayApply THEN keepAccepted ELSE acceptedFence
          /\ evidence' = IF mayApply THEN evidence \cup page ELSE evidence
          /\ phase' = IF ~mayApply THEN "aborted" ELSE IF needOlder THEN "reading" ELSE "done"
          /\ cursor' = IF mayApply /\ needOlder THEN cursor + 1 ELSE cursor
          /\ changedRetiredQueue' = (changedRetiredQueue
                                        \/ (host # scanScope /\ mayApply
                                            /\ <<earlierFence, laterFence, acceptedFence>>
                                                # <<keepEarlier, keepLater, keepAccepted>>))
    /\ UNCHANGED <<host, scanScope, pages>>

Next == BeginScan \/ SwitchHost \/ ReceivePage
Spec == Init /\ [][Next]_vars

ProofsUnlockCompletedRecovery ==
    LET available == pages[1] \cup pages[2]
    IN (phase = "done" /\ host = scanScope) =>
          /\ ("earlier" \in available => ~earlierFence)
          /\ ({"earlier", "later"} \subseteq available => ~laterFence)
          /\ ("accepted" \in available => ~acceptedFence)

NeverClearLaterBeforeEarlier == earlierFence => laterFence
NoForeignBoundaryMutation == ~changedRetiredQueue
=============================================================================
