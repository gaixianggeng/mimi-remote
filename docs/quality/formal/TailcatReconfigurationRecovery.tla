-------------------- MODULE TailcatReconfigurationRecovery ------------------
EXTENDS Naturals

CONSTANTS MaxAttempts, MaxFailures, RecoverRollback
ASSUME /\ MaxAttempts = 3
       /\ MaxFailures = 2
       /\ RecoverRollback \in BOOLEAN

OldRoute == 1
CandidateRoute == 2
NoProcess == 0

VARIABLES enabled, configuredRoute, runningRoute, phase, retryOwner,
          attempts, failures, recovered
vars == <<enabled, configuredRoute, runningRoute, phase, retryOwner,
          attempts, failures, recovered>>

(* internal/httpapi/tailcat_sidecar.go:start/waitUntilReady。
   初始进程已就绪，计数只包含此后的候选、回滚和重试启动。 *)
Init ==
    /\ enabled = TRUE
    /\ configuredRoute = OldRoute
    /\ runningRoute = OldRoute
    /\ phase = "settled"
    /\ retryOwner = FALSE
    /\ attempts = 0
    /\ failures = 0
    /\ recovered = FALSE

(* internal/httpapi/tailcat_mode.go:reconfigure 记录原配置和运行状态。
   internal/httpapi/tailcat_sidecar.go:stopForReconfiguration/stopProcess 标记主动停止。 *)
BeginReconfigure ==
    /\ phase = "settled"
    /\ enabled
    /\ runningRoute = OldRoute
    /\ attempts = 0
    /\ phase' = "stoppingOld"
    /\ UNCHANGED <<enabled, configuredRoute, runningRoute, retryOwner,
                   attempts, failures, recovered>>

(* internal/httpapi/tailcat_sidecar.go:reap 清除当前进程，随后在同一把锁里
   判断是否重启。中间态仅允许 Schedule 结算。 *)
OldExit ==
    /\ phase = "stoppingOld"
    /\ runningRoute' = NoProcess
    /\ phase' = "reapedDeliberate"
    /\ UNCHANGED <<enabled, configuredRoute, retryOwner, attempts, failures, recovered>>

(* internal/httpapi/tailcat_sidecar.go:reap 的意外退出对照路径。 *)
UnexpectedExit ==
    /\ phase = "settled"
    /\ enabled
    /\ runningRoute = OldRoute
    /\ attempts = 0
    /\ runningRoute' = NoProcess
    /\ phase' = "reapedUnexpected"
    /\ UNCHANGED <<enabled, configuredRoute, retryOwner, attempts, failures, recovered>>

(* internal/httpapi/tailcat_sidecar_restart.go:scheduleRestartLocked 跳过主动停止、
   启动期间和禁用后的退出。 *)
Schedule ==
    /\ phase \in {"reapedDeliberate", "reapedUnexpected"}
    /\ phase' = IF phase = "reapedDeliberate" THEN "candidate" ELSE "settled"
    /\ retryOwner' = (retryOwner \/ (enabled /\ phase = "reapedUnexpected"))
    /\ UNCHANGED <<enabled, configuredRoute, runningRoute, attempts, failures, recovered>>

MayFail == ~recovered /\ failures < MaxFailures

(* internal/httpapi/tailcat_mode.go:reconfigure 安装候选配置并启动。
   internal/httpapi/tailcat_sidecar.go:start/finishStart 的就绪失败清除进程。
   这里将就绪等待与该次启动的结算合并，保留操作锁内的边界。 *)
CandidateStart(success) ==
    /\ phase = "candidate"
    /\ attempts < MaxAttempts
    /\ (success \/ MayFail)
    /\ configuredRoute' = CandidateRoute
    /\ runningRoute' = IF success THEN CandidateRoute ELSE NoProcess
    /\ attempts' = attempts + 1
    /\ failures' = IF success THEN failures ELSE failures + 1
    /\ phase' = IF success THEN "settled" ELSE "restore"
    /\ UNCHANGED <<enabled, retryOwner, recovered>>

(* internal/httpapi/tailcat_sidecar.go:rollbackDERPMap 恢复身份和原配置，
   再使用独立上下文尝试启动一次。 *)
RestorePrevious ==
    /\ phase = "restore"
    /\ configuredRoute' = OldRoute
    /\ phase' = "rollback"
    /\ UNCHANGED <<enabled, runningRoute, retryOwner, attempts, failures, recovered>>

