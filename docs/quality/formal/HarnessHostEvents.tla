------------------------------- MODULE HarnessHostEvents -------------------------------
EXTENDS Naturals

CONSTANTS MaxConnections, RetireEndedCarrier, CheckRetirementGeneration, BindOpenGeneration,
          RetireStoppedCarrier, WaitForStopRetirement

VARIABLES carrier, connected, eventsUsed, phase, eventGeneration,
          duplicateEventsOpen, closedReplacement, openOnReplacement

vars == <<carrier, connected, eventsUsed, phase, eventGeneration,
          duplicateEventsOpen, closedReplacement, openOnReplacement>>

Init ==
    /\ carrier = 0
    /\ connected = FALSE
    /\ eventsUsed = FALSE
    /\ phase = "idle"
    /\ eventGeneration = 0
    /\ duplicateEventsOpen = FALSE
    /\ closedReplacement = FALSE
    /\ openOnReplacement = FALSE

ConnectCarrier ==
    /\ ~connected
    /\ carrier < MaxConnections
    /\ carrier' = carrier + 1
    /\ connected' = TRUE
    /\ eventsUsed' = FALSE
    /\ UNCHANGED <<phase, eventGeneration, duplicateEventsOpen, closedReplacement, openOnReplacement>>

CarrierEOF ==
    /\ connected
    /\ connected' = FALSE
    /\ UNCHANGED <<carrier, eventsUsed, phase, eventGeneration,
                   duplicateEventsOpen, closedReplacement, openOnReplacement>>

BeginOpen ==
    /\ connected
    /\ (phase = "idle" \/ (~WaitForStopRetirement /\ phase = "stopping"))
    /\ phase' = "opening"
    /\ eventGeneration' = carrier
    /\ UNCHANGED <<carrier, connected, eventsUsed, duplicateEventsOpen, closedReplacement, openOnReplacement>>

FinishOpen ==
    /\ phase = "opening"
    /\ LET mayOpen == connected /\ (~BindOpenGeneration \/ eventGeneration = carrier)
       IN /\ phase' = IF mayOpen THEN "active" ELSE "idle"
          /\ eventsUsed' = IF mayOpen THEN TRUE ELSE eventsUsed
          /\ duplicateEventsOpen' = (duplicateEventsOpen \/ (mayOpen /\ eventsUsed))
          /\ openOnReplacement' = (openOnReplacement \/ (mayOpen /\ eventGeneration # carrier))
    /\ UNCHANGED <<carrier, connected, eventGeneration, closedReplacement>>

ObserveStreamEnd ==
    /\ phase = "active"
    /\ phase' = "retiring"
    /\ UNCHANGED <<carrier, connected, eventsUsed, eventGeneration,
                   duplicateEventsOpen, closedReplacement, openOnReplacement>>

StopObservation ==
    /\ phase = "active"
    /\ phase' = "stopping"
    /\ UNCHANGED <<carrier, connected, eventsUsed, eventGeneration,
                   duplicateEventsOpen, closedReplacement, openOnReplacement>>

FinishRetirement ==
    /\ phase \in {"retiring", "stopping"}
    /\ LET retire == IF phase = "stopping" THEN RetireStoppedCarrier ELSE RetireEndedCarrier
           shouldClose == connected /\ retire
                           /\ (~CheckRetirementGeneration \/ eventGeneration = carrier)
       IN /\ connected' = IF shouldClose THEN FALSE ELSE connected
          /\ closedReplacement' = (closedReplacement \/ (shouldClose /\ eventGeneration # carrier))
    /\ phase' = "idle"
    /\ UNCHANGED <<carrier, eventsUsed, eventGeneration, duplicateEventsOpen, openOnReplacement>>

Next ==
    \/ ConnectCarrier
    \/ CarrierEOF
    \/ BeginOpen
    \/ FinishOpen
    \/ ObserveStreamEnd
    \/ StopObservation
    \/ FinishRetirement

Spec == Init /\ [][Next]_vars

EventsBoundOncePerCarrier == ~duplicateEventsOpen
LateRetirementPreservesReplacement == ~closedReplacement
OpenRequiresItsGeneration == ~openOnReplacement
========================================================================================
