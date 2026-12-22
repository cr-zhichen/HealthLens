import BackgroundTasks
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

    private var apnsToken: String?
    private var apnsEnv: String = "production"
    private var notificationAuth: String = "notDetermined"
    private var queuedSyncRequest: (id: String?, sourceLabel: String)?
    private var pendingCategoryBackfills: Set<HealthCategory> = []
    private var activeBackgroundTask: UIBackgroundTaskIdentifier = .invalid

    private init() {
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

    private func startBackgroundProtection(name: String) {
        endBackgroundProtection()
        activeBackgroundTask = UIApplication.shared.beginBackgroundTask(withName: name) { [weak self] in
            Task { @MainActor in
                self?.endBackgroundProtection()
            }
        }
    }

    private func endBackgroundProtection() {
        guard activeBackgroundTask != .invalid else { return }
        UIApplication.shared.endBackgroundTask(activeBackgroundTask)
        activeBackgroundTask = .invalid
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

    func restoreBackgroundServicesOnLaunch() {
        guard onboardingCompleted, credentials != nil else { return }
        healthKit.setupBackgroundDelivery(for: enabledCategories) { [weak self] in
            await self?.syncNow(sourceLabel: "后台自动同步")
        }
        scheduleBackgroundTasks()
    }

    func handleAppBecameActive() async {
        todayUploadedCount = stateStore.todayUploadedCount
        guard onboardingCompleted, let credentials else { return }
        await flushRetryQueue(credentials: credentials)
        await checkPendingRemoteRequests()
        // 一次性将近 90 天睡眠记录按「夜间主睡眠 / 白天小睡」重新拆分上传，修正旧版混入白天心率的记录
        if !stateStore.sleepSplitV2Migrated && enabledCategories.contains(.sleep) && !isSyncing {
            await refreshRecentSleepSplit(credentials: credentials)
        }
        // 超过 15 分钟未同步，或尚有未完成的历史数据时自动执行前台同步与续传
        let staleSec = lastSyncDate.map { Date().timeIntervalSince($0) } ?? .infinity
        if (staleSec >= 15 * 60 || !backfillDone) && !isSyncing {
            await syncNow(
                sourceLabel: !backfillDone ? "自动续传历史数据" : "前台自动同步",
                daysWindow: dynamicDaysWindow()
            )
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
            appVersion: Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "0.1.2"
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

    func authorizeHealthKit(includeSimulatorWrite: Bool = false) async throws {
        #if targetEnvironment(simulator)
        let shareTypes = includeSimulatorWrite ? SimulatorSampleSeeder.writeTypes : Set<HKSampleType>()
        #else
        let shareTypes = Set<HKSampleType>()
        #endif
        try await healthKit.requestReadAuthorization(for: enabledCategories, shareTypes: shareTypes)
        healthKit.setupBackgroundDelivery(for: enabledCategories) { [weak self] in
            await self?.syncNow(sourceLabel: "后台自动同步")
        }
        await pushDeviceMetadata()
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
        guard onboardingCompleted else { return }

        if enabled {
            Task {
                try? await authorizeHealthKit()
                await backfillSingleCategoryHistory(category)
            }
        } else {
            healthKit.setupBackgroundDelivery(for: enabledCategories) { [weak self] in
                await self?.syncNow(sourceLabel: "后台自动同步")
            }
            Task { await pushDeviceMetadata() }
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

    func pushDeviceMetadata() async {
        guard let credentials else { return }
        let payload = DevicePatchPayload(
            name: deviceName,
            deviceModel: UIDevice.current.model,
            systemVersion: UIDevice.current.systemVersion,
            appVersion: Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "0.1.2",
            apnsToken: apnsToken,
            apnsEnv: apnsEnv,
            notificationAuth: notificationAuth,
            enabledCategories: enabledCategories.map(\.rawValue).sorted(),
            backfillProgress: backfillProgress,
            backfillDone: backfillDone
        )
        try? await api.patchDevice(credentials: credentials, payload: payload)
    }

    func enqueueOrRunSync(syncRequestId: String?, sourceLabel: String) async {
        if isSyncing {
            queuedSyncRequest = (syncRequestId, sourceLabel)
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
        reconcile: Bool = false
    ) async {
        guard let credentials else { return }
        if isSyncing {
            if syncRequestId != nil {
                queuedSyncRequest = (syncRequestId, sourceLabel)
            }
            return
        }
        isSyncing = true
        startBackgroundProtection(name: "HealthLensSync")

        let hadAnchors = stateStore.hasAnyAnchors
        let window = daysWindow ?? dynamicDaysWindow(minimum: 7)
        await flushRetryQueue(credentials: credentials)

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
            let collected = try await healthKit.collectBatch(
                categories: enabledCategories,
                startDate: start,
                endDate: end,
                stateStore: stateStore,
                useAnchors: !reconcile,
                syncRequestId: syncRequestId,
                reconcileDates: reconcileDates,
                backfillProgress: backfillProgress,
                backfillDone: backfillDone
            )
            do {
                let res = try await api.uploadBatch(credentials: credentials, batch: collected.batch)
                for (key, anchor) in collected.pendingAnchors {
                    stateStore.saveAnchor(anchor, for: key)
                }
                recordSuccessfulUpload(res: res, fallbackCount: collected.batch.totalItemCount)
                recentSucceeded = true
                let count = res.uploadedCount ?? collected.batch.totalItemCount
                let delText = (res.deletedCount ?? 0) > 0 ? "，删除 \(res.deletedCount ?? 0) 条" : ""
                appendLog(source: sourceLabel, detail: "同步 \(count) 条记录\(delText)", status: "已完成", ok: true)
                if stateStore.backfillDone || reconcile {
                    showBanner("已同步 \(count) 条健康记录")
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
                    stateStore.enqueuePendingBatch(collected.batch)
                    appendLog(source: sourceLabel, detail: "网络暂不可用，已加入离线重试队列", status: "待重试", ok: false)
                    showBanner(apiErr.localizedDescription)
                }
            } catch {
                stateStore.enqueuePendingBatch(collected.batch)
                appendLog(source: sourceLabel, detail: "网络暂不可用，已加入离线重试队列", status: "待重试", ok: false)
                showBanner(error.localizedDescription)
            }
        } catch HealthKitAccessError.databaseLocked {
            if let syncRequestId {
                _ = try? await api.reportLocked(credentials: credentials, syncRequestId: syncRequestId)
                appendLog(source: sourceLabel, detail: "手机锁屏无法读取健康数据，已通知服务端提醒解锁", status: "等待解锁", ok: false)
            } else {
                appendLog(source: sourceLabel, detail: "手机锁屏期间无法访问健康数据库", status: "等待解锁", ok: false)
            }
        } catch {
            appendLog(source: sourceLabel, detail: error.localizedDescription, status: "同步失败", ok: false)
            showBanner(error.localizedDescription)
        }

        if recentSucceeded && !reconcile && !stateStore.backfillDone {
            await drainHistoricalBackfill(
                credentials: credentials,
                initialCursorIfFresh: (!hadAnchors && window >= 30) ? start : nil
            )
        }

        backfillStatusDetail = nil
        endBackgroundProtection()
        isSyncing = false

        if !pendingCategoryBackfills.isEmpty {
            let queuedCategories = pendingCategoryBackfills
            pendingCategoryBackfills.removeAll()
            for cat in queuedCategories where enabledCategories.contains(cat) {
                await backfillSingleCategoryHistory(cat)
            }
        }

        if let pending = queuedSyncRequest {
            queuedSyncRequest = nil
            await syncNow(syncRequestId: pending.id, sourceLabel: pending.sourceLabel)
        }
    }

    func handleRemoteSyncRequest(
        syncRequestId: String,
        initiator: String,
        notifyIfLocked: Bool = true
    ) async -> RemoteSyncOutcome {
        guard let credentials, !isSyncing else { return .lockedHandled }
        isSyncing = true
        defer { isSyncing = false }

        let window = dynamicDaysWindow(minimum: 3)
        let start = Calendar.current.date(byAdding: .day, value: -window, to: Date()) ?? Date().addingTimeInterval(-Double(window) * 86400)
        do {
            let collected = try await healthKit.collectBatch(
                categories: enabledCategories,
                startDate: start,
                endDate: Date(),
                stateStore: stateStore,
                useAnchors: true,
                syncRequestId: syncRequestId
            )
            let res = try await api.uploadBatch(credentials: credentials, batch: collected.batch)
            for (k, anchor) in collected.pendingAnchors {
                stateStore.saveAnchor(anchor, for: k)
            }
            recordSuccessfulUpload(res: res, fallbackCount: collected.batch.totalItemCount)
            appendLog(source: "\(initiator) 请求同步", detail: "静默唤醒完成，新增 \(res.uploadedCount ?? 0) 条记录", status: "已完成", ok: true)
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
        guard let pending = try? await api.fetchPendingSyncRequests(credentials: credentials) else { return }
        for req in pending {
            _ = await handleRemoteSyncRequest(syncRequestId: req.id, initiator: req.initiator)
        }
    }

    private func refreshRecentSleepSplit(credentials: PairedCredentials) async {
        guard !isSyncing else { return }
        isSyncing = true
        startBackgroundProtection(name: "HealthLensSleepSplit")
        defer {
            endBackgroundProtection()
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
        startBackgroundProtection(name: "HealthLensBackfill")
        await drainHistoricalBackfill(credentials: credentials, initialCursorIfFresh: nil)
        backfillStatusDetail = nil
        endBackgroundProtection()
        isSyncing = false
    }

    private func drainHistoricalBackfill(
        credentials: PairedCredentials,
        initialCursorIfFresh: Date?
    ) async {
        guard !stateStore.backfillDone else { return }

        do {
            if stateStore.backfillCursorDate == nil || stateStore.backfillAnchorStartDate == nil {
                backfillStatusDetail = "正在扫描 Apple 健康历史范围…"
                let earliest = try await healthKit.earliestSampleDate(for: enabledCategories)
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

                let collected = try await healthKit.collectBatch(
                    categories: enabledCategories,
                    startDate: chunkStart,
                    endDate: chunkEnd,
                    stateStore: stateStore,
                    useAnchors: false,
                    syncRequestId: nil,
                    includeRecentHourly: false,
                    backfillProgress: nextProgress,
                    backfillDone: isFinalChunk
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
            appendLog(
                source: "历史数据同步",
                detail: "已同步至 \(backfillProgress)%，\(error.localizedDescription)",
                status: "待续传",
                ok: false
            )
            scheduleBackgroundTasks()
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
        startBackgroundProtection(name: "HealthLensCategoryBackfill")
        defer {
            backfillStatusDetail = nil
            endBackgroundProtection()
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
        for cat in enabledCategories {
            map[cat.rawValue] = now
        }
        categoryLastSync = map
        stateStore.categoryLastSync = map
    }

    private func flushRetryQueue(credentials: PairedCredentials) async {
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
