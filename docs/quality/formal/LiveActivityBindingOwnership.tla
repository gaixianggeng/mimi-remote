------------------- MODULE LiveActivityBindingOwnership ---------------------
EXTENDS Naturals

CONSTANTS RecheckBeforeResolve, RecheckBeforePublish, PersistBacklogOnCleanupFailure
ASSUME /\ RecheckBeforeResolve \in BOOLEAN
       /\ RecheckBeforePublish \in BOOLEAN
       /\ PersistBacklogOnCleanupFailure \in BOOLEAN

Revisions == {1, 2}
Availabilities == {"pending", "ready", "off", "disable_pending", "failed"}
OpPhases == {"idle", "issuing", "resolving", "publishing", "done"}

VARIABLES
    toggleOn,
    bindingRev,
    availability,
    savedTicketRev,
    hostRegisteredRev,
    issuedTickets,
    backlogTickets,
    backlogUnregister,
    opPhase,
    opBindingRev,
    opTicket,
    opTargetHost

vars == <<toggleOn, bindingRev, availability, savedTicketRev, hostRegisteredRev,
          issuedTickets, backlogTickets, backlogUnregister, opPhase,
          opBindingRev, opTicket, opTargetHost>>

(* ios/MimiRemote/Sources/State/LiveActivityCoordinator.swift:
   Starts enabled and bound to profile revision 1 with no ticket registered yet. *)
Init ==
    /\ toggleOn = TRUE
    /\ bindingRev = 1
    /\ availability = "pending"
    /\ savedTicketRev = 0
    /\ hostRegisteredRev = [r \in Revisions |-> 0]
    /\ issuedTickets = {}
    /\ backlogTickets = {}
    /\ backlogUnregister = FALSE
    /\ opPhase = "idle"
    /\ opBindingRev = 0
    /\ opTicket = 0
    /\ opTargetHost = 0

(* registerStartTokenIfNeeded captures binding at revision bindingRev and starts
   issueAndRegister -> provider.issueTicket(...). *)
StartRegistration ==
    /\ opPhase = "idle"
    /\ toggleOn
    /\ opPhase' = "issuing"
    /\ opBindingRev' = bindingRev
    /\ opTicket' = 0
    /\ opTargetHost' = 0
    /\ UNCHANGED <<toggleOn, bindingRev, availability, savedTicketRev,
                   hostRegisteredRev, issuedTickets, backlogTickets,
                   backlogUnregister>>

(* provider.issueTicket returns a ticket bound to opBindingRev. *)
IssueTicketSucceed ==
    /\ opPhase = "issuing"
    /\ opPhase' = "resolving"
    /\ opTicket' = opBindingRev
    /\ issuedTickets' = issuedTickets \cup {opBindingRev}
    /\ UNCHANGED <<toggleOn, bindingRev, availability, savedTicketRev,
                   hostRegisteredRev, backlogTickets, backlogUnregister,
                   opBindingRev, opTargetHost>>

(* issueAndRegister calls makeClient(binding.profileID) and client.registerLiveActivity(...).
   - Pre-fix (RecheckBeforeResolve = FALSE): resolves the CURRENT host client for
     profileID (which may now be revision 2 after re-pair!) and registers revision 1's
     ticket on host revision 2, or registers after toggleOff.
   - Fixed (RecheckBeforeResolve = TRUE): checks isBindingCurrent(binding) before
     resolving client; if retired, attempts revokeTicket and persists failed revoke
     into backlogTickets when PersistBacklogOnCleanupFailure = TRUE. *)
