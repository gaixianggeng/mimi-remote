------------------------ MODULE ProviderPushAdmission ------------------------
CONSTANT SerializePush
Tickets == {"A", "B"}

\* A timer can select an update before the delivery path finishes preparation.
\* End becomes urgent at local selection, and Push admission models only the
\* local transport call, not arrival or application order at APNs or the device.
VARIABLES update, ending, lateOldPush
vars == <<update, ending, lateOldPush>>

Init ==
    /\ update = [ticket \in Tickets |-> "window"]
    /\ ending = [ticket \in Tickets |-> "none"]
    /\ lateOldPush = FALSE

SelectUpdate(ticket) ==
    /\ update[ticket] = "window"
    /\ update' = [update EXCEPT ![ticket] = "selected"]
    /\ UNCHANGED <<ending, lateOldPush>>

SelectEnd(ticket) ==
    /\ ending[ticket] = "none"
    /\ ending' = [ending EXCEPT ![ticket] = "selected"]
    /\ update' = IF update[ticket] = "window"
                  THEN [update EXCEPT ![ticket] = "dropped"]
                  ELSE update
    /\ UNCHANGED lateOldPush

AdmitUpdate(ticket) ==
    /\ update[ticket] = "selected"
    /\ (~SerializePush \/ ending[ticket] = "none")
    /\ update' = [update EXCEPT ![ticket] = "push"]
    /\ lateOldPush' = (lateOldPush \/ ending[ticket] \in {"push", "done"})
    /\ UNCHANGED ending

DropSuperseded(ticket) ==
    /\ SerializePush
    /\ update[ticket] = "selected"
    /\ ending[ticket] # "none"
    /\ update' = [update EXCEPT ![ticket] = "dropped"]
    /\ UNCHANGED <<ending, lateOldPush>>

AdmitEnd(ticket) ==
    /\ ending[ticket] = "selected"
    /\ (~SerializePush \/ update[ticket] # "push")
    /\ ending' = [ending EXCEPT ![ticket] = "push"]
    /\ UNCHANGED <<update, lateOldPush>>

FinishUpdate(ticket) ==
    /\ update[ticket] = "push"
    /\ update' = [update EXCEPT ![ticket] = "done"]
    /\ UNCHANGED <<ending, lateOldPush>>

FinishEnd(ticket) ==
    /\ ending[ticket] = "push"
    /\ ending' = [ending EXCEPT ![ticket] = "done"]
    /\ UNCHANGED <<update, lateOldPush>>

Next ==
    \E ticket \in Tickets :
      \/ SelectUpdate(ticket)
      \/ SelectEnd(ticket)
      \/ AdmitUpdate(ticket)
      \/ DropSuperseded(ticket)
      \/ AdmitEnd(ticket)
      \/ FinishUpdate(ticket)
      \/ FinishEnd(ticket)

Spec == Init /\ [][Next]_vars

TypeOK ==
    /\ update \in [Tickets -> {"window", "selected", "push", "done", "dropped"}]
    /\ ending \in [Tickets -> {"none", "selected", "push", "done"}]
    /\ lateOldPush \in BOOLEAN

OlderUpdateNeverStartsAfterEnd == ~lateOldPush
OnePushPerTicket == \A ticket \in Tickets : ~(update[ticket] = "push" /\ ending[ticket] = "push")

=============================================================================
