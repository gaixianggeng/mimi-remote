------------------- MODULE IOSWebSocketStatusSettlement ----------------------
CONSTANTS RecheckBeforePublish, ReportedStatuses

\* 一个复用的会话 ID，两个 Socket 实例和两个 HostScope。每个 Scope 有不同的指纹。
Scopes == {"A", "B"}
Fingerprints == {"credA", "credB"}
Fingerprint(scope) == IF scope = "A" THEN "credA" ELSE "credB"
Sockets == {"first", "replacement"}
TerminalStatuses == {"failed", "disconnected", "credentialsInvalid"}
ASSUME /\ RecheckBeforePublish \in BOOLEAN
       /\ ReportedStatuses \subseteq TerminalStatuses
       /\ ReportedStatuses # {}
NoCallback == [socket |-> "none", scope |-> "A", fingerprint |-> "none", kind |-> "none"]

VARIABLES host, socket, socketFingerprint, status, mailbox, callback, phase, effects
vars == <<host, socket, socketFingerprint, status, mailbox, callback, phase, effects>>

EffectNames == {"staleStatus", "wrongCredential", "clearedReplacement"}

\* ios/MimiRemote/Sources/State/SessionStoreConnection.swift:connectWebSocket
\* 初态是 A 已登记并同步公布 connecting。mailbox 可含更早同 Scope 同会话
\* 连接遗留的事件：disconnectWebSocket 安排异步 flush，同 Scope 不清空队列。
Init ==
    /\ host = "A"
    /\ socket = "first"
    /\ socketFingerprint = Fingerprint(host)
    /\ status = "connecting"
    /\ mailbox \in BOOLEAN
    /\ callback = NoCallback
    /\ phase = "idle"
    /\ effects = {}

\* ios/MimiRemote/Sources/State/SessionStoreConnection.swift:connectWebSocket (onEvent)
EnqueueEvent ==
    /\ socket = "first"
    /\ phase = "idle"
    /\ status = "connected"
    /\ ~mailbox
    /\ mailbox' = TRUE
    /\ UNCHANGED <<host, socket, socketFingerprint, status, callback, phase, effects>>

\* ios/MimiRemote/Sources/State/SessionStoreConnection.swift:connectWebSocket (onStatus)
\* 同文件 isCurrentWebSocketConnection 核对已登记会话、连接代次和当前 Scope。
\* ios/MimiRemote/Sources/Core/API/CodexAppServerSessionClients.swift:CodexAppServerSessionWebSocketClient.connect
\* 凭据拒绝发生在建连失败时，尚未消费该 Socket 的事件；它可排空同 lease 的遗留事件。
AdmitStatus(kind) ==
    /\ phase = "idle"
    /\ socket \in Sockets
    /\ kind # "credentialsInvalid" \/ status = "connecting"
    /\ callback' = [socket |-> socket, scope |-> host, fingerprint |-> socketFingerprint, kind |-> kind]
    /\ phase' = "admitted"
    /\ UNCHANGED <<host, socket, socketFingerprint, status, mailbox, effects>>

\* ios/MimiRemote/Sources/State/SessionStoreConnection.swift:flushRuntimeEvents
\* 有一个事件时消费者持有原 lease，等待 applyRuntimeEvent 的 reducer。
DrainStep ==
    /\ phase = "admitted"
    /\ phase' = IF mailbox THEN "reducing" ELSE "drained"
    /\ mailbox' = FALSE
    /\ UNCHANGED <<host, socket, socketFingerprint, status, callback, effects>>

\* ios/MimiRemote/Sources/State/SessionStoreConnection.swift:applyRuntimeEvent, flushRuntimeEvents
\* 换 Scope 会丢弃 reducer 输出，但 flushRuntimeEvents 仍会返回到原 onStatus。
FinishDrain ==
    /\ phase = "reducing"
    /\ phase' = "drained"
    /\ UNCHANGED <<host, socket, socketFingerprint, status, mailbox, callback, effects>>

