import BackgroundTasks
import CoreLocation
import Foundation
import HealthKit
import UIKit

enum MainTab: String {
    case sync
    case metrics
    case settings
}

enum RemoteSyncOutcome {
    case uploaded
    case lockedHandled
    case failed
}

@MainActor
final class SyncEngine: ObservableObject {
    static let shared = SyncEngine()

    let keychain = KeychainStore()
    let stateStore = SyncStateStore()
    let api = APIClient()
    let healthKit = HealthKitManager()
    let locationManager = LocationManager()
    let scheduleManager = ScheduleManager()
    let alarmManager = AlarmKitManager()
    let motionManager = MotionContextManager()
    let oppoProvider: OppoHealthProvider
    lazy var wearableWriter = WearableHealthKitWriter(store: healthKit.store)
    private var wearableProviders: [WearableCloudProvider] { [oppoProvider] }

    @Published var credentials: PairedCredentials?
    @Published var onboardingCompleted: Bool
    @Published var onboardingStep: Int = 1
    @Published var selectedTab: MainTab = .sync
    @Published var enabledCategories: Set<HealthCategory>
    @Published var deviceName: String
    @Published var isSyncing: Bool = false
    @Published var lastSyncDate: Date?
    @Published var todayUploadedCount: Int
    @Published var backfillProgress: Int
    @Published var backfillDone: Bool
    @Published var backfillEarliestDate: Date?
    @Published var backfillStatusDetail: String?
    @Published var syncLogs: [SyncLogEntry]
    @Published var categoryLastSync: [String: Date]
    @Published var pushChannelState: PushChannelState = .unsupported
    @Published var bannerMessage: String?
    @Published var recordBriefVisits: Bool
    @Published var locationFences: [LocationPlaceFence]
    @Published var lastLocationSummary: String?
    @Published var lastLocationUpdatedAt: Date?
    @Published var locationAuthStatus: CLAuthorizationStatus
    @Published var motionTrackingEnabled: Bool
    @Published var syncWorkoutRoutes: Bool
    @Published var shareDeviceRuntime: Bool
    @Published var selectedCalendarIds: [String]
    @Published var availableCalendars: [CalendarSourceOption] = []
    @Published var activeAlarms: [DeviceAlarmPayload] = []
    @Published var recentSignals: [ContextSignalPayload] = []
    @Published var wearableSources: [WearableSourceStatusPayload] = []
    @Published var isSyncingWearable: Bool = false
    @Published var wearableSyncProgress: WearableSyncProgress?
    @Published var oppoSyncReport: WearableSyncReport?
    @Published var deniedWearableWriteLabels: [String] = []
    @Published var bridgeHrvToHealthKit: Bool

    private var apnsToken: String?
    private var apnsEnv: String = "production"
    private var notificationAuth: String = "notDetermined"
    private var queuedSyncRequest: (id: String?, sourceLabel: String, daysWindow: Int?, forceWearablePull: Bool, forceFullWearableHistory: Bool)?
    private var pendingCategoryBackfills: Set<HealthCategory> = []
    private var lastUploadedLocation: (lat: Double, lon: Double, label: String?, at: Date)?
    private var observerDebounceTask: Task<Bool, Never>?
    private var lastSelfHealthKitWriteAt: Date?
    private var isFlushingRetryQueue = false
    private var isDrainingCommands = false

    nonisolated static func isCancellationError(_ error: Error) -> Bool {
        if error is CancellationError { return true }
        if let urlErr = error as? URLError, urlErr.code == .cancelled { return true }
        let nsErr = error as NSError
        return nsErr.domain == NSURLErrorDomain && nsErr.code == NSURLErrorCancelled
    }

    var enabledHealthCategories: Set<HealthCategory> {
        Set(enabledCategories.filter(\.isHealthKitBacked))
    }

    private init() {
        self.oppoProvider = OppoHealthProvider(stateStore: stateStore)
        let creds = keychain.load()
        self.credentials = creds
        self.onboardingCompleted = creds != nil && stateStore.onboardingCompleted
        self.onboardingStep = (creds != nil && !stateStore.onboardingCompleted) ? 2 : 1
        self.enabledCategories = stateStore.enabledCategories
        let storedName = stateStore.deviceName
        self.deviceName = storedName.isEmpty ? UIDevice.current.name : storedName
        self.lastSyncDate = stateStore.lastSyncDate
        self.todayUploadedCount = stateStore.todayUploadedCount
        self.backfillProgress = stateStore.backfillProgress
        self.backfillDone = stateStore.backfillDone
        self.backfillEarliestDate = stateStore.backfillEarliestDate
        self.syncLogs = stateStore.syncLogs
        self.categoryLastSync = stateStore.categoryLastSync
        self.recordBriefVisits = stateStore.recordBriefVisits
        self.locationFences = stateStore.locationFences
        self.lastLocationSummary = stateStore.lastLocationSummary
        self.lastLocationUpdatedAt = stateStore.lastLocationUpdatedAt
        self.locationAuthStatus = locationManager.authorizationStatus
        self.motionTrackingEnabled = stateStore.motionTrackingEnabled
        self.syncWorkoutRoutes = stateStore.syncWorkoutRoutes
        self.shareDeviceRuntime = stateStore.shareDeviceRuntime
        self.selectedCalendarIds = stateStore.selectedCalendarIds
        self.recentSignals = stateStore.recentSignalsCache
        self.availableCalendars = scheduleManager.availableEventCalendars()
        self.activeAlarms = alarmManager.loadCurrentAlarms(stateStore: stateStore)
        self.wearableSources = [oppoProvider].compactMap { $0.currentStatus() }
        self.oppoSyncReport = stateStore.loadWearableSyncReport(providerId: WearableProviderDescriptor.oppo.id)
        let savedBridgeHrv = stateStore.bridgeHrvToHealthKit
        self.bridgeHrvToHealthKit = savedBridgeHrv
        if oppoProvider.connectionState == .connected {
            self.deniedWearableWriteLabels = wearableWriter.deniedWriteTypeLabels(
                for: Set(enabledCategories.filter(\.isHealthKitBacked)),
                includeHrv: savedBridgeHrv
            )
        }
        bindLocationCallbacks()
    }

    private func bindLocationCallbacks() {
        locationManager.onAuthorizationChanged = { [weak self] status in
            guard let self else { return }
            self.locationAuthStatus = status
            guard self.onboardingCompleted, self.enabledCategories.contains(.location) else { return }
            self.locationManager.configureMonitoring(enabled: true, fences: self.locationFences)
            if self.locationManager.isAuthorized && self.lastLocationUpdatedAt == nil {
                _ = await self.reportCurrentLocation(source: .manual, syncRequestId: nil)
            }
        }
        locationManager.onBackgroundLocation = { [weak self] location, source in
            guard let self else { return }
            await self.handleBackgroundLocationCapture(location, source: source)
        }
        locationManager.onVisit = { [weak self] visit in
            guard let self else { return }
            await self.handleCapturedVisit(visit)
        }
        locationManager.onRegionTransition = { [weak self] fenceId, isEntry in
            guard let self else { return }
            await self.handleGeofenceTransition(fenceId: fenceId, isEntry: isEntry)
        }
    }

    var historyCompletedSummaryText: String {
        guard let earliest = backfillEarliestDate else { return "全部历史数据" }
        return "全部历史数据（自 \(Self.ymString(from: earliest)) 起）"
    }

    private static func ymString(from date: Date) -> String {
        let fmt = DateFormatter()
        fmt.calendar = Calendar(identifier: .gregorian)
        fmt.locale = Locale(identifier: "en_US_POSIX")
        fmt.timeZone = .current
        fmt.dateFormat = "yyyy-MM"
        return fmt.string(from: date)
    }

    /// 为每次后台任务分配独立的 UIBackgroundTaskIdentifier，避免健康同步与位置回调并发时互相提前终止。
    private func beginBackgroundProtection(name: String) -> UIBackgroundTaskIdentifier {
        var taskId: UIBackgroundTaskIdentifier = .invalid
        taskId = UIApplication.shared.beginBackgroundTask(withName: name) {
            if taskId != .invalid {
                UIApplication.shared.endBackgroundTask(taskId)
                taskId = .invalid
            }
        }
        return taskId
    }

    private func endBackgroundProtection(_ taskId: UIBackgroundTaskIdentifier) {
        guard taskId != .invalid else { return }
        UIApplication.shared.endBackgroundTask(taskId)
    }

    var serverHostLabel: String {
        guard let raw = credentials?.serverURL, let url = URL(string: raw), let host = url.host else {
            return credentials?.serverURL ?? "未连接"
        }
        if let port = url.port {
            return "\(host):\(port)"
        }
        return host
    }

    var lastSyncDisplayText: String {
        guard let lastSyncDate else { return "尚未同步" }
        let mins = max(0, Int(Date().timeIntervalSince(lastSyncDate) / 60))
        if mins < 1 { return "刚刚" }
        if mins < 60 { return "\(mins) 分钟前" }
        let hours = mins / 60
        if hours < 24 { return "\(hours) 小时前" }
        return "\(hours / 24) 天前"
    }

    private func dynamicDaysWindow(minimum: Int = 3, maximum: Int = 30) -> Int {
        guard let lastSyncDate else { return max(minimum, 7) }
        let elapsedDays = Int(ceil(Date().timeIntervalSince(lastSyncDate) / 86_400)) + 2
        return min(maximum, max(minimum, elapsedDays))
    }

    /// 合并 Apple Watch 连续触发的多路 HKObserverQuery 后台回调（2 秒防抖），
    /// 防抖任务仅负责 2 秒等待而不包裹实际同步，避免本 App 写入系统「健康」触发的回调反过来取消正在运行的同步任务。
    private func scheduleObserverSync() async {
        if isSyncingWearable { return }
        if let lastWrite = lastSelfHealthKitWriteAt, Date().timeIntervalSince(lastWrite) < 10.0 {
            return
        }
        if isSyncing {
            if queuedSyncRequest == nil {
                queuedSyncRequest = (
                    id: nil,
                    sourceLabel: "后台自动同步",
                    daysWindow: nil,
                    forceWearablePull: false,
                    forceFullWearableHistory: false
                )
            }
            return
        }
        observerDebounceTask?.cancel()
        let sleepTask = Task { @MainActor () -> Bool in
            do {
                try await Task.sleep(nanoseconds: 2_000_000_000)
                return !Task.isCancelled
            } catch {
                return false
            }
        }
        observerDebounceTask = sleepTask
        let shouldProceed = await sleepTask.value
        if observerDebounceTask == sleepTask {
            observerDebounceTask = nil
        }
        guard shouldProceed, !isSyncing, !isSyncingWearable else { return }
        if let lastWrite = lastSelfHealthKitWriteAt, Date().timeIntervalSince(lastWrite) < 10.0 {
            return
        }
        await syncNow(sourceLabel: "后台自动同步")
    }

