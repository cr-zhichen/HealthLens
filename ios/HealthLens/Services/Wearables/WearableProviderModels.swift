import Foundation
import HealthKit

enum WearableMetadataKey {
    static let providerId = "HLThirdPartyProviderId"
    static let providerName = "HLThirdPartyProviderName"
}

enum WearableSourceLabel {
    static func badgeText(for sourceName: String) -> String {
        "来自 \(sourceName)"
    }

    static func deviceSourceText(for status: WearableSourceStatusPayload) -> String {
        switch status.status {
        case "expired":
            return "\(status.sourceName)（登录已过期）"
        case "error":
            return "\(status.sourceName)（同步异常）"
        default:
            return status.sourceName
        }
    }
}

struct WearableProviderDescriptor: Equatable, Sendable {
    let id: String
    let displayName: String
    let manufacturer: String

    static let oppo = WearableProviderDescriptor(
        id: "oppo",
        displayName: "OPPO 健康",
        manufacturer: "OPPO"
    )
}

enum WearableConnectionState: String, Codable, Equatable, Sendable {
    case disconnected
    case connected
    case expired
    case error
}

struct WearableSourceStatusPayload: Codable, Equatable, Sendable, Identifiable {
    var id: String { provider }
    let provider: String
    let sourceName: String
    let accountLabel: String?
    let status: String
    let connectedAt: Int64
    let lastSyncAt: Int64?
}

struct WearableQuantityRecord {
    let syncIdentifier: String
    let syncVersion: Int
    let identifier: HKQuantityTypeIdentifier
    let value: Double
    let unit: HKUnit
    let start: Date
    let end: Date

    init(
        syncIdentifier: String,
        syncVersion: Int = 1,
        identifier: HKQuantityTypeIdentifier,
        value: Double,
        unit: HKUnit,
        start: Date,
        end: Date? = nil
    ) {
        self.syncIdentifier = syncIdentifier
        self.syncVersion = syncVersion
        self.identifier = identifier
        self.value = value
        self.unit = unit
        self.start = start
        self.end = max(start, end ?? start)
    }
}

struct WearableBloodPressureRecord {
    let syncIdentifier: String
    let syncVersion: Int
    let systolicMmHg: Double
    let diastolicMmHg: Double
    let date: Date

    init(
        syncIdentifier: String,
        syncVersion: Int = 1,
        systolicMmHg: Double,
        diastolicMmHg: Double,
        date: Date
    ) {
        self.syncIdentifier = syncIdentifier
        self.syncVersion = syncVersion
        self.systolicMmHg = systolicMmHg
        self.diastolicMmHg = diastolicMmHg
        self.date = date
    }
}

struct WearableCategoryRecord {
    let syncIdentifier: String
    let syncVersion: Int
    let identifier: HKCategoryTypeIdentifier
    let value: Int
    let start: Date
    let end: Date

    init(
        syncIdentifier: String,
        syncVersion: Int = 1,
        identifier: HKCategoryTypeIdentifier,
        value: Int,
        start: Date,
        end: Date
    ) {
        self.syncIdentifier = syncIdentifier
        self.syncVersion = syncVersion
        self.identifier = identifier
        self.value = value
        self.start = start
        self.end = max(start, end)
    }
}

struct WearableWorkoutDraft {
    let syncIdentifier: String
    let syncVersion: Int
    let activityType: HKWorkoutActivityType
    let start: Date
    let end: Date
    let durationSec: Double
    let activeEnergyKcal: Double?
    let totalDistanceM: Double?

    init(
        syncIdentifier: String,
        syncVersion: Int = 1,
        activityType: HKWorkoutActivityType,
        start: Date,
        end: Date,
        durationSec: Double,
        activeEnergyKcal: Double?,
        totalDistanceM: Double?
    ) {
        self.syncIdentifier = syncIdentifier
        self.syncVersion = syncVersion
        self.activityType = activityType
        self.start = start
        self.end = max(start, end)
        self.durationSec = durationSec
        self.activeEnergyKcal = activeEnergyKcal
        self.totalDistanceM = totalDistanceM
    }
}

struct WearableSleepSupplement: Codable, Equatable, Sendable {
    let date: String
    let wristTempDelta: Double?
    let breathingDisturbances: Double?
    let avgHrv: Double?
    let provider: String
    let sourceName: String

    init(
        date: String,
        wristTempDelta: Double?,
        breathingDisturbances: Double?,
        avgHrv: Double? = nil,
        provider: String,
        sourceName: String
    ) {
        self.date = date
        self.wristTempDelta = wristTempDelta
        self.breathingDisturbances = breathingDisturbances
        self.avgHrv = avgHrv
        self.provider = provider
        self.sourceName = sourceName
    }
}

