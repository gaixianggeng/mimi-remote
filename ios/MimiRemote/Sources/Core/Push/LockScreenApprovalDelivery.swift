import Combine
import Foundation
import SwiftUI

#if canImport(UIKit)
import UIKit
#endif

/// 一次锁屏交互。decision 为空表示用户点了通知本身，也就是「查看详情」。
struct LockScreenApprovalDelivery: Equatable, Identifiable {
    let navigationIntent = UUID()
    let notification: LockScreenApprovalNotification
    let decision: LockScreenApprovalDecision?
    /// 系统回调给出的真实 UNNotificationRequest.identifier。
    /// 静默推送没有这个回调值，Store 会从 deliveredNotifications() 反查。
    let requestIdentifier: String?

    var opensSession: Bool { decision == nil && notification.event != .resolved }

	var id: String {
		notification.approvalIdentifier + "|" + (decision?.rawValue ?? "open") + "|" + navigationIntent.uuidString
	}

	init?(
		userInfo: [AnyHashable: Any],
		actionIdentifier: String,
		requestIdentifier: String? = nil
	) {
		guard let notification = LockScreenApprovalNotification(userInfo: userInfo) else {
			return nil
		}
		self.notification = notification
		self.decision = notification.event == .pending && notification.kind.isActionableFromLockScreen
			? LockScreenApprovalCategory.decision(forActionIdentifier: actionIdentifier)
			: nil
		self.requestIdentifier = requestIdentifier
	}
}

/// 一次投递处理完的结论。只有 `handled` 才会把通知从收件箱消费掉；
/// `retryLater` 表示这次还没开始导航就拿不到可用连接（恢复失败、任务被取消），通知留在
/// 收件箱，下一次前台恢复成功后再试，而不是静默丢掉用户的点击。一旦路由或选择已经切向
/// 目标会话，就只能返回 `handled`，否则同一次点击会在下次闸门打开时被重放。
enum NotificationDeliveryOutcome: Equatable, Sendable {
    case handled
    case retryLater
}

/// 系统回调只负责严格解码并入队，真正的网络动作在视图层执行。静默推送只等待
/// 本地通知清理完成，不等待网络请求。
@MainActor
final class LockScreenApprovalInbox: ObservableObject {
    @Published private(set) var pending: LockScreenApprovalDelivery?
    var navigationOwnership = NotificationNavigationOwnership()
    private let locatingResult = CurrentValueSubject<UUID?, Never>(nil)

    /// 会话列表和旧会话恢复让出第一个请求窗口。只等定位，不等 thread/read；
    /// 否则通知断线时等 bootstrap，bootstrap 又在等通知。慢定位也不能无限挡住重连。
    func prioritizeResultLookup() async {
        guard let id = locatingResult.value, navigationOwnership.isCurrent(id) else { return }
        let deadline = Just(()).delay(for: .seconds(2), scheduler: DispatchQueue.main)
        for await intent in locatingResult.prefix(untilOutputFrom: deadline).values {
            if intent != id { return }
        }
    }

    func finishLookup(_ intent: UUID) {
        if locatingResult.value == intent { locatingResult.send(nil) }
    }

	@discardableResult
	func receive(
		userInfo: [AnyHashable: Any],
		actionIdentifier: String,
		requestIdentifier: String? = nil
	) -> Bool {
		guard let delivery = LockScreenApprovalDelivery(
			userInfo: userInfo,
			actionIdentifier: actionIdentifier,
			requestIdentifier: requestIdentifier
		) else {
			return false
		}
        if delivery.opensSession {
            _ = navigationOwnership.accept(delivery.navigationIntent)
        }
		locatingResult.send(delivery.notification.event == .completed ? delivery.navigationIntent : nil)
		pending = delivery
		return true
    }

    /// 仅用户明确点按重试才重新排入查看操作。不能抢走后续点击或重放审批。
    func retryOpen(_ delivery: LockScreenApprovalDelivery) -> Bool {
        guard delivery.opensSession,
              navigationOwnership.isCurrent(delivery.navigationIntent),
              pending == nil || pending == delivery else { return false }
        _ = navigationOwnership.accept(delivery.navigationIntent)
        locatingResult.send(delivery.notification.event == .completed ? delivery.navigationIntent : nil)
        pending = delivery
        return true
    }

    func consume(_ delivery: LockScreenApprovalDelivery) {
        guard pending == delivery else { return }
        finishLookup(delivery.navigationIntent)
        pending = nil
    }

    func processPending(
        _ handler: (LockScreenApprovalDelivery) async -> NotificationDeliveryOutcome
    ) async {
        guard let delivery = pending else { return }
        // SwiftUI 用 pending 作为 task id。网络操作前清空它会取消正在执行的
        // 通知路由；完成后再消费，同时保留执行期间新收到的通知。
        let outcome = await handler(delivery)
        // 处理方是唯一裁判：它已经把用户带到目标会话就必须消费，哪怕任务在途中被场景
        // 切换或新一轮前台恢复取消。否则下一次闸门打开会把同一次点击当成新点击重放，
        // 把已经离开的用户再次拉回详情。只有处理方判定“这次尚未开始导航”才以 retryLater 保留。
        guard outcome == .handled else { return }
        consume(delivery)
    }
}

/// Device Token 只在 UIApplicationDelegate 回调里出现，而 SwiftUI App 本身拿不到
/// 这些回调。这个桥接把它们转交给 Store，同时保证 App 不持有 delegate 生命周期。
@MainActor
enum PushDeviceTokenBridge {
	static var onToken: ((Data) -> Void)?
	static var onFailure: ((Error) -> Void)?
	/// 静默的「已处理」推送不会经过通知点击回调，只能在这里拿到。
	static var onSilentPayload: (([AnyHashable: Any]) async -> Void)?
}

#if canImport(UIKit)
final class PushApplicationDelegate: NSObject, UIApplicationDelegate {
    func application(
        _ application: UIApplication,
        didRegisterForRemoteNotificationsWithDeviceToken deviceToken: Data
    ) {
        Task { @MainActor in
            PushDeviceTokenBridge.onToken?(deviceToken)
        }
    }

    func application(
        _ application: UIApplication,
        didFailToRegisterForRemoteNotificationsWithError error: Error
    ) {
        Task { @MainActor in
            PushDeviceTokenBridge.onFailure?(error)
        }
    }

    func application(
        _ application: UIApplication,
        didReceiveRemoteNotification userInfo: [AnyHashable: Any],
        fetchCompletionHandler completionHandler: @escaping (UIBackgroundFetchResult) -> Void
    ) {
        Task { @MainActor in
            // 系统只有在这个 completion 返回后才会认为后台清理完成；必须等待
            // Store 反查并删除真实 delivered request，而不是 fire-and-forget。
            await PushDeviceTokenBridge.onSilentPayload?(userInfo)
            completionHandler(.noData)
        }
    }
}
#endif
