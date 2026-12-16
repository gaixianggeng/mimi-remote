--------------------- MODULE ManagedDeviceEntitlementLease ---------------------
EXTENDS Naturals

CONSTANTS MaxGrant, MaxToken, MaxDevice, Guarded
ASSUME Guarded \in BOOLEAN

Grants == 1..MaxGrant
Tokens == 1..MaxToken
Devices == 1..MaxDevice
Requests == {"list", "remove"}
Phases == {"idle", "issuing", "ready", "sent", "unauthorized", "sampled", "done"}

VARIABLES grant, reconciledGrant, cache, tokenGrants, nextToken, requests,
          serverDevice, serverGrant, currentDevice, nextDevice, crossedRetry, staleRevocation

vars == <<grant, reconciledGrant, cache, tokenGrants, nextToken, requests,
          serverDevice, serverGrant, currentDevice, nextDevice, crossedRetry, staleRevocation>>

\* 一个安装、一次设备列表刷新和一次独立设备删除。删除目标是列表中的另一台设备。
\* 缓存只建模有效的 beta 兑换会话。tokenGrants 和 sampledDevice 记录来源，客户端不读取它们。
EmptyRequest ==
    [phase |-> "idle", originalGrant |-> 0, token |-> 0, attempt |-> 0,
     observedDevice |-> 0, sampledDevice |-> 0, listedDevice |-> 0]

Init ==
    /\ grant = 1
    /\ reconciledGrant = 1
    /\ cache = 0
    /\ tokenGrants = [token \in Tokens |-> 0]
    /\ nextToken = 1
    /\ requests = [request \in Requests |-> EmptyRequest]
    /\ serverDevice = 0
    /\ serverGrant = 0
    /\ currentDevice = 0
    /\ nextDevice = 1
    /\ crossedRetry = FALSE
    /\ staleRevocation = FALSE

\* ios/MimiRemote/Sources/State/ManagedConnectionEntitlementStore.swift:performRedemption/acceptRedemption。
\* 权益先发布到 entitlement store，设备 store 在下次操作时核对权益。
RedeemReplacement ==
    /\ grant < MaxGrant
    /\ grant' = grant + 1
    /\ UNCHANGED <<reconciledGrant, cache, tokenGrants, nextToken, requests,
                   serverDevice, serverGrant, currentDevice, nextDevice, crossedRetry, staleRevocation>>

\* ios/MimiRemote/Sources/State/ManagedConnectionDeviceStore.swift:reconcileEntitlement/validManagementToken。
\* 修复后缓存记录所属权益，命中与写入前都核对 expectedScope；Previous 配置关闭 Guarded 复现原反例。
AcquireToken(request, existingToken, originalGrant, attempt, observedDev) ==
    /\ reconciledGrant' = grant
    /\ cache' = IF Guarded /\ existingToken = 0 /\ reconciledGrant # grant THEN 0 ELSE existingToken
    /\ IF existingToken # 0 THEN
           /\ requests' = [requests EXCEPT ![request] =
                [EmptyRequest EXCEPT !.phase = "ready", !.originalGrant = originalGrant,
                                     !.token = existingToken, !.attempt = attempt,
                                     !.observedDevice = observedDev]]
           /\ UNCHANGED <<tokenGrants, nextToken>>
       ELSE
           /\ nextToken \in Tokens
           /\ requests' = [requests EXCEPT ![request] =
                [EmptyRequest EXCEPT !.phase = "issuing", !.originalGrant = originalGrant,
                                     !.token = nextToken, !.attempt = attempt,
                                     !.observedDevice = observedDev]]
           /\ tokenGrants' = [tokenGrants EXCEPT ![nextToken] = grant]
           /\ nextToken' = nextToken + 1

\* ios/MimiRemote/Sources/State/ManagedConnectionDeviceStore.swift:refreshDevices/removeDevice/withRefreshedManagementToken。
BeginRequest(request) ==
    /\ requests[request].phase = "idle"
    /\ LET cacheUsable == IF Guarded
                          THEN reconciledGrant = grant /\ cache # 0 /\ tokenGrants[cache] = grant
                          ELSE reconciledGrant = grant
       IN AcquireToken(request, IF cacheUsable THEN cache ELSE 0, grant, 1, currentDevice)
    /\ UNCHANGED <<grant, serverDevice, serverGrant, currentDevice, nextDevice, crossedRetry, staleRevocation>>

