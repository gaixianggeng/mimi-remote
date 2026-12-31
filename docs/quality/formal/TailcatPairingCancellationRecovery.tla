----------------- MODULE TailcatPairingCancellationRecovery -----------------
EXTENDS Naturals

CONSTANTS KeepPendingOnCancel, KeepPendingOnReclaimCancel
ASSUME /\ KeepPendingOnCancel \in BOOLEAN
       /\ KeepPendingOnReclaimCancel \in BOOLEAN

VARIABLES sidecar, pairFlag, destroyedInFlight, issuedPairs
vars == <<sidecar, pairFlag, destroyedInFlight, issuedPairs>>

\* internal/httpapi/tailcat_sidecar.go:Pair/reclaimTimedOutPair
\* sidecar: "idle" | "building" | "ready"
Init ==
    /\ sidecar = "idle"
    /\ pairFlag = FALSE
    /\ destroyedInFlight = FALSE
    /\ issuedPairs = 0

\* 首次发出 POST /pair 且在途被调用方取消；辅助程序仍会继续把节点建完。
CancelInitialPair ==
    /\ sidecar = "idle"
    /\ ~pairFlag
    /\ issuedPairs = 0
    /\ sidecar' = "building"
    /\ pairFlag' = KeepPendingOnCancel
    /\ issuedPairs' = issuedPairs + 1
    /\ UNCHANGED destroyedInFlight

\* 首次发出 POST /pair 且超时；辅助程序继续构建，pairFlag = TRUE。
TimeoutInitialPair ==
    /\ sidecar = "idle"
    /\ ~pairFlag
    /\ issuedPairs = 0
    /\ sidecar' = "building"
    /\ pairFlag' = TRUE
    /\ issuedPairs' = issuedPairs + 1
    /\ UNCHANGED destroyedInFlight

\* 辅助程序完成正在构建的短期配对节点。
FinishBuilding ==
    /\ sidecar = "building"
    /\ sidecar' = "ready"
    /\ UNCHANGED <<pairFlag, destroyedInFlight, issuedPairs>>

\* 重试进入 reclaimTimedOutPair 时调用方取消 /status 等待。
\* 修复前会清除 pairFlag 并落入 /pair 路径（因 ctx 已取消当次失败），导致后续重试重发 POST /pair 拆掉在建或已建节点。
CancelReclaim ==
    /\ pairFlag
    /\ sidecar \in {"building", "ready"}
    /\ IF KeepPendingOnReclaimCancel THEN
           UNCHANGED <<sidecar, pairFlag, destroyedInFlight, issuedPairs>>
       ELSE
           /\ pairFlag' = FALSE
           /\ UNCHANGED <<sidecar, destroyedInFlight, issuedPairs>>

\* 节点已就绪后调用方再次 Pair：若 pairFlag = TRUE 则通过 /status 复用；否则重发 /pair 拆掉重建。
RetryAfterReady ==
    /\ sidecar = "ready"
    /\ issuedPairs < 2
    /\ IF pairFlag THEN
           /\ pairFlag' = FALSE
           /\ sidecar' = "idle"
           /\ UNCHANGED <<destroyedInFlight, issuedPairs>>
       ELSE
           /\ destroyedInFlight' = TRUE
           /\ sidecar' = "building"
           /\ issuedPairs' = issuedPairs + 1
           /\ UNCHANGED pairFlag

Next ==
    \/ CancelInitialPair
    \/ TimeoutInitialPair
    \/ FinishBuilding
    \/ CancelReclaim
    \/ RetryAfterReady

Spec == Init /\ [][Next]_vars

TypeOK ==
    /\ sidecar \in {"idle", "building", "ready"}
    /\ pairFlag \in BOOLEAN
    /\ destroyedInFlight \in BOOLEAN
    /\ issuedPairs \in 0..2

NoDestructivePairOverPendingNode == ~destroyedInFlight
=============================================================================
