------------------ MODULE HarnessTransportRetirement ------------------
EXTENDS Naturals, Sequences

CONSTANTS MaxRetirements, WaitForPhysicalClose, CleanOriginTransport, SeparateAttempts

VARIABLES installed, connected, physicalOpen, attempts, retirementQueue

vars == <<installed, connected, physicalOpen, attempts, retirementQueue>>

Transports == {"A", "B"}
Destinations == Transports \cup {"unchanged"}
NoAttempt == "none"

Init ==
    /\ installed = "A"
    /\ connected = FALSE
    /\ physicalOpen = {}
    /\ attempts = [t \in Transports |-> NoAttempt]
    /\ retirementQueue = <<>>

StartConnect ==
    /\ ~connected
    /\ WaitForPhysicalClose => retirementQueue = <<>>
    /\ attempts[installed] = NoAttempt
    /\ SeparateAttempts \/ \A t \in Transports : attempts[t] = NoAttempt
    /\ attempts' = [attempts EXCEPT ![installed] = "eligible"]
    /\ UNCHANGED <<installed, connected, physicalOpen, retirementQueue>>

FinishConnect(transport) ==
    /\ attempts[transport] # NoAttempt
    /\ LET valid == attempts[transport] = "eligible" /\ transport = installed
           cleanup == IF CleanOriginTransport THEN transport ELSE installed
       IN /\ connected' = IF valid THEN TRUE ELSE connected
          /\ physicalOpen' = IF valid THEN physicalOpen \cup {transport} ELSE physicalOpen \ {cleanup}
    /\ attempts' = [attempts EXCEPT ![transport] = NoAttempt]
    /\ UNCHANGED <<installed, retirementQueue>>

RequestRetirement(destination) ==
    /\ Len(retirementQueue) < MaxRetirements
    /\ retirementQueue' = Append(retirementQueue, destination)
    /\ connected' = FALSE
    /\ attempts' = [attempts EXCEPT ![installed] = IF @ = "eligible" THEN "retired" ELSE @]
    /\ UNCHANGED <<installed, physicalOpen>>

FinishRetirement ==
    /\ retirementQueue # <<>>
    /\ LET destination == Head(retirementQueue)
       IN installed' = IF destination = "unchanged" THEN installed ELSE destination
    /\ physicalOpen' = physicalOpen \ {installed}
    /\ retirementQueue' = Tail(retirementQueue)
    /\ UNCHANGED <<connected, attempts>>

Next ==
    \/ StartConnect
    \/ FinishRetirement
    \/ \E t \in Transports : FinishConnect(t)
    \/ \E d \in Destinations : RequestRetirement(d)

Spec == Init /\ [][Next]_vars

PublishedConnectionHasPhysicalCarrier == connected => installed \in physicalOpen

ReplacementCanConnectWithRetiredOrigin ==
    (retirementQueue = <<>> /\ ~connected /\ attempts[installed] = NoAttempt
     /\ \E t \in Transports \ {installed} : attempts[t] = "retired")
    => ENABLED StartConnect
======================================================================
