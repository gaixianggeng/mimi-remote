--------------------- MODULE DeepSeekCredentialPublication ------------------
EXTENDS Naturals

CONSTANTS MaxGeneration, ProtectGeneration, ShareCancelledFailure
ASSUME /\ MaxGeneration = 3
       /\ ProtectGeneration \in BOOLEAN
       /\ ShareCancelledFailure \in BOOLEAN

Router == "router"
CLI == "cli"
Producers == {Router, CLI}
ConfigImage == "canonical"
NoOwner == "none"
Generations == 1..MaxGeneration

VARIABLES harness, configImage, tokenFile, attempts, lockOwner, committed,
          highWater, cooldown, waiter
vars == <<harness, configImage, tokenFile, attempts, lockOwner, committed,
          highWater, cooldown, waiter>>

EmptyAttempt == [phase |-> "idle", original |-> "", candidate |-> 0]
ActiveRouter == attempts[Router].phase \notin {"idle", "done"}

Init ==
    /\ harness = 1
    /\ configImage = ConfigImage
    /\ tokenFile = 1
    /\ attempts = [p \in Producers |-> EmptyAttempt]
    /\ lockOwner = NoOwner
    /\ committed = 1
    /\ highWater = 1
    /\ cooldown = "none"
    /\ waiter = [phase |-> "idle", rejected |-> 0]

(* internal/setup/deepseek_recovery.go:RotateDeepSeekCredential
   所描述的外部 Harness 重启。地址保持相同，启动凭据随进程代次改变。 *)
RestartHarness ==
    /\ harness < MaxGeneration
    /\ harness' = harness + 1
    /\ UNCHANGED <<configImage, tokenFile, attempts, lockOwner, committed,
                   highWater, cooldown, waiter>>

(* internal/httpapi/harness_native_auth.go:openDeepSeekClient/renewRejectedDeepSeekCredential
   认证被拒，持有 Router 专用门，复读凭据后进入恢复。
   internal/setup/deepseek_recovery.go:rotateDeepSeekCredential 读取配置原件。 *)
BeginRenewal ==
    /\ attempts[Router].phase = "idle"
    /\ tokenFile # harness
    /\ attempts' = [attempts EXCEPT ![Router] =
         [EmptyAttempt EXCEPT !.phase = "loaded", !.original = configImage]]
    /\ UNCHANGED <<harness, configImage, tokenFile, lockOwner, committed,
                   highWater, cooldown, waiter>>

(* cmd/agentd/runtime.go:runDeepSeekRuntime 与
   internal/setup/deepseek.go:configureDeepSeek/refreshDeepSeek。 *)
BeginRefresh ==
    /\ attempts[CLI].phase = "idle"
    /\ attempts' = [attempts EXCEPT ![CLI] =
         [EmptyAttempt EXCEPT !.phase = "loaded", !.original = configImage]]
    /\ UNCHANGED <<harness, configImage, tokenFile, lockOwner, committed,
                   highWater, cooldown, waiter>>

(* internal/setup/deepseek_recovery.go:recoverRejectedDeepSeek 与
   internal/setup/deepseek.go:findDeepSeekCandidate 调用
   internal/setup/deepseek_discovery_darwin.go:discoverDeepSeekLaunchAgent。 *)
Discover(p) ==
    /\ attempts[p].phase = "loaded"
    /\ attempts' = [attempts EXCEPT ![p].phase = "discovered", ![p].candidate = harness]
    /\ UNCHANGED <<harness, configImage, tokenFile, lockOwner, committed,
                   highWater, cooldown, waiter>>

(* internal/setup/deepseek.go:probeAndRecheckDeepSeek 在提交锁之外探测并复核 PID。 *)
ProbeAndRecheck(p) ==
    /\ attempts[p].phase = "discovered"
    /\ attempts[p].candidate = harness
    /\ attempts' = [attempts EXCEPT ![p].phase = "verified"]
    /\ UNCHANGED <<harness, configImage, tokenFile, lockOwner, committed,
                   highWater, cooldown, waiter>>

