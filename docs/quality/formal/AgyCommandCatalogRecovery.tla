-------------------- MODULE AgyCommandCatalogRecovery ----------------------
EXTENDS Naturals

CONSTANTS ClearInflightOnError, FenceByRevision, MaxFlights, MaxRev
ASSUME /\ ClearInflightOnError \in BOOLEAN
       /\ FenceByRevision \in BOOLEAN
       /\ MaxFlights \in Nat /\ MaxFlights >= 2
       /\ MaxRev \in Nat /\ MaxRev >= 3

Flights == 1..MaxFlights
Values == {"empty", "discover_v1", "discover_v2", "live"}
FlightStates == {"idle", "running", "succeeded", "failed"}

VARIABLES
    cacheVersion,
    cacheValue,
    cacheFresh,
    cacheInflight,
    nextRev,
    nextFlight,
    flightState,
    flightRev,
    flightValue,
    liveRev

vars == <<cacheVersion, cacheValue, cacheFresh, cacheInflight, nextRev,
          nextFlight, flightState, flightRev, flightValue, liveRev>>

(* bridges/agy-acp/src/agy/commands.ts: CommandCatalog starts empty. *)
Init ==
    /\ cacheVersion = 0
    /\ cacheValue = "empty"
    /\ cacheFresh = FALSE
    /\ cacheInflight = 0
    /\ nextRev = 0
    /\ nextFlight = 0
    /\ flightState = [f \in Flights |-> "idle"]
    /\ flightRev = [f \in Flights |-> 0]
    /\ flightValue = [f \in Flights |-> IF f = 1 THEN "discover_v1" ELSE "discover_v2"]
    /\ liveRev = 0

(* CommandCatalog.list(cwd, sandbox, forceReload):
   - Normal calls reuse cache when fresh & non-empty, or join an active inflight.
   - Pre-fix (FenceByRevision = FALSE): forceReload also joins existing.inflight
     even if that flight already settled with an error.
   - Fixed: forceReload starts a fresh revisioned flight, and settled errors clear
     cacheInflight so both normal and forced calls can retry. *)
StartDiscovery(forceReload) ==
    /\ forceReload \in BOOLEAN
    /\ ~( ~forceReload /\ cacheFresh /\ cacheValue # "empty" )
    /\ ~( cacheInflight # 0 /\ (~forceReload \/ ~FenceByRevision) )
    /\ nextFlight < MaxFlights
    /\ nextRev < MaxRev
    /\ LET f == nextFlight + 1
           rev == nextRev + 1
       IN /\ nextFlight' = f
          /\ nextRev' = rev
          /\ cacheVersion' = rev
          /\ cacheInflight' = f
          /\ flightState' = [flightState EXCEPT ![f] = "running"]
          /\ flightRev' = [flightRev EXCEPT ![f] = rev]
    /\ UNCHANGED <<cacheValue, cacheFresh, flightValue, liveRev>>

(* CommandCatalog.list .then(commands => ...):
   - Pre-fix (FenceByRevision = FALSE): unconditionally overwrites cache entry,
     even if observeLiveCommands or a newer forceReload already advanced revision.
   - Fixed (FenceByRevision = TRUE): commits only if cacheVersion = flightRev[f]. *)
DiscoverSucceed(f) ==
    /\ f \in Flights
    /\ flightState[f] = "running"
    /\ flightState' = [flightState EXCEPT ![f] = "succeeded"]
    /\ IF ~FenceByRevision \/ cacheVersion = flightRev[f]
          THEN /\ cacheValue' = flightValue[f]
               /\ cacheFresh' = TRUE
               /\ cacheInflight' = 0
          ELSE UNCHANGED <<cacheValue, cacheFresh, cacheInflight>>
    /\ UNCHANGED <<cacheVersion, nextRev, nextFlight, flightRev, flightValue, liveRev>>

(* CommandCatalog.list .catch(error => ...):
   - Pre-fix (ClearInflightOnError = FALSE): returns fallback without clearing
     cacheInflight, permanently poisoning later list() and forceReload calls.
   - Fixed (ClearInflightOnError = TRUE): clears cacheInflight when this flight
     is still the current revision's inflight slot. *)
DiscoverFail(f) ==
    /\ f \in Flights
    /\ flightState[f] = "running"
    /\ flightState' = [flightState EXCEPT ![f] = "failed"]
    /\ IF ClearInflightOnError /\ cacheVersion = flightRev[f] /\ cacheInflight = f
          THEN cacheInflight' = 0
          ELSE UNCHANGED cacheInflight
    /\ UNCHANGED <<cacheVersion, cacheValue, cacheFresh, nextRev, nextFlight,
                   flightRev, flightValue, liveRev>>

(* CommandCatalog.observeLiveCommands(cwd, commands):
   Publishes authoritative live commands and advances revision. *)
ObserveLive ==
    /\ liveRev = 0
    /\ nextRev < MaxRev
    /\ LET rev == nextRev + 1
       IN /\ liveRev' = rev
          /\ nextRev' = rev
          /\ cacheVersion' = rev
          /\ cacheValue' = "live"
          /\ cacheFresh' = TRUE
          /\ cacheInflight' = 0
    /\ UNCHANGED <<nextFlight, flightState, flightRev, flightValue>>

Next ==
    \/ \E forceReload \in BOOLEAN : StartDiscovery(forceReload)
    \/ \E f \in Flights : DiscoverSucceed(f)
    \/ \E f \in Flights : DiscoverFail(f)
    \/ ObserveLive

Spec == Init /\ [][Next]_vars

TypeOK ==
    /\ cacheVersion \in 0..MaxRev
    /\ cacheValue \in Values
    /\ cacheFresh \in BOOLEAN
    /\ cacheInflight \in 0..MaxFlights
    /\ nextRev \in 0..MaxRev
    /\ nextFlight \in 0..MaxFlights
    /\ flightState \in [Flights -> FlightStates]
    /\ flightRev \in [Flights -> 0..MaxRev]
    /\ flightValue \in [Flights -> {"discover_v1", "discover_v2"}]
    /\ liveRev \in 0..MaxRev

(* A settled (failed or succeeded) flight never remains pinned in cacheInflight. *)
NoSettledFailedInflight ==
    cacheInflight # 0 => flightState[cacheInflight] = "running"

(* Once live commands are observed at liveRev, no earlier discovery flight
   started before liveRev can overwrite cacheValue. *)
OlderDiscoveryNeverOverwritesLive ==
    \A f \in Flights :
        (liveRev > 0 /\ flightRev[f] > 0 /\ flightRev[f] < liveRev)
            => cacheValue # flightValue[f]

=============================================================================
