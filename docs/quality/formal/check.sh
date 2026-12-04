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
  local diagnostic="$violation_kind $expected_violation is violated."
  case "$violation_kind" in
    'Action property')
      expected_status=13
      ;;
    'Temporal property')
      # TLC only names the violation category. Require a single explicit property.
      expected_status=13
      diagnostic='Temporal properties were violated.'
      if ! awk -v property="$expected_violation" '
        $1 == "PROPERTY" || $1 == "PROPERTIES" {
          declarations++
          if ($1 == "PROPERTY" && NF == 2 && $2 == property) matches++
        }
        END { exit !(declarations == 1 && matches == 1) }
      ' "$config.cfg"; then
        printf '%s must declare only PROPERTY %s\n' "$config" "$expected_violation" >&2
        exit 1
      fi
      ;;
  esac
  "$java_bin" -XX:+UseParallelGC -Xmx1g -cp "$jar" tlc2.TLC \
    -workers 1 -metadir "$scratch/$config" -config "$config.cfg" "$module" \
    >"$output" 2>&1 || status=$?

  if [[ -z "$expected_violation" ]]; then
    if [[ $status -eq 0 ]] && grep -Fq 'Model checking completed. No error has been found.' "$output"; then
      printf '\n%s\n' "$config"
      grep -E '^[0-9]+ states generated,.*distinct states found|depth of the complete state graph' "$output"
      return
    fi
  elif [[ $status -eq $expected_status ]] && grep -Fq "$diagnostic" "$output"; then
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

# 第二轮审计：普通配置描述修复后的实现，Previous 配置复现修复前的反例。
check TailcatReconfigurationRecovery TailcatReconfigurationRecovery
check TailcatReconfigurationRecovery TailcatReconfigurationRecoveryPrevious EnabledWithoutProcessHasRecoveryOwner
check TailcatReconfigurationRecovery TailcatReconfigurationRecoveryPreviousLiveness TransientFailureEventuallyRecovers 'Temporal property'
check AgyOverlayColdLoad AgyOverlayColdLoad
check AgyOverlayColdLoad AgyOverlayColdLoadPreviousReuse NoAcknowledgedTurnIdReuse
check AgyOverlayColdLoad AgyOverlayColdLoadPreviousDisk DrainedDiskContainsCommittedAttempts
check PushDeviceRetirementOwnership PushDeviceRetirementOwnership
check PushDeviceRetirementOwnership PushDeviceRetirementOwnershipPrevious RetiredCleanupCannotDeleteCurrentTickets
check PushDeviceRetirementOwnership PushDeviceRetirementOwnershipPreviousActions NewActionsKeepCurrentDeviceMembership
check PushDeviceRetirementOwnership PushDeviceRetirementOwnershipConvergence

# 第二轮凭据专题：修复后通过，Previous 配置复现修复前反例。
check DeepSeekCredentialPublication DeepSeekCredentialPublication
check DeepSeekCredentialPublication DeepSeekCredentialPublicationPreviousCommit CommittedCredentialGenerationNeverRegresses
check DeepSeekCredentialPublication DeepSeekCredentialPublicationPreviousCooldown CancelDoesNotPoisonHealthyWaiters
check IOSWebSocketStatusSettlement IOSWebSocketStatusSettlement
check IOSWebSocketStatusSettlement IOSWebSocketStatusSettlementPreviousCredential InvalidationMatchesReportingCredential
check IOSWebSocketStatusSettlement IOSWebSocketStatusSettlementPreviousReplacement OldFailureDoesNotClearReplacement
check ManagedDeviceEntitlementLease ManagedDeviceEntitlementLease
check ManagedDeviceEntitlementLease ManagedDeviceEntitlementLeasePreviousCacheUse InitialRequestUsesOriginalGrant
check ManagedDeviceEntitlementLease ManagedDeviceEntitlementLeasePreviousList ListCannotRevokeNewerRegistration
check ManagedDeviceEntitlementLease ManagedDeviceEntitlementLeasePreviousRetry RetryKeepsOriginalGrant

# 第三轮审计：未建模的高风险状态机（普通配置验证修复，Previous 配置复现原反例）。
check TailcatPairingCancellationRecovery TailcatPairingCancellationRecovery
check TailcatPairingCancellationRecovery TailcatPairingCancellationRecoveryPreviousCancel NoDestructivePairOverPendingNode
check TailcatPairingCancellationRecovery TailcatPairingCancellationRecoveryPreviousReclaimCancel NoDestructivePairOverPendingNode
check ApprovalNotificationOrder ApprovalNotificationOrder
check ApprovalNotificationOrder ApprovalNotificationOrderPrevious PendingNeverDeliveredAfterResolved
check LiveActivityStartRetryBudget LiveActivityStartRetryBudget
check LiveActivityStartRetryBudget LiveActivityStartRetryBudgetPreviousRotation StaleStartFailurePreservesReplacement
check LiveActivityStartRetryBudget LiveActivityStartRetryBudgetPreviousPeriodCarryover EachPeriodKeepsFullRetryBudget
check LiveActivityStartRetryBudget LiveActivityStartRetryBudgetPreviousStaleSuccess NoDuplicateStartInSamePeriod

# 第三轮审计（批次二）：LAN 策略探测取消归属、上传尝试结算与 Tailcat 备用线路结算。
check LANGateProbeAdmission LANGateProbeAdmission
check LANGateProbeAdmission LANGateProbeAdmissionPreviousWaiter ActiveProbeNotInvalidatedByWaiter
check LANGateProbeAdmission LANGateProbeAdmissionPreviousOwnerCancel HealthyGateNotRevokedByCallerCancel
check FileUploadAttemptSettlement FileUploadAttemptSettlement
check FileUploadAttemptSettlement FileUploadAttemptSettlementPrevious UploadingRequiresActiveTask
check FileUploadAttemptSettlement FileUploadAttemptSettlementPreviousRetry UploadingProgressMatchesActiveAttempt
check TailcatSavedRouteSettlement TailcatSavedRouteSettlement
check TailcatSavedRouteSettlement TailcatSavedRouteSettlementPreviousDisable NoStaleGenerationOverwrite
check TailcatSavedRouteSettlement TailcatSavedRouteSettlementPreviousFallbackPreflight NoCrossProfilePublication
check TailcatSavedRouteSettlement TailcatSavedRouteSettlementPreviousFallbackStop ConnectedRouteRetainsEndpointAndMode

# 第三轮审计（批次三）：iOS 前台凭据恢复与退后台代次、Agy 命令目录失败恢复、iOS 实时活动票据绑定归属。
check ForegroundCredentialRestore ForegroundCredentialRestore
check ForegroundCredentialRestore ForegroundCredentialRestorePrevious NoCredentialsPublishedInBackground
check ForegroundCredentialRestore ForegroundCredentialRestorePreviousCancel CanceledTaskNeverPublishes
check AgyCommandCatalogRecovery AgyCommandCatalogRecovery
check AgyCommandCatalogRecovery AgyCommandCatalogRecoveryPreviousError NoSettledFailedInflight
check AgyCommandCatalogRecovery AgyCommandCatalogRecoveryPreviousLive OlderDiscoveryNeverOverwritesLive
check LiveActivityBindingOwnership LiveActivityBindingOwnership
check LiveActivityBindingOwnership LiveActivityBindingOwnershipPreviousRebind NoCrossRevisionHostRegistration
check LiveActivityBindingOwnership LiveActivityBindingOwnershipPreviousToggle DisabledNeverPublishesReady