    /// 检测服务端数据清理纪元变化：若用户在网页控制台清空过数据，立即清空本地指纹与锚点以便自动补齐。
    @discardableResult
    private func applyServerDataEpoch(_ remoteEpoch: Int?) -> Bool {
        guard let remoteEpoch, remoteEpoch > 0 else { return false }
        let localEpoch = stateStore.serverDataEpoch
        if localEpoch > 0 && remoteEpoch != localEpoch {
            stateStore.clearAnchors()
            stateStore.resetBackfill()
            stateStore.serverDataEpoch = remoteEpoch
            backfillDone = false
            backfillProgress = 0
            return true
        }
        if localEpoch == 0 {
            stateStore.serverDataEpoch = remoteEpoch
        }
        return false
    }

    func restoreBackgroundServicesOnLaunch() {
        guard onboardingCompleted, credentials != nil else { return }
        healthKit.setupBackgroundDelivery(for: enabledHealthCategories) { [weak self] in
            await self?.scheduleObserverSync()
        }
        locationManager.configureMonitoring(
            enabled: enabledCategories.contains(.location),
            fences: locationFences
        )
        scheduleBackgroundTasks()
    }

    func handleAppBecameActive() async {
        todayUploadedCount = stateStore.todayUploadedCount
        locationAuthStatus = locationManager.authorizationStatus
        scheduleManager.refreshAuthorizationStatus()
        alarmManager.refreshAuthorizationStatus()
        motionManager.refreshAuthorizationStatus()
        availableCalendars = scheduleManager.availableEventCalendars()
        activeAlarms = alarmManager.loadCurrentAlarms(stateStore: stateStore)
        recentSignals = stateStore.recentSignalsCache
        performWearableStressCleanupIfNeeded()
        refreshWearableStatuses()
        guard onboardingCompleted, let credentials else { return }
        await flushRetryQueue(credentials: credentials)
        await flushPendingLocationReport(credentials: credentials)
        await flushPendingSignals(credentials: credentials)
        await drainPendingDeviceCommands()
        await checkPendingRemoteRequests()
        // 一次性将近 90 天睡眠记录按「夜间主睡眠 / 白天小睡」重新拆分上传，修正旧版混入白天心率的记录
        if !stateStore.sleepSplitV2Migrated && enabledCategories.contains(.sleep) && !isSyncing {
            await refreshRecentSleepSplit(credentials: credentials)
        }
        // 超过 15 分钟未同步，或尚有未完成的历史数据（含穿戴历史回溯）时自动执行前台同步与续传
        let staleSec = lastSyncDate.map { Date().timeIntervalSince($0) } ?? .infinity
        let needsWearableHistory = wearableProviders.contains {
            $0.connectionState == .connected && !$0.isHistorySyncComplete
        }
        if (staleSec >= 15 * 60 || !backfillDone || needsWearableHistory) && !isSyncing {
            await syncNow(
                sourceLabel: (!backfillDone || needsWearableHistory) ? "自动续传历史数据" : "前台自动同步",
                daysWindow: dynamicDaysWindow()
            )
        } else {
            await pushDeviceMetadata()
        }
    }

    func pair(serverURL: String, code: String) async throws {
        let normalizedURL = PairingLinkParser.normalizeServerURL(serverURL)
        guard let normalizedCode = PairingLinkParser.normalizeCode(code) else {
            throw APIClientError.serverError(status: 400, message: "请输入有效的 8 位配对码")
        }
        let req = PairingExchangeRequest(
            code: normalizedCode,
            deviceName: deviceName,
            deviceModel: UIDevice.current.model,
            systemVersion: UIDevice.current.systemVersion,
            appVersion: Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "0.3.4"
        )
        let res = try await api.exchangePairing(serverURL: normalizedURL, request: req)
        let creds = PairedCredentials(
            serverURL: normalizedURL,
            deviceId: res.deviceId,
            deviceToken: res.deviceToken,
            username: res.username
        )
        try keychain.save(creds)
        credentials = creds
        stateStore.deviceName = deviceName
        onboardingStep = 2
        showBanner("已连接服务器 \(serverHostLabel)")
    }

    func authorizeHealthKit(
        includeSimulatorWrite: Bool = false,
        promptPerObject: Bool = false
    ) async throws {
        #if targetEnvironment(simulator)
        var shareTypes = includeSimulatorWrite ? SimulatorSampleSeeder.writeTypes : Set<HKSampleType>()
        #else
        var shareTypes = Set<HKSampleType>()
        #endif
        if wearableSources.contains(where: { $0.status == "connected" }) {
            shareTypes.formUnion(
                WearableHealthKitWriter.writeTypes(
                    for: enabledHealthCategories,
                    includeHrv: bridgeHrvToHealthKit
                )
            )
        }
        if !enabledHealthCategories.isEmpty || !shareTypes.isEmpty {
            try await healthKit.requestReadAuthorization(
                for: enabledHealthCategories,
                shareTypes: shareTypes,
                promptPerObject: promptPerObject
            )
            healthKit.setupBackgroundDelivery(for: enabledHealthCategories) { [weak self] in
                await self?.scheduleObserverSync()
            }
        }
        await pushDeviceMetadata()
    }

    func requestMedicationPermissions() async {
        do {
            try await healthKit.requestMedicationObjectAuthorization()
            if onboardingCompleted && enabledCategories.contains(.medications) {
                await backfillSingleCategoryHistory(.medications)
            }
        } catch {
            showBanner(error.localizedDescription)
        }
    }

    func completeOnboarding(enableNotifications: Bool) async {
        if enableNotifications {
            _ = await PushNotificationManager.shared?.requestPermissionAndRegister()
        } else {
            // 即使关闭可见提醒，仍注册远程静默推送令牌以支持后台静默唤醒
            UIApplication.shared.registerForRemoteNotifications()
        }
        stateStore.onboardingCompleted = true
        onboardingCompleted = true
        selectedTab = .sync
        locationManager.configureMonitoring(
            enabled: enabledCategories.contains(.location),
            fences: locationFences
        )
        await pushDeviceMetadata()
        stateStore.sleepSplitV2Migrated = true
        await syncNow(sourceLabel: "首次全量同步", daysWindow: 30)
        scheduleBackgroundTasks()
    }

    func toggleCategory(_ category: HealthCategory, enabled: Bool) {
        if enabled {
            enabledCategories.insert(category)
        } else {
            enabledCategories.remove(category)
        }
        stateStore.enabledCategories = enabledCategories

        if category == .location {
            if enabled {
                // 位置权限与健康指标独立申请，在引导页或指标页开启开关时即刻请求
                locationManager.requestAlwaysPermission()
                guard onboardingCompleted else { return }
                locationManager.configureMonitoring(enabled: true, fences: locationFences)
                Task {
                    await pushDeviceMetadata()
                    if locationManager.isAuthorized {
                        _ = await reportCurrentLocation(source: .manual, syncRequestId: nil)
                    }
                }
            } else {
                locationManager.stopAllMonitoring()
                stateStore.pendingLocationReport = nil
                guard onboardingCompleted else { return }
                Task { await pushDeviceMetadata() }
            }
            return
        }

        if category == .schedule {
            if enabled {
                Task {
                    _ = await scheduleManager.requestFullAccess()
                    availableCalendars = scheduleManager.availableEventCalendars()
                    guard onboardingCompleted else { return }
                    await pushDeviceMetadata()
                    await syncScheduleIfEnabled(syncRequestId: nil)
                }
            } else if onboardingCompleted {
                Task { await pushDeviceMetadata() }
            }
            return
        }

        if category == .alarms {
            if enabled {
                Task {
                    _ = await alarmManager.requestAuthorization()
                    activeAlarms = alarmManager.loadCurrentAlarms(stateStore: stateStore)
                    guard onboardingCompleted else { return }
                    await pushDeviceMetadata()
                    await syncAlarmsIfEnabled(syncRequestId: nil)
                }
            } else if onboardingCompleted {
                Task { await pushDeviceMetadata() }
            }
            return
        }

        if category == .signals {
            guard onboardingCompleted else { return }
            Task {
                await pushDeviceMetadata()
                if enabled, let credentials {
                    await flushPendingSignals(credentials: credentials)
                }
            }
            return
        }

        guard onboardingCompleted else { return }

        if enabled {
            Task {
                try? await authorizeHealthKit(promptPerObject: category == .medications)
                await backfillSingleCategoryHistory(category)
            }
        } else {
            healthKit.setupBackgroundDelivery(for: enabledHealthCategories) { [weak self] in
                await self?.scheduleObserverSync()
            }
            Task { await pushDeviceMetadata() }
        }
    }

    func setMotionTrackingEnabled(_ enabled: Bool) {
        motionTrackingEnabled = enabled
        stateStore.motionTrackingEnabled = enabled
        guard enabled else { return }
        Task {
            _ = await motionManager.requestAuthorization()
            if onboardingCompleted {
                await syncMotionIfEnabled(syncRequestId: nil)
            }
        }
    }

    func setSyncWorkoutRoutes(_ enabled: Bool) {
        syncWorkoutRoutes = enabled
        stateStore.syncWorkoutRoutes = enabled
    }

    func setShareDeviceRuntime(_ enabled: Bool) {
        shareDeviceRuntime = enabled
        stateStore.shareDeviceRuntime = enabled
        guard onboardingCompleted else { return }
        Task { await pushDeviceMetadata() }
    }

    func toggleCalendarSelection(_ calendarId: String) {
        let allIds = Set(availableCalendars.map(\.id))
        var set = selectedCalendarIds.isEmpty ? allIds : Set(selectedCalendarIds)
        if set.contains(calendarId) {
            if set.count <= 1 {
                showBanner("至少保留一个同步日历")
                return
            }
            set.remove(calendarId)
        } else {
            set.insert(calendarId)
        }
        // 全选时恢复为空数组，使新增日历默认自动纳入同步
        selectedCalendarIds = (!allIds.isEmpty && set == allIds) ? [] : Array(set).sorted()
        stateStore.selectedCalendarIds = selectedCalendarIds
        if onboardingCompleted && enabledCategories.contains(.schedule) {
            Task { await syncScheduleIfEnabled(syncRequestId: nil) }
        }
    }

    func syncScheduleManually() async {
        guard enabledCategories.contains(.schedule) else { return }
        let ok = await syncScheduleIfEnabled(syncRequestId: nil)
        if ok {
            showBanner("已同步日程与提醒事项")
        }
    }

    func cancelActiveAlarm(id: String) async {
        do {
            try alarmManager.cancelAlarm(idString: id, stateStore: stateStore)
            activeAlarms = alarmManager.activeAlarms
            await syncAlarmsIfEnabled(syncRequestId: nil)
            showBanner("已取消系统闹钟")
        } catch {
            showBanner(error.localizedDescription)
        }
    }

    func clearContextSignals() async {
        stateStore.pendingSignals = []
        stateStore.recentSignalsCache = []
        recentSignals = []
        guard let credentials else { return }
        try? await api.reportSignals(
            credentials: credentials,
            request: SignalsReportRequest(signals: [], clearAll: true)
        )
        showBanner("已清空场景信号记录")
    }