enum WearableMetricGroupId: String, Codable, CaseIterable, Sendable {
    case activity
    case heartRate = "heart_rate"
    case hrv
    case sleep
    case vitals
    case body
    case workouts
    case cycle
    case supplements

    var title: String {
        switch self {
        case .activity: return "步数与活动"
        case .heartRate: return "心率与静息心率"
        case .hrv: return "心率变异性（HRV · RMSSD）"
        case .sleep: return "睡眠阶段与时长"
        case .vitals: return "血氧、呼吸、血压与血糖"
        case .body: return "体重与体脂"
        case .workouts: return "运动记录"
        case .cycle: return "生理周期"
        case .supplements: return "压力、腕温与心电补充"
        }
    }

    func destination(bridgeHrvToHealthKit: Bool) -> String {
        switch self {
        case .supplements: return "direct"
        case .hrv: return bridgeHrvToHealthKit ? "healthkit" : "direct"
        default: return "healthkit"
        }
    }
}

struct WearableMetricGroupSummary: Codable, Equatable, Identifiable, Sendable {
    let id: String
    let title: String
    let destination: String
    var fetchedCount: Int
    var writtenCount: Int
    var unauthorizedCount: Int
    var earliestDate: String?
    var latestDate: String?
}

struct WearableSyncReport: Codable, Equatable, Sendable {
    let providerId: String
    let sourceName: String
    let syncedAtMs: Int64
    let historyComplete: Bool
    let earliestDate: String?
    let latestDate: String?
    let totalWrittenToHealthKit: Int
    let totalDirectSupplements: Int
    let totalUnauthorizedSkipped: Int
    let lastRunWrittenCount: Int
    let lastRunSupplementCount: Int
    let groups: [WearableMetricGroupSummary]

    static func maxAllowedDateString(syncedAtMs: Int64) -> String? {
        guard syncedAtMs > 0 else { return nil }
        let f = DateFormatter()
        f.dateFormat = "yyyy-MM-dd"
        f.locale = Locale(identifier: "en_US_POSIX")
        f.timeZone = TimeZone(identifier: "Asia/Shanghai") ?? .current
        // 留 1 天时区宽限，拦截明显漂移的未来脏日期（如旧版偏移误差遗留的 2029-xx-xx）。
        return f.string(from: Date(timeIntervalSince1970: Double(syncedAtMs) / 1000.0 + 86_400))
    }

    static func sanitizeDateString(_ date: String?, maxValidDate: String?) -> String? {
        guard let d = date, !d.isEmpty else { return nil }
        if let ceiling = maxValidDate, d > ceiling { return nil }
        return d
    }

    private static func sanitizeGroup(_ g: WearableMetricGroupSummary, maxValidDate: String?) -> WearableMetricGroupSummary {
        WearableMetricGroupSummary(
            id: g.id,
            title: g.title,
            destination: g.destination,
            fetchedCount: g.fetchedCount,
            writtenCount: g.writtenCount,
            unauthorizedCount: g.unauthorizedCount,
            earliestDate: sanitizeDateString(g.earliestDate, maxValidDate: maxValidDate),
            latestDate: sanitizeDateString(g.latestDate, maxValidDate: maxValidDate)
        )
    }

