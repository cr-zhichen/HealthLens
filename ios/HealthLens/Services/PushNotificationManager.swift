import BackgroundTasks
import Foundation
import UIKit
import UserNotifications

enum PushChannelState: String {
    case ready
    case denied
    case unsupported
}

@MainActor
final class PushNotificationManager: NSObject, UIApplicationDelegate, UNUserNotificationCenterDelegate {
    static weak var shared: PushNotificationManager?
    private(set) var apnsTokenHex: String?
    private(set) var notificationAuth: String = "notDetermined"

    override init() {
        super.init()
        PushNotificationManager.shared = self
    }

    func application(
        _ application: UIApplication,
        didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]? = nil
    ) -> Bool {
        UNUserNotificationCenter.current().delegate = self
        registerBackgroundTasks()

        if SyncEngine.shared.onboardingCompleted {
            application.registerForRemoteNotifications()
            SyncEngine.shared.restoreBackgroundServicesOnLaunch()
        }

        Task { @MainActor in
            await refreshAuthorizationStatus()
        }
        return true
    }

    private func registerBackgroundTasks() {
        BGTaskScheduler.shared.register(forTaskWithIdentifier: "cn.ccrui.healthlens.refresh", using: nil) { task in
            let work = Task { @MainActor in
                await SyncEngine.shared.drainPendingDeviceCommands()
                await SyncEngine.shared.checkPendingRemoteRequests()
                await SyncEngine.shared.syncNow(sourceLabel: "后台刷新同步")
                SyncEngine.shared.scheduleBackgroundTasks()
                task.setTaskCompleted(success: !Task.isCancelled)
            }
            task.expirationHandler = {
                work.cancel()
                task.setTaskCompleted(success: false)
            }
        }

        BGTaskScheduler.shared.register(forTaskWithIdentifier: "cn.ccrui.healthlens.backfill", using: nil) { task in
            let work = Task { @MainActor in
                await SyncEngine.shared.resumeHistoricalBackfill()
                SyncEngine.shared.scheduleBackgroundTasks()
                task.setTaskCompleted(success: !Task.isCancelled)
            }
            task.expirationHandler = {
                work.cancel()
                task.setTaskCompleted(success: false)
            }
        }
    }

    func requestPermissionAndRegister() async -> Bool {
        let center = UNUserNotificationCenter.current()
        let granted = (try? await center.requestAuthorization(options: [.alert, .sound, .badge])) ?? false
        await refreshAuthorizationStatus()
        UIApplication.shared.registerForRemoteNotifications()
        return granted
    }

    func refreshAuthorizationStatus() async {
        let settings = await UNUserNotificationCenter.current().notificationSettings()
        let authValue: String
        switch settings.authorizationStatus {
        case .authorized, .provisional, .ephemeral:
            authValue = "granted"
        case .notDetermined:
            authValue = "notDetermined"
        default:
            authValue = "denied"
        }
        notificationAuth = authValue
        if SyncEngine.shared.onboardingCompleted || authValue == "granted" {
            UIApplication.shared.registerForRemoteNotifications()
        }
        SyncEngine.shared.updatePushStatus(
            token: apnsTokenHex,
            apnsEnv: Self.apnsEnvironment,
            auth: authValue
        )
    }

    func application(
        _ application: UIApplication,
        didRegisterForRemoteNotificationsWithDeviceToken deviceToken: Data
    ) {
        let hex = deviceToken.map { String(format: "%02x", $0) }.joined()
        apnsTokenHex = hex
        SyncEngine.shared.updatePushStatus(
            token: hex,
            apnsEnv: Self.apnsEnvironment,
            auth: notificationAuth
        )
    }

    func application(
        _ application: UIApplication,
        didFailToRegisterForRemoteNotificationsWithError error: Error
    ) {
        SyncEngine.shared.updatePushStatus(
            token: nil,
            apnsEnv: Self.apnsEnvironment,
            auth: notificationAuth
        )
    }

    /// 处理 APNs 静默后台唤醒推送（content-available: 1），支持健康同步与下行设备指令。
    func application(
        _ application: UIApplication,
        didReceiveRemoteNotification userInfo: [AnyHashable: Any],
        fetchCompletionHandler completionHandler: @escaping (UIBackgroundFetchResult) -> Void
    ) {
        guard let hl = userInfo["hl"] as? [String: Any],
              let pushType = hl["type"] as? String else {
            completionHandler(.noData)
            return
        }

        if pushType == "device_command" {
            Task { @MainActor in
                let handled = await SyncEngine.shared.handleRemoteCommandPush()
                completionHandler(handled ? .newData : .noData)
            }
            return
        }

        guard pushType == "sync_request",
              let reqId = hl["syncRequestId"] as? String else {
            completionHandler(.noData)
            return
        }
        let initiator = (hl["initiator"] as? String) ?? "AI 应用"
        let notifyIfLocked = (hl["notifyIfLocked"] as? Bool) ?? true
        let rawCategories = hl["categories"] as? [String]
        let requestedCategories: Set<HealthCategory>? = rawCategories.map {
            Set($0.compactMap(HealthCategory.init(rawValue:)))
        }
        Task { @MainActor in
            let outcome = await SyncEngine.shared.handleRemoteSyncRequest(
                syncRequestId: reqId,
                initiator: initiator,
                requestedCategories: requestedCategories,
                notifyIfLocked: notifyIfLocked
            )
            switch outcome {
            case .uploaded:
                completionHandler(.newData)
            case .lockedHandled:
                completionHandler(.noData)
            case .failed:
                completionHandler(.failed)
            }
        }
    }

    /// 前台也展示解锁提醒横幅。
    func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        willPresent notification: UNNotification
    ) async -> UNNotificationPresentationOptions {
        [.banner, .sound]
    }

    /// 用户点击锁屏/横幅提醒后解锁进入 App，自动为对应 AI 应用执行增量同步。
    func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        didReceive response: UNNotificationResponse
    ) async {
        let userInfo = response.notification.request.content.userInfo
        let hl = userInfo["hl"] as? [String: Any]
        let reqId = hl?["syncRequestId"] as? String
        let initiator = (hl?["initiator"] as? String) ?? "AI 应用"
        #if targetEnvironment(simulator)
        SyncEngine.shared.healthKit.simulatedLocked = false
        #endif
        SyncEngine.shared.selectedTab = .sync
        await SyncEngine.shared.drainPendingDeviceCommands()
        await SyncEngine.shared.enqueueOrRunSync(
            syncRequestId: reqId,
            sourceLabel: "\(initiator) 请求同步"
        )
    }

    /// 读取安装包描述文件中的 aps-environment；无描述文件（App Store / TestFlight）视为正式环境。
    static let apnsEnvironment: String = {
        guard let url = Bundle.main.url(forResource: "embedded", withExtension: "mobileprovision"),
              let data = try? Data(contentsOf: url),
              let text = String(data: data, encoding: .isoLatin1),
              let start = text.range(of: "<?xml"),
              let end = text.range(of: "</plist>"),
              let xml = text[start.lowerBound..<end.upperBound].data(using: .isoLatin1),
              let plist = try? PropertyListSerialization.propertyList(from: xml, format: nil) as? [String: Any],
              let entitlements = plist["Entitlements"] as? [String: Any]
        else { return "production" }
        return entitlements["aps-environment"] as? String == "development" ? "sandbox" : "production"
    }()
}