    func setRecordBriefVisits(_ enabled: Bool) {
        recordBriefVisits = enabled
        stateStore.recordBriefVisits = enabled
        guard !enabled, let credentials else { return }
        Task {
            let clearReq = LocationReportRequest(
                syncRequestId: nil,
                current: nil,
                visits: [],
                clearVisits: true
            )
            do {
                _ = try await api.reportLocation(credentials: credentials, report: clearReq)
                stateStore.pendingLocationReport = nil
            } catch {
                stateStore.savePendingLocationReport(clearReq)
            }
        }
    }

    func addLocationFence(
        label: String,
        latitude: Double,
        longitude: Double,
        radiusMeters: Double = 200
    ) {
        let trimmed = label.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        let fence = LocationPlaceFence(
            label: String(trimmed.prefix(24)),
            latitude: latitude,
            longitude: longitude,
            radiusMeters: radiusMeters
        )
        locationFences.append(fence)
        if locationFences.count > 20 {
            locationFences = Array(locationFences.suffix(20))
        }
        stateStore.locationFences = locationFences
        locationManager.configureMonitoring(
            enabled: enabledCategories.contains(.location),
            fences: locationFences
        )
        showBanner("已添加常用地点「\(fence.label)」")
        if onboardingCompleted && enabledCategories.contains(.location) && locationManager.isAuthorized {
            Task {
                _ = await reportCurrentLocation(source: .manual, syncRequestId: nil)
            }
        }
    }

    func removeLocationFence(id: UUID) {
        locationFences.removeAll { $0.id == id }
        stateStore.locationFences = locationFences
        locationManager.configureMonitoring(
            enabled: enabledCategories.contains(.location),
            fences: locationFences
        )
    }

    func refreshLocationManually() async {
        guard enabledCategories.contains(.location) else { return }
        let ok = await reportCurrentLocation(source: .manual, syncRequestId: nil)
        if ok {
            showBanner(lastLocationSummary.map { "已更新位置：\($0)" } ?? "已更新当前位置")
        }
    }

    func renameDevice(_ newName: String) async {
        let trimmed = newName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        deviceName = trimmed
        stateStore.deviceName = trimmed
        await pushDeviceMetadata()
        showBanner("已更新设备名称")
    }

    func updatePushStatus(token: String?, apnsEnv: String, auth: String) {
        self.apnsToken = token ?? self.apnsToken
        self.apnsEnv = apnsEnv
        self.notificationAuth = auth
        if auth == "denied" {
            pushChannelState = .denied
        } else if self.apnsToken != nil {
            pushChannelState = .ready
        } else {
            #if targetEnvironment(simulator)
            pushChannelState = auth == "granted" ? .ready : .unsupported
            #else
            pushChannelState = .unsupported
            #endif
        }
        Task { await pushDeviceMetadata() }
    }

    func refreshWearableStatuses() {
        wearableSources = wearableProviders.compactMap { $0.currentStatus() }
        oppoSyncReport = stateStore.loadWearableSyncReport(providerId: WearableProviderDescriptor.oppo.id)
        if oppoProvider.connectionState == .connected {
            deniedWearableWriteLabels = wearableWriter.deniedWriteTypeLabels(
                for: enabledHealthCategories,
                includeHrv: bridgeHrvToHealthKit
            )
        } else {
            deniedWearableWriteLabels = []
        }
    }

    func handleWearableConnected(_ status: WearableSourceStatusPayload) async {
        refreshWearableStatuses()
        do {
            try await wearableWriter.requestWriteAuthorization(
                for: enabledHealthCategories,
                includeHrv: bridgeHrvToHealthKit
            )
        } catch {
            showBanner(error.localizedDescription)
        }
        refreshWearableStatuses()
        await pushDeviceMetadata()
        showBanner("已连接 \(status.sourceName)，正在同步全部云端历史")
        await syncNow(
            sourceLabel: "同步\(status.sourceName)全部历史",
            daysWindow: 30,
            forceWearablePull: true,
            forceFullWearableHistory: true
        )
    }

    func setBridgeHrvToHealthKit(_ enabled: Bool) {
        guard bridgeHrvToHealthKit != enabled else { return }
        bridgeHrvToHealthKit = enabled
        stateStore.bridgeHrvToHealthKit = enabled
        Task {
            oppoProvider.resetHrvCursors()
            stateStore.clearSleepAndHrvFingerprints()
            if enabled {
                try? await wearableWriter.requestWriteAuthorization(
                    for: enabledHealthCategories,
                    includeHrv: true
                )
            } else {
                lastSelfHealthKitWriteAt = Date()
                await wearableWriter.removeBridgedHrvSamples()
                lastSelfHealthKitWriteAt = Date()
                stateStore.wearableHrvDefaultCleaned = true
            }
            refreshWearableStatuses()
            await syncNow(
                sourceLabel: enabled ? "同步 HRV 至系统「健康」" : "切换 HRV 仅直传健康透镜",
                daysWindow: 30,
                forceWearablePull: true,
                forceFullWearableHistory: false
            )
        }
    }

    func syncWearableManually() async {
        guard !wearableSources.isEmpty else { return }
        try? await wearableWriter.requestWriteAuthorization(
            for: enabledHealthCategories,
            includeHrv: bridgeHrvToHealthKit
        )
        refreshWearableStatuses()
        let label = oppoProvider.isHistorySyncComplete ? "手动增量同步穿戴数据" : "继续同步穿戴全部历史"
        await syncNow(
            sourceLabel: label,
            daysWindow: 30,
            forceWearablePull: true,
            forceFullWearableHistory: false
        )
    }

    func exportOppoDebugSample(onProgress: (@Sendable (String) -> Void)? = nil) async throws -> OppoHealthProvider.DebugSampleDump {
        try await oppoProvider.exportDebugSampleDump(onProgress: onProgress)
    }

    func resyncWearableFullHistory(providerId: String = WearableProviderDescriptor.oppo.id) async {
        guard let provider = wearableProviders.first(where: { $0.descriptor.id == providerId }) else { return }
        provider.resetHistoryCursors()
        stateStore.clearSleepAndHrvFingerprints()
        if !bridgeHrvToHealthKit {
            lastSelfHealthKitWriteAt = Date()
            await wearableWriter.removeBridgedHrvSamples(providerId: providerId)
            lastSelfHealthKitWriteAt = Date()
        }
        lastSelfHealthKitWriteAt = Date()
        await wearableWriter.removeBridgedSleepSamples(providerId: providerId)
        lastSelfHealthKitWriteAt = Date()
        oppoSyncReport = nil
        try? await wearableWriter.requestWriteAuthorization(
            for: enabledHealthCategories,
            includeHrv: bridgeHrvToHealthKit
        )
        refreshWearableStatuses()
        await syncNow(
            sourceLabel: "重新同步\(provider.descriptor.displayName)全部历史",
            daysWindow: 30,
            forceWearablePull: true,
            forceFullWearableHistory: true
        )
    }

    func disconnectWearable(providerId: String) async {
        if let provider = wearableProviders.first(where: { $0.descriptor.id == providerId }) {
            let name = provider.descriptor.displayName
            provider.disconnect()
            wearableSyncProgress = nil
            oppoSyncReport = nil
            deniedWearableWriteLabels = []
            refreshWearableStatuses()
            await pushDeviceMetadata()
            showBanner("已断开 \(name)")
        }
    }

    private func cachedWearableSupplements(from startDate: Date, to endDate: Date) -> [WearableSyncOutput] {
        var result: [WearableSyncOutput] = []
        for provider in wearableProviders where provider.connectionState == .connected {
            if let cached = stateStore.loadWearableCachedSupplements(providerId: provider.descriptor.id) {
                let sliced = cached.toSyncOutput(descriptor: provider.descriptor, from: startDate, to: endDate)
                if sliced.pathBCount > 0 {
                    result.append(sliced)
                }
            }
        }
        return result
    }

    private func formatWearableBreakdownSummary(_ report: WearableSyncReport) -> String {
        let nonZero = report.groups.filter { $0.writtenCount > 0 }
        guard !nonZero.isEmpty else { return "" }
        let parts = nonZero.prefix(5).map { group -> String in
            let shortName: String = switch group.id {
            case WearableMetricGroupId.activity.rawValue: "步数"
            case WearableMetricGroupId.heartRate.rawValue: "心率"
            case WearableMetricGroupId.hrv.rawValue: "HRV"
            case WearableMetricGroupId.sleep.rawValue: "睡眠"
            case WearableMetricGroupId.vitals.rawValue: "体征"
            case WearableMetricGroupId.body.rawValue: "体重"
            case WearableMetricGroupId.workouts.rawValue: "运动"
            case WearableMetricGroupId.cycle.rawValue: "周期"
            case WearableMetricGroupId.supplements.rawValue: "补充"
            default: group.title
            }
            return "\(shortName) \(group.writtenCount)"
        }
        return "（\(parts.joined(separator: " · "))）"
    }

    private func performWearableStressCleanupIfNeeded() {
        guard !stateStore.wearableStressOffsetV2Cleaned else { return }
        var staleIds = Set(stateStore.pendingWearableDeletedSampleIds)
        for provider in wearableProviders {
            let removed = stateStore.purgeCachedStressSupplements(providerId: provider.descriptor.id)
            staleIds.formUnion(removed)
            provider.resetStressCursors()
        }
        stateStore.pendingWearableDeletedSampleIds = Array(staleIds).sorted()
        stateStore.wearableStressOffsetV2Cleaned = true
    }