\* ios/MimiRemote/Sources/State/SessionStoreConnection.swift:applyWebSocketStatus (.connected)
MarkConnected ==
    /\ phase \in {"idle", "reducing"}
    /\ socket \in Sockets
    /\ phase = "idle" \/ socket = "replacement"
    /\ status = "connecting"
    /\ status' = "connected"
    /\ UNCHANGED <<host, socket, socketFingerprint, mailbox, callback, phase, effects>>

\* ios/MimiRemote/Sources/State/SessionStoreHostSwitching.swift:commitPreparedConnection
\* ios/MimiRemote/Sources/State/SessionStoreTurns.swift:returnToSessionList, selectSession
\* ios/MimiRemote/Sources/State/SessionStoreConnection.swift:connectWebSocket, disconnectWebSocket
\* 合并换主机后建连，或返回列表退役后重新打开同一会话并建连。
ReplaceSocket(scope) ==
    /\ phase = "reducing"
    /\ socket = "first"
    /\ host' = scope
    /\ socket' = "replacement"
    /\ socketFingerprint' = Fingerprint(scope)
    /\ status' = "connecting"
    /\ UNCHANGED <<mailbox, callback, phase, effects>>

OwnsSocket == callback.socket = socket /\ callback.scope = host

\* ios/MimiRemote/Sources/State/SessionStoreConnection.swift:connectWebSocket, applyWebSocketStatus
\* 修复后在 await flushRuntimeEvents 之后重新核对 isCurrentWebSocketConnection，
\* 并按报告 Socket 捕获的 credentialFingerprint 校验凭据归属。
PublishStatus ==
    /\ phase = "drained"
    /\ phase' = "published"
    /\ IF RecheckBeforePublish /\ ~OwnsSocket
          THEN UNCHANGED <<socket, socketFingerprint, status, effects>>
          ELSE LET rejected == callback.kind = "credentialsInvalid"
                               /\ (IF RecheckBeforePublish THEN callback.fingerprint ELSE socketFingerprint)
                                  = Fingerprint(host)
               IN /\ socket' = "none"
                  /\ socketFingerprint' = "none"
                  /\ status' = IF rejected THEN "terminated" ELSE "reconnecting"
                  /\ effects' = effects
                        \cup (IF ~OwnsSocket THEN {"staleStatus"} ELSE {})
                        \cup (IF rejected /\ callback.fingerprint # Fingerprint(host)
                                THEN {"wrongCredential"} ELSE {})
                        \cup (IF ~OwnsSocket /\ socket = "replacement"
                                THEN {"clearedReplacement"} ELSE {})
    /\ UNCHANGED <<host, mailbox, callback>>

Next ==
    \/ EnqueueEvent
    \/ \E kind \in ReportedStatuses : AdmitStatus(kind)
    \/ DrainStep
    \/ FinishDrain
    \/ MarkConnected
    \/ \E scope \in Scopes : ReplaceSocket(scope)
    \/ PublishStatus

Spec == Init /\ [][Next]_vars

TypeOK ==
    /\ host \in Scopes
    /\ socket \in Sockets \cup {"none"}
    /\ socketFingerprint \in Fingerprints \cup {"none"}
    /\ status \in {"connecting", "connected", "reconnecting", "terminated"}
    /\ mailbox \in BOOLEAN
    /\ callback \in {NoCallback} \cup [socket : Sockets, scope : Scopes,
                                        fingerprint : Fingerprints, kind : TerminalStatuses]
    /\ phase \in {"idle", "admitted", "reducing", "drained", "published"}
    /\ effects \subseteq EffectNames

CurrentSocketOwnsStatus == "staleStatus" \notin effects
InvalidationMatchesReportingCredential == "wrongCredential" \notin effects
OldFailureDoesNotClearReplacement == "clearedReplacement" \notin effects
=============================================================================
