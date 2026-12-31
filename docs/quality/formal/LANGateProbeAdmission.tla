----------------------- MODULE LANGateProbeAdmission -----------------------
EXTENDS Naturals

CONSTANTS DenyOnWaiterCancel, PublishOnOwnerCancel, MaxGen
ASSUME /\ DenyOnWaiterCancel \in BOOLEAN
       /\ PublishOnOwnerCancel \in BOOLEAN
       /\ MaxGen \in Nat
       /\ MaxGen >= 3

Callers == {"watcher", "pairing"}
Codes == {"allowed", "probe_timeout", "lan_firewall_blocked"}
CallerStates == {"idle", "waiting", "probing", "done"}
PolicyStates == {"none", "allowed", "denied"}

VARIABLES
    generation,
    watching,
    diagnostic,
    liveConns,
    slotOwner,
    callerState,
    callerGen,
    callerResult,
    callerCanceled,
    osPolicy,
    osEventCount

vars == <<generation, watching, diagnostic, liveConns, slotOwner,
          callerState, callerGen, callerResult, callerCanceled,
          osPolicy, osEventCount>>

(* internal/networkaccess/lan_gate.go:LANGate starts armed by watchLANPolicy
   after EvtSubscribe succeeds (watching = TRUE, diagnostic = probe_timeout). *)
Init ==
    /\ generation = 1
    /\ watching = TRUE
    /\ diagnostic = "probe_timeout"
    /\ liveConns = 0
    /\ slotOwner = "none"
    /\ callerState = [c \in Callers |-> "idle"]
    /\ callerGen = [c \in Callers |-> 0]
    /\ callerResult = [c \in Callers |-> "none"]
    /\ callerCanceled = [c \in Callers |-> FALSE]
    /\ osPolicy = "none"
    /\ osEventCount = 0

(* internal/networkaccess/lan_gate.go:admit admits a LAN socket only while
   watching is true and diagnostic is empty ("allowed"). *)
AdmitLANConn ==
    /\ watching
    /\ diagnostic = "allowed"
    /\ liveConns = 0
    /\ liveConns' = 1
    /\ UNCHANGED <<generation, watching, diagnostic, slotOwner,
                   callerState, callerGen, callerResult, callerCanceled,
                   osPolicy, osEventCount>>

CloseLANConn ==
    /\ liveConns = 1
    /\ liveConns' = 0
    /\ UNCHANGED <<generation, watching, diagnostic, slotOwner,
                   callerState, callerGen, callerResult, callerCanceled,
                   osPolicy, osEventCount>>

(* cmd/agentd/network_policy_watch.go:watchLANPolicy and
   internal/httpapi/pairing_gate.go:directRoute / module_status.go:confirmLANHandler
   invoke LANGate.Confirm(ctx). *)
StartConfirm(c) ==
    /\ callerState[c] = "idle"
    /\ callerState' = [callerState EXCEPT ![c] = "waiting"]
    /\ callerGen' = [callerGen EXCEPT ![c] = 0]
    /\ callerResult' = [callerResult EXCEPT ![c] = "none"]
    /\ callerCanceled' = [callerCanceled EXCEPT ![c] = FALSE]
    /\ UNCHANGED <<generation, watching, diagnostic, liveConns, slotOwner,
                   osPolicy, osEventCount>>

(* internal/networkaccess/lan_gate.go:Confirm acquires g.slot and captures
   (generation, watching) under g.mu. If !watching, Confirm returns immediately. *)
AcquireSlot(c) ==
    /\ callerState[c] = "waiting"
    /\ slotOwner = "none"
    /\ IF ~watching
          THEN /\ callerState' = [callerState EXCEPT ![c] = "done"]
               /\ callerResult' = [callerResult EXCEPT ![c] = "lan_firewall_blocked"]
               /\ UNCHANGED <<slotOwner, callerGen>>
          ELSE /\ slotOwner' = c
               /\ callerState' = [callerState EXCEPT ![c] = "probing"]
               /\ callerGen' = [callerGen EXCEPT ![c] = generation]
               /\ UNCHANGED callerResult
    /\ UNCHANGED <<generation, watching, diagnostic, liveConns,
                   callerCanceled, osPolicy, osEventCount>>

(* internal/networkaccess/lan_gate.go:Confirm <-ctx.Done() while waiting on g.slot.
   Pre-fix (DenyOnWaiterCancel = TRUE) called g.deny(), incrementing generation,
   setting diagnostic = probe_timeout, and closing liveConns.
   Fixed (DenyOnWaiterCancel = FALSE) returns probe_timeout only to this caller. *)
WaiterCancel(c) ==
    /\ callerState[c] = "waiting"
    /\ callerState' = [callerState EXCEPT ![c] = "done"]
    /\ callerResult' = [callerResult EXCEPT ![c] = "probe_timeout"]
    /\ callerCanceled' = [callerCanceled EXCEPT ![c] = TRUE]
    /\ IF DenyOnWaiterCancel /\ generation < MaxGen
          THEN /\ generation' = generation + 1
               /\ diagnostic' = "probe_timeout"
               /\ liveConns' = 0
          ELSE UNCHANGED <<generation, diagnostic, liveConns>>
    /\ UNCHANGED <<watching, slotOwner, callerGen, osPolicy, osEventCount>>

(* internal/networkaccess/lan_gate.go:Confirm probe finishes with an un-canceled
   caller context. Publishes code only when captured generation still matches. *)