    private func pullAndBridgeWearables(
        categories: Set<HealthCategory>,
        days: Int,
        force: Bool,
        forceFullHistory: Bool
    ) async -> Date? {
        let connected = wearableProviders.filter { $0.connectionState == .connected }
        guard !connected.isEmpty else { return nil }
        performWearableStressCleanupIfNeeded()
        isSyncingWearable = true
        defer {
            isSyncingWearable = false
            wearableSyncProgress = nil
            refreshWearableStatuses()
        }
        if wearableWriter.hasUndeterminedWriteTypes(for: categories, includeHrv: bridgeHrvToHealthKit),
           force || UIApplication.shared.applicationState == .active {
            try? await wearableWriter.requestWriteAuthorization(for: categories, includeHrv: bridgeHrvToHealthKit)
        }
        // 升级一次性清理：默认关闭 HRV 写系统「健康」时移除旧版桥接 HRV，并清理旧版秒/分换算异常的桥接睡眠样本
        if !bridgeHrvToHealthKit && !stateStore.wearableHrvDefaultCleaned {
            lastSelfHealthKitWriteAt = Date()
            await wearableWriter.removeBridgedHrvSamples()
            lastSelfHealthKitWriteAt = Date()
            for provider in connected {
                provider.resetHrvCursors()
            }
            stateStore.clearSleepAndHrvFingerprints()
            stateStore.wearableHrvDefaultCleaned = true
        }
        if !stateStore.wearableSleepUnitsV2Cleaned {
            lastSelfHealthKitWriteAt = Date()
            await wearableWriter.removeBridgedSleepSamples()
            lastSelfHealthKitWriteAt = Date()
            for provider in connected {
                provider.resetSleepCursors()
            }
            stateStore.clearSleepAndHrvFingerprints()
            stateStore.wearableSleepUnitsV2Cleaned = true
        }
        deniedWearableWriteLabels = wearableWriter.deniedWriteTypeLabels(
            for: categories,
            includeHrv: bridgeHrvToHealthKit
        )

        var earliestDate: Date?
        for provider in connected {
            let sourceName = provider.descriptor.displayName
            wearableSyncProgress = WearableSyncProgress(
                providerId: provider.descriptor.id,
                sourceName: sourceName,
                phaseTitle: "正在连接 \(sourceName)…",
                fractionCompleted: 0.02,
                fetchedSoFar: 0,
                writtenSoFar: 0
            )
            do {
                let writer = self.wearableWriter
                let result = try await provider.pullData(
                    categories: categories,
                    recentDays: days,
                    force: force,
                    forceFullHistory: forceFullHistory,
                    bridgeHrvToHealthKit: bridgeHrvToHealthKit,
                    onProgress: { [weak self] progress in
                        self?.wearableSyncProgress = progress
                    },
                    onFlushPathA: { chunk in
                        await MainActor.run { self.lastSelfHealthKitWriteAt = Date() }
                        let summary = await writer.write(chunk)
                        if summary.writtenCount > 0 {
                            await MainActor.run { self.lastSelfHealthKitWriteAt = Date() }
                        }
                        return summary
                    }
                )
                let report = result.report
                oppoSyncReport = report
                deniedWearableWriteLabels = wearableWriter.deniedWriteTypeLabels(
                    for: categories,
                    includeHrv: bridgeHrvToHealthKit
                )
                if let d = result.earliestSyncedDate {
                    if let cur = earliestDate {
                        if d < cur { earliestDate = d }
                    } else {
                        earliestDate = d
                    }
                }

                let spanText: String = {
                    if let e = report.earliestDate, let l = report.latestDate {
                        return e == l ? "，日期 \(e)" : "，覆盖 \(e) 至 \(l)"
                    }
                    return ""
                }()

                if report.lastRunWrittenCount > 0 {
                    let breakdown = formatWearableBreakdownSummary(report)
                    let unauthNote = report.totalUnauthorizedSkipped > 0
                        ? "；另有 \(report.totalUnauthorizedSkipped) 条未获写入授权"
                        : ""
                    appendLog(
                        source: "\(sourceName) 同步",
                        detail: "本次写入系统「健康」\(report.lastRunWrittenCount) 条\(breakdown)\(spanText)\(unauthNote)",
                        status: report.totalUnauthorizedSkipped > 0 ? "部分未授权" : "已完成",
                        ok: report.totalUnauthorizedSkipped == 0
                    )
                } else if report.totalUnauthorizedSkipped > 0 {
                    let deniedText = deniedWearableWriteLabels.isEmpty
                        ? ""
                        : "（\(deniedWearableWriteLabels.joined(separator: "、"))）"
                    appendLog(
                        source: "\(sourceName) 同步",
                        detail: "拉取到历史记录，但未获系统「健康」写入权限\(deniedText)，请在「设置 → 健康 → 数据访问与设备 → 健康透镜」开启写入",
                        status: "缺少写权限",
                        ok: false
                    )
                    if force {
                        showBanner("请先在系统「设置 → 健康 → 数据访问与设备 → 健康透镜」开启写入权限")
                    }
                } else if report.lastRunSupplementCount > 0 {
                    appendLog(
                        source: "\(sourceName) 同步",
                        detail: "已同步 \(report.lastRunSupplementCount) 条第三方补充指标\(spanText)",
                        status: "已完成",
                        ok: true
                    )
                } else if force {
                    appendLog(
                        source: "\(sourceName) 同步",
                        detail: report.historyComplete
                            ? "云端数据已是最新\(spanText)"
                            : "云端暂未返回新记录，请确认已在 OPPO 健康 App 开启云同步",
                        status: "无新数据",
                        ok: true
                    )
                }
            } catch WearableProviderError.sessionExpired(let expiredName) {
                refreshWearableStatuses()
                await pushDeviceMetadata()
                appendLog(
                    source: "\(expiredName) 同步",
                    detail: "\(expiredName)登录已过期，请前往设置重新验证",
                    status: "需重新验证",
                    ok: false
                )
                if force {
                    showBanner("\(expiredName)登录已过期，请前往设置重新验证")
                }
            } catch {
                if Self.isCancellationError(error) {
                    break
                }
                if force {
                    appendLog(
                        source: "\(sourceName) 同步",
                        detail: error.localizedDescription,
                        status: "拉取失败",
                        ok: false
                    )
                    showBanner(error.localizedDescription)
                }
            }
        }
        return earliestDate
    }

    func pushDeviceMetadata() async {
        guard let credentials else { return }
        let runtime = shareDeviceRuntime ? DeviceRuntimeInspector.capture() : nil
        let payload = DevicePatchPayload(
            name: deviceName,
            deviceModel: UIDevice.current.model,
            systemVersion: UIDevice.current.systemVersion,
            appVersion: Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "0.3.4",
            apnsToken: apnsToken,
            apnsEnv: apnsEnv,
            notificationAuth: notificationAuth,
            enabledCategories: enabledCategories.map(\.rawValue).sorted(),
            backfillProgress: backfillProgress,
            backfillDone: backfillDone,
            deviceTimezone: runtime?.deviceTimezone,
            batteryLevel: runtime?.batteryLevel,
            batteryState: runtime?.batteryState,
            lowPowerMode: runtime?.lowPowerMode,
            audioRoute: runtime?.audioRoute,
            clearRuntime: shareDeviceRuntime ? nil : true,
            wearableSources: wearableSources
        )
        try? await api.patchDevice(credentials: credentials, payload: payload)
    }

    func enqueueOrRunSync(syncRequestId: String?, sourceLabel: String) async {
        if isSyncing {
            queuedSyncRequest = (
                id: syncRequestId ?? queuedSyncRequest?.id,
                sourceLabel: sourceLabel,
                daysWindow: queuedSyncRequest?.daysWindow,
                forceWearablePull: queuedSyncRequest?.forceWearablePull ?? false,
                forceFullWearableHistory: queuedSyncRequest?.forceFullWearableHistory ?? false
            )
            return
        }
        await syncNow(
            syncRequestId: syncRequestId,
            sourceLabel: sourceLabel,
            daysWindow: dynamicDaysWindow(minimum: 7)
        )
    }

    func syncNow(
        syncRequestId: String? = nil,
        sourceLabel: String = "手动立即同步",
        daysWindow: Int? = nil,
        reconcile: Bool = false,
        forceWearablePull: Bool = false,
        forceFullWearableHistory: Bool = false
    ) async {
        // 使用非结构化 Task 隔离调用方取消（如下拉刷新回弹、切页或监听防抖），防止正在进行的同步被误取消
        let task = Task { @MainActor in
            await self.performSync(
                syncRequestId: syncRequestId,
                sourceLabel: sourceLabel,
                daysWindow: daysWindow,
                reconcile: reconcile,
                forceWearablePull: forceWearablePull,
                forceFullWearableHistory: forceFullWearableHistory,
                allowEpochRecovery: true
            )
        }
        await task.value
    }