    static func merging(
        previous: WearableSyncReport?,
        currentRun: WearableSyncReport,
        resetHistory: Bool
    ) -> WearableSyncReport {
        let maxValidDate = maxAllowedDateString(syncedAtMs: currentRun.syncedAtMs)
        if resetHistory || previous == nil {
            return WearableSyncReport(
                providerId: currentRun.providerId,
                sourceName: currentRun.sourceName,
                syncedAtMs: currentRun.syncedAtMs,
                historyComplete: currentRun.historyComplete,
                earliestDate: sanitizeDateString(currentRun.earliestDate, maxValidDate: maxValidDate),
                latestDate: sanitizeDateString(currentRun.latestDate, maxValidDate: maxValidDate),
                totalWrittenToHealthKit: currentRun.totalWrittenToHealthKit,
                totalDirectSupplements: currentRun.totalDirectSupplements,
                totalUnauthorizedSkipped: currentRun.totalUnauthorizedSkipped,
                lastRunWrittenCount: currentRun.lastRunWrittenCount,
                lastRunSupplementCount: currentRun.lastRunSupplementCount,
                groups: currentRun.groups.map { sanitizeGroup($0, maxValidDate: maxValidDate) }
            )
        }
        guard let prev = previous else { return currentRun }

        var prevById: [String: WearableMetricGroupSummary] = [:]
        for g in prev.groups { prevById[g.id] = sanitizeGroup(g, maxValidDate: maxValidDate) }

        var currentById: [String: WearableMetricGroupSummary] = [:]
        for g in currentRun.groups { currentById[g.id] = sanitizeGroup(g, maxValidDate: maxValidDate) }

        let orderedIds = WearableMetricGroupId.allCases.map(\.rawValue)
        var mergedGroups: [WearableMetricGroupSummary] = []
        for gid in orderedIds {
            let p = prevById[gid]
            let c = currentById[gid]
            switch (p, c) {
            case (nil, nil):
                continue
            case (let existing?, nil):
                mergedGroups.append(existing)
            case (nil, let fresh?):
                mergedGroups.append(fresh)
            case (let existing?, let fresh?):
                if existing.destination != fresh.destination {
                    mergedGroups.append(fresh)
                } else {
                    let mergedEarliest = minDateString(existing.earliestDate, fresh.earliestDate)
                    let mergedLatest = maxDateString(existing.latestDate, fresh.latestDate)
                    let isDirect = fresh.destination == "direct"
                    mergedGroups.append(WearableMetricGroupSummary(
                        id: fresh.id,
                        title: fresh.title,
                        destination: fresh.destination,
                        fetchedCount: isDirect ? max(existing.fetchedCount, fresh.fetchedCount) : (existing.fetchedCount + fresh.fetchedCount),
                        writtenCount: isDirect ? max(existing.writtenCount, fresh.writtenCount) : (existing.writtenCount + fresh.writtenCount),
                        unauthorizedCount: fresh.unauthorizedCount,
                        earliestDate: mergedEarliest,
                        latestDate: mergedLatest
                    ))
                }
            }
        }

        let totalHK = mergedGroups
            .filter { $0.destination == "healthkit" }
            .reduce(0) { $0 + $1.writtenCount }
        let totalSupp = mergedGroups
            .filter { $0.destination == "direct" }
            .reduce(0) { $0 + $1.writtenCount }
        let totalUnauth = mergedGroups.reduce(0) { $0 + $1.unauthorizedCount }

        return WearableSyncReport(
            providerId: currentRun.providerId,
            sourceName: currentRun.sourceName,
            syncedAtMs: currentRun.syncedAtMs,
            historyComplete: currentRun.historyComplete,
            earliestDate: minDateString(
                sanitizeDateString(prev.earliestDate, maxValidDate: maxValidDate),
                sanitizeDateString(currentRun.earliestDate, maxValidDate: maxValidDate)
            ),
            latestDate: maxDateString(
                sanitizeDateString(prev.latestDate, maxValidDate: maxValidDate),
                sanitizeDateString(currentRun.latestDate, maxValidDate: maxValidDate)
            ),
            totalWrittenToHealthKit: totalHK,
            totalDirectSupplements: totalSupp,
            totalUnauthorizedSkipped: totalUnauth,
            lastRunWrittenCount: currentRun.lastRunWrittenCount,
            lastRunSupplementCount: currentRun.lastRunSupplementCount,
            groups: mergedGroups
        )
    }

    static func minDateString(_ a: String?, _ b: String?) -> String? {
        switch (a, b) {
        case (nil, nil): return nil
        case (let x?, nil): return x
        case (nil, let y?): return y
        case (let x?, let y?): return min(x, y)
        }
    }

    static func maxDateString(_ a: String?, _ b: String?) -> String? {
        switch (a, b) {
        case (nil, nil): return nil
        case (let x?, nil): return x
        case (nil, let y?): return y
        case (let x?, let y?): return max(x, y)
        }
    }
}

struct WearableSyncProgress: Equatable, Sendable {
    let providerId: String
    let sourceName: String
    let phaseTitle: String
    let fractionCompleted: Double
    let fetchedSoFar: Int
    let writtenSoFar: Int
}

struct WearableDatasetCursorState: Codable, Equatable, Sendable {
    var versionWatermarks: [String: Int64] = [:]
    var completedDatasets: Set<String> = []
    var coveredStepDays: Set<String> = []
    var oppoSleepStages: [Int: Int]?
    var coveredSleepDays: Set<String> = []
    var historyComplete: Bool = false
    var lastFullSyncCompletedAtMs: Int64? = nil
}

struct WearableCachedSupplements: Codable, Equatable, Sendable {
    let providerId: String
    let sourceName: String
    var dailyMetrics: [DailyMetricPayload]
    var sleepFields: [String: WearableSleepSupplement]
    var samples: [HealthSamplePayload]

    var totalCount: Int {
        dailyMetrics.count + sleepFields.count + samples.count
    }