(* internal/setup/deepseek.go:probeAndRecheckDeepSeek 拒绝探测时已变化的进程。
   internal/httpapi/harness_native_auth.go:renewRejectedDeepSeekCredential 记录失败。 *)
ProbeRejected(p) ==
    /\ attempts[p].phase = "discovered"
    /\ attempts[p].candidate # harness
    /\ attempts' = [attempts EXCEPT ![p].phase = "done"]
    /\ cooldown' = IF p = Router THEN "failed" ELSE cooldown
    /\ UNCHANGED <<harness, configImage, tokenFile, lockOwner, committed, highWater, waiter>>

(* internal/setup/deepseek.go:storeDeepSeekConnection 在锁外检查相同内容的快路径。
   配置编码仅包含固定地址、路径和标志，两次写入可以产生完全相同的字节。 *)
PrepareCommit(p) ==
    /\ attempts[p].phase = "verified"
    /\ LET unchanged == tokenFile = attempts[p].candidate
       IN /\ attempts' = [attempts EXCEPT ![p].phase = IF unchanged THEN "done" ELSE "pending"]
          /\ cooldown' = IF unchanged /\ p = Router THEN "none" ELSE cooldown
    /\ UNCHANGED <<harness, configImage, tokenFile, lockOwner, committed, highWater, waiter>>

(* internal/setup/config_commit_lock.go:withConfigCommitLock 与
   internal/config/config_commit_lock.go:WithConfigCommitLock。 *)
AcquireCommitLock(p) ==
    /\ attempts[p].phase = "pending"
    /\ lockOwner = NoOwner
    /\ lockOwner' = p
    /\ attempts' = [attempts EXCEPT ![p].phase = "locked"]
    /\ UNCHANGED <<harness, configImage, tokenFile, committed, highWater, cooldown, waiter>>

(* internal/setup/deepseek.go:storeDeepSeekConnection 在提交锁内复核配置原件与当前 Harness PID，
   阻止旧代次覆盖已提交的新凭据；Previous 配置关闭 ProtectGeneration 复现原反例。 *)
PublishToken(p) ==
    /\ attempts[p].phase = "locked"
    /\ lockOwner = p
    /\ attempts[p].original = configImage
    /\ (~ProtectGeneration \/ attempts[p].candidate = harness)
    /\ tokenFile' = attempts[p].candidate
    /\ attempts' = [attempts EXCEPT ![p].phase = "tokenPublished"]
    /\ UNCHANGED <<harness, configImage, lockOwner, committed, highWater, cooldown, waiter>>

RejectOldGeneration(p) ==
    /\ ProtectGeneration
    /\ attempts[p].phase = "locked"
    /\ lockOwner = p
    /\ attempts[p].candidate # harness
    /\ attempts' = [attempts EXCEPT ![p].phase = "done"]
    /\ lockOwner' = NoOwner
    /\ cooldown' = IF p = Router THEN "failed" ELSE cooldown
    /\ UNCHANGED <<harness, configImage, tokenFile, committed, highWater, waiter>>

(* internal/setup/transaction.go:writeSetupFilesAtomically 随后替换配置并同步目录。
   internal/httpapi/harness_native_auth.go:renewRejectedDeepSeekCredential 成功时清除冷却。 *)
PublishConfig(p) ==
    /\ attempts[p].phase = "tokenPublished"
    /\ lockOwner = p
    /\ configImage' = ConfigImage
    /\ committed' = attempts[p].candidate
    /\ highWater' = IF committed' > highWater THEN committed' ELSE highWater
    /\ attempts' = [attempts EXCEPT ![p].phase = "done"]
    /\ lockOwner' = NoOwner
    /\ cooldown' = IF p = Router THEN "none" ELSE cooldown
    /\ UNCHANGED <<harness, tokenFile, waiter>>