    private func performSync(
        syncRequestId: String?,
        sourceLabel: String,
        daysWindow: Int?,
        reconcile: Bool,
        forceWearablePull: Bool,
        forceFullWearableHistory: Bool,
        allowEpochRecovery: Bool
    ) async {
        guard let credentials else { return }
        if isSyncing {
            if syncRequestId != nil || forceWearablePull || forceFullWearableHistory
                || sourceLabel.contains("手动") || sourceLabel.contains("同步") {
                let mergedDays = max(daysWindow ?? 0, queuedSyncRequest?.daysWindow ?? 0)
                queuedSyncRequest = (
                    id: syncRequestId ?? queuedSyncRequest?.id,
                    sourceLabel: sourceLabel,
                    daysWindow: mergedDays > 0 ? mergedDays : nil,
                    forceWearablePull: forceWearablePull || (queuedSyncRequest?.forceWearablePull ?? false),
                    forceFullWearableHistory: forceFullWearableHistory || (queuedSyncRequest?.forceFullWearableHistory ?? false)
                )
            }
            return
        }
        isSyncing = true
        let bgTask = beginBackgroundProtection(name: "HealthLensSync")

        let hadAnchors = stateStore.hasAnyAnchors
        let window = daysWindow ?? dynamicDaysWindow(minimum: 7)
        let healthCategories = enabledHealthCategories
        await flushRetryQueue(credentials: credentials)
        await flushPendingSignals(credentials: credentials)
        await drainPendingDeviceCommands()
        var locationUpdated = false
        let isManualTrigger = sourceLabel.contains("手动")
            || sourceLabel.contains("下拉")
            || sourceLabel.contains("首次")
        if enabledCategories.contains(.location) {
            await flushPendingLocationReport(credentials: credentials)
            let locStaleSec = lastLocationUpdatedAt.map { Date().timeIntervalSince($0) } ?? .infinity
            if locationManager.isAuthorized && (isManualTrigger || locStaleSec >= 30 * 60) {
                locationUpdated = await reportCurrentLocation(
                    source: .manual,
                    syncRequestId: healthCategories.isEmpty ? syncRequestId : nil
                )
            }
        }
        await syncMotionIfEnabled(syncRequestId: nil)
        await syncAlarmsIfEnabled(syncRequestId: nil)
        _ = await syncScheduleIfEnabled(syncRequestId: nil)
        await pushDeviceMetadata()

        var needsEpochRecovery = false
        if healthCategories.isEmpty {
            stateStore.backfillDone = true
            backfillDone = true
            backfillProgress = 100
            if locationUpdated {
                appendLog(
                    source: sourceLabel,
                    detail: lastLocationSummary.map { "已更新位置：\($0)" } ?? "已更新当前位置",
                    status: "已完成",
                    ok: true
                )
                showBanner(lastLocationSummary.map { "已更新位置：\($0)" } ?? "已更新当前位置")
            }
        } else {
            let end = Date()
            let start = Calendar.current.date(byAdding: .day, value: -window, to: end) ?? end.addingTimeInterval(-Double(window) * 86400)
            var reconcileDates: [String] = []
            if reconcile {
                let fmt = HealthKitManager.ymdFormatter()
                for offset in 0..<window {
                    if let d = Calendar.current.date(byAdding: .day, value: -offset, to: end) {
                        reconcileDates.append(fmt.string(from: d))
                    }
                }
            }

            var recentSucceeded = false
            do {
                let earliestWearableDate = await pullAndBridgeWearables(
                    categories: healthCategories,
                    days: min(window, 30),
                    force: forceWearablePull || isManualTrigger,
                    forceFullHistory: forceFullWearableHistory
                )
                // 若穿戴历史同步写入了早于当前窗口的数据，自动打开主引擎历史回填覆盖至该最早日期
                if let earliestWearableDate, earliestWearableDate < start.addingTimeInterval(-60) {
                    if stateStore.backfillDone {
                        stateStore.backfillAnchorStartDate = start
                        stateStore.backfillCursorDate = start
                        stateStore.backfillEarliestDate = stateStore.backfillEarliestDate.map { min($0, earliestWearableDate) } ?? earliestWearableDate
                        stateStore.backfillDone = false
                    } else {
                        stateStore.backfillEarliestDate = stateStore.backfillEarliestDate.map { min($0, earliestWearableDate) } ?? earliestWearableDate
                    }
                    backfillDone = stateStore.backfillDone
                    backfillEarliestDate = stateStore.backfillEarliestDate
                    backfillProgress = stateStore.backfillProgress
                }
                let wearableSupplements = cachedWearableSupplements(from: start, to: end)
                let collected = try await healthKit.collectBatch(
                    categories: healthCategories,
                    startDate: start,
                    endDate: end,
                    stateStore: stateStore,
                    useAnchors: !reconcile,
                    syncRequestId: syncRequestId,
                    reconcileDates: reconcileDates,
                    backfillProgress: backfillProgress,
                    backfillDone: backfillDone,
                    filterUnchangedAggregates: !reconcile,
                    wearableSupplements: wearableSupplements
                )
                var uploadBatch = collected.batch
                let pendingDel = stateStore.pendingWearableDeletedSampleIds
                if !pendingDel.isEmpty {
                    var validSampleIds = Set(uploadBatch.samples.map(\.id))
                    for provider in wearableProviders where provider.connectionState == .connected {
                        if let cached = stateStore.loadWearableCachedSupplements(providerId: provider.descriptor.id) {
                            validSampleIds.formUnion(cached.samples.map(\.id))
                        }
                    }
                    let extraDeletes = pendingDel.filter { !validSampleIds.contains($0) }
                    if !extraDeletes.isEmpty {
                        uploadBatch.deletedIds = Array(Set(uploadBatch.deletedIds).union(extraDeletes)).sorted()
                    }
                }
                do {
                    let res = try await api.uploadBatch(credentials: credentials, batch: uploadBatch)
                    let epochChanged = applyServerDataEpoch(res.dataEpoch)
                    if epochChanged && allowEpochRecovery {
                        // 服务端曾清空数据：已清空本地指纹与锚点，立即重新执行一次完整近期同步补齐
                        needsEpochRecovery = true
                    } else {
                        if !pendingDel.isEmpty {
                            stateStore.pendingWearableDeletedSampleIds = []
                        }
                        for (key, anchor) in collected.pendingAnchors {
                            stateStore.saveAnchor(anchor, for: key)
                        }
                        stateStore.mergeAggregateFingerprints(collected.pendingFingerprints)
                        recordSuccessfulUpload(res: res, fallbackCount: uploadBatch.totalItemCount)
                        recentSucceeded = true
                        let count = res.uploadedCount ?? collected.batch.totalItemCount
                        let delCount = res.deletedCount ?? 0
                        if count == 0 && delCount == 0 {
                            appendLog(source: sourceLabel, detail: "已是最新，无新增变化", status: "已完成", ok: true)
                            if (stateStore.backfillDone || reconcile) && isManualTrigger {
                                showBanner("已是最新，无新增变化")
                            }
                        } else {
                            let delText = delCount > 0 ? "，删除 \(delCount) 条" : ""
                            appendLog(source: sourceLabel, detail: "同步 \(count) 条记录\(delText)", status: "已完成", ok: true)
                            if stateStore.backfillDone || reconcile {
                                showBanner(count > 0 ? "已同步 \(count) 条健康记录" : "已同步删除 \(delCount) 条记录")
                            }
                        }
                    }
                } catch let apiErr as APIClientError {
                    switch apiErr {
                    case .unauthorized:
                        appendLog(source: sourceLabel, detail: apiErr.localizedDescription, status: "需重新配对", ok: false)
                        showBanner(apiErr.localizedDescription)
                    case .serverError(let status, _) where status >= 400 && status < 500 && status != 429:
                        appendLog(source: sourceLabel, detail: apiErr.localizedDescription, status: "同步失败", ok: false)
                        showBanner(apiErr.localizedDescription)
                    default:
                        let hasPayload = collected.batch.totalItemCount > 0 || !collected.batch.deletedIds.isEmpty
                        if hasPayload {
                            stateStore.enqueuePendingBatch(collected.batch)
                            appendLog(source: sourceLabel, detail: "网络暂不可用，已加入离线重试队列", status: "待重试", ok: false)
                        } else {
                            appendLog(source: sourceLabel, detail: "网络暂不可用，暂未能刷新同步状态", status: "同步失败", ok: false)
                        }
                        showBanner(apiErr.localizedDescription)
                    }
                } catch {
                    if Self.isCancellationError(error) {
                        // 任务取消不视作网络故障，避免反复入队离线重试并弹出「已取消」提示
                    } else {
                        let hasPayload = collected.batch.totalItemCount > 0 || !collected.batch.deletedIds.isEmpty
                        if hasPayload {
                            stateStore.enqueuePendingBatch(collected.batch)
                            appendLog(source: sourceLabel, detail: "网络暂不可用，已加入离线重试队列", status: "待重试", ok: false)
                        } else {
                            appendLog(source: sourceLabel, detail: "网络暂不可用，暂未能刷新同步状态", status: "同步失败", ok: false)
                        }
                        showBanner(error.localizedDescription)
                    }
                }
            } catch HealthKitAccessError.databaseLocked {
                if let syncRequestId {
                    _ = try? await api.reportLocked(credentials: credentials, syncRequestId: syncRequestId)
                    appendLog(source: sourceLabel, detail: "手机锁屏无法读取健康数据，已通知服务端提醒解锁", status: "等待解锁", ok: false)
                } else {
                    appendLog(source: sourceLabel, detail: "手机锁屏期间无法访问健康数据库", status: "等待解锁", ok: false)
                }
            } catch {
                if !Self.isCancellationError(error) {
                    appendLog(source: sourceLabel, detail: error.localizedDescription, status: "同步失败", ok: false)
                    showBanner(error.localizedDescription)
                }
            }

            if recentSucceeded && !reconcile && !stateStore.backfillDone {
                await drainHistoricalBackfill(
                    credentials: credentials,
                    initialCursorIfFresh: (!hadAnchors && window >= 30) ? start : nil
                )
            }
        }

        backfillStatusDetail = nil
        endBackgroundProtection(bgTask)
        isSyncing = false

        if needsEpochRecovery {
            await performSync(
                syncRequestId: syncRequestId,
                sourceLabel: sourceLabel,
                daysWindow: max(window, 30),
                reconcile: false,
                forceWearablePull: forceWearablePull,
                forceFullWearableHistory: forceFullWearableHistory,
                allowEpochRecovery: false
            )
            return
        }

        if !pendingCategoryBackfills.isEmpty {
            let queuedCategories = pendingCategoryBackfills
            pendingCategoryBackfills.removeAll()
            for cat in queuedCategories where enabledCategories.contains(cat) {
                await backfillSingleCategoryHistory(cat)
            }
        }

        if let pending = queuedSyncRequest {
            queuedSyncRequest = nil
            await syncNow(
                syncRequestId: pending.id,
                sourceLabel: pending.sourceLabel,
                daysWindow: pending.daysWindow,
                forceWearablePull: pending.forceWearablePull,
                forceFullWearableHistory: pending.forceFullWearableHistory
            )
        }
    }