(* internal/httpapi/tailcat_sidecar.go:rollbackDERPMap/start/finishStart。
   回滚启动失败后经 tailcat_sidecar_restart.go:ensureRestartLoop 登记退避重启。
   RecoverRollback = FALSE 对照修复前直接返回、无人重试的实现。 *)
RollbackStart(success) ==
    /\ phase = "rollback"
    /\ attempts < MaxAttempts
    /\ (success \/ MayFail)
    /\ runningRoute' = IF success THEN OldRoute ELSE NoProcess
    /\ attempts' = attempts + 1
    /\ failures' = IF success THEN failures ELSE failures + 1
    /\ retryOwner' = (retryOwner \/ (RecoverRollback /\ ~success))
    /\ phase' = "settled"
    /\ UNCHANGED <<enabled, configuredRoute, recovered>>

(* internal/httpapi/tailcat_sidecar.go:waitUntilReady 的外部就绪条件恢复后，
   此有限模型中启动不再发生瞬时失败。 *)
ConnectivityRecovers ==
    /\ phase = "settled"
    /\ failures > 0
    /\ ~recovered
    /\ recovered' = TRUE
    /\ UNCHANGED <<enabled, configuredRoute, runningRoute, phase, retryOwner, attempts, failures>>

(* internal/httpapi/tailcat_sidecar_restart.go:restartLoop/attemptRestart
   等待退避计时器，经 operationMu 确认仍需启动。 *)
Retry(success) ==
    /\ phase = "settled"
    /\ enabled
    /\ retryOwner
    /\ runningRoute = NoProcess
    /\ attempts < MaxAttempts
    /\ (success \/ MayFail)
    /\ runningRoute' = IF success THEN configuredRoute ELSE NoProcess
    /\ attempts' = attempts + 1
    /\ failures' = IF success THEN failures ELSE failures + 1
    /\ phase' = "settleRetry"
    /\ UNCHANGED <<enabled, configuredRoute, retryOwner, recovered>>

(* internal/httpapi/tailcat_sidecar_restart.go:settleRestartLoop 仅在进程就绪
   或不再需要启动时注销循环。 *)
SettleRetry ==
    /\ phase = "settleRetry"
    /\ phase' = "settled"
    /\ retryOwner' = (enabled /\ runningRoute = NoProcess)
    /\ UNCHANGED <<enabled, configuredRoute, runningRoute, attempts, failures, recovered>>

(* internal/httpapi/tailcat_sidecar.go:Stop/stop/stopProcess 与
   internal/httpapi/tailcat_sidecar_restart.go:cancelRestartLocked。
   一个动作抽象串行命令已完成禁用和主动停止。 *)
Disable ==
    /\ phase = "settled"
    /\ enabled
    /\ enabled' = FALSE
    /\ runningRoute' = NoProcess
    /\ retryOwner' = FALSE
    /\ UNCHANGED <<configuredRoute, phase, attempts, failures, recovered>>

Next ==
    \/ BeginReconfigure
    \/ OldExit
    \/ UnexpectedExit
    \/ Schedule
    \/ \E success \in BOOLEAN : CandidateStart(success)
    \/ RestorePrevious
    \/ \E success \in BOOLEAN : RollbackStart(success)
    \/ ConnectivityRecovers
    \/ \E success \in BOOLEAN : Retry(success)
    \/ SettleRetry
    \/ Disable

RetryAfterRecovery == recovered /\ Retry(TRUE)

Spec == Init /\ [][Next]_vars
        /\ WF_vars(ConnectivityRecovers)
        /\ WF_vars(RetryAfterRecovery)
        /\ WF_vars(SettleRetry)

TypeOK ==
    /\ enabled \in BOOLEAN
    /\ configuredRoute \in {OldRoute, CandidateRoute}
    /\ runningRoute \in {NoProcess, OldRoute, CandidateRoute}
    /\ phase \in {"settled", "stoppingOld", "reapedDeliberate", "reapedUnexpected",
                 "candidate", "restore", "rollback", "settleRetry"}
    /\ retryOwner \in BOOLEAN
    /\ attempts \in 0..MaxAttempts
    /\ failures \in 0..MaxFailures
    /\ recovered \in BOOLEAN

EnabledWithoutProcessHasRecoveryOwner ==
    (phase = "settled" /\ enabled /\ runningRoute = NoProcess) => retryOwner

TransientFailureEventuallyRecovers ==
    (phase = "settled" /\ recovered /\ enabled /\ runningRoute = NoProcess)
        ~> (~enabled \/ runningRoute # NoProcess)

DeliberateDisableCannotRestart ==
    ~enabled => (runningRoute = NoProcess /\ ~retryOwner)
=============================================================================