ResolveAndRegister(cleanupOk) ==
    /\ opPhase = "resolving"
    /\ cleanupOk \in BOOLEAN
    /\ IF RecheckBeforeResolve /\ (~toggleOn \/ bindingRev # opBindingRev)
          THEN /\ opPhase' = "done"
               /\ IF cleanupOk
                     THEN /\ issuedTickets' = issuedTickets \ {opTicket}
                          /\ UNCHANGED <<availability, backlogTickets>>
                     ELSE /\ UNCHANGED issuedTickets
                          /\ IF PersistBacklogOnCleanupFailure
                                THEN /\ backlogTickets' = backlogTickets \cup {opTicket}
                                     /\ availability' = IF ~toggleOn THEN "disable_pending" ELSE availability
                                ELSE UNCHANGED <<availability, backlogTickets>>
               /\ UNCHANGED <<hostRegisteredRev, opTargetHost, backlogUnregister>>
          ELSE /\ opPhase' = "publishing"
               /\ opTargetHost' = bindingRev
               /\ hostRegisteredRev' = [hostRegisteredRev EXCEPT ![bindingRev] = opBindingRev]
               /\ UNCHANGED <<availability, issuedTickets, backlogTickets, backlogUnregister>>
    /\ UNCHANGED <<toggleOn, bindingRev, savedTicketRev, opBindingRev, opTicket>>

(* registerStartTokenIfNeeded saves record and publishes availability = .ready.
   - Pre-fix (RecheckBeforePublish = FALSE): unconditionally saves record and sets
     availability = .ready even if setToggle(false) or profile re-pair occurred while
     registerLiveActivity was in flight.
   - Fixed (RecheckBeforePublish = TRUE): rechecks isBindingCurrent(binding); if
     retired, attempts immediate unregister + revoke and persists any failed cleanup
     into backlog (setting availability = .disablePending while toggle is off). *)
PublishRegistration(cleanupOk) ==
    /\ opPhase = "publishing"
    /\ cleanupOk \in BOOLEAN
    /\ opPhase' = "done"
    /\ IF RecheckBeforePublish /\ (~toggleOn \/ bindingRev # opBindingRev)
          THEN /\ IF cleanupOk
                     THEN /\ hostRegisteredRev' = [hostRegisteredRev EXCEPT ![opTargetHost] = 0]
                          /\ issuedTickets' = issuedTickets \ {opTicket}
                          /\ UNCHANGED <<availability, backlogTickets, backlogUnregister>>
                     ELSE /\ UNCHANGED <<hostRegisteredRev, issuedTickets>>
                          /\ IF PersistBacklogOnCleanupFailure
                                THEN /\ backlogTickets' = backlogTickets \cup {opTicket}
                                     /\ backlogUnregister' = (backlogUnregister \/ ~toggleOn)
                                     /\ availability' = IF ~toggleOn THEN "disable_pending" ELSE availability
                                ELSE UNCHANGED <<availability, backlogTickets, backlogUnregister>>
               /\ UNCHANGED savedTicketRev
          ELSE /\ savedTicketRev' = opBindingRev
               /\ availability' = "ready"
               /\ UNCHANGED <<hostRegisteredRev, issuedTickets, backlogTickets, backlogUnregister>>
    /\ UNCHANGED <<toggleOn, bindingRev, opBindingRev, opTicket, opTargetHost>>

(* drainBacklog eventually retries persisted ticket revocations and remote unregister. *)
DrainBacklog ==
    /\ (backlogTickets # {} \/ backlogUnregister)
    /\ issuedTickets' = issuedTickets \ backlogTickets
    /\ hostRegisteredRev' = IF backlogUnregister THEN [r \in Revisions |-> 0] ELSE hostRegisteredRev
    /\ backlogTickets' = {}
    /\ backlogUnregister' = FALSE
    /\ availability' = IF ~toggleOn THEN "off" ELSE availability
    /\ UNCHANGED <<toggleOn, bindingRev, savedTicketRev, opPhase, opBindingRev,
                   opTicket, opTargetHost>>

(* setToggle(false): synchronously marks isToggleOn = false and availability = .off
   while enqueuing teardown behind the currently running registration. *)
ToggleOff ==
    /\ toggleOn
    /\ toggleOn' = FALSE
    /\ availability' = IF (backlogTickets # {} \/ backlogUnregister) THEN "disable_pending" ELSE "off"
    /\ UNCHANGED <<bindingRev, savedTicketRev, hostRegisteredRev, issuedTickets,
                   backlogTickets, backlogUnregister, opPhase, opBindingRev,
                   opTicket, opTargetHost>>

(* Re-pairing or rebinding the same profileID advances profileRevision to 2 so
   makeClient(profileID) now points to the replacement host revision. *)
RepairSameProfile ==
    /\ bindingRev = 1
    /\ bindingRev' = 2
    /\ UNCHANGED <<toggleOn, availability, savedTicketRev, hostRegisteredRev,
                   issuedTickets, backlogTickets, backlogUnregister, opPhase,
                   opBindingRev, opTicket, opTargetHost>>

Next ==
    \/ StartRegistration
    \/ IssueTicketSucceed
    \/ \E ok \in BOOLEAN : ResolveAndRegister(ok)
    \/ \E ok \in BOOLEAN : PublishRegistration(ok)
    \/ DrainBacklog
    \/ ToggleOff
    \/ RepairSameProfile

Spec == Init /\ [][Next]_vars

TypeOK ==
    /\ toggleOn \in BOOLEAN
    /\ bindingRev \in Revisions
    /\ availability \in Availabilities
    /\ savedTicketRev \in {0} \cup Revisions
    /\ hostRegisteredRev \in [Revisions -> {0} \cup Revisions]
    /\ issuedTickets \subseteq Revisions
    /\ backlogTickets \subseteq Revisions
    /\ backlogUnregister \in BOOLEAN
    /\ opPhase \in OpPhases
    /\ opBindingRev \in {0} \cup Revisions
    /\ opTicket \in {0} \cup Revisions
    /\ opTargetHost \in {0} \cup Revisions

(* A ticket issued for binding revision 1 is never registered on re-paired host revision 2. *)
NoCrossRevisionHostRegistration ==
    hostRegisteredRev[2] # 1

(* Turning the Live Activity toggle off prevents any in-flight registration from publishing .ready. *)
DisabledNeverPublishesReady ==
    ~toggleOn => availability # "ready"

(* Any registration that aborts without saving its ticket either revoked it immediately
   or durably persisted it into LiveActivityRevocationBacklog for retry. *)
NoOrphanedProviderTicket ==
    (opPhase = "done" /\ opTicket # 0 /\ savedTicketRev # opTicket)
        => (opTicket \notin issuedTickets \/ opTicket \in backlogTickets)

(* If immediate agentd unregister fails after toggle-off on the same binding,
   backlogUnregister is persisted and UI stays .disablePending rather than .off. *)
FailedDisabledUnregisterTrackedInBacklog ==
    (opPhase = "done" /\ ~toggleOn /\ bindingRev = opBindingRev /\ savedTicketRev = 0 /\ hostRegisteredRev[1] # 0)
        => (backlogUnregister /\ availability = "disable_pending")

=============================================================================
