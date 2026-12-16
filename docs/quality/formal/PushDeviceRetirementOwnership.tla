-------------------- MODULE PushDeviceRetirementOwnership -------------------
CONSTANTS SerializeLifecycle, ProtectActivity, ProtectActions
ASSUME /\ SerializeLifecycle \in BOOLEAN
       /\ ProtectActivity \in BOOLEAN
       /\ ProtectActions \in BOOLEAN

Original == 1
Replacement == 2
Absent == 0
Generations == {Absent, Original, Replacement}

VARIABLES device, activity, providerReply, retirement, approval, lostCurrentTicket
vars == <<device, activity, providerReply, retirement, approval, lostCurrentTicket>>

(* internal/pushbridge/manager.go:RegisterDevice/RetireDevice/retireDeviceIfTicket
   与 internal/pushbridge/liveactivity.go:registerTicket 共用 deviceLifecycle。
   SerializeLifecycle = FALSE 对照修复前的实现。 *)
NotRetiring == SerializeLifecycle => retirement.phase \notin {"actions", "activity"}

(* 只保留一个设备标识；代次是模型中的归属记录，生产清理只接收设备 ID。
   两次登记使用同一用途的活动票据，后登记的替换同槽的旧票据。 *)
Init ==
    /\ device = Original
    /\ activity = Original
    /\ providerReply = Absent
    /\ retirement = [phase |-> "idle", owner |-> Absent]
    /\ approval = [sample |-> Absent, owner |-> Absent, member |-> FALSE]
    /\ lostCurrentTicket = FALSE

(* internal/pushbridge/manager.go:fanout 保存发出通知所用的设备通知票据。
   初始设备可先收到此前已结算审批的静默通知。 *)
SendOriginalNotification ==
    /\ device = Original
    /\ providerReply = Absent
    /\ providerReply' = Original
    /\ UNCHANGED <<device, activity, retirement, approval, lostCurrentTicket>>

(* internal/httpapi/push.go:pushUnregisterDevice 调用
   internal/pushbridge/manager.go:RetireDevice 与 DeviceStore.Remove。
   模型的显式注销从成功删除原登记的分支开始。 *)
UnregisterOriginal ==
    /\ retirement.phase = "idle"
    /\ device = Original
    /\ device' = Absent
    /\ retirement' = [phase |-> "actions", owner |-> device]
    /\ UNCHANGED <<activity, providerReply, approval, lostCurrentTicket>>

(* internal/pushbridge/manager.go:fanout 与
   internal/pushbridge/devices.go:DeviceStore.RemoveIfTicket。
   回复先核对原通知票据，删除成功后才进入扇出的两次清理。 *)
ReceiveProviderReply ==
    /\ providerReply = Original
    /\ (device = Original => retirement.phase = "idle")
    /\ providerReply' = Absent
    /\ IF device = providerReply
          THEN /\ device' = Absent
               /\ retirement' = [phase |-> "actions", owner |-> device]
          ELSE UNCHANGED <<device, retirement>>
    /\ UNCHANGED <<activity, approval, lostCurrentTicket>>

(* internal/httpapi/push.go:pushRegisterDevice 调用
   internal/pushbridge/manager.go:RegisterDevice 与 DeviceStore.Register。 *)
RegisterReplacement ==
    /\ NotRetiring
    /\ device = Absent
    /\ retirement.owner = Original
    /\ device' = Replacement
    /\ UNCHANGED <<activity, providerReply, retirement, approval, lostCurrentTicket>>

(* internal/httpapi/push_liveactivity.go:pushRegisterLiveActivity，
   internal/pushbridge/liveactivity.go:LiveActivityEngine.Register 与
   internal/pushbridge/liveactivity_store.go:ActivityTicketStore.Register。
   该路径在替代设备已存在后登记一张有效票据。 *)
RegisterReplacementActivity ==
    /\ NotRetiring
    /\ device = Replacement
    /\ activity # Replacement
    /\ activity' = Replacement
    /\ UNCHANGED <<device, providerReply, retirement, approval, lostCurrentTicket>>

(* internal/pushbridge/manager.go:PreparePending 先从
   internal/pushbridge/devices.go:DeviceStore.Active 取得设备快照。 *)
SampleApprovalDevices ==
    /\ approval.sample = Absent
    /\ device # Absent
    /\ approval' = [approval EXCEPT !.sample = device]
    /\ UNCHANGED <<device, activity, providerReply, retirement, lostCurrentTicket>>

(* internal/pushbridge/actions.go:ActionStore.Issue 保存此前采样的设备 ID。
   owner 只用于区分签发依据的登记代次。 *)
IssueApproval ==
    /\ approval.sample # Absent
    /\ approval.owner = Absent
    /\ approval' = [approval EXCEPT !.owner = approval.sample, !.member = TRUE]
    /\ UNCHANGED <<device, activity, providerReply, retirement, lostCurrentTicket>>

(* internal/httpapi/push.go:pushUnregisterDevice 与
   internal/pushbridge/manager.go:fanout 均调用
   internal/pushbridge/actions.go:ActionStore.RevokeDevice。
   ProtectActions 是归属检查的对照开关。 *)
RevokeActions ==
    /\ retirement.phase = "actions"
    /\ retirement' = [retirement EXCEPT !.phase = "activity"]
    /\ approval' = [approval EXCEPT !.member =
         (approval.member /\ ProtectActions /\ approval.owner # retirement.owner)]
    /\ UNCHANGED <<device, activity, providerReply, lostCurrentTicket>>

(* internal/pushbridge/liveactivity.go:LiveActivityEngine.RemoveDevice
   调用 internal/pushbridge/liveactivity_store.go:ActivityTicketStore.RemoveDevice，
   按设备 ID 删除票据，再移除内存投递状态。ProtectActivity 是对照开关。 *)
RemoveActivity ==
    /\ retirement.phase = "activity"
    /\ retirement' = [retirement EXCEPT !.phase = "done"]
    /\ activity' = IF ProtectActivity /\ activity # retirement.owner
                    THEN activity ELSE Absent
    /\ lostCurrentTicket' = (lostCurrentTicket \/
         (activity = device /\ device # Absent /\ activity' = Absent))
    /\ UNCHANGED <<device, providerReply, approval>>

Next ==
    \/ SendOriginalNotification
    \/ UnregisterOriginal
    \/ ReceiveProviderReply
    \/ RegisterReplacement
    \/ RegisterReplacementActivity
    \/ SampleApprovalDevices
    \/ IssueApproval
    \/ RevokeActions
    \/ RemoveActivity

Spec == Init /\ [][Next]_vars /\ WF_vars(RevokeActions) /\ WF_vars(RemoveActivity)

TypeOK ==
    /\ device \in Generations
    /\ activity \in Generations
    /\ providerReply \in {Absent, Original}
    /\ retirement \in [phase : {"idle", "actions", "activity", "done"},
                        owner : {Absent, Original}]
    /\ approval \in [sample : Generations, owner : Generations, member : BOOLEAN]
    /\ lostCurrentTicket \in BOOLEAN

RetiredCleanupCannotDeleteCurrentTickets == ~lostCurrentTicket

NewActionsKeepCurrentDeviceMembership ==
    (approval.owner # Absent /\ approval.owner = device) => approval.member

DeviceAndActivityOwnershipConverge ==
    (retirement.phase \in {"actions", "activity"})
        ~> (retirement.phase = "done" /\ activity \in {Absent, device})
=============================================================================