\* ios/MimiRemote/Sources/State/ManagedConnectionDeviceStore.swift:validManagementToken；
\* ios/MimiRemote/Sources/Core/API/ManagedConnectionDeviceAPIClient.swift:createManagementSession。
PublishManagementToken(request) ==
    /\ requests[request].phase = "issuing"
    /\ IF Guarded /\ grant # requests[request].originalGrant THEN
           /\ reconciledGrant' = grant
           /\ cache' = IF reconciledGrant = grant THEN cache ELSE 0
           /\ requests' = [requests EXCEPT ![request].phase = "done"]
       ELSE
           /\ reconciledGrant' = IF Guarded THEN grant ELSE reconciledGrant
           /\ cache' = requests[request].token
           /\ requests' = [requests EXCEPT ![request].phase = "ready"]
    /\ UNCHANGED <<grant, tokenGrants, nextToken, serverDevice,
                   serverGrant, currentDevice, nextDevice, crossedRetry, staleRevocation>>

\* ios/MimiRemote/Sources/State/ManagedConnectionDeviceStore.swift:withRefreshedManagementToken；
\* ios/MimiRemote/Sources/Core/API/ManagedConnectionDeviceAPIClient.swift:listDevices/removeDevice。
IssueRequest(request) ==
    /\ requests[request].phase = "ready"
    /\ requests' = [requests EXCEPT ![request].phase = "sent"]
    /\ crossedRetry' = (crossedRetry \/
           (requests[request].attempt = 2 /\ tokenGrants[requests[request].token] # requests[request].originalGrant))
    /\ UNCHANGED <<grant, reconciledGrant, cache, tokenGrants, nextToken,
                   serverDevice, serverGrant, currentDevice, nextDevice, staleRevocation>>

\* ios/MimiRemote/Sources/State/ManagedConnectionDeviceStore.swift:withRefreshedManagementToken。
\* 401 到达与 MainActor 处理该回执之间允许兑换新权益。
ReceiveUnauthorized(request) ==
    /\ requests[request].phase = "sent"
    /\ requests' = [requests EXCEPT ![request].phase = "unauthorized"]
    /\ UNCHANGED <<grant, reconciledGrant, cache, tokenGrants, nextToken, serverDevice,
                   serverGrant, currentDevice, nextDevice, crossedRetry, staleRevocation>>

\* ios/MimiRemote/Sources/State/ManagedConnectionDeviceStore.swift:invalidateManagementSession/withRefreshedManagementToken。
RetryRequest(request) ==
    /\ requests[request].phase = "unauthorized"
    /\ requests[request].attempt = 1
    /\ IF Guarded /\ grant # requests[request].originalGrant THEN
           /\ cache' = IF cache = requests[request].token THEN 0 ELSE cache
           /\ requests' = [requests EXCEPT ![request].phase = "done"]
           /\ UNCHANGED <<reconciledGrant, tokenGrants, nextToken>>
       ELSE
           /\ LET existingToken == IF reconciledGrant = grant /\ cache # requests[request].token
                                      /\ (~Guarded \/ (cache # 0 /\ tokenGrants[cache] = grant))
                                   THEN cache ELSE 0
              IN AcquireToken(request, existingToken, requests[request].originalGrant, 2, requests[request].observedDevice)
    /\ UNCHANGED <<grant, serverDevice, serverGrant, currentDevice, nextDevice, crossedRetry, staleRevocation>>

\* ios/MimiRemote/Sources/State/ManagedConnectionDeviceStore.swift:withRefreshedManagementToken/removeDevice。
FinishRequest(request) ==
    /\ \/ request = "remove" /\ requests[request].phase = "sent"
       \/ requests[request].phase = "unauthorized" /\ requests[request].attempt = 2
    /\ cache' = IF requests[request].phase = "unauthorized" /\ cache = requests[request].token THEN 0 ELSE cache
    /\ requests' = [requests EXCEPT ![request].phase = "done"]
    /\ UNCHANGED <<grant, reconciledGrant, tokenGrants, nextToken, serverDevice,
                   serverGrant, currentDevice, nextDevice, crossedRetry, staleRevocation>>

\* ios/MimiRemote/Sources/State/ManagedConnectionDeviceStore.swift:ensureMobileDeviceRegistered/reconcileEntitlement；
\* ios/MimiRemote/Sources/Core/Security/ManagedConnectionMobileIdentityStore.swift:rememberRegisteredDeviceID。
RegisterDevice ==
    /\ currentDevice = 0
    /\ serverDevice = 0
    /\ nextDevice \in Devices
    /\ reconciledGrant' = grant
    /\ cache' = IF reconciledGrant = grant THEN cache ELSE 0
    /\ currentDevice' = nextDevice
    /\ serverDevice' = nextDevice
    /\ serverGrant' = grant
    /\ nextDevice' = nextDevice + 1
    /\ UNCHANGED <<grant, tokenGrants, nextToken, requests, crossedRetry, staleRevocation>>

\* ios/MimiRemote/Sources/Core/API/ManagedConnectionDeviceAPIClient.swift:removeDevice；另一管理客户端可先删除远端登记。
RevokeServerDevice ==
    /\ serverDevice # 0
    /\ serverDevice' = 0
    /\ serverGrant' = 0
    /\ UNCHANGED <<grant, reconciledGrant, cache, tokenGrants, nextToken, requests,
                   currentDevice, nextDevice, crossedRetry, staleRevocation>>

\* ios/MimiRemote/Sources/Core/API/ManagedConnectionDeviceAPIClient.swift:listDevices；服务端采样和 MainActor 提交分开。
SampleDeviceList ==
    /\ requests["list"].phase = "sent"
    /\ requests' = [requests EXCEPT !["list"].phase = "sampled",
         !["list"].sampledDevice = currentDevice,
         !["list"].listedDevice = IF tokenGrants[requests["list"].token] = serverGrant THEN serverDevice ELSE 0]
    /\ UNCHANGED <<grant, reconciledGrant, cache, tokenGrants, nextToken, serverDevice,
                   serverGrant, currentDevice, nextDevice, crossedRetry, staleRevocation>>

\* ios/MimiRemote/Sources/State/ManagedConnectionDeviceStore.swift:refreshDevices/reconcileCurrentDeviceAfterRemoteRevocation；
\* ios/MimiRemote/Sources/Core/Security/ManagedConnectionMobileIdentityStore.swift:rotateCredentialAfterRevocation。
ReconcileDeviceList ==
    /\ requests["list"].phase = "sampled"
    /\ LET staleGrant == Guarded /\ grant # requests["list"].originalGrant
           sameObserved == ~Guarded \/ (requests["list"].observedDevice # 0
                                        /\ currentDevice = requests["list"].observedDevice)
           rotate == ~staleGrant /\ sameObserved
                     /\ currentDevice # 0 /\ requests["list"].listedDevice # currentDevice
       IN /\ currentDevice' = IF rotate THEN 0 ELSE currentDevice
          /\ staleRevocation' = (staleRevocation \/
                  (rotate /\ currentDevice # requests["list"].sampledDevice))
    /\ requests' = [requests EXCEPT !["list"].phase = "done"]
    /\ UNCHANGED <<grant, reconciledGrant, cache, tokenGrants, nextToken, serverDevice,
                   serverGrant, nextDevice, crossedRetry>>

Next ==
    \/ RedeemReplacement
    \/ \E request \in Requests :
           \/ BeginRequest(request)
           \/ PublishManagementToken(request)
           \/ IssueRequest(request)
           \/ ReceiveUnauthorized(request)
           \/ RetryRequest(request)
           \/ FinishRequest(request)
    \/ RegisterDevice
    \/ RevokeServerDevice
    \/ SampleDeviceList
    \/ ReconcileDeviceList

Spec == Init /\ [][Next]_vars

TypeOK ==
    /\ grant \in Grants
    /\ reconciledGrant \in Grants
    /\ cache \in Tokens \cup {0}
    /\ tokenGrants \in [Tokens -> Grants \cup {0}]
    /\ nextToken \in 1..(MaxToken + 1)
    /\ requests \in [Requests -> [phase : Phases, originalGrant : Grants \cup {0},
          token : Tokens \cup {0}, attempt : 0..2, observedDevice : Devices \cup {0},
          sampledDevice : Devices \cup {0}, listedDevice : Devices \cup {0}]]
    /\ serverDevice \in Devices \cup {0}
    /\ serverGrant \in Grants \cup {0}
    /\ currentDevice \in Devices \cup {0}
    /\ nextDevice \in 1..(MaxDevice + 1)
    /\ crossedRetry \in BOOLEAN
    /\ staleRevocation \in BOOLEAN

CurrentGrantOwnsManagementToken ==
    (cache # 0 /\ reconciledGrant = grant) => tokenGrants[cache] = grant

InitialRequestUsesOriginalGrant ==
    \A request \in Requests :
        (requests[request].phase = "sent" /\ requests[request].attempt = 1)
            => tokenGrants[requests[request].token] = requests[request].originalGrant

RetryKeepsOriginalGrant == ~crossedRetry

ListCannotRevokeNewerRegistration == ~staleRevocation
================================================================================
