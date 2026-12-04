-------------------- MODULE TailcatSavedRouteSettlement ---------------------
EXTENDS Naturals

CONSTANTS
    GuardDisableAfterStop,
    GuardFallbackAfterStop,
    GuardFallbackAfterPreflight,
    MaxGen

ASSUME /\ GuardDisableAfterStop \in BOOLEAN
       /\ GuardFallbackAfterStop \in BOOLEAN
       /\ GuardFallbackAfterPreflight \in BOOLEAN
       /\ MaxGen \in Nat
       /\ MaxGen >= 4

Profiles == {1, 2}
ControllerStates == {"connected", "disabled", "using_saved", "failed"}
DisablePhases == {"idle", "stopping", "done"}
FallbackPhases == {"idle", "stopping", "preflighting", "done"}

VARIABLES
    activeProfile,
    generation,
    controllerState,
    stateOwnerProfile,
    stateOwnerGen,
    highestPublishedGen,
    modeEnabled,
    endpointActive,
    routeOwnerProfile,
    disablePhase,
    disableGen,
    disableProfile,
    fallbackPhase,
    fallbackGen,
    fallbackProfile

vars == <<activeProfile, generation, controllerState, stateOwnerProfile,
          stateOwnerGen, highestPublishedGen, modeEnabled, endpointActive,
          routeOwnerProfile, disablePhase, disableGen, disableProfile,
          fallbackPhase, fallbackGen, fallbackProfile>>

(* ios/MimiRemote/Sources/State/TailcatExperimentController.swift:
   Starts connected on profile 1 at generation 1. *)
Init ==
    /\ activeProfile = 1
    /\ generation = 1
    /\ controllerState = "connected"
    /\ stateOwnerProfile = 1
    /\ stateOwnerGen = 1
    /\ highestPublishedGen = 1
    /\ modeEnabled = TRUE
    /\ endpointActive = TRUE
    /\ routeOwnerProfile = 1
    /\ disablePhase = "idle"
    /\ disableGen = 0
    /\ disableProfile = 0
    /\ fallbackPhase = "idle"
    /\ fallbackGen = 0
    /\ fallbackProfile = 0

(* TailcatExperimentController.setEnabled(false, appStore:):
   Increments generation and awaits runtime.stop(). *)
StartDisable ==
    /\ disablePhase = "idle"
    /\ generation < MaxGen
    /\ LET nextGen == generation + 1
       IN /\ generation' = nextGen
          /\ disablePhase' = "stopping"
          /\ disableGen' = nextGen
          /\ disableProfile' = activeProfile
    /\ UNCHANGED <<activeProfile, controllerState, stateOwnerProfile,
                   stateOwnerGen, highestPublishedGen, modeEnabled,
                   endpointActive, routeOwnerProfile, fallbackPhase,
                   fallbackGen, fallbackProfile>>

(* Resumes after await runtime.stop() inside setEnabled(false, appStore:).
   Pre-fix (GuardDisableAfterStop = FALSE) unconditionally clears shared
   endpoint/mode and sets state = .disabled.
   Fixed (GuardDisableAfterStop = TRUE) verifies generation and activeProfile
   before mutating AppStore or controller state. *)
FinishDisableStop ==
    /\ disablePhase = "stopping"
    /\ disablePhase' = "done"
    /\ IF ~GuardDisableAfterStop \/ (disableGen = generation /\ disableProfile = activeProfile)
          THEN /\ modeEnabled' = FALSE
               /\ endpointActive' = FALSE
               /\ routeOwnerProfile' = disableProfile
               /\ controllerState' = "disabled"
               /\ stateOwnerProfile' = disableProfile
               /\ stateOwnerGen' = disableGen
               /\ highestPublishedGen' = IF disableGen > highestPublishedGen
                                         THEN disableGen
                                         ELSE highestPublishedGen
          ELSE UNCHANGED <<modeEnabled, endpointActive, routeOwnerProfile,
                           controllerState, stateOwnerProfile, stateOwnerGen,
                           highestPublishedGen>>
    /\ UNCHANGED <<activeProfile, generation, disableGen, disableProfile,
                   fallbackPhase, fallbackGen, fallbackProfile>>

(* TailcatExperimentController.useSavedRouteOnce(_:appStore:):
   Increments generation and awaits runtime.stop(). *)
StartFallback ==
    /\ fallbackPhase = "idle"
    /\ generation < MaxGen
    /\ LET nextGen == generation + 1
       IN /\ generation' = nextGen
          /\ fallbackPhase' = "stopping"
          /\ fallbackGen' = nextGen
          /\ fallbackProfile' = activeProfile
    /\ UNCHANGED <<activeProfile, controllerState, stateOwnerProfile,
                   stateOwnerGen, highestPublishedGen, modeEnabled,
                   endpointActive, routeOwnerProfile, disablePhase,
                   disableGen, disableProfile>>

(* Resumes after await runtime.stop() inside useSavedRouteOnce.
   Pre-fix (GuardFallbackAfterStop = FALSE) unconditionally clears endpoint/mode
   and proceeds to appStore.preflightConnection(...).
   Fixed (GuardFallbackAfterStop = TRUE) retires if generation or activeProfile
   changed while stopping. *)
