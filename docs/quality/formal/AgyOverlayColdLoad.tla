------------------------ MODULE AgyOverlayColdLoad --------------------------
EXTENDS Naturals, Sequences

CONSTANT PublishOnlyFirstLoad
ASSUME PublishOnlyFirstLoad \in BOOLEAN

Readers == {"catalog", "turn"}
Reservations == 1..2
Ordinals == 1..2
Attempts == [reservation : Reservations, ordinal : Ordinals, attemptSeq : Ordinals]
Image == UNION { [1..n -> Attempts] : n \in 0..2 }
EmptyRead == [phase |-> "idle", image |-> <<>>]

VARIABLES loaded, reads, memory, disk, queued, active, writePhase, writeImage, acknowledged, drained
vars == <<loaded, reads, memory, disk, queued, active, writePhase, writeImage, acknowledged, drained>>

Entries(image) == {image[i] : i \in DOMAIN image}

\* bridges/agy-acp/src/agy/overlay.ts:AgyOverlay.constructor, AgyOverlay.load
\* 磁盘已有合法空表。两次 readFile 都可取得该表，回调可在不同时间恢复。
Init ==
    /\ loaded = FALSE
    /\ reads = [reader \in Readers |-> EmptyRead]
    /\ memory = <<>>
    /\ disk = <<>>
    /\ queued = 0
    /\ active = 0
    /\ writePhase = "idle"
    /\ writeImage = <<>>
    /\ acknowledged = <<>>
    /\ drained = FALSE

\* bridges/agy-acp/src/agy/catalog.ts:AgyCatalog.list
\* bridges/agy-acp/src/handlers/turns.ts:createTurnHandlers.openExisting
\* bridges/agy-acp/src/agy/overlay.ts:AgyOverlay.load (loaded 检查与 readFile)
ReadSnapshot(reader) ==
    /\ ~loaded
    /\ reads[reader].phase = "idle"
    /\ reads' = [reads EXCEPT ![reader] = [phase |-> "read", image |-> disk]]
    /\ UNCHANGED <<loaded, memory, disk, queued, active, writePhase, writeImage, acknowledged, drained>>

\* bridges/agy-acp/src/agy/overlay.ts:AgyOverlay.load/readInitial (读取恢复后赋值)
\* 并发冷加载共享同一次读取，只有首次读取发布镜像。PublishOnlyFirstLoad = FALSE
\* 对照修复前每个调用各自 readFile 并覆盖内存的实现。
ApplySnapshot(reader) ==
    /\ reads[reader].phase = "read"
    /\ reads' = [reads EXCEPT ![reader].phase = "applied"]
    /\ loaded' = TRUE
    /\ memory' = IF PublishOnlyFirstLoad /\ loaded THEN memory ELSE reads[reader].image
    /\ UNCHANGED <<disk, queued, active, writePhase, writeImage, acknowledged, drained>>

\* bridges/agy-acp/src/agy/overlay.ts:AgyOverlay.reserveTurnAttempt, AgyOverlay.enqueueMutation
\* 单会话的两次调用在前一次返回后进入同一 mutationChain。
\* bridges/agy-acp/src/runtime/threadRuntime.ts:ThreadRuntime.startTurn, ThreadRuntime.runPrompt
\* 可选取首个 ACP 在写入原生回合前退出的路径。旧回合清除 currentTurn 后等待转写，
\* 新客户端回放为空，可在旧收尾入队前提交第二次预留，序号下限仍为 1。
QueueReservation ==
    /\ reads["turn"].phase = "applied"
    /\ queued < 2
    /\ queued = Len(acknowledged)
    /\ ~drained
    /\ queued' = queued + 1
    /\ UNCHANGED <<loaded, reads, memory, disk, active, writePhase, writeImage, acknowledged, drained>>

\* bridges/agy-acp/src/agy/overlay.ts:AgyOverlay.reserveTurnAttempt, AgyOverlay.persist
\* 这两次调用的原生转写均不增加序号下限。内存中的尝试序列同时保存序号和尝试 ID，
\* reservation 代表各调用的不同提示，用于区分复用同一 ID 的两次预留。
Reserve ==
    /\ loaded
    /\ writePhase = "idle"
    /\ queued > Len(acknowledged)
    /\ active' = Len(acknowledged) + 1
    /\ LET ordinal == Len(memory) + 1
           entry == [reservation |-> active', ordinal |-> ordinal, attemptSeq |-> ordinal]
       IN memory' = Append(memory, entry)
    /\ writeImage' = memory'
    /\ writePhase' = "pending"
    /\ UNCHANGED <<loaded, reads, disk, queued, acknowledged, drained>>

\* bridges/agy-acp/src/agy/overlay.ts:AgyOverlay.persist (writeChain 与 rename)
Rename ==
    /\ writePhase = "pending"
    /\ disk' = writeImage
    /\ writePhase' = "renamed"
    /\ UNCHANGED <<loaded, reads, memory, queued, active, writeImage, acknowledged, drained>>

\* bridges/agy-acp/src/agy/overlay.ts:AgyOverlay.reserveTurnAttempt (等待 persist 后返回)
Acknowledge ==
    /\ writePhase = "renamed"
    /\ acknowledged' = Append(acknowledged, writeImage[Len(writeImage)])
    /\ active' = 0
    /\ writePhase' = "idle"
    /\ writeImage' = <<>>
    /\ UNCHANGED <<loaded, reads, memory, disk, queued, drained>>

\* bridges/agy-acp/src/agy/overlay.ts:AgyOverlay.flush
\* 观察两次调用后的排空；直接 load 仍不属于两个 Promise 链。
Flush ==
    /\ ~drained
    /\ queued = 2
    /\ Len(acknowledged) = queued
    /\ writePhase = "idle"
    /\ drained' = TRUE
    /\ UNCHANGED <<loaded, reads, memory, disk, queued, active, writePhase, writeImage, acknowledged>>

Next ==
    \/ \E reader \in Readers : ReadSnapshot(reader) \/ ApplySnapshot(reader)
    \/ QueueReservation
    \/ Reserve
    \/ Rename
    \/ Acknowledge
    \/ Flush

Spec == Init /\ [][Next]_vars

TypeOK ==
    /\ loaded \in BOOLEAN
    /\ reads \in [Readers -> [phase : {"idle", "read", "applied"}, image : Image]]
    /\ memory \in Image
    /\ disk \in Image
    /\ queued \in 0..2
    /\ active \in {0} \cup Reservations
    /\ writePhase \in {"idle", "pending", "renamed"}
    /\ writeImage \in Image
    /\ acknowledged \in Image
    /\ drained \in BOOLEAN

AcknowledgedReservationSurvivesLateLoad == Entries(acknowledged) \subseteq Entries(memory)

NoAcknowledgedTurnIdReuse ==
    \A i, j \in DOMAIN acknowledged :
        i # j => /\ acknowledged[i].ordinal # acknowledged[j].ordinal
                 /\ acknowledged[i].attemptSeq # acknowledged[j].attemptSeq

DrainedDiskContainsCommittedAttempts == drained => Entries(acknowledged) \subseteq Entries(disk)
=============================================================================
