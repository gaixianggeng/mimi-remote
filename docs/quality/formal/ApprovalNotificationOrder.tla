--------------------- MODULE ApprovalNotificationOrder ----------------------
CONSTANTS SerializeOrder
ASSUME SerializeOrder \in BOOLEAN

VARIABLES actionState, pendingPhase, resolvedPhase, resolvedMarked, deliveredPendingAfterResolved
vars == <<actionState, pendingPhase, resolvedPhase, resolvedMarked, deliveredPendingAfterResolved>>

\* internal/pushbridge/manager.go:PreparePending/PrepareResolve/fanoutResolved
Init ==
    /\ actionState = "pending"
    /\ pendingPhase = "prepared"
    /\ resolvedPhase = "none"
    /\ resolvedMarked = FALSE
    /\ deliveredPendingAfterResolved = FALSE

\* PreparePending 返回的闭包进入投递前检查 resolvedMarked 并登记 pendingInFlight。
StartPending ==
    /\ pendingPhase = "prepared"
    /\ IF SerializeOrder /\ resolvedMarked THEN
           pendingPhase' = "skipped"
       ELSE
           pendingPhase' = "inflight"
    /\ UNCHANGED <<actionState, resolvedPhase, resolvedMarked, deliveredPendingAfterResolved>>

\* pending 投递完成。若此时 resolved 已发送完成，则锁屏会在撤下后再次弹出陈旧卡片。
FinishPending ==
    /\ pendingPhase = "inflight"
    /\ pendingPhase' = "sent"
    /\ deliveredPendingAfterResolved' = (deliveredPendingAfterResolved \/ resolvedPhase = "sent")
    /\ UNCHANGED <<actionState, resolvedPhase, resolvedMarked>>

\* PrepareResolve / Decide 同步将动作转为终态并排队 resolved 投递。
RevokeAction ==
    /\ actionState = "pending"
    /\ actionState' = "resolved"
    /\ resolvedPhase' = "prepared"
    /\ UNCHANGED <<pendingPhase, resolvedMarked, deliveredPendingAfterResolved>>

\* resolved 投递开始：标记 resolvedMarked，并在 SerializeOrder 下等待在途 pending 完成。
StartResolved ==
    /\ resolvedPhase = "prepared"
    /\ resolvedMarked' = TRUE
    /\ IF SerializeOrder /\ pendingPhase = "inflight" THEN
           resolvedPhase' = "waiting"
       ELSE
           resolvedPhase' = "sent"
    /\ UNCHANGED <<actionState, pendingPhase, deliveredPendingAfterResolved>>

\* 在途 pending 结束后，等待中的 resolved 继续发出。
FinishWaitingResolved ==
    /\ resolvedPhase = "waiting"
    /\ pendingPhase \in {"sent", "skipped"}
    /\ resolvedPhase' = "sent"
    /\ UNCHANGED <<actionState, pendingPhase, resolvedMarked, deliveredPendingAfterResolved>>

Next ==
    \/ StartPending
    \/ FinishPending
    \/ RevokeAction
    \/ StartResolved
    \/ FinishWaitingResolved

Spec == Init /\ [][Next]_vars

TypeOK ==
    /\ actionState \in {"pending", "resolved"}
    /\ pendingPhase \in {"prepared", "inflight", "sent", "skipped"}
    /\ resolvedPhase \in {"none", "prepared", "waiting", "sent"}
    /\ resolvedMarked \in BOOLEAN
    /\ deliveredPendingAfterResolved \in BOOLEAN

PendingNeverDeliveredAfterResolved == ~deliveredPendingAfterResolved
=============================================================================