FinishFallbackStop ==
    /\ fallbackPhase = "stopping"
    /\ IF ~GuardFallbackAfterStop \/ (fallbackGen = generation /\ fallbackProfile = activeProfile)
          THEN /\ fallbackPhase' = "preflighting"
               /\ modeEnabled' = FALSE
               /\ endpointActive' = FALSE
               /\ routeOwnerProfile' = fallbackProfile
          ELSE /\ fallbackPhase' = "done"
               /\ UNCHANGED <<modeEnabled, endpointActive, routeOwnerProfile>>
    /\ UNCHANGED <<activeProfile, generation, controllerState, stateOwnerProfile,
                   stateOwnerGen, highestPublishedGen, disablePhase, disableGen,
                   disableProfile, fallbackGen, fallbackProfile>>

(* Resumes after await appStore.preflightConnection(...) inside useSavedRouteOnce.
   Pre-fix (GuardFallbackAfterPreflight = FALSE) unconditionally writes
   .usingTemporaryRoute or .failed into controller state.
   Fixed (GuardFallbackAfterPreflight = TRUE) checks generation and activeProfile. *)
FinishFallbackPreflight(connected) ==
    /\ fallbackPhase = "preflighting"
    /\ connected \in BOOLEAN
    /\ fallbackPhase' = "done"
    /\ IF ~GuardFallbackAfterPreflight \/ (fallbackGen = generation /\ fallbackProfile = activeProfile)
          THEN /\ controllerState' = IF connected THEN "using_saved" ELSE "failed"
               /\ stateOwnerProfile' = fallbackProfile
               /\ stateOwnerGen' = fallbackGen
               /\ highestPublishedGen' = IF fallbackGen > highestPublishedGen
                                         THEN fallbackGen
                                         ELSE highestPublishedGen
          ELSE UNCHANGED <<controllerState, stateOwnerProfile, stateOwnerGen,
                           highestPublishedGen>>
    /\ UNCHANGED <<activeProfile, generation, modeEnabled, endpointActive,
                   routeOwnerProfile, disablePhase, disableGen, disableProfile,
                   fallbackGen, fallbackProfile>>

(* Superseding setEnabled(true) + prepareRoute on the active profile. *)
EnableRoute ==
    /\ generation < MaxGen
    /\ LET nextGen == generation + 1
       IN /\ generation' = nextGen
          /\ controllerState' = "connected"
          /\ stateOwnerProfile' = activeProfile
          /\ stateOwnerGen' = nextGen
          /\ highestPublishedGen' = nextGen
          /\ modeEnabled' = TRUE
          /\ endpointActive' = TRUE
          /\ routeOwnerProfile' = activeProfile
    /\ UNCHANGED <<activeProfile, disablePhase, disableGen, disableProfile,
                   fallbackPhase, fallbackGen, fallbackProfile>>

(* Switching active host profile to profile 2 and activating its route.
   Models both a direct AppStore profile switch (generation unchanged) and
   a controller-coordinated switch (generation incremented). *)
SwitchProfile(bumpGen) ==
    /\ activeProfile = 1
    /\ bumpGen \in BOOLEAN
    /\ (~bumpGen \/ generation < MaxGen)
    /\ LET nextGen == IF bumpGen THEN generation + 1 ELSE generation
       IN /\ activeProfile' = 2
          /\ generation' = nextGen
          /\ controllerState' = "connected"
          /\ stateOwnerProfile' = 2
          /\ stateOwnerGen' = nextGen
          /\ highestPublishedGen' = IF nextGen > highestPublishedGen
                                    THEN nextGen
                                    ELSE highestPublishedGen
          /\ modeEnabled' = TRUE
          /\ endpointActive' = TRUE
          /\ routeOwnerProfile' = 2
    /\ UNCHANGED <<disablePhase, disableGen, disableProfile,
                   fallbackPhase, fallbackGen, fallbackProfile>>

Next ==
    \/ StartDisable
    \/ FinishDisableStop
    \/ StartFallback
    \/ FinishFallbackStop
    \/ \E connected \in BOOLEAN : FinishFallbackPreflight(connected)
    \/ EnableRoute
    \/ \E bumpGen \in BOOLEAN : SwitchProfile(bumpGen)

Spec == Init /\ [][Next]_vars

TypeOK ==
    /\ activeProfile \in Profiles
    /\ generation \in 1..MaxGen
    /\ controllerState \in ControllerStates
    /\ stateOwnerProfile \in Profiles
    /\ stateOwnerGen \in 1..MaxGen
    /\ highestPublishedGen \in 1..MaxGen
    /\ modeEnabled \in BOOLEAN
    /\ endpointActive \in BOOLEAN
    /\ routeOwnerProfile \in Profiles
    /\ disablePhase \in DisablePhases
    /\ disableGen \in 0..MaxGen
    /\ disableProfile \in {0} \cup Profiles
    /\ fallbackPhase \in FallbackPhases
    /\ fallbackGen \in 0..MaxGen
    /\ fallbackProfile \in {0} \cup Profiles

(* Published controller state and route fields always belong to the active profile. *)
NoCrossProfilePublication ==
    /\ stateOwnerProfile = activeProfile
    /\ routeOwnerProfile = activeProfile

(* A retired operation from an older generation cannot overwrite a newer published state. *)
NoStaleGenerationOverwrite ==
    stateOwnerGen >= highestPublishedGen

(* A currently connected generation's published endpoint and mode cannot be
   cleared by a retired stop from an earlier generation. *)
ConnectedRouteRetainsEndpointAndMode ==
    (controllerState = "connected" /\ stateOwnerGen = generation) => (modeEnabled /\ endpointActive)

=============================================================================