    func handleRemoteSyncRequest(
        syncRequestId: String,
        initiator: String,
        requestedCategories: Set<HealthCategory>? = nil,
        notifyIfLocked: Bool = true
    ) async -> RemoteSyncOutcome {
        guard let credentials else { return .lockedHandled }

        let targetCategories = requestedCategories.map { enabledCategories.intersection($0) } ?? enabledCategories
        let wantsLocation = (requestedCategories?.contains(.location) ?? enabledCategories.contains(.location))
            && enabledCategories.contains(.location)
        let wantsAlarms = (requestedCategories?.contains(.alarms) ?? enabledCategories.contains(.alarms))
            && enabledCategories.contains(.alarms)
        let wantsSchedule = (requestedCategories?.contains(.schedule) ?? enabledCategories.contains(.schedule))
            && enabledCategories.contains(.schedule)
        let wantsMotion = (requestedCategories?.contains(.activity) ?? enabledCategories.contains(.activity))
            && enabledCategories.contains(.activity)
            && motionTrackingEnabled
        let healthCategories = Set(targetCategories.filter(\.isHealthKitBacked))

        // 顺手消费待执行的下行写入指令与刷新锁屏可读的实时动作/系统闹钟
        await drainPendingDeviceCommands()
        if wantsMotion {
            await syncMotionIfEnabled(syncRequestId: syncRequestId)
        }
        if wantsAlarms {
            await syncAlarmsIfEnabled(syncRequestId: healthCategories.isEmpty ? syncRequestId : nil)
        }

        // 纯位置或纯闹钟刷新请求：即使设备锁屏或正在同步健康数据，也可直接后台完成，不触发锁屏提醒
        if healthCategories.isEmpty && !wantsSchedule {
            if wantsLocation {
                let ok = await reportCurrentLocation(source: .onDemand, syncRequestId: syncRequestId)
                if ok {
                    appendLog(
                        source: "\(initiator) 请求位置",
                        detail: lastLocationSummary.map { "静默刷新完成：\($0)" } ?? "静默位置刷新完成",
                        status: "已完成",
                        ok: true
                    )
                    return .uploaded
                }
                return .failed
            }
            return wantsAlarms ? .uploaded : .lockedHandled
        }

        guard !isSyncing else { return .lockedHandled }
        isSyncing = true
        defer { isSyncing = false }

        if wantsLocation {
            _ = await reportCurrentLocation(source: .onDemand, syncRequestId: syncRequestId)
        }
        if wantsSchedule {
            if healthCategories.isEmpty && !UIApplication.shared.isProtectedDataAvailable {
                guard notifyIfLocked else {
                    appendLog(
                        source: "\(initiator) 请求同步",
                        detail: "手机处于锁屏状态，本次请求未开启解锁提醒",
                        status: "等待解锁",
                        ok: false
                    )
                    return .lockedHandled
                }
                let lockRes = try? await api.reportLocked(credentials: credentials, syncRequestId: syncRequestId)
                let statusText: String = switch lockRes?.status {
                case "skipped_dnd": "免打扰跳过"
                case "skipped_cooldown": "冷却期跳过"
                case "notified_user": "已发解锁提醒"
                default: "等待解锁"
                }
                appendLog(
                    source: "\(initiator) 请求同步",
                    detail: lockRes?.note ?? "手机处于锁屏状态，已通知服务端处理",
                    status: statusText,
                    ok: false
                )
                return .lockedHandled
            }
            let scheduleOk = await syncScheduleIfEnabled(syncRequestId: healthCategories.isEmpty ? syncRequestId : nil)
            if healthCategories.isEmpty {
                if scheduleOk {
                    appendLog(
                        source: "\(initiator) 请求日程",
                        detail: "静默同步日程与待办完成",
                        status: "已完成",
                        ok: true
                    )
                    return .uploaded
                }
                return .failed
            }
        }

        let window = dynamicDaysWindow(minimum: 3)
        let now = Date()
        let start = Calendar.current.date(byAdding: .day, value: -window, to: now) ?? now.addingTimeInterval(-Double(window) * 86400)
        do {
            if UIApplication.shared.isProtectedDataAvailable {
                _ = await pullAndBridgeWearables(
                    categories: healthCategories,
                    days: min(window, 30),
                    force: false,
                    forceFullHistory: false
                )
            }
            let wearableSupplements = cachedWearableSupplements(from: start, to: now)
            let collected = try await healthKit.collectBatch(
                categories: healthCategories,
                startDate: start,
                endDate: now,
                stateStore: stateStore,
                useAnchors: true,
                syncRequestId: syncRequestId,
                filterUnchangedAggregates: true,
                wearableSupplements: wearableSupplements
            )
            let res = try await api.uploadBatch(credentials: credentials, batch: collected.batch)
            let epochChanged = applyServerDataEpoch(res.dataEpoch)
            let finalRes: SyncUploadResponse
            let finalFallbackCount: Int
            if epochChanged {
                // 服务端曾清空数据：已清空本地缓存，当次静默唤醒立即全量补传近 30 天以便 AI 读取最新数据
                let recoveryStart = Calendar.current.date(byAdding: .day, value: -30, to: now)
                    ?? now.addingTimeInterval(-30 * 86_400)
                let recoverySupplements = cachedWearableSupplements(from: recoveryStart, to: now)
                let recoveryCollected = try await healthKit.collectBatch(
                    categories: healthCategories,
                    startDate: recoveryStart,
                    endDate: now,
                    stateStore: stateStore,
                    useAnchors: false,
                    syncRequestId: syncRequestId,
                    filterUnchangedAggregates: false,
                    wearableSupplements: recoverySupplements
                )
                let recoveryRes = try await api.uploadBatch(credentials: credentials, batch: recoveryCollected.batch)
                for (k, anchor) in recoveryCollected.pendingAnchors {
                    stateStore.saveAnchor(anchor, for: k)
                }
                stateStore.mergeAggregateFingerprints(recoveryCollected.pendingFingerprints)
                finalRes = recoveryRes
                finalFallbackCount = recoveryCollected.batch.totalItemCount
            } else {
                for (k, anchor) in collected.pendingAnchors {
                    stateStore.saveAnchor(anchor, for: k)
                }
                stateStore.mergeAggregateFingerprints(collected.pendingFingerprints)
                finalRes = res
                finalFallbackCount = collected.batch.totalItemCount
            }
            recordSuccessfulUpload(res: finalRes, fallbackCount: finalFallbackCount)
            let uploadedCount = finalRes.uploadedCount ?? 0
            let detail = uploadedCount == 0 ? "静默唤醒完成，数据已是最新" : "静默唤醒完成，新增 \(uploadedCount) 条记录"
            appendLog(source: "\(initiator) 请求同步", detail: detail, status: "已完成", ok: true)
            return .uploaded
        } catch HealthKitAccessError.databaseLocked {
            guard notifyIfLocked else {
                appendLog(
                    source: "\(initiator) 请求同步",
                    detail: "手机处于锁屏状态，本次请求未开启解锁提醒",
                    status: "等待解锁",
                    ok: false
                )
                return .lockedHandled
            }
            let lockRes = try? await api.reportLocked(credentials: credentials, syncRequestId: syncRequestId)
            let statusText: String = switch lockRes?.status {
            case "skipped_dnd": "免打扰跳过"
            case "skipped_cooldown": "冷却期跳过"
            case "notified_user": "已发解锁提醒"
            default: "等待解锁"
            }
            appendLog(
                source: "\(initiator) 请求同步",
                detail: lockRes?.note ?? "手机处于锁屏状态，已通知服务端处理",
                status: statusText,
                ok: false
            )
            return .lockedHandled
        } catch {
            return .failed
        }
    }

    func checkPendingRemoteRequests() async {
        guard let credentials, !isSyncing else { return }
        guard let pendingRes = try? await api.fetchPendingSyncRequests(credentials: credentials) else { return }
        _ = applyServerDataEpoch(pendingRes.dataEpoch)
        for req in pendingRes.requests {
            let parsed = Set(req.categories.compactMap(HealthCategory.init(rawValue:)))
            _ = await handleRemoteSyncRequest(
                syncRequestId: req.id,
                initiator: req.initiator,
                requestedCategories: parsed.isEmpty ? nil : parsed,
                notifyIfLocked: req.notifyIfLocked ?? true
            )
        }
    }

    private func refreshRecentSleepSplit(credentials: PairedCredentials) async {
        guard !isSyncing else { return }
        isSyncing = true
        let bgTask = beginBackgroundProtection(name: "HealthLensSleepSplit")
        defer {
            endBackgroundProtection(bgTask)
            isSyncing = false
        }
        let end = Date()
        let start = Calendar.current.date(byAdding: .day, value: -90, to: end) ?? end.addingTimeInterval(-90 * 86_400)
        do {
            let collected = try await healthKit.collectBatch(
                categories: [.sleep],
                startDate: start,
                endDate: end,
                stateStore: stateStore,
                useAnchors: false,
                syncRequestId: nil,
                includeRecentHourly: false
            )
            if collected.batch.totalItemCount > 0 {
                let res = try await api.uploadBatch(credentials: credentials, batch: collected.batch)
                recordSuccessfulUpload(res: res, fallbackCount: collected.batch.totalItemCount)
            }
            stateStore.sleepSplitV2Migrated = true
        } catch {
            // 下次打开 App 时自动重试
        }
    }

    func resumeHistoricalBackfill() async {
        guard let credentials, !stateStore.backfillDone, !isSyncing else { return }
        isSyncing = true
        let bgTask = beginBackgroundProtection(name: "HealthLensBackfill")
        await drainHistoricalBackfill(credentials: credentials, initialCursorIfFresh: nil)
        backfillStatusDetail = nil
        endBackgroundProtection(bgTask)
        isSyncing = false
    }

    private func drainHistoricalBackfill(
        credentials: PairedCredentials,
        initialCursorIfFresh: Date?
    ) async {
        guard !stateStore.backfillDone else { return }

        do {
            let healthCategories = enabledHealthCategories
            if stateStore.backfillCursorDate == nil || stateStore.backfillAnchorStartDate == nil {
                backfillStatusDetail = "正在扫描 Apple 健康历史范围…"
                let earliest = try await healthKit.earliestSampleDate(for: healthCategories)
                let startCursor = initialCursorIfFresh ?? Date()
                stateStore.backfillEarliestDate = earliest
                backfillEarliestDate = earliest

                guard let earliest, earliest < startCursor else {
                    stateStore.backfillDone = true
                    backfillDone = true
                    backfillProgress = 100
                    await pushDeviceMetadata()
                    return
                }
                stateStore.backfillAnchorStartDate = startCursor
                stateStore.backfillCursorDate = startCursor
                backfillProgress = stateStore.backfillProgress
            } else {
                backfillEarliestDate = stateStore.backfillEarliestDate
            }

            var recordsUploaded = 0
            while !Task.isCancelled,
                  let cursor = stateStore.backfillCursorDate,
                  let earliest = stateStore.backfillEarliestDate {
                if cursor <= earliest {
                    stateStore.backfillDone = true
                    backfillDone = true
                    backfillProgress = 100
                    await pushDeviceMetadata()
                    break
                }

                let chunkEnd = cursor
                let rawStart = Calendar.current.date(byAdding: .day, value: -30, to: chunkEnd) ?? chunkEnd.addingTimeInterval(-30 * 86400)
                let chunkStart = max(earliest, rawStart)
                let isFinalChunk = chunkStart <= earliest

                backfillStatusDetail = "正在同步 \(Self.ymString(from: chunkStart)) 历史数据…"

                let nextProgress: Int = {
                    if isFinalChunk { return 100 }
                    guard let anchorStart = stateStore.backfillAnchorStartDate else { return backfillProgress }
                    let total = anchorStart.timeIntervalSince(earliest)
                    guard total > 0 else { return 100 }
                    let covered = max(0, min(total, anchorStart.timeIntervalSince(chunkStart)))
                    return min(99, max(1, Int((covered / total * 100.0).rounded())))
                }()

                let chunkSupplements = cachedWearableSupplements(from: chunkStart, to: chunkEnd)
                let collected = try await healthKit.collectBatch(
                    categories: healthCategories,
                    startDate: chunkStart,
                    endDate: chunkEnd,
                    stateStore: stateStore,
                    useAnchors: false,
                    syncRequestId: nil,
                    includeRecentHourly: false,
                    backfillProgress: nextProgress,
                    backfillDone: isFinalChunk,
                    wearableSupplements: chunkSupplements
                )

                if collected.batch.totalItemCount == 0 {
                    stateStore.backfillCursorDate = chunkStart
                    if isFinalChunk {
                        stateStore.backfillDone = true
                        backfillDone = true
                        backfillProgress = 100
                        await pushDeviceMetadata()
                        break
                    }
                    backfillProgress = stateStore.backfillProgress
                    continue
                }

                let res = try await api.uploadBatch(credentials: credentials, batch: collected.batch)
                let count = res.uploadedCount ?? collected.batch.totalItemCount
                recordsUploaded += count
                recordSuccessfulUpload(res: res, fallbackCount: collected.batch.totalItemCount)

                stateStore.backfillCursorDate = chunkStart
                if isFinalChunk {
                    stateStore.backfillDone = true
                }
                backfillProgress = stateStore.backfillProgress
                backfillDone = stateStore.backfillDone
            }

            if stateStore.backfillDone {
                let sinceText = stateStore.backfillEarliestDate.map { "自 \(Self.ymString(from: $0)) 起的" } ?? ""
                appendLog(
                    source: "全量历史同步",
                    detail: "已同步\(sinceText)全部历史，共 \(recordsUploaded) 条记录",
                    status: "已完成",
                    ok: true
                )
                showBanner("全部历史数据已同步完成")
            }
        } catch HealthKitAccessError.databaseLocked {
            let cursorText = stateStore.backfillCursorDate.map { Self.ymString(from: $0) } ?? ""
            appendLog(
                source: "历史数据同步",
                detail: "手机锁屏已暂停（\(backfillProgress)% \(cursorText)），解锁打开后自动继续",
                status: "待续传",
                ok: false
            )
            scheduleBackgroundTasks()
        } catch {
            if !Self.isCancellationError(error) {
                appendLog(
                    source: "历史数据同步",
                    detail: "已同步至 \(backfillProgress)%，\(error.localizedDescription)",
                    status: "待续传",
                    ok: false
                )
                scheduleBackgroundTasks()
            }
        }
    }