(* internal/httpapi/harness_native_auth.go:renewRejectedDeepSeekCredential 使用调用者上下文。 *)
CancelRenewal ==
    /\ attempts[Router].phase = "loaded"
    /\ attempts' = [attempts EXCEPT ![Router].phase = "cancelled"]
    /\ UNCHANGED <<harness, configImage, tokenFile, lockOwner, committed,
                   highWater, cooldown, waiter>>

(* 修复后仅在 ctx.Err() == nil 时记录 failedAt；Previous 配置打开 ShareCancelledFailure 复现原反例。 *)
FinishCancelledRenewal ==
    /\ attempts[Router].phase = "cancelled"
    /\ attempts' = [attempts EXCEPT ![Router].phase = "done"]
    /\ cooldown' = IF ShareCancelledFailure THEN "cancelled" ELSE cooldown
    /\ UNCHANGED <<harness, configImage, tokenFile, lockOwner, committed, highWater, waiter>>

(* internal/httpapi/harness_native_auth.go:openDeepSeekClient 与
   deepSeekCredentialRenewal.acquire：另一健康调用者也收到拒绝，在门外等待。 *)
QueueHealthyWaiter ==
    /\ waiter.phase = "idle"
    /\ ActiveRouter
    /\ tokenFile # harness
    /\ waiter' = [phase |-> "queued", rejected |-> tokenFile]
    /\ UNCHANGED <<harness, configImage, tokenFile, attempts, lockOwner,
                   committed, highWater, cooldown>>

(* internal/httpapi/harness_native_auth.go:renewRejectedDeepSeekCredential 先复读，
   仅当凭据未变化时检查冷却。模型记录健康调用者的这一入场决策。 *)
CheckHealthyWaiter ==
    /\ waiter.phase = "queued"
    /\ ~ActiveRouter
    /\ waiter' = [waiter EXCEPT !.phase =
         CASE tokenFile # waiter.rejected -> "retry"
           [] cooldown = "cancelled" -> "blockedByCancellation"
           [] cooldown = "failed" -> "blockedByFailure"
           [] OTHER -> "renew"]
    /\ UNCHANGED <<harness, configImage, tokenFile, attempts, lockOwner,
                   committed, highWater, cooldown>>

(* internal/httpapi/harness_native_auth.go:renewRejectedDeepSeekCredential 的
   time.Since 判断抽象为冷却到期。 *)
CooldownExpires ==
    /\ cooldown # "none"
    /\ cooldown' = "none"
    /\ UNCHANGED <<harness, configImage, tokenFile, attempts, lockOwner,
                   committed, highWater, waiter>>

Next ==
    \/ RestartHarness
    \/ BeginRenewal
    \/ BeginRefresh
    \/ \E p \in Producers :
         Discover(p) \/ ProbeAndRecheck(p) \/ ProbeRejected(p) \/ PrepareCommit(p)
         \/ AcquireCommitLock(p) \/ PublishToken(p) \/ RejectOldGeneration(p) \/ PublishConfig(p)
    \/ CancelRenewal
    \/ FinishCancelledRenewal
    \/ QueueHealthyWaiter
    \/ CheckHealthyWaiter
    \/ CooldownExpires

Spec == Init /\ [][Next]_vars

TypeOK ==
    /\ harness \in Generations
    /\ configImage = ConfigImage
    /\ tokenFile \in Generations
    /\ attempts \in [Producers ->
         [phase : {"idle", "loaded", "discovered", "verified", "pending", "locked",
                   "tokenPublished", "cancelled", "done"},
          original : {"", ConfigImage}, candidate : 0..MaxGeneration]]
    /\ lockOwner \in Producers \cup {NoOwner}
    /\ committed \in Generations
    /\ highWater \in Generations
    /\ cooldown \in {"none", "cancelled", "failed"}
    /\ waiter \in [phase : {"idle", "queued", "retry", "renew",
                              "blockedByCancellation", "blockedByFailure"},
                    rejected : 0..MaxGeneration]

CommittedCredentialGenerationNeverRegresses == committed = highWater
CancelDoesNotPoisonHealthyWaiters == waiter.phase # "blockedByCancellation"
=============================================================================
