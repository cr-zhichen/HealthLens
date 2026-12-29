import BackgroundTasks
import SwiftUI

@main
struct HealthLensApp: App {
    @UIApplicationDelegateAdaptor(PushNotificationManager.self) var pushDelegate
    @StateObject private var engine = SyncEngine.shared
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some Scene {
        WindowGroup {
            Group {
                if engine.onboardingCompleted {
                    MainTabView()
                } else {
                    OnboardingView()
                }
            }
            .environmentObject(engine)
            .overlay(alignment: .top) {
                if let msg = engine.bannerMessage {
                    Text(msg)
                        .font(.footnote.weight(.medium))
                        .foregroundStyle(.primary)
                        .lineLimit(2)
                        .padding(.horizontal, 14)
                        .padding(.vertical, 9)
                        .background(
                            Color(.secondarySystemGroupedBackground),
                            in: RoundedRectangle(cornerRadius: 8, style: .continuous)
                        )
                        .overlay(
                            RoundedRectangle(cornerRadius: 8, style: .continuous)
                                .strokeBorder(Color(.separator).opacity(0.65), lineWidth: 0.5)
                        )
                        .shadow(color: Color.black.opacity(0.10), radius: 8, x: 0, y: 2)
                        .padding(.horizontal, 16)
                        .padding(.top, 8)
                        .transition(
                            reduceMotion
                                ? .opacity
                                : .move(edge: .top).combined(with: .opacity)
                        )
                }
            }
            .animation(.easeOut(duration: 0.2), value: engine.bannerMessage)
            .onOpenURL { url in
                Task { @MainActor in
                    await handleIncomingURL(url)
                }
            }
            .onChange(of: scenePhase) { _, phase in
                if phase == .active, engine.onboardingCompleted {
                    Task {
                        await engine.handleAppBecameActive()
                    }
                }
            }
            .onReceive(
                NotificationCenter.default.publisher(
                    for: UIApplication.protectedDataDidBecomeAvailableNotification
                )
            ) { _ in
                if engine.onboardingCompleted {
                    Task {
                        await engine.handleAppBecameActive()
                    }
                }
            }
            .task {
                if engine.onboardingCompleted {
                    engine.restoreBackgroundServicesOnLaunch()
                    await engine.handleAppBecameActive()
                }
            }
        }
    }

    @MainActor
    private func handleIncomingURL(_ url: URL) async {
        if let parsed = PairingLinkParser.parse(qrOrText: url.absoluteString) {
            do {
                try await engine.pair(serverURL: parsed.serverURL, code: parsed.code)
            } catch {
                engine.showBanner(error.localizedDescription)
            }
            return
        }

        #if targetEnvironment(simulator)
        guard url.scheme?.lowercased() == "healthlens",
              url.host?.lowercased() == "debug",
              let comps = URLComponents(url: url, resolvingAgainstBaseURL: false),
              let action = comps.queryItems?.first(where: { $0.name == "action" })?.value else {
            return
        }
        switch action {
        case "auth_with_write":
            do {
                try await engine.authorizeHealthKit(includeSimulatorWrite: true)
                engine.onboardingStep = 3
            } catch {
                engine.showBanner(error.localizedDescription)
            }
        case "seed":
            do {
                try await SimulatorSampleSeeder.seedInitial30Days(store: engine.healthKit.store)
                engine.showBanner("已向模拟器健康数据库写入示例数据")
            } catch {
                engine.showBanner("写入示例数据失败：\(error.localizedDescription)")
            }
        case "seed_fresh":
            do {
                try await SimulatorSampleSeeder.seedFreshUnlockSamples(store: engine.healthKit.store)
                engine.showBanner("已写入最新增量健康样本")
            } catch {
                engine.showBanner(error.localizedDescription)
            }
        case "delete_latest_workout":
            do {
                if let deleted = try await SimulatorSampleSeeder.deleteLatestWorkout(store: engine.healthKit.store) {
                    engine.showBanner("已删除运动记录 \(deleted.prefix(8))")
                }
            } catch {
                engine.showBanner(error.localizedDescription)
            }
        case "set_simulated_lock":
            let locked = comps.queryItems?.first(where: { $0.name == "locked" })?.value == "true"
            engine.healthKit.simulatedLocked = locked
            engine.showBanner(locked ? "已开启模拟锁屏状态" : "已解除模拟锁屏状态")
        case "check_pending":
            await engine.checkPendingRemoteRequests()
        case "sync_now":
            let reqId = comps.queryItems?.first(where: { $0.name == "requestId" })?.value
            let source = comps.queryItems?.first(where: { $0.name == "source" })?.value ?? "手动立即同步"
            await engine.syncNow(syncRequestId: reqId, sourceLabel: source, daysWindow: 14)
        case "complete_onboarding":
            await engine.completeOnboarding(enableNotifications: true)
        case "preview_onboarding":
            let stepStr = comps.queryItems?.first(where: { $0.name == "step" })?.value ?? "1"
            engine.onboardingStep = Int(stepStr) ?? 1
            engine.onboardingCompleted = false
        case "restore_main":
            engine.onboardingCompleted = engine.credentials != nil && engine.stateStore.onboardingCompleted
        case "tab":
            if let name = comps.queryItems?.first(where: { $0.name == "name" })?.value,
               let tab = MainTab(rawValue: name) {
                engine.selectedTab = tab
            }
        default:
            break
        }
        #endif
    }
}
