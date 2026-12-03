#!/usr/bin/env bash
set -euo pipefail

if [[ $# -ne 1 || ! -f $1 ]]; then
  printf 'Usage: %s <tla2tools.jar>\n' "$0" >&2
  exit 2
fi

jar="$(cd "$(dirname "$1")" && pwd)/$(basename "$1")"
scratch="$(mktemp -d)"
trap 'rm -rf "$scratch"' EXIT
java_bin="${TLC_JAVA:-java}"
export LC_ALL=C
cd "$(dirname "$0")"

check() {
  local module="$1" config="$2" expected_violation="${3:-}"
  local output="$scratch/$config.log" status=0
  local violation_kind="${4:-Invariant}" expected_status=12
  if [[ "$violation_kind" == 'Action property' ]]; then
    expected_status=13
  fi
  "$java_bin" -XX:+UseParallelGC -Xmx1g -cp "$jar" tlc2.TLC \
    -workers 1 -metadir "$scratch/$config" -config "$config.cfg" "$module" \
    >"$output" 2>&1 || status=$?

  if [[ -z "$expected_violation" ]]; then
    if [[ $status -eq 0 ]] && grep -Fq 'Model checking completed. No error has been found.' "$output"; then
      printf '\n%s\n' "$config"
      grep -E '^[0-9]+ states generated,.*distinct states found|depth of the complete state graph' "$output"
      return
    fi
  elif [[ $status -eq $expected_status ]] && grep -Fq "$violation_kind $expected_violation is violated." "$output"; then
    printf '%s found expected counterexample: %s\n' "$config" "$expected_violation"
    if [[ "${TLC_SHOW_COUNTEREXAMPLES:-0}" == 1 ]]; then
      cat "$output"
    fi
    return
  fi

  printf 'Unexpected TLC result for %s (exit %s)\n' "$config" "$status" >&2
  cat "$output" >&2
  exit 1
}

check BrokerRetirement BrokerRetirement
check BrokerRetirement BrokerRetirementLegacy NoStaleRetirement
check BrokerQueueReservation BrokerQueueReservation
check BrokerQueueReservation BrokerQueueReservationLegacy NoUnobservedAcceptedWork
check BrokerSubscription BrokerSubscription
check BrokerSubscription BrokerSubscriptionLegacyWake NoForgottenRelease
check BrokerSubscription BrokerSubscriptionLegacyScan NoReleaseWithNewWork
check BrokerTurnHandoff BrokerTurnHandoff
check BrokerTurnHandoff BrokerTurnHandoffLegacyDetach NoRetiredLiveWork
check BrokerTurnHandoff BrokerTurnHandoffLateAck NoRevivedTurn
check QueuedTurnBoundaryRecovery QueuedTurnBoundaryRecovery
check QueuedTurnBoundaryRecovery QueuedTurnBoundaryRecoveryForgetsProof ProofsUnlockCompletedRecovery
check QueuedTurnBoundaryRecovery QueuedTurnBoundaryRecoveryLegacyHost NoForeignBoundaryMutation
check QueuedTurnBoundaryRecovery QueuedTurnBoundaryRecoveryStopsAfterFirstPage ProofsUnlockCompletedRecovery
check QueuedCancellationSettlement QueuedCancellationSettlement
check QueuedCancellationSettlement QueuedCancellationSettlementLegacyHost OldStopCannotModifyReplacementHost
check QueuedCancellationSettlement QueuedCancellationSettlementLegacyStorage FailedSaveRetainsLocalTracking
check WorktreeCleanupLease WorktreeCleanupLeaseGuarded
check WorktreeCleanupLease WorktreeCleanupLeaseNoInstanceGuard PlanDoesNotRemoveReplacement
check WorktreeCleanupLease WorktreeCleanupLeaseNoListGuard StageBDoesNotPublishStaleScope
check ThreadGoalHost ThreadGoalHost
check ThreadGoalHost ThreadGoalHostLegacy NoForeignGoal
check ThreadGoalHost ThreadGoalHostNoRegistry NoRetiredGoal
check ThreadGoalHost ThreadGoalHostUncounted BusyTracksCurrentWork
check ThreadGoalHost ThreadGoalHostRecommitLeaks RegistryMatchesCurrentOperations
check NotificationResolutionOwnership NotificationResolutionOwnership
check NotificationResolutionOwnership NotificationResolutionOwnershipLegacyFeedback FeedbackRequiresCurrentIntent
check NotificationResolutionOwnership NotificationResolutionOwnershipLegacyTermination CredentialTerminationRequiresCurrentIntent
check RuntimeCapabilityProbe RuntimeCapabilityProbe
check RuntimeCapabilityProbe RuntimeCapabilityProbeIgnoresRevocation ProjectionMatchesKnownEvidence
check RuntimeCapabilityProbe RuntimeCapabilityProbeStaleFallback ProjectionMatchesKnownEvidence
check RuntimeCapabilityProbe RuntimeCapabilityProbeOutOfOrder ProjectionMatchesKnownEvidence
check RuntimeCapabilityProbe RuntimeCapabilityProbeReturnsAfterRetirement NoForeignRecovery
check AggregateModelRefresh AggregateModelRefresh
check AggregateModelRefresh AggregateModelRefreshLegacyRecommit LoadingMatchesActiveWork
check AggregateModelRefresh AggregateModelRefreshScopeOnly NoRetiredPublication
check HarnessInteraction HarnessInteraction
check HarnessInteraction HarnessInteractionLegacy NoSubmitAfterKnownCancellation
check HarnessInteraction HarnessInteractionLegacySettlement NoOldSettlementErasesReplacement
check HarnessRelay HarnessRelay
check HarnessRelay HarnessRelayLegacy NoWriteAfterStreamEnd
check HarnessFollowRetirement HarnessFollowRetirement
check HarnessFollowRetirement HarnessFollowRetirementLegacyEnd EndAllowsImmediateReopen
check HarnessFollowRetirement HarnessFollowRetirementLegacySlot PhysicalFollowCapacity
check HarnessHostEvents HarnessHostEvents
check HarnessHostEvents HarnessHostEventsClosesReplacement LateRetirementPreservesReplacement
check HarnessHostEvents HarnessHostEventsReusesEndedCarrier EventsBoundOncePerCarrier
check HarnessHostEvents HarnessHostEventsStopRestartsOldCarrier EventsBoundOncePerCarrier
check HarnessHostEvents HarnessHostEventsUnboundOpen OpenRequiresItsGeneration
check HarnessTransportRetirement HarnessTransportRetirement
check HarnessTransportRetirement HarnessTransportRetirementEarlyConnect PublishedConnectionHasPhysicalCarrier
check HarnessTransportRetirement HarnessTransportRetirementGlobalAttempt ReplacementCanConnectWithRetiredOrigin
check HarnessTransportRetirement HarnessTransportRetirementWrongCleanup PublishedConnectionHasPhysicalCarrier
check HarnessPromptObservation HarnessPromptObservation
check HarnessPromptObservation HarnessPromptObservationLegacy ActiveWorkKeepsObserver
check HarnessTurnAttribution HarnessTurnAttribution
check HarnessTurnAttribution HarnessTurnAttributionLegacy OnlyMimiTurnsNotify
check ManagedProcessShutdown ManagedProcessShutdown
check ManagedProcessShutdown ManagedProcessShutdownLegacy SuccessMeansReaped
check PairingActivation PairingActivation
check PairingActivation PairingActivationLegacy NoRetiredActivationPublishesGate
check PairingActivation PairingActivationLegacyRoute NoIssueFromRetiredPreflight
check MacPairingEnable MacPairingEnable
check MacPairingEnable MacPairingEnablePreviousError NoRetiredEnableError
check MacPairingEnable MacPairingEnablePreviousWake SettledEnableAllowsNewCheck
check MacAppUpdate MacAppUpdate
check MacAppUpdate MacAppUpdateUnserialized OneReadAtATime
check MacAppUpdate MacAppUpdateUnthrottled AutomaticWaitsForInterval
check MacAppUpdate MacAppUpdateStickyDeferral DeferralOnlyHidesMatchingVersion
check ClaudeOwnershipObservation ClaudeOwnershipObservation
check ClaudeOwnershipObservation ClaudeOwnershipObservationPrevious FailedObservationDoesNotAdvanceCache
check ClaudeIdleTurnHandoff ClaudeIdleTurnHandoff
check ClaudeIdleTurnHandoff ClaudeIdleTurnHandoffPrevious StartedHasEnqueuedInput
check ClaudeIdleTurnHandoff ClaudeIdleTurnHandoffIgnoresRevocation RevokedIdleStopDoesNotReopen
check AgyReplayCapture AgyReplayCapture
check AgyReplayCapture AgyReplayCapturePrevious CaptureHasLiveOwner
check AgyReplayTimeout AgyReplayTimeout
check AgyReplayTimeout AgyReplayTimeoutPrevious NoTimedOutHistoryIsAttributed
check AgyAccountMetadata AgyAccountMetadata
check AgyAccountMetadata AgyAccountMetadataPrevious QuotaPlanFromValidGeneration
check AgyAccountMetadata AgyAccountMetadataExactGeneration EligibleReplyPublishes
check BridgeSessionRetention BridgeSessionRetention
check BridgeSessionRetention BridgeSessionRetentionPreviousAnonymous AnonymousCleanupIsFinal
check BridgeSessionRetention BridgeSessionRetentionPreviousNamed NamedReaperPreservesInFlightRequests
check BridgeSessionRetention BridgeSessionRetentionPreviousAdmission OnlyCurrentConnectionStartsNewRequests
check ActivityDelivery ActivityDelivery
check ActivityDelivery ActivityDeliveryPrevious CurrentDeliveryIsSerialized
check ActivityTurnIdentity ActivityTurnIdentity
check ActivityTurnIdentity ActivityTurnIdentityPrevious RetiredTurnNeverRestarts
check ActivityTurnIdentity ActivityTurnIdentityPreviousCompletion OtherTurnCannotEndActiveTurn 'Action property'
check ActivityTicketRotation ActivityTicketRotation
check ActivityTicketRotation ActivityTicketRotationPrevious ReplacementKeepsItsOwnRetrySchedule
check ApprovalDeviceSnapshot ApprovalDeviceSnapshot
check ApprovalDeviceSnapshot ApprovalDeviceSnapshotLegacy ReturnedSnapshotIsImmutable
check ApprovalSettlement ApprovalSettlement
check ApprovalSettlement ApprovalSettlementLegacy ProceedRequiresSettlement
check PushDrain PushDrain
check PushDrain PushDrainLegacy QuiescentAfterClose
check ProviderPushAdmission ProviderPushAdmission
check ProviderPushAdmission ProviderPushAdmissionPrevious OlderUpdateNeverStartsAfterEnd
check TailcatForwarder TailcatForwarder
check TailcatActivationOwnership TailcatActivationOwnership
check TailcatActivationOwnership TailcatActivationOwnershipLegacyRoute RollbackPreservesNewerRoute
check TailcatActivationOwnership TailcatActivationOwnershipLegacyLink NoLinkAfterPartialRollback
check TailcatActivationOwnership TailcatActivationOwnershipLegacyProjection NoLinkDuringRestoration
check SetupPublication SetupPublication
check SetupPublication SetupPublicationExisting