    private func backfillSingleCategoryHistory(_ category: HealthCategory) async {
        guard let credentials else { return }
        if isSyncing {
            pendingCategoryBackfills.insert(category)
            return
        }
        if !stateStore.backfillDone {
            await syncNow(sourceLabel: "同步「\(category.displayName)」历史", daysWindow: 30)
            return
        }

        isSyncing = true
        let bgTask = beginBackgroundProtection(name: "HealthLensCategoryBackfill")
        defer {
            backfillStatusDetail = nil
            endBackgroundProtection(bgTask)
            isSyncing = false
        }

        do {
            let targetSet: Set<HealthCategory> = [category]
            guard let earliest = try await healthKit.earliestSampleDate(for: targetSet) else {
                appendLog(source: "同步「\(category.displayName)」", detail: "Apple 健康中暂无该分类的历史记录", status: "已完成", ok: true)
                await pushDeviceMetadata()
                return
            }

            var cursor = Date()
            var totalUploaded = 0
            while !Task.isCancelled && cursor > earliest {
                let rawStart = Calendar.current.date(byAdding: .day, value: -30, to: cursor) ?? cursor.addingTimeInterval(-30 * 86400)
                let chunkStart = max(earliest, rawStart)
                backfillStatusDetail = "正在同步「\(category.displayName)」\(Self.ymString(from: chunkStart))…"

                let collected = try await healthKit.collectBatch(
                    categories: targetSet,
                    startDate: chunkStart,
                    endDate: cursor,
                    stateStore: stateStore,
                    useAnchors: false,
                    syncRequestId: nil,
                    includeRecentHourly: false
                )
                if collected.batch.totalItemCount > 0 {
                    let res = try await api.uploadBatch(credentials: credentials, batch: collected.batch)
                    totalUploaded += res.uploadedCount ?? collected.batch.totalItemCount
                    recordSuccessfulUpload(res: res, fallbackCount: collected.batch.totalItemCount)
                }
                cursor = chunkStart
            }

            if let prevEarliest = stateStore.backfillEarliestDate {
                if earliest < prevEarliest {
                    stateStore.backfillEarliestDate = earliest
                    backfillEarliestDate = earliest
                }
            } else {
                stateStore.backfillEarliestDate = earliest
                backfillEarliestDate = earliest
            }

            appendLog(
                source: "同步「\(category.displayName)」",
                detail: "已同步自 \(Self.ymString(from: earliest)) 起的全部历史，共 \(totalUploaded) 条记录",
                status: "已完成",
                ok: true
            )
            showBanner("已同步「\(category.displayName)」全部历史")
            await pushDeviceMetadata()
        } catch {
            appendLog(source: "同步「\(category.displayName)」", detail: error.localizedDescription, status: "同步失败", ok: false)
            showBanner(error.localizedDescription)
        }
    }

    func reconcileLast30Days() async {
        await syncNow(sourceLabel: "重新核对近 30 天数据", daysWindow: 30, reconcile: true)
    }

    func disconnect() async {
        if let credentials {
            try? await api.disconnectDevice(credentials: credentials)
        }
        locationManager.stopAllMonitoring()
        keychain.clear()
        stateStore.resetAll()
        credentials = nil
        onboardingCompleted = false
        onboardingStep = 1
        lastSyncDate = nil
        todayUploadedCount = 0
        backfillProgress = 0
        backfillDone = false
        backfillEarliestDate = nil
        backfillStatusDetail = nil
        syncLogs = []
        categoryLastSync = [:]
        enabledCategories = HealthCategory.defaultSet
        recordBriefVisits = false
        locationFences = []
        lastLocationSummary = nil
        lastLocationUpdatedAt = nil
        lastUploadedLocation = nil
        motionTrackingEnabled = false
        syncWorkoutRoutes = true
        shareDeviceRuntime = true
        selectedCalendarIds = []
        activeAlarms = []
        recentSignals = []
        showBanner("已断开设备配对")
    }

    func scheduleBackgroundTasks() {
        let refresh = BGAppRefreshTaskRequest(identifier: "cn.ccrui.healthlens.refresh")
        refresh.earliestBeginDate = Date(timeIntervalSinceNow: 30 * 60)
        try? BGTaskScheduler.shared.submit(refresh)

        if !backfillDone {
            let processing = BGProcessingTaskRequest(identifier: "cn.ccrui.healthlens.backfill")
            processing.requiresNetworkConnectivity = true
            processing.requiresExternalPower = true
            try? BGTaskScheduler.shared.submit(processing)
        }
    }

    private func recordSuccessfulUpload(res: SyncUploadResponse, fallbackCount: Int) {
        let now = Date()
        lastSyncDate = now
        stateStore.lastSyncDate = now
        let nextToday = res.todayUploadedCount ?? (stateStore.todayUploadedCount + fallbackCount)
        todayUploadedCount = nextToday
        stateStore.todayUploadedCount = nextToday
        var map = categoryLastSync
        for cat in enabledHealthCategories {
            map[cat.rawValue] = now
        }
        categoryLastSync = map
        stateStore.categoryLastSync = map
    }

    private func reportCurrentLocation(
        source: LocationReportSource,
        syncRequestId: String?
    ) async -> Bool {
        guard onboardingCompleted,
              credentials != nil,
              enabledCategories.contains(.location),
              locationManager.isAuthorized else {
            return false
        }
        do {
            let location = try await locationManager.requestSingleLocation(timeoutSeconds: 12)
            return await uploadLocation(
                location,
                source: source,
                visit: nil,
                syncRequestId: syncRequestId,
                overridePlaceLabel: nil
            )
        } catch {
            if source == .manual {
                showBanner(error.localizedDescription)
            }
            return false
        }
    }

    private func handleBackgroundLocationCapture(_ location: CLLocation, source: LocationReportSource) async {
        guard onboardingCompleted, enabledCategories.contains(.location) else { return }
        let bgTask = beginBackgroundProtection(name: "HealthLensLocationUpdate")
        defer { endBackgroundProtection(bgTask) }
        _ = await uploadLocation(
            location,
            source: source,
            visit: nil,
            syncRequestId: nil,
            overridePlaceLabel: nil
        )
        // 借用低功耗位置唤醒窗口顺手刷新动作/久坐快照与待执行下行指令
        await syncMotionIfEnabled(syncRequestId: nil)
        await drainPendingDeviceCommands()
    }

    private func handleCapturedVisit(_ visit: CLVisit) async {
        guard onboardingCompleted, enabledCategories.contains(.location) else { return }
        let bgTask = beginBackgroundProtection(name: "HealthLensVisitUpdate")
        defer { endBackgroundProtection(bgTask) }

        let departure: Date? = visit.departureDate == .distantFuture ? nil : visit.departureDate
        let hasKnownArrival = visit.arrivalDate != .distantPast
        let recordedAt = departure ?? (hasKnownArrival ? visit.arrivalDate : Date())
        let clLocation = CLLocation(
            coordinate: visit.coordinate,
            altitude: 0,
            horizontalAccuracy: visit.horizontalAccuracy,
            verticalAccuracy: -1,
            timestamp: recordedAt
        )
        // arrivalDate == .distantPast 表示开启监听前已停留，仅更新最新位置快照，不写入可能重复/倒置的停留点
        let visitInterval: (arrival: Date, departure: Date?)? = hasKnownArrival
            ? (arrival: visit.arrivalDate, departure: departure)
            : nil
        _ = await uploadLocation(
            clLocation,
            source: .visit,
            visit: visitInterval,
            syncRequestId: nil,
            overridePlaceLabel: nil
        )
    }

    private func handleGeofenceTransition(fenceId: String, isEntry: Bool) async {
        guard onboardingCompleted, enabledCategories.contains(.location) else { return }
        let bgTask = beginBackgroundProtection(name: "HealthLensGeofenceUpdate")
        defer { endBackgroundProtection(bgTask) }

        let matchedFence = locationFences.first { $0.id.uuidString == fenceId }
        if isEntry {
            let loc: CLLocation
            if let live = try? await locationManager.requestSingleLocation(timeoutSeconds: 8) {
                loc = live
            } else if let matchedFence {
                loc = CLLocation(latitude: matchedFence.latitude, longitude: matchedFence.longitude)
            } else {
                return
            }
            _ = await uploadLocation(
                loc,
                source: .geofenceEnter,
                visit: nil,
                syncRequestId: nil,
                overridePlaceLabel: matchedFence?.label
            )
        } else if let live = try? await locationManager.requestSingleLocation(timeoutSeconds: 8) {
            _ = await uploadLocation(
                live,
                source: .geofenceExit,
                visit: nil,
                syncRequestId: nil,
                overridePlaceLabel: nil,
                excludingFenceId: matchedFence?.id
            )
        }
    }

    private func uploadLocation(
        _ location: CLLocation,
        source: LocationReportSource,
        visit: (arrival: Date, departure: Date?)?,
        syncRequestId: String?,
        overridePlaceLabel: String?,
        excludingFenceId: UUID? = nil
    ) async -> Bool {
        guard let credentials, enabledCategories.contains(.location) else { return false }

        let matchedLabel = overridePlaceLabel ?? LocationFenceMatcher.matchLabel(
            latitude: location.coordinate.latitude,
            longitude: location.coordinate.longitude,
            fences: locationFences,
            excludingId: excludingFenceId
        )
        let shouldSend = LocationReportDeduplicator.shouldUpload(
            source: source,
            latitude: location.coordinate.latitude,
            longitude: location.coordinate.longitude,
            placeLabel: matchedLabel,
            recordedAt: location.timestamp,
            lastUploadedLatitude: lastUploadedLocation?.lat,
            lastUploadedLongitude: lastUploadedLocation?.lon,
            lastUploadedPlaceLabel: lastUploadedLocation?.label,
            lastUploadedAt: lastUploadedLocation?.at
        )
        guard shouldSend || syncRequestId != nil else { return true }

        let semantics = await locationManager.resolveSemantics(
            for: location,
            fences: locationFences,
            overridePlaceLabel: matchedLabel,
            excludingFenceId: excludingFenceId
        )
        guard enabledCategories.contains(.location) else { return false }

        let accuracy: Double? = location.horizontalAccuracy >= 0 ? location.horizontalAccuracy : nil
        let nearbyList: [NearbyPlacePayload]? = semantics.nearbyPlaces.isEmpty ? nil : semantics.nearbyPlaces
        let snapshot = LocationSnapshotPayload(
            recordedAt: Int64(location.timestamp.timeIntervalSince1970 * 1000),
            source: source,
            latitude: location.coordinate.latitude,
            longitude: location.coordinate.longitude,
            horizontalAccuracyM: accuracy,
            country: semantics.country,
            region: semantics.region,
            city: semantics.city,
            district: semantics.district,
            street: semantics.street,
            landmark: semantics.landmark,
            nearbyPlaces: nearbyList,
            placeLabel: semantics.placeLabel,
            locationTimezone: semantics.locationTimezone
        )

        var visitPayloads: [LocationVisitPayload] = []
        if let visit, recordBriefVisits {
            let latKey = Int((location.coordinate.latitude * 1000).rounded())
            let lonKey = Int((location.coordinate.longitude * 1000).rounded())
            let visitId = "visit:\(Int64(visit.arrival.timeIntervalSince1970)):\(latKey):\(lonKey)"
            visitPayloads.append(LocationVisitPayload(
                id: visitId,
                arrivalAt: Int64(visit.arrival.timeIntervalSince1970 * 1000),
                departureAt: visit.departure.map { Int64($0.timeIntervalSince1970 * 1000) },
                latitude: location.coordinate.latitude,
                longitude: location.coordinate.longitude,
                horizontalAccuracyM: accuracy,
                country: semantics.country,
                region: semantics.region,
                city: semantics.city,
                district: semantics.district,
                street: semantics.street,
                landmark: semantics.landmark,
                nearbyPlaces: nearbyList,
                placeLabel: semantics.placeLabel,
                locationTimezone: semantics.locationTimezone
            ))
        }

        // 若离线关闭停留点后尚未把 clearVisits 送达服务端，随本次位置上报一并携带
        let carryClearVisits: Bool? = (!recordBriefVisits && stateStore.pendingLocationReport?.clearVisits == true) ? true : nil
        let report = LocationReportRequest(
            syncRequestId: syncRequestId,
            current: snapshot,
            visits: visitPayloads,
            clearVisits: carryClearVisits
        )
        do {
            _ = try await api.reportLocation(credentials: credentials, report: report)
            recordLocationUploadState(snapshot: snapshot)
            stateStore.pendingLocationReport = nil
            return true
        } catch APIClientError.unauthorized {
            stateStore.pendingLocationReport = nil
            return false
        } catch APIClientError.serverError(let status, _) where status >= 400 && status < 500 && status != 429 {
            return false
        } catch {
            stateStore.savePendingLocationReport(report)
            return false
        }
    }

