-------------------------- MODULE PairingActivation --------------------------
EXTENDS Naturals

CONSTANTS Legacy, MaxEpoch
ASSUME /\ Legacy \in BOOLEAN
       /\ MaxEpoch \in Nat \ {0}

VARIABLES page, epoch, owner, waitingRefresh, verified, gate, ticket,
          retiredPublish, staleIssue
vars == <<page, epoch, owner, waitingRefresh, verified, gate, ticket,
          retiredPublish, staleIssue>>

(* The single nonzero owner denotes the PageState.RunAsync gate. In ordinary
   WinUI usage there cannot be a second refresh or issue while it is held. *)
Init ==
    /\ page = "pair"
    /\ epoch = 1
    /\ owner = 0
    /\ waitingRefresh = TRUE
    /\ verified = 0
    /\ gate = "confirmed"
    /\ ticket = 0
    /\ retiredPublish = FALSE
    /\ staleIssue = FALSE

StartRefresh ==
    /\ page = "pair"
    /\ waitingRefresh
    /\ owner = 0
    /\ owner' = epoch
    /\ waitingRefresh' = FALSE
    /\ UNCHANGED <<page, epoch, verified, gate, ticket, retiredPublish, staleIssue>>

Leave ==
    /\ page = "pair"
    /\ page' = "overview"
    /\ ticket' = 0
    /\ waitingRefresh' = FALSE
    /\ verified' = IF Legacy THEN verified ELSE 0
    /\ UNCHANGED <<epoch, owner, gate, retiredPublish, staleIssue>>

Reactivate ==
    /\ page = "overview"
    /\ gate = "confirmed"
    /\ epoch < MaxEpoch
    /\ page' = "pair"
    /\ epoch' = epoch + 1
    /\ IF owner = 0 THEN
            /\ owner' = epoch'
            /\ waitingRefresh' = FALSE
        ELSE
            /\ UNCHANGED owner
            /\ waitingRefresh' = TRUE
    /\ UNCHANGED <<verified, gate, ticket, retiredPublish, staleIssue>>

CanPublish == page = "pair" /\ owner = epoch

Complete(success) ==
    /\ owner # 0
    /\ owner' = 0
    /\ IF Legacy \/ CanPublish THEN
            /\ retiredPublish' = (retiredPublish \/ ~CanPublish)
            /\ verified' = IF success THEN owner ELSE 0
            /\ gate' = IF success THEN "confirmed" ELSE "unconfigured"
            /\ page' = IF success THEN page ELSE "setup"
            /\ ticket' = IF success THEN ticket ELSE 0
        ELSE UNCHANGED <<page, verified, gate, ticket, retiredPublish>>
    /\ UNCHANGED <<epoch, waitingRefresh, staleIssue>>

Generate ==
    /\ page = "pair"
    /\ gate = "confirmed"
    /\ owner = 0
    /\ verified # 0
    /\ ticket = 0
    /\ ticket' = epoch
    /\ staleIssue' = (staleIssue \/ verified # epoch)
    /\ UNCHANGED <<page, epoch, owner, waitingRefresh, verified, gate, retiredPublish>>

Next == StartRefresh \/ Leave \/ Reactivate \/ Complete(FALSE) \/ Complete(TRUE) \/ Generate
Spec == Init /\ [][Next]_vars

TypeOK ==
    /\ page \in {"pair", "overview", "setup"}
    /\ epoch \in 1..MaxEpoch
    /\ owner \in 0..epoch
    /\ waitingRefresh \in BOOLEAN
    /\ verified \in 0..epoch
    /\ gate \in {"confirmed", "unconfigured"}
    /\ ticket \in 0..epoch
    /\ retiredPublish \in BOOLEAN
    /\ staleIssue \in BOOLEAN

NoRetiredActivationPublishesGate == ~retiredPublish
NoIssueFromRetiredPreflight == ~staleIssue
=============================================================================
