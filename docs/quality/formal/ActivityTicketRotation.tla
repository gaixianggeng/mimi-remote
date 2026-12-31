---------------------- MODULE ActivityTicketRotation ----------------------
EXTENDS Naturals

\* One device registration, one update delivery slot and successive update tickets.
\* Renewing an update ticket resets delivery state while the old provider call drains.
CONSTANTS MaxTicket, TicketGuard

ASSUME /\ MaxTicket \in Nat \ {0}
       /\ TicketGuard \in BOOLEAN

VARIABLES ticket, inFlight, lastDelivered, backoffOwner
vars == <<ticket, inFlight, lastDelivered, backoffOwner>>

Init ==
    /\ ticket = 0
    /\ inFlight = 0
    /\ lastDelivered = 0
    /\ backoffOwner = 0

RegisterTicket ==
    /\ ticket < MaxTicket
    /\ ticket' = ticket + 1
    /\ lastDelivered' = 0
    /\ backoffOwner' = 0
    /\ UNCHANGED inFlight

Emit ==
    /\ ticket # 0
    /\ ticket # lastDelivered
    /\ inFlight = 0
    /\ backoffOwner = 0
    /\ inFlight' = ticket
    /\ UNCHANGED <<ticket, lastDelivered, backoffOwner>>

Complete(retryable) ==
    /\ inFlight # 0
    /\ inFlight' = 0
    /\ UNCHANGED ticket
    /\ lastDelivered' =
        IF ~retryable /\ inFlight = ticket THEN inFlight ELSE lastDelivered
    /\ backoffOwner' =
        IF retryable /\ (~TicketGuard \/ inFlight = ticket)
        THEN inFlight
        ELSE 0

BackoffElapsed ==
    /\ backoffOwner # 0
    /\ backoffOwner' = 0
    /\ UNCHANGED <<ticket, inFlight, lastDelivered>>

Next ==
    \/ RegisterTicket
    \/ Emit
    \/ \E retryable \in BOOLEAN : Complete(retryable)
    \/ BackoffElapsed

Spec == Init /\ [][Next]_vars

TypeOK == /\ ticket \in 0..MaxTicket
          /\ inFlight \in 0..ticket
          /\ lastDelivered \in 0..ticket
          /\ backoffOwner \in 0..ticket

ReplacementKeepsItsOwnRetrySchedule ==
    backoffOwner = 0 \/ backoffOwner = ticket

OnlyCurrentTicketCanBeMarkedDelivered ==
    lastDelivered = 0 \/ lastDelivered = ticket

=============================================================================