    private func recordLocationUploadState(snapshot: LocationSnapshotPayload) {
        let now = Date()
        let summary = snapshot.displaySummary
        lastUploadedLocation = (snapshot.latitude, snapshot.longitude, snapshot.placeLabel, now)
        lastLocationSummary = summary
        lastLocationUpdatedAt = now
        stateStore.lastLocationSummary = summary
        stateStore.lastLocationUpdatedAt = now
        var map = categoryLastSync
        map[HealthCategory.location.rawValue] = now
        categoryLastSync = map
        stateStore.categoryLastSync = map
    }

    func handleRemoteCommandPush() async -> Bool {
        let bgTask = beginBackgroundProtection(name: "HealthLensDeviceCommand")
        defer { endBackgroundProtection(bgTask) }
        return await drainPendingDeviceCommands()
    }

    @discardableResult
    func drainPendingDeviceCommands() async -> Bool {
        guard onboardingCompleted, let credentials, !isDrainingCommands else { return false }
        isDrainingCommands = true
        defer { isDrainingCommands = false }

        guard let res = try? await api.fetchPendingCommands(credentials: credentials),
              !res.commands.isEmpty else {
            return false
        }

        var didExecuteAny = false
        var shouldSyncSchedule = false
        var shouldSyncAlarms = false

        for cmd in res.commands {
            if let cachedNativeId = stateStore.executedNativeId(for: cmd.id) {
                try? await api.reportCommandResult(
                    credentials: credentials,
                    commandId: cmd.id,
                    result: CommandResultRequest(
                        status: "executed",
                        result: ["nativeId": .string(cachedNativeId), "deduplicated": .bool(true)],
                        error: nil
                    )
                )
                continue
            }

            if cmd.category == "alarms" {
                guard enabledCategories.contains(.alarms) else {
                    try? await api.reportCommandResult(
                        credentials: credentials,
                        commandId: cmd.id,
                        result: CommandResultRequest(status: "failed", result: nil, error: "手机端尚未开启「系统闹钟与倒计时」")
                    )
                    continue
                }
                do {
                    let (nativeId, extra) = try await alarmManager.executeCommand(cmd, stateStore: stateStore)
                    stateStore.recordExecutedCommand(commandId: cmd.id, nativeId: nativeId)
                    try? await api.reportCommandResult(
                        credentials: credentials,
                        commandId: cmd.id,
                        result: CommandResultRequest(status: "executed", result: extra, error: nil)
                    )
                    didExecuteAny = true
                    shouldSyncAlarms = true
                    let title = cmd.payload["title"]?.stringValue ?? "系统闹钟"
                    appendLog(
                        source: "\(cmd.initiator) 闹钟指令",
                        detail: cmd.kind == "alarm_cancel" ? "已取消闹钟" : "已设定系统闹钟「\(title)」",
                        status: "已完成",
                        ok: true
                    )
                } catch {
                    try? await api.reportCommandResult(
                        credentials: credentials,
                        commandId: cmd.id,
                        result: CommandResultRequest(status: "failed", result: nil, error: error.localizedDescription)
                    )
                    appendLog(source: "\(cmd.initiator) 闹钟指令", detail: error.localizedDescription, status: "执行失败", ok: false)
                }
            } else if cmd.category == "schedule" {
                guard enabledCategories.contains(.schedule) else {
                    try? await api.reportCommandResult(
                        credentials: credentials,
                        commandId: cmd.id,
                        result: CommandResultRequest(status: "failed", result: nil, error: "手机端尚未开启「日历与提醒事项」")
                    )
                    continue
                }
                do {
                    let (nativeId, extra) = try await scheduleManager.executeCommand(cmd)
                    stateStore.recordExecutedCommand(commandId: cmd.id, nativeId: nativeId)
                    try? await api.reportCommandResult(
                        credentials: credentials,
                        commandId: cmd.id,
                        result: CommandResultRequest(status: "executed", result: extra, error: nil)
                    )
                    didExecuteAny = true
                    shouldSyncSchedule = true
                    let title = cmd.payload["title"]?.stringValue ?? "日程与提醒"
                    appendLog(
                        source: "\(cmd.initiator) 日程写入",
                        detail: "已写入系统日历/提醒事项「\(title)」",
                        status: "已完成",
                        ok: true
                    )
                } catch ScheduleAccessError.protectedDataLocked {
                    try? await api.reportCommandResult(
                        credentials: credentials,
                        commandId: cmd.id,
                        result: CommandResultRequest(status: "locked_pending", result: nil, error: "手机锁屏，解锁后自动写入")
                    )
                    appendLog(source: "\(cmd.initiator) 日程写入", detail: "手机锁屏暂无法写入系统日历，解锁后自动完成", status: "等待解锁", ok: false)
                } catch {
                    try? await api.reportCommandResult(
                        credentials: credentials,
                        commandId: cmd.id,
                        result: CommandResultRequest(status: "failed", result: nil, error: error.localizedDescription)
                    )
                    appendLog(source: "\(cmd.initiator) 日程写入", detail: error.localizedDescription, status: "执行失败", ok: false)
                }
            }
        }

        if shouldSyncAlarms {
            await syncAlarmsIfEnabled(syncRequestId: nil)
        }
        if shouldSyncSchedule {
            _ = await syncScheduleIfEnabled(syncRequestId: nil)
        }
        return didExecuteAny
    }

    func syncMotionIfEnabled(syncRequestId: String?) async {
        guard onboardingCompleted,
              let credentials,
              enabledCategories.contains(.activity),
              motionTrackingEnabled else { return }
        guard let snapshot = await motionManager.captureSnapshot(syncRequestId: syncRequestId) else { return }
        try? await api.reportMotion(credentials: credentials, payload: snapshot)
    }

    @discardableResult
    func syncScheduleIfEnabled(syncRequestId: String?) async -> Bool {
        guard onboardingCompleted,
              let credentials,
              enabledCategories.contains(.schedule) else { return false }
        do {
            let payload = try await scheduleManager.collectSnapshot(
                selectedCalendarIds: selectedCalendarIds,
                syncRequestId: syncRequestId
            )
            try await api.syncSchedule(credentials: credentials, request: payload)
            var map = categoryLastSync
            map[HealthCategory.schedule.rawValue] = Date()
            categoryLastSync = map
            stateStore.categoryLastSync = map
            return true
        } catch {
            return false
        }
    }

    func syncAlarmsIfEnabled(syncRequestId: String?) async {
        guard onboardingCompleted,
              let credentials,
              enabledCategories.contains(.alarms) else { return }
        let list = alarmManager.loadCurrentAlarms(stateStore: stateStore)
        activeAlarms = list
        do {
            try await api.syncAlarms(
                credentials: credentials,
                request: AlarmsSyncRequest(syncRequestId: syncRequestId, alarms: list, clearAll: nil)
            )
            var map = categoryLastSync
            map[HealthCategory.alarms.rawValue] = Date()
            categoryLastSync = map
            stateStore.categoryLastSync = map
        } catch {
            // 忽略瞬态网络异常
        }
    }

    private func flushPendingSignals(credentials: PairedCredentials) async {
        guard enabledCategories.contains(.signals) else { return }
        let queued = stateStore.pendingSignals
        guard !queued.isEmpty else { return }
        do {
            try await api.reportSignals(
                credentials: credentials,
                request: SignalsReportRequest(signals: queued, clearAll: nil)
            )
            stateStore.pendingSignals = []
            var map = categoryLastSync
            map[HealthCategory.signals.rawValue] = Date()
            categoryLastSync = map
            stateStore.categoryLastSync = map
        } catch APIClientError.unauthorized {
            stateStore.pendingSignals = []
        } catch {
            // 保留离线队列待下次补传
        }
    }

    private func flushPendingLocationReport(credentials: PairedCredentials) async {
        guard let pending = stateStore.pendingLocationReport else { return }
        do {
            _ = try await api.reportLocation(credentials: credentials, report: pending)
            if let current = pending.current {
                recordLocationUploadState(snapshot: current)
            }
            stateStore.pendingLocationReport = nil
        } catch APIClientError.unauthorized {
            stateStore.pendingLocationReport = nil
        } catch APIClientError.serverError(let status, _) where status >= 400 && status < 500 && status != 429 {
            stateStore.pendingLocationReport = nil
        } catch {
            // 保留单槽待下次重试
        }
    }

    private func flushRetryQueue(credentials: PairedCredentials) async {
        guard !isFlushingRetryQueue else { return }
        isFlushingRetryQueue = true
        defer { isFlushingRetryQueue = false }
        let queue = stateStore.loadPendingBatches()
        guard !queue.isEmpty else { return }
        var remaining: [SyncUploadBatch] = []
        for batch in queue {
            do {
                _ = try await api.uploadBatch(credentials: credentials, batch: batch)
            } catch APIClientError.unauthorized {
                // 设备已失效，清空离线队列避免无效重试
                remaining = []
                break
            } catch {
                remaining.append(batch)
            }
        }
        stateStore.savePendingBatches(remaining)
    }

    private func appendLog(source: String, detail: String, status: String, ok: Bool) {
        let entry = SyncLogEntry(
            id: UUID(),
            timestamp: Date(),
            source: source,
            detail: detail,
            status: status,
            ok: ok
        )
        stateStore.appendLog(entry)
        syncLogs = stateStore.syncLogs
    }

    func showBanner(_ message: String) {
        bannerMessage = message
        Task { @MainActor in
            try? await Task.sleep(nanoseconds: 2_800_000_000)
            if bannerMessage == message {
                bannerMessage = nil
            }
        }
    }
}
