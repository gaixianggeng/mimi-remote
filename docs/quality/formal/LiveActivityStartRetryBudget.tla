-------------------- MODULE LiveActivityStartRetryBudget --------------------
EXTENDS Naturals

CONSTANTS MaxAttempts, GuardStartTicket, ScopeAttemptsToPeriod, RecordStaleStartSuccess
ASSUME /\ MaxAttempts = 2
       /\ GuardStartTicket \in BOOLEAN
       /\ ScopeAttemptsToPeriod \in BOOLEAN
       /\ RecordStaleStartSuccess \in BOOLEAN

Tickets == 1..2
Periods == 1..2

VARIABLES activePeriod, currentStartTicket, observedStartTicket, inFlightTicket, inFlightPeriod,
          attempts, attemptPeriod, startedPeriod, succeededPeriod,
          backedOffForNewTicket, prematureSuppression, duplicateStartInPeriod
vars == <<activePeriod, currentStartTicket, observedStartTicket, inFlightTicket, inFlightPeriod,
          attempts, attemptPeriod, startedPeriod, succeededPeriod,
          backedOffForNewTicket, prematureSuppression, duplicateStartInPeriod>>

\* internal/pushbridge/liveactivity.go:reconcileLocked/complete
Init ==
    /\ activePeriod = 1
    /\ currentStartTicket = 1
    /\ observedStartTicket = 1
    /\ inFlightTicket = 0
    /\ inFlightPeriod = 0
    /\ attempts = 0
    /\ attemptPeriod = 0
    /\ startedPeriod = 0
    /\ succeededPeriod = 0
    /\ backedOffForNewTicket = FALSE
    /\ prematureSuppression = FALSE
    /\ duplicateStartInPeriod = FALSE

\* 设备轮换 push-to-start 票据。
RotateStartTicket ==
    /\ currentStartTicket = 1
    /\ currentStartTicket' = 2
    /\ IF GuardStartTicket THEN
           /\ observedStartTicket' = 2
           /\ attempts' = 0
           /\ attemptPeriod' = 0
       ELSE
           UNCHANGED <<observedStartTicket, attempts, attemptPeriod>>
    /\ UNCHANGED <<activePeriod, inFlightTicket, inFlightPeriod, startedPeriod, succeededPeriod,
                   backedOffForNewTicket, prematureSuppression, duplicateStartInPeriod>>

\* 旧活跃期结束、进入新活跃期。
AdvancePeriod ==
    /\ activePeriod = 1
    /\ inFlightTicket = 0
    /\ activePeriod' = 2
    /\ UNCHANGED <<currentStartTicket, observedStartTicket, inFlightTicket, inFlightPeriod,
                   attempts, attemptPeriod, startedPeriod, succeededPeriod,
                   backedOffForNewTicket, prematureSuppression, duplicateStartInPeriod>>

\* 发起当前活跃期的一次 start 投递。
EmitStart ==
    /\ inFlightTicket = 0
    /\ startedPeriod # activePeriod
    /\ inFlightTicket' = currentStartTicket
    /\ inFlightPeriod' = activePeriod
    /\ duplicateStartInPeriod' = (duplicateStartInPeriod \/ succeededPeriod = activePeriod)
    /\ UNCHANGED <<activePeriod, currentStartTicket, observedStartTicket, attempts,
                   attemptPeriod, startedPeriod, succeededPeriod,
                   backedOffForNewTicket, prematureSuppression>>

\* 投递成功：若在途期间票据已轮换，仍须记下本轮活跃期已启动，避免新票据重复 push-to-start。
SucceedStart ==
    /\ inFlightTicket # 0
    /\ inFlightTicket' = 0
    /\ inFlightPeriod' = 0
    /\ succeededPeriod' = inFlightPeriod
    /\ IF GuardStartTicket /\ inFlightTicket # currentStartTicket THEN
           /\ startedPeriod' = IF RecordStaleStartSuccess THEN inFlightPeriod ELSE startedPeriod
           /\ UNCHANGED <<attempts, attemptPeriod>>
       ELSE
           /\ startedPeriod' = inFlightPeriod
           /\ attempts' = 0
           /\ attemptPeriod' = 0
    /\ UNCHANGED <<activePeriod, currentStartTicket, observedStartTicket,
                   backedOffForNewTicket, prematureSuppression, duplicateStartInPeriod>>

\* 投递发生瞬时失败。
FailStart ==
    /\ inFlightTicket # 0
    /\ inFlightTicket' = 0
    /\ inFlightPeriod' = 0
    /\ IF GuardStartTicket /\ inFlightTicket # currentStartTicket THEN
           UNCHANGED <<attempts, attemptPeriod, startedPeriod, backedOffForNewTicket, prematureSuppression>>
       ELSE
           LET baseAttempts == IF ScopeAttemptsToPeriod /\ attemptPeriod # inFlightPeriod
                               THEN 0 ELSE attempts
               nextAttempts == baseAttempts + 1
               suppress == nextAttempts >= MaxAttempts
               wrongTicket == inFlightTicket # currentStartTicket
               crossPeriodShortBudget ==
                   suppress /\ inFlightPeriod = 2 /\ attemptPeriod = 1 /\ attempts > 0 /\ baseAttempts > 0
           IN /\ attempts' = IF suppress THEN 0 ELSE nextAttempts
              /\ attemptPeriod' = IF suppress THEN 0 ELSE inFlightPeriod
              /\ startedPeriod' = IF suppress THEN inFlightPeriod ELSE startedPeriod
              /\ backedOffForNewTicket' = (backedOffForNewTicket \/ wrongTicket)
              /\ prematureSuppression' = (prematureSuppression \/ crossPeriodShortBudget
                    \/ (suppress /\ wrongTicket))
    /\ UNCHANGED <<activePeriod, currentStartTicket, observedStartTicket,
                   succeededPeriod, duplicateStartInPeriod>>

Next ==
    \/ RotateStartTicket
    \/ AdvancePeriod
    \/ EmitStart
    \/ SucceedStart
    \/ FailStart

Spec == Init /\ [][Next]_vars

TypeOK ==
    /\ activePeriod \in Periods
    /\ currentStartTicket \in Tickets
    /\ observedStartTicket \in Tickets
    /\ inFlightTicket \in {0} \cup Tickets
    /\ inFlightPeriod \in {0} \cup Periods
    /\ attempts \in 0..MaxAttempts
    /\ attemptPeriod \in {0} \cup Periods
    /\ startedPeriod \in {0} \cup Periods
    /\ succeededPeriod \in {0} \cup Periods
    /\ backedOffForNewTicket \in BOOLEAN
    /\ prematureSuppression \in BOOLEAN
    /\ duplicateStartInPeriod \in BOOLEAN

StaleStartFailurePreservesReplacement == ~backedOffForNewTicket
EachPeriodKeepsFullRetryBudget == ~prematureSuppression
NoDuplicateStartInSamePeriod == ~duplicateStartInPeriod
=============================================================================
