------------------- MODULE LiveActivityBindingOwnership ---------------------
EXTENDS Naturals

CONSTANTS RecheckBeforeResolve, RecheckBeforePublish
ASSUME /\ RecheckBeforeResolve \in BOOLEAN
       /\ RecheckBeforePublish \in BOOLEAN

Revisions == {1, 2}
Availabilities == {"pending", "ready", "off", "failed"}
OpPhases == {"idle", "issuing", "resolving", "publishing", "done"}

VARIABLES
    toggleOn,
    bindingRev,
    availability,
    savedTicketRev,
    hostRegisteredRev,
    issuedTickets,
    opPhase,
    opBindingRev,
    opTicket,
    opTargetHost

vars == <<toggleOn, bindingRev, availability, savedTicketRev, hostRegisteredRev,
          issuedTickets, opPhase, opBindingRev, opTicket, opTargetHost>>

(* ios/MimiRemote/Sources/State/LiveActivityCoordinator.swift:
   Starts enabled and bound to profile revision 1 with no ticket registered yet. *)
Init ==
    /\ toggleOn = TRUE
    /\ bindingRev = 1
    /\ availability = "pending"
    /\ savedTicketRev = 0
    /\ hostRegisteredRev = [r \in Revisions |-> 0]
    /\ issuedTickets = {}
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
                   hostRegisteredRev, issuedTickets>>

(* provider.issueTicket returns a ticket bound to opBindingRev. *)
IssueTicketSucceed ==
    /\ opPhase = "issuing"
    /\ opPhase' = "resolving"
    /\ opTicket' = opBindingRev
    /\ issuedTickets' = issuedTickets \cup {opBindingRev}
    /\ UNCHANGED <<toggleOn, bindingRev, availability, savedTicketRev,
                   hostRegisteredRev, opBindingRev, opTargetHost>>

(* issueAndRegister calls makeClient(binding.profileID) and client.registerLiveActivity(...).
   - Pre-fix (RecheckBeforeResolve = FALSE): resolves the CURRENT host client for
     profileID (which may now be revision 2 after re-pair!) and registers revision 1's
     ticket on host revision 2, or registers after toggleOff.
   - Fixed (RecheckBeforeResolve = TRUE): checks isBindingCurrent(binding) before
     resolving client; if retired, revokes opTicket and aborts. *)
ResolveAndRegister ==
    /\ opPhase = "resolving"
    /\ IF RecheckBeforeResolve /\ (~toggleOn \/ bindingRev # opBindingRev)
          THEN /\ opPhase' = "done"
               /\ issuedTickets' = issuedTickets \ {opTicket}
               /\ UNCHANGED <<hostRegisteredRev, opTargetHost>>
          ELSE /\ opPhase' = "publishing"
               /\ opTargetHost' = bindingRev
               /\ hostRegisteredRev' = [hostRegisteredRev EXCEPT ![bindingRev] = opBindingRev]
               /\ UNCHANGED issuedTickets
    /\ UNCHANGED <<toggleOn, bindingRev, availability, savedTicketRev,
                   opBindingRev, opTicket>>

(* registerStartTokenIfNeeded saves record and publishes availability = .ready.
   - Pre-fix (RecheckBeforePublish = FALSE): unconditionally saves record and sets
     availability = .ready even if setToggle(false) or profile re-pair occurred while
     registerLiveActivity was in flight.
   - Fixed (RecheckBeforePublish = TRUE): rechecks isBindingCurrent(binding); if
     retired, unregisters from opTargetHost, revokes opTicket, and does not publish. *)
PublishRegistration ==
    /\ opPhase = "publishing"
    /\ opPhase' = "done"
    /\ IF RecheckBeforePublish /\ (~toggleOn \/ bindingRev # opBindingRev)
          THEN /\ hostRegisteredRev' = [hostRegisteredRev EXCEPT ![opTargetHost] = 0]
               /\ issuedTickets' = issuedTickets \ {opTicket}
               /\ UNCHANGED <<availability, savedTicketRev>>
          ELSE /\ savedTicketRev' = opBindingRev
               /\ availability' = "ready"
               /\ UNCHANGED <<hostRegisteredRev, issuedTickets>>
    /\ UNCHANGED <<toggleOn, bindingRev, opBindingRev, opTicket, opTargetHost>>

(* setToggle(false): synchronously marks isToggleOn = false and availability = .off
   while enqueuing teardown behind the currently running registration. *)
ToggleOff ==
    /\ toggleOn
    /\ toggleOn' = FALSE
    /\ availability' = "off"
    /\ UNCHANGED <<bindingRev, savedTicketRev, hostRegisteredRev, issuedTickets,
                   opPhase, opBindingRev, opTicket, opTargetHost>>

(* Re-pairing or rebinding the same profileID advances profileRevision to 2 so
   makeClient(profileID) now points to the replacement host revision. *)
RepairSameProfile ==
    /\ bindingRev = 1
    /\ bindingRev' = 2
    /\ UNCHANGED <<toggleOn, availability, savedTicketRev, hostRegisteredRev,
                   issuedTickets, opPhase, opBindingRev, opTicket, opTargetHost>>

Next ==
    \/ StartRegistration
    \/ IssueTicketSucceed
    \/ ResolveAndRegister
    \/ PublishRegistration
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

(* Any registration that aborts without saving its ticket revokes that ticket at the provider. *)
NoOrphanedProviderTicket ==
    (opPhase = "done" /\ opTicket # 0 /\ savedTicketRev # opTicket) => opTicket \notin issuedTickets

=============================================================================