ProbeComplete(c, code) ==
    /\ callerState[c] = "probing"
    /\ slotOwner = c
    /\ code \in Codes
    /\ slotOwner' = "none"
    /\ callerState' = [callerState EXCEPT ![c] = "done"]
    /\ IF callerGen[c] # generation
          THEN /\ callerResult' = [callerResult EXCEPT ![c] = "lan_firewall_blocked"]
               /\ UNCHANGED <<diagnostic, liveConns, osPolicy>>
          ELSE /\ callerResult' = [callerResult EXCEPT ![c] = code]
               /\ diagnostic' = code
               /\ liveConns' = IF code = "allowed" THEN liveConns ELSE 0
               /\ osPolicy' = IF code = "allowed" THEN "allowed" ELSE "denied"
    /\ UNCHANGED <<generation, watching, callerGen, callerCanceled, osEventCount>>

(* internal/networkaccess/lan_gate.go:Confirm caller context cancels while this
   caller holds g.slot and runs g.probe(ctx).
   Pre-fix (PublishOnOwnerCancel = TRUE) forced code = probe_timeout and published
   it into g.diagnostic, closing liveConns even when the gate was already allowed.
   Fixed (PublishOnOwnerCancel = FALSE) returns probe_timeout to the canceled
   caller without modifying shared gate state or liveConns. *)
ProbeOwnerCancel(c) ==
    /\ callerState[c] = "probing"
    /\ slotOwner = c
    /\ slotOwner' = "none"
    /\ callerState' = [callerState EXCEPT ![c] = "done"]
    /\ callerCanceled' = [callerCanceled EXCEPT ![c] = TRUE]
    /\ IF PublishOnOwnerCancel
          THEN IF callerGen[c] # generation
                  THEN /\ callerResult' = [callerResult EXCEPT ![c] = "lan_firewall_blocked"]
                       /\ UNCHANGED <<diagnostic, liveConns>>
                  ELSE /\ callerResult' = [callerResult EXCEPT ![c] = "probe_timeout"]
                       /\ diagnostic' = "probe_timeout"
                       /\ liveConns' = 0
          ELSE /\ callerResult' = [callerResult EXCEPT ![c] = "probe_timeout"]
               /\ UNCHANGED <<diagnostic, liveConns>>
    /\ UNCHANGED <<generation, watching, callerGen, osPolicy, osEventCount>>

(* internal/networkaccess/lan_gate.go:Invalidate called by watchLANPolicy on OS
   network/firewall change notification (newWatching = TRUE) or lost subscription /
   shutdown (newWatching = FALSE). *)
Invalidate(newWatching) ==
    /\ osEventCount = 0
    /\ generation < MaxGen
    /\ newWatching \in BOOLEAN
    /\ generation' = generation + 1
    /\ watching' = newWatching
    /\ diagnostic' = IF newWatching THEN "probe_timeout" ELSE "lan_firewall_blocked"
    /\ liveConns' = 0
    /\ osPolicy' = "none"
    /\ osEventCount' = 1
    /\ UNCHANGED <<slotOwner, callerState, callerGen, callerResult, callerCanceled>>

ResetCaller(c) ==
    /\ callerState[c] = "done"
    /\ callerState' = [callerState EXCEPT ![c] = "idle"]
    /\ callerGen' = [callerGen EXCEPT ![c] = 0]
    /\ callerResult' = [callerResult EXCEPT ![c] = "none"]
    /\ callerCanceled' = [callerCanceled EXCEPT ![c] = FALSE]
    /\ UNCHANGED <<generation, watching, diagnostic, liveConns, slotOwner,
                   osPolicy, osEventCount>>

Next ==
    \/ AdmitLANConn
    \/ CloseLANConn
    \/ \E c \in Callers : StartConfirm(c)
    \/ \E c \in Callers : AcquireSlot(c)
    \/ \E c \in Callers : WaiterCancel(c)
    \/ \E c \in Callers, code \in Codes : ProbeComplete(c, code)
    \/ \E c \in Callers : ProbeOwnerCancel(c)
    \/ \E w \in BOOLEAN : Invalidate(w)
    \/ \E c \in Callers : ResetCaller(c)

Spec == Init /\ [][Next]_vars

TypeOK ==
    /\ generation \in 1..MaxGen
    /\ watching \in BOOLEAN
    /\ diagnostic \in Codes
    /\ liveConns \in {0, 1}
    /\ slotOwner \in Callers \cup {"none"}
    /\ callerState \in [Callers -> CallerStates]
    /\ callerGen \in [Callers -> 0..MaxGen]
    /\ callerResult \in [Callers -> Codes \cup {"none"}]
    /\ callerCanceled \in [Callers -> BOOLEAN]
    /\ osPolicy \in PolicyStates
    /\ osEventCount \in {0, 1}

(* Active LAN connections only exist while watching is armed and policy is allowed. *)
LiveConnRequiresAllowed ==
    liveConns > 0 => (watching /\ diagnostic = "allowed")

(* An individual caller cancellation never revokes a gate whose authoritative
   OS policy for the current generation is still allowed. *)
HealthyGateNotRevokedByCallerCancel ==
    osPolicy = "allowed" => diagnostic = "allowed"

(* Without an OS Invalidate event, a waiter canceling on g.slot never advances
   generation out from under the active probe owner. *)
ActiveProbeNotInvalidatedByWaiter ==
    (slotOwner # "none" /\ osEventCount = 0) => callerGen[slotOwner] = generation

(* Every canceled caller fails closed and never observes "allowed". *)
CanceledCallerFailsClosed ==
    \A c \in Callers : (callerState[c] = "done" /\ callerCanceled[c]) => callerResult[c] # "allowed"

(* After an OS Invalidate, the gate cannot stay or become allowed unless a probe
   for the new generation confirms it (tracked via osPolicy). *)
AllowedRequiresAuthoritativeConfirmation ==
    diagnostic = "allowed" => (watching /\ osPolicy = "allowed")

=============================================================================