    func merging(_ output: WearableSyncOutput) -> WearableCachedSupplements {
        var dailyByKey: [String: DailyMetricPayload] = [:]
        for m in dailyMetrics {
            dailyByKey["\(m.date)::\(m.metric)"] = m
        }
        for m in output.supplementDailyMetrics {
            dailyByKey["\(m.date)::\(m.metric)"] = m
        }

        var mergedSleep = sleepFields
        for (day, incoming) in output.supplementSleepFields {
            if let existing = mergedSleep[day] {
                mergedSleep[day] = WearableSleepSupplement(
                    date: day,
                    wristTempDelta: incoming.wristTempDelta ?? existing.wristTempDelta,
                    breathingDisturbances: incoming.breathingDisturbances ?? existing.breathingDisturbances,
                    avgHrv: incoming.avgHrv ?? existing.avgHrv,
                    provider: incoming.provider,
                    sourceName: incoming.sourceName
                )
            } else {
                mergedSleep[day] = incoming
            }
        }

        var samplesById: [String: HealthSamplePayload] = [:]
        for s in samples {
            samplesById[s.id] = s
        }
        for s in output.supplementSamples {
            samplesById[s.id] = s
        }

        return WearableCachedSupplements(
            providerId: providerId,
            sourceName: sourceName,
            dailyMetrics: dailyByKey.values.sorted {
                $0.date == $1.date ? $0.metric < $1.metric : $0.date < $1.date
            },
            sleepFields: mergedSleep,
            samples: samplesById.values.sorted { $0.startAt < $1.startAt }
        )
    }

    func toSyncOutput(
        descriptor: WearableProviderDescriptor,
        from startDate: Date,
        to endDate: Date
    ) -> WearableSyncOutput {
        let fmt = HealthKitManager.ymdFormatter()
        let startYmd = fmt.string(from: startDate)
        let endYmd = fmt.string(from: endDate)

        var out = WearableSyncOutput.empty(for: descriptor)
        out.supplementDailyMetrics = dailyMetrics.filter { $0.date >= startYmd && $0.date <= endYmd }
        out.supplementSleepFields = sleepFields.filter { $0.key >= startYmd && $0.key <= endYmd }
        out.supplementSamples = samples.filter { $0.localDate >= startYmd && $0.localDate <= endYmd }
        return out
    }
}

struct WearablePullSessionResult {
    let supplementOutput: WearableSyncOutput
    let report: WearableSyncReport
    let earliestSyncedDate: Date?
}

struct WearableSyncOutput {
    let descriptor: WearableProviderDescriptor
    var quantityRecords: [WearableQuantityRecord] = []
    var bloodPressureRecords: [WearableBloodPressureRecord] = []
    var categoryRecords: [WearableCategoryRecord] = []
    var workoutDrafts: [WearableWorkoutDraft] = []
    var supplementDailyMetrics: [DailyMetricPayload] = []
    var supplementSleepFields: [String: WearableSleepSupplement] = [:]
    var supplementSamples: [HealthSamplePayload] = []

    var pathACount: Int {
        quantityRecords.count + bloodPressureRecords.count + categoryRecords.count + workoutDrafts.count
    }

    var pathBCount: Int {
        supplementDailyMetrics.count + supplementSleepFields.count + supplementSamples.count
    }

    static func empty(for descriptor: WearableProviderDescriptor) -> WearableSyncOutput {
        WearableSyncOutput(descriptor: descriptor)
    }
}

enum WearableProviderError: LocalizedError, Equatable {
    case notConnected
    case sessionExpired(sourceName: String)
    case networkUnavailable
    case invalidInput(String)
    case authFailed(String)
    case unsupportedVerification
    case cryptoFailed

    var errorDescription: String? {
        switch self {
        case .notConnected:
            return "尚未连接第三方穿戴数据源"
        case .sessionExpired(let name):
            return "\(name)登录已过期，请前往设置重新验证"
        case .networkUnavailable:
            return "网络连接失败，请稍后重试"
        case .invalidInput(let msg):
            return msg
        case .authFailed(let msg):
            return msg
        case .unsupportedVerification:
            return "当前账号触发了暂不支持的安全验证方式，请稍后再试"
        case .cryptoFailed:
            return "安全加密初始化失败，请重试"
        }
    }
}

protocol WearableCloudProvider: AnyObject {
    var descriptor: WearableProviderDescriptor { get }
    var connectionState: WearableConnectionState { get }
    var isHistorySyncComplete: Bool { get }
    func currentStatus() -> WearableSourceStatusPayload?
    func resetHistoryCursors()
    func resetHrvCursors()
    func resetSleepCursors()
    func resetStressCursors()
    func pullData(
        categories: Set<HealthCategory>,
        recentDays: Int,
        force: Bool,
        forceFullHistory: Bool,
        bridgeHrvToHealthKit: Bool,
        onProgress: @escaping @Sendable @MainActor (WearableSyncProgress) -> Void,
        onFlushPathA: @escaping @Sendable (WearableSyncOutput) async -> WearableWriteSummary
    ) async throws -> WearablePullSessionResult
    func disconnect()
}
