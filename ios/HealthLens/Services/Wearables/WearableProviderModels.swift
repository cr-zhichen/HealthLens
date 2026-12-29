import Foundation
import HealthKit

enum WearableMetadataKey {
    static let providerId = "HLThirdPartyProviderId"
    static let providerName = "HLThirdPartyProviderName"
}

enum WearableSourceLabel {
    static func badgeText(for sourceName: String) -> String {
        "第三方数据 · 来源：\(sourceName)"
    }

    static func deviceSourceText(for status: WearableSourceStatusPayload) -> String {
        switch status.status {
        case "expired":
            return "第三方数据源 · \(status.sourceName)（登录已过期）"
        case "error":
            return "第三方数据源 · \(status.sourceName)（同步异常）"
        default:
            return "第三方数据源 · \(status.sourceName)"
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

struct WearableSleepSupplement: Equatable, Sendable {
    let date: String
    let wristTempDelta: Double?
    let breathingDisturbances: Double?
    let provider: String
    let sourceName: String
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
    func currentStatus() -> WearableSourceStatusPayload?
    func pullData(
        categories: Set<HealthCategory>,
        days: Int,
        force: Bool
    ) async throws -> WearableSyncOutput
    func disconnect()
}
