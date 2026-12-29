import CoreLocation
import Foundation

enum AnyCodableValue: Codable, Equatable, Sendable {
    case string(String)
    case number(Double)
    case bool(Bool)
    case array([AnyCodableValue])
    case object([String: AnyCodableValue])
    case null

    init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        if container.decodeNil() {
            self = .null
        } else if let b = try? container.decode(Bool.self) {
            self = .bool(b)
        } else if let n = try? container.decode(Double.self) {
            self = .number(n)
        } else if let s = try? container.decode(String.self) {
            self = .string(s)
        } else if let arr = try? container.decode([AnyCodableValue].self) {
            self = .array(arr)
        } else if let obj = try? container.decode([String: AnyCodableValue].self) {
            self = .object(obj)
        } else {
            self = .null
        }
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        switch self {
        case .string(let s): try container.encode(s)
        case .number(let n): try container.encode(n)
        case .bool(let b): try container.encode(b)
        case .array(let a): try container.encode(a)
        case .object(let o): try container.encode(o)
        case .null: try container.encodeNil()
        }
    }

    var stringValue: String? {
        if case .string(let s) = self { return s }
        return nil
    }

    var doubleValue: Double? {
        if case .number(let n) = self { return n }
        return nil
    }

    var intValue: Int? {
        if case .number(let n) = self { return Int(n.rounded()) }
        return nil
    }

    var int64Value: Int64? {
        if case .number(let n) = self { return Int64(n.rounded()) }
        return nil
    }

    var boolValue: Bool? {
        if case .bool(let b) = self { return b }
        return nil
    }

    var intArrayValue: [Int]? {
        if case .array(let arr) = self {
            return arr.compactMap(\.intValue)
        }
        return nil
    }
}

struct PairingExchangeRequest: Codable {
    let code: String
    let deviceName: String
    let deviceModel: String
    let systemVersion: String
    let appVersion: String
}

struct PairingExchangeResponse: Codable {
    let deviceId: String
    let deviceToken: String
    let username: String
    let serverOrigin: String
}

struct SupplementSourcePayload: Codable, Equatable, Sendable {
    let provider: String
    let sourceName: String
}

struct DevicePatchPayload: Codable {
    var name: String?
    var deviceModel: String?
    var systemVersion: String?
    var appVersion: String?
    var apnsToken: String?
    var apnsEnv: String?
    var notificationAuth: String?
    var enabledCategories: [String]?
    var backfillProgress: Int?
    var backfillDone: Bool?
    var deviceTimezone: String?
    var batteryLevel: Int?
    var batteryState: String?
    var lowPowerMode: Bool?
    var audioRoute: String?
    var clearRuntime: Bool?
    var wearableSources: [WearableSourceStatusPayload]?
}

struct DailyMetricPayload: Codable, Equatable {
    let date: String
    let metric: String
    let category: String
    let unit: String
    let sum: Double?
    let avg: Double?
    let min: Double?
    let max: Double?
    let latest: Double?
    let sampleCount: Int
    let sourceProvider: String?
    let sourceName: String?

    init(
        date: String,
        metric: String,
        category: String,
        unit: String,
        sum: Double?,
        avg: Double?,
        min: Double?,
        max: Double?,
        latest: Double?,
        sampleCount: Int,
        sourceProvider: String? = nil,
        sourceName: String? = nil
    ) {
        self.date = date
        self.metric = metric
        self.category = category
        self.unit = unit
        self.sum = sum
        self.avg = avg
        self.min = min
        self.max = max
        self.latest = latest
        self.sampleCount = sampleCount
        self.sourceProvider = sourceProvider
        self.sourceName = sourceName
    }
}

struct HourlyMetricPayload: Codable, Equatable {
    let hourStart: Int64
    let localDate: String
    let metric: String
    let category: String
    let unit: String
    let sum: Double?
    let avg: Double?
    let min: Double?
    let max: Double?
    let sampleCount: Int
}

struct SleepStageInterval: Codable, Equatable {
    let stage: String
    let startAt: Int64
    let endAt: Int64
}

struct SleepSessionPayload: Codable, Equatable {
    let id: String
    let date: String
    let isPrimary: Bool
    let startAt: Int64
    let endAt: Int64
    let inBedSec: Int
    let asleepSec: Int
    let deepSec: Int
    let remSec: Int
    let coreSec: Int
    let awakeSec: Int
    let efficiency: Double
    let avgHr: Double?
    let minHr: Double?
    let avgHrv: Double?
    let wristTempDelta: Double?
    let respiratoryRate: Double?
    let breathingDisturbances: Double?
    let stages: [SleepStageInterval]
    let sourceProvider: String?
    let sourceName: String?
    let supplementSources: [String: SupplementSourcePayload]?

    init(
        id: String,
        date: String,
        isPrimary: Bool,
        startAt: Int64,
        endAt: Int64,
        inBedSec: Int,
        asleepSec: Int,
        deepSec: Int,
        remSec: Int,
        coreSec: Int,
        awakeSec: Int,
        efficiency: Double,
        avgHr: Double?,
        minHr: Double?,
        avgHrv: Double?,
        wristTempDelta: Double?,
        respiratoryRate: Double?,
        breathingDisturbances: Double?,
        stages: [SleepStageInterval],
        sourceProvider: String? = nil,
        sourceName: String? = nil,
        supplementSources: [String: SupplementSourcePayload]? = nil
    ) {
        self.id = id
        self.date = date
        self.isPrimary = isPrimary
        self.startAt = startAt
        self.endAt = endAt
        self.inBedSec = inBedSec
        self.asleepSec = asleepSec
        self.deepSec = deepSec
        self.remSec = remSec
        self.coreSec = coreSec
        self.awakeSec = awakeSec
        self.efficiency = efficiency
        self.avgHr = avgHr
        self.minHr = minHr
        self.avgHrv = avgHrv
        self.wristTempDelta = wristTempDelta
        self.respiratoryRate = respiratoryRate
        self.breathingDisturbances = breathingDisturbances
        self.stages = stages
        self.sourceProvider = sourceProvider
        self.sourceName = sourceName
        self.supplementSources = supplementSources
    }
}

struct WorkoutPayload: Codable, Equatable {
    let id: String
    let activityType: String
    let activityLabel: String
    let startAt: Int64
    let endAt: Int64
    let localDate: String
    let durationSec: Double
    let activeEnergyKcal: Double?
    let totalDistanceM: Double?
    let elevationAscendedM: Double?
    let avgHr: Double?
    let maxHr: Double?
    let avgPaceSecPerKm: Double?
    let avgPowerW: Double?
    let hrZones: [Double]
    let metadata: [String: AnyCodableValue]
    let sourceProvider: String?
    let sourceName: String?

    init(
        id: String,
        activityType: String,
        activityLabel: String,
        startAt: Int64,
        endAt: Int64,
        localDate: String,
        durationSec: Double,
        activeEnergyKcal: Double?,
        totalDistanceM: Double?,
        elevationAscendedM: Double?,
        avgHr: Double?,
        maxHr: Double?,
        avgPaceSecPerKm: Double?,
        avgPowerW: Double?,
        hrZones: [Double],
        metadata: [String: AnyCodableValue] = [:],
        sourceProvider: String? = nil,
        sourceName: String? = nil
    ) {
        self.id = id
        self.activityType = activityType
        self.activityLabel = activityLabel
        self.startAt = startAt
        self.endAt = endAt
        self.localDate = localDate
        self.durationSec = durationSec
        self.activeEnergyKcal = activeEnergyKcal
        self.totalDistanceM = totalDistanceM
        self.elevationAscendedM = elevationAscendedM
        self.avgHr = avgHr
        self.maxHr = maxHr
        self.avgPaceSecPerKm = avgPaceSecPerKm
        self.avgPowerW = avgPowerW
        self.hrZones = hrZones
        self.metadata = metadata
        self.sourceProvider = sourceProvider
        self.sourceName = sourceName
    }
}

struct WorkoutSplitItem: Codable, Equatable {
    let index: Int
    let distanceM: Double
    let durationSec: Double
    let paceSecPerKm: Double?
    let avgHr: Double?
}

struct WorkoutRoutePoint: Codable, Equatable {
    let lat: Double
    let lon: Double
    let eleM: Double?
    let tSec: Int
}

struct WorkoutHeartRatePoint: Codable, Equatable {
    let tSec: Int
    let bpm: Double
}

struct WorkoutDetailPayload: Codable, Equatable {
    let splits: [WorkoutSplitItem]
    let heartRateSeries: [WorkoutHeartRatePoint]
    let routePoints: [WorkoutRoutePoint]
}

struct HealthSamplePayload: Codable, Equatable {
    let id: String
    let category: String
    let type: String
    let startAt: Int64
    let endAt: Int64
    let localDate: String
    let valueNum: Double?
    let valueNum2: Double?
    let valueText: String?
    let unit: String
    let sourceName: String
    let sourceProvider: String?
    let payload: [String: AnyCodableValue]

    init(
        id: String,
        category: String,
        type: String,
        startAt: Int64,
        endAt: Int64,
        localDate: String,
        valueNum: Double?,
        valueNum2: Double?,
        valueText: String?,
        unit: String,
        sourceName: String,
        sourceProvider: String? = nil,
        payload: [String: AnyCodableValue] = [:]
    ) {
        self.id = id
        self.category = category
        self.type = type
        self.startAt = startAt
        self.endAt = endAt
        self.localDate = localDate
        self.valueNum = valueNum
        self.valueNum2 = valueNum2
        self.valueText = valueText
        self.unit = unit
        self.sourceName = sourceName
        self.sourceProvider = sourceProvider
        self.payload = payload
    }
}

struct MedicationPayload: Codable, Equatable {
    let id: String
    let displayName: String
    let nickname: String?
    let generalForm: String
    let isArchived: Bool
    let hasSchedule: Bool
}

struct MedicationLogPayload: Codable, Equatable {
    let id: String
    let medicationId: String
    let medicationName: String
    let status: String
    let scheduleType: String
    let scheduledAt: Int64?
    let loggedAt: Int64
    let localDate: String
    let doseQuantity: Double?
    let scheduledQuantity: Double?
    let unit: String
}

struct SyncUploadBatch: Codable {
    let batchId: String
    let syncRequestId: String?
    let categories: [String]
    let dailyMetrics: [DailyMetricPayload]
    let hourlyMetrics: [HourlyMetricPayload]
    let sleepSessions: [SleepSessionPayload]
    let workouts: [WorkoutPayload]
    let samples: [HealthSamplePayload]
    let medications: [MedicationPayload]
    let medicationLogs: [MedicationLogPayload]
    let deletedIds: [String]
    let reconcileDates: [String]
    let workoutDetails: [String: WorkoutDetailPayload]?
    let backfillProgress: Int?
    let backfillDone: Bool?

    init(
        batchId: String,
        syncRequestId: String?,
        categories: [String],
        dailyMetrics: [DailyMetricPayload],
        hourlyMetrics: [HourlyMetricPayload],
        sleepSessions: [SleepSessionPayload],
        workouts: [WorkoutPayload],
        samples: [HealthSamplePayload],
        medications: [MedicationPayload] = [],
        medicationLogs: [MedicationLogPayload] = [],
        deletedIds: [String],
        reconcileDates: [String],
        workoutDetails: [String: WorkoutDetailPayload]? = nil,
        backfillProgress: Int?,
        backfillDone: Bool?
    ) {
        self.batchId = batchId
        self.syncRequestId = syncRequestId
        self.categories = categories
        self.dailyMetrics = dailyMetrics
        self.hourlyMetrics = hourlyMetrics
        self.sleepSessions = sleepSessions
        self.workouts = workouts
        self.samples = samples
        self.medications = medications
        self.medicationLogs = medicationLogs
        self.deletedIds = deletedIds
        self.reconcileDates = reconcileDates
        self.workoutDetails = workoutDetails
        self.backfillProgress = backfillProgress
        self.backfillDone = backfillDone
    }

    var totalItemCount: Int {
        dailyMetrics.count
            + hourlyMetrics.count
            + sleepSessions.count
            + workouts.count
            + samples.count
            + medications.count
            + medicationLogs.count
    }
}

struct MotionReportPayload: Codable, Equatable {
    let syncRequestId: String?
    let recordedAt: Int64
    let currentActivity: String
    let confidence: String
    let stationarySince: Int64?
    let stationaryMinutes: Int?
    let todaySteps: Int?
    let todayDistanceM: Double?
    let todayFloors: Int?
    let automotiveMinutes24h: Int?
    let walkingMinutes24h: Int?
}

struct CalendarEventPayload: Codable, Equatable {
    let id: String
    let calendarTitle: String
    let title: String
    let location: String?
    let notes: String?
    let startAt: Int64
    let endAt: Int64
    let localDate: String
    let isAllDay: Bool
    let availability: String
}

struct ReminderItemPayload: Codable, Equatable {
    let id: String
    let listTitle: String
    let title: String
    let notes: String?
    let dueAt: Int64?
    let hasTime: Bool
    let priority: Int
    let isCompleted: Bool
    let completedAt: Int64?
}

struct ScheduleSyncRequest: Codable, Equatable {
    let syncRequestId: String?
    let windowStartAt: Int64?
    let windowEndAt: Int64?
    let events: [CalendarEventPayload]
    let reminders: [ReminderItemPayload]
    let clearAll: Bool?
}

struct DeviceAlarmPayload: Codable, Equatable, Identifiable {
    let id: String
    let title: String
    let kind: String
    let state: String
    let fixedAt: Int64?
    let hour: Int?
    let minute: Int?
    let weekdays: [Int]
    let durationSec: Int?
    let snoozeSec: Int?
}

struct StoredAlarmMeta: Codable, Equatable {
    let title: String
    let kind: String
    let fixedAt: Int64?
    let hour: Int?
    let minute: Int?
    let weekdays: [Int]
    let durationSec: Int?
    let snoozeSec: Int?
}

struct AlarmsSyncRequest: Codable, Equatable {
    let syncRequestId: String?
    let alarms: [DeviceAlarmPayload]
    let clearAll: Bool?
}

struct ContextSignalPayload: Codable, Equatable, Identifiable {
    let id: String
    let source: String
    let signalKind: String
    let title: String
    let valueText: String?
    let note: String?
    let recordedAt: Int64
    let localDate: String
}

struct SignalsReportRequest: Codable, Equatable {
    let signals: [ContextSignalPayload]
    let clearAll: Bool?
}

struct PendingDeviceCommand: Codable, Identifiable, Equatable {
    let id: String
    let category: String
    let kind: String
    let initiator: String
    let payload: [String: AnyCodableValue]
    let status: String
    let createdAt: Int64
}

struct PendingCommandsResponse: Codable {
    let commands: [PendingDeviceCommand]
}

struct CommandResultRequest: Codable {
    let status: String
    let result: [String: AnyCodableValue]?
    let error: String?
}

/// 均匀降采样户外运动路线航点至上限（默认 300 点），保留首尾点并控制 R2 归档体积。
enum WorkoutRouteDownsampler {
    static func downsample(
        locations: [CLLocation],
        workoutStart: Date,
        maxPoints: Int = 300
    ) -> [WorkoutRoutePoint] {
        guard !locations.isEmpty, maxPoints > 0 else { return [] }
        let selected: [CLLocation]
        if locations.count <= maxPoints {
            selected = locations
        } else if maxPoints == 1 {
            selected = [locations[0]]
        } else {
            var out: [CLLocation] = []
            out.reserveCapacity(maxPoints)
            let lastIdx = locations.count - 1
            for i in 0..<maxPoints {
                let idx = Int((Double(i) * Double(lastIdx) / Double(maxPoints - 1)).rounded())
                out.append(locations[min(lastIdx, max(0, idx))])
            }
            selected = out
        }
        return selected.map { loc in
            let ele: Double? = loc.verticalAccuracy >= 0 ? (loc.altitude * 10).rounded() / 10 : nil
            return WorkoutRoutePoint(
                lat: (loc.coordinate.latitude * 1_000_000).rounded() / 1_000_000,
                lon: (loc.coordinate.longitude * 1_000_000).rounded() / 1_000_000,
                eleM: ele,
                tSec: max(0, Int(loc.timestamp.timeIntervalSince(workoutStart).rounded()))
            )
        }
    }
}

/// 根据有序定位航点按每公里切分运动分段配速，并关联对应时间段的平均心率。
enum WorkoutSplitCalculator {
    static func computeKmSplits(
        locations: [CLLocation],
        heartRates: [(date: Date, bpm: Double)] = []
    ) -> [WorkoutSplitItem] {
        guard locations.count >= 2 else { return [] }
        var splits: [WorkoutSplitItem] = []
        var splitIdx = 1
        var accDist: Double = 0
        var splitStartDate = locations[0].timestamp
        var prev = locations[0]

        func avgHrIn(start: Date, end: Date) -> Double? {
            let vals = heartRates.filter { $0.date >= start && $0.date <= end }.map(\.bpm)
            guard !vals.isEmpty else { return nil }
            return (vals.reduce(0, +) / Double(vals.count)).rounded()
        }

        for cur in locations.dropFirst() {
            let stepDist = cur.distance(from: prev)
            if stepDist.isFinite && stepDist >= 0 && stepDist < 500 {
                accDist += stepDist
            }
            if accDist >= 1000.0 {
                let dur = max(1, cur.timestamp.timeIntervalSince(splitStartDate))
                let pace = (dur / (accDist / 1000.0)).rounded()
                splits.append(WorkoutSplitItem(
                    index: splitIdx,
                    distanceM: (accDist * 10).rounded() / 10,
                    durationSec: dur.rounded(),
                    paceSecPerKm: pace,
                    avgHr: avgHrIn(start: splitStartDate, end: cur.timestamp)
                ))
                splitIdx += 1
                accDist = 0
                splitStartDate = cur.timestamp
            }
            prev = cur
        }
        if accDist >= 100.0, let last = locations.last {
            let dur = max(1, last.timestamp.timeIntervalSince(splitStartDate))
            let pace = (dur / (accDist / 1000.0)).rounded()
            splits.append(WorkoutSplitItem(
                index: splitIdx,
                distanceM: (accDist * 10).rounded() / 10,
                durationSec: dur.rounded(),
                paceSecPerKm: pace,
                avgHr: avgHrIn(start: splitStartDate, end: last.timestamp)
            ))
        }
        return splits
    }
}

struct SyncUploadResponse: Codable {
    let ok: Bool
    let deduplicated: Bool?
    let uploadedCount: Int?
    let unchangedCount: Int?
    let deletedCount: Int?
    let todayUploadedCount: Int?
    let lastSyncAt: Int64?
    let dataEpoch: Int?
}

struct PendingSyncRequestItem: Codable, Identifiable {
    let id: String
    let initiator: String
    let categories: [String]
    let reason: String
    let notifyIfLocked: Bool?
    let status: String
    let deliveryMode: String
    let createdAt: Int64
}

struct PendingSyncResponse: Codable {
    let dataEpoch: Int?
    let requests: [PendingSyncRequestItem]
}

struct LockedReportResponse: Codable {
    let ok: Bool
    let status: String
    let note: String?
}

struct SyncLogEntry: Codable, Identifiable, Equatable {
    let id: UUID
    let timestamp: Date
    let source: String
    let detail: String
    let status: String
    let ok: Bool
}

enum SleepStageKind: String, Codable {
    case inBed = "in_bed"
    case awake
    case core
    case deep
    case rem
    case asleepUnspecified = "asleep"
}

struct RawSleepSegment: Equatable {
    let stage: SleepStageKind
    let start: Date
    let end: Date
    let sourceProvider: String?
    let sourceName: String?

    init(
        stage: SleepStageKind,
        start: Date,
        end: Date,
        sourceProvider: String? = nil,
        sourceName: String? = nil
    ) {
        self.stage = stage
        self.start = start
        self.end = end
        self.sourceProvider = sourceProvider
        self.sourceName = sourceName
    }
}

/// 将来自多设备（Apple Watch / iPhone）的重叠睡眠分段按连续簇归并去重，并拆分夜间主睡眠与白天小睡。
enum SleepStageMerger {
    /// 相邻睡眠分段间隔达到 2 小时即视为独立睡眠（避免将早起后的午休合并到夜间睡眠）。
    static let clusterSplitGapSeconds: TimeInterval = 2 * 3600

    static func mergeOvernightSessions(
        segments: [RawSleepSegment],
        calendar: Calendar = .current
    ) -> [SleepSessionPayload] {
        let valid = segments.filter { $0.end > $0.start }.sorted { $0.start < $1.start }
        guard !valid.isEmpty else { return [] }

        // 1. 按 2 小时无睡眠间隔切分独立睡眠簇
        var clusters: [[RawSleepSegment]] = []
        var curCluster: [RawSleepSegment] = [valid[0]]
        var curMaxEnd = valid[0].end
        for seg in valid.dropFirst() {
            if seg.start.timeIntervalSince(curMaxEnd) >= clusterSplitGapSeconds {
                clusters.append(curCluster)
                curCluster = [seg]
                curMaxEnd = seg.end
            } else {
                curCluster.append(seg)
                if seg.end > curMaxEnd { curMaxEnd = seg.end }
            }
        }
        clusters.append(curCluster)

        let formatter = DateFormatter()
        formatter.calendar = calendar
        formatter.timeZone = calendar.timeZone
        formatter.dateFormat = "yyyy-MM-dd"

        struct RawCluster {
            let dateKey: String
            let startAt: Date
            let endAt: Date
            let inBedSec: Int
            let asleepSec: Int
            let deepSec: Int
            let remSec: Int
            let coreSec: Int
            let awakeSec: Int
            let efficiency: Double
            let intervals: [SleepStageInterval]
            let sourceProvider: String?
            let sourceName: String?
        }

        // 2. 为每个睡眠簇计算去重时长与归属日期（原生 Apple Watch 阶段优先于同夜第三方桥接阶段；按深睡/REM > 核心 > 清醒互斥去重叠）
        var byDate: [String: [RawCluster]] = [:]
        for cluster in clusters {
            let rawSorted = cluster.sorted { $0.start < $1.start }
            let hasNativeAsleep = rawSorted.contains {
                $0.sourceProvider == nil && ($0.stage == .deep || $0.stage == .rem || $0.stage == .core || $0.stage == .asleepUnspecified)
            }
            let sorted = hasNativeAsleep ? rawSorted.filter { $0.sourceProvider == nil } : rawSorted
            let startAt = sorted.map(\.start).min() ?? Date()
            let endAt = sorted.map(\.end).max() ?? startAt

            let deepIntervals = mergedIntervals(sorted.filter { $0.stage == .deep })
            let remRaw = mergedIntervals(sorted.filter { $0.stage == .rem })
            let remIntervals = subtractingIntervals(remRaw, removing: deepIntervals)
            let highPriorityAsleep = mergedDateIntervals(deepIntervals + remIntervals)
            let coreRaw = mergedIntervals(sorted.filter { $0.stage == .core || $0.stage == .asleepUnspecified })
            let coreIntervals = subtractingIntervals(coreRaw, removing: highPriorityAsleep)
            let allAsleepIntervals = mergedDateIntervals(highPriorityAsleep + coreIntervals)
            let awakeRaw = mergedIntervals(sorted.filter { $0.stage == .awake })
            let awakeIntervals = subtractingIntervals(awakeRaw, removing: allAsleepIntervals)

            let deepSec = durationOf(deepIntervals)
            let remSec = durationOf(remIntervals)
            let coreSec = durationOf(coreIntervals)
            let awakeSec = durationOf(awakeIntervals)
            let asleepUnion = durationOf(allAsleepIntervals)
            let inBedUnion = unionDuration(sorted)
            let inBedSec = max(inBedUnion, asleepUnion + awakeSec)
            guard inBedSec > 0 else { continue }

            let endHour = calendar.component(.hour, from: endAt)
            let targetDate: Date
            if endHour >= 20 && asleepUnion >= 3 * 3600 {
                targetDate = calendar.date(byAdding: .day, value: 1, to: endAt) ?? endAt
            } else {
                targetDate = endAt
            }
            let dateKey = formatter.string(from: targetDate)
            let efficiency = min(100.0, (Double(asleepUnion) / Double(inBedSec)) * 100.0)
            let intervals = sorted.map {
                SleepStageInterval(
                    stage: $0.stage.rawValue,
                    startAt: Int64($0.start.timeIntervalSince1970 * 1000),
                    endAt: Int64($0.end.timeIntervalSince1970 * 1000)
                )
            }
            let hasNativeSegment = sorted.contains { $0.sourceProvider == nil }
            let thirdPartySeg = hasNativeSegment ? nil : sorted.first { $0.sourceProvider != nil }
            byDate[dateKey, default: []].append(RawCluster(
                dateKey: dateKey,
                startAt: startAt,
                endAt: endAt,
                inBedSec: inBedSec,
                asleepSec: asleepUnion,
                deepSec: deepSec,
                remSec: remSec,
                coreSec: coreSec,
                awakeSec: awakeSec,
                efficiency: (efficiency * 10).rounded() / 10,
                intervals: intervals,
                sourceProvider: thirdPartySeg?.sourceProvider,
                sourceName: thirdPartySeg?.sourceName
            ))
        }

        // 3. 每日最长睡眠簇标记为主睡眠，其余有效簇（>=10 分钟入睡或 >=15 分钟在床）标记为白天小睡
        var output: [SleepSessionPayload] = []
        for dateKey in byDate.keys.sorted() {
            guard let dayClusters = byDate[dateKey], !dayClusters.isEmpty else { continue }
            let primaryIndex = dayClusters.indices.max { a, b in
                let ca = dayClusters[a]
                let cb = dayClusters[b]
                if ca.asleepSec != cb.asleepSec { return ca.asleepSec < cb.asleepSec }
                return ca.inBedSec < cb.inBedSec
            } ?? 0

            for (idx, c) in dayClusters.enumerated() {
                let isPrimary = idx == primaryIndex
                if !isPrimary && c.asleepSec < 600 && c.inBedSec < 900 {
                    continue
                }
                let startSec = Int64(c.startAt.timeIntervalSince1970)
                let sessionId = isPrimary ? "sleep:\(dateKey):primary" : "sleep:\(dateKey):nap:\(startSec)"
                output.append(SleepSessionPayload(
                    id: sessionId,
                    date: dateKey,
                    isPrimary: isPrimary,
                    startAt: Int64(c.startAt.timeIntervalSince1970 * 1000),
                    endAt: Int64(c.endAt.timeIntervalSince1970 * 1000),
                    inBedSec: c.inBedSec,
                    asleepSec: c.asleepSec,
                    deepSec: c.deepSec,
                    remSec: c.remSec,
                    coreSec: c.coreSec,
                    awakeSec: c.awakeSec,
                    efficiency: c.efficiency,
                    avgHr: nil,
                    minHr: nil,
                    avgHrv: nil,
                    wristTempDelta: nil,
                    respiratoryRate: nil,
                    breathingDisturbances: nil,
                    stages: c.intervals,
                    sourceProvider: c.sourceProvider,
                    sourceName: c.sourceName
                ))
            }
        }
        return output.sorted { $0.startAt < $1.startAt }
    }

    static func unionDuration(_ segments: [RawSleepSegment]) -> Int {
        durationOf(mergedIntervals(segments))
    }

    private static func mergedIntervals(_ segments: [RawSleepSegment]) -> [(Date, Date)] {
        mergedDateIntervals(segments.map { ($0.start, $0.end) })
    }

    private static func mergedDateIntervals(_ intervals: [(Date, Date)]) -> [(Date, Date)] {
        let valid = intervals.filter { $0.1 > $0.0 }.sorted { $0.0 < $1.0 }
        guard !valid.isEmpty else { return [] }
        var out: [(Date, Date)] = []
        var curStart = valid[0].0
        var curEnd = valid[0].1
        for (s, e) in valid.dropFirst() {
            if s <= curEnd {
                if e > curEnd { curEnd = e }
            } else {
                out.append((curStart, curEnd))
                curStart = s
                curEnd = e
            }
        }
        out.append((curStart, curEnd))
        return out
    }

    private static func subtractingIntervals(
        _ base: [(Date, Date)],
        removing: [(Date, Date)]
    ) -> [(Date, Date)] {
        guard !base.isEmpty, !removing.isEmpty else { return base }
        var result: [(Date, Date)] = []
        for (bStart, bEnd) in base {
            var pieces: [(Date, Date)] = [(bStart, bEnd)]
            for (rStart, rEnd) in removing {
                var nextPieces: [(Date, Date)] = []
                for (pStart, pEnd) in pieces {
                    if rEnd <= pStart || rStart >= pEnd {
                        nextPieces.append((pStart, pEnd))
                    } else {
                        if rStart > pStart {
                            nextPieces.append((pStart, rStart))
                        }
                        if rEnd < pEnd {
                            nextPieces.append((rEnd, pEnd))
                        }
                    }
                }
                pieces = nextPieces
                if pieces.isEmpty { break }
            }
            result.append(contentsOf: pieces)
        }
        return result
    }

    private static func durationOf(_ intervals: [(Date, Date)]) -> Int {
        let total = intervals.reduce(0.0) { $0 + max(0, $1.1.timeIntervalSince($1.0)) }
        return Int(total.rounded())
    }
}

/// 为滚动窗口聚合项（日汇总、小时汇总、按日期整天分组的睡眠）生成稳定数值指纹，
/// 常规增量同步时过滤未变化条目，避免每次点同步都重传数天历史聚合数据。
enum SyncAggregateFingerprinter {
    static let retentionDays: Int = 45

    struct FilteredResult {
        let dailyMetrics: [DailyMetricPayload]
        let hourlyMetrics: [HourlyMetricPayload]
        let sleepSessions: [SleepSessionPayload]
        let updatedFingerprints: [String: String]
    }

    static func dailyKey(for item: DailyMetricPayload) -> String {
        "d:\(item.date):\(item.metric)"
    }

    static func dailyFingerprint(for item: DailyMetricPayload) -> String {
        "\(item.unit)|\(fmt(item.sum))|\(fmt(item.avg))|\(fmt(item.min))|\(fmt(item.max))|\(fmt(item.latest))|\(item.sourceProvider ?? "")"
    }

    static func hourlyKey(for item: HourlyMetricPayload) -> String {
        "h:\(item.localDate):\(item.hourStart):\(item.metric)"
    }

    static func hourlyFingerprint(for item: HourlyMetricPayload) -> String {
        "\(item.unit)|\(fmt(item.sum))|\(fmt(item.avg))|\(fmt(item.min))|\(fmt(item.max))"
    }

    static func sleepDayKey(for date: String) -> String {
        "s:\(date)"
    }

    static func sleepDayFingerprint(for sessions: [SleepSessionPayload]) -> String {
        sessions
            .sorted { $0.id < $1.id }
            .map { s in
                let stagesSig = s.stages.map { "\($0.stage):\($0.startAt)-\($0.endAt)" }.joined(separator: ",")
                let suppSig = (s.supplementSources ?? [:])
                    .keys.sorted()
                    .map { "\($0):\(s.supplementSources?[$0]?.provider ?? "")" }
                    .joined(separator: ",")
                return "\(s.id)|\(s.isPrimary ? 1 : 0)|\(s.startAt)|\(s.endAt)|\(s.inBedSec)|\(s.asleepSec)|\(s.deepSec)|\(s.remSec)|\(s.coreSec)|\(s.awakeSec)|\(fmt(s.efficiency))|\(fmt(s.avgHr))|\(fmt(s.minHr))|\(fmt(s.avgHrv))|\(fmt(s.wristTempDelta))|\(fmt(s.respiratoryRate))|\(fmt(s.breathingDisturbances))|\(s.sourceProvider ?? "")|\(suppSig)|\(stagesSig)"
            }
            .joined(separator: ";")
    }

    static func filter(
        dailyMetrics: [DailyMetricPayload],
        hourlyMetrics: [HourlyMetricPayload],
        sleepSessions: [SleepSessionPayload],
        existingFingerprints: [String: String],
        filterUnchanged: Bool
    ) -> FilteredResult {
        var nextDaily: [DailyMetricPayload] = []
        var nextHourly: [HourlyMetricPayload] = []
        var nextSleeps: [SleepSessionPayload] = []
        var updates: [String: String] = [:]

        for item in dailyMetrics {
            let key = dailyKey(for: item)
            let fp = dailyFingerprint(for: item)
            updates[key] = fp
            if !filterUnchanged || existingFingerprints[key] != fp {
                nextDaily.append(item)
            }
        }

        for item in hourlyMetrics {
            let key = hourlyKey(for: item)
            let fp = hourlyFingerprint(for: item)
            updates[key] = fp
            if !filterUnchanged || existingFingerprints[key] != fp {
                nextHourly.append(item)
            }
        }

        // 睡眠按归属日期整天原子比较：同日新增午睡或补齐心率时将该日全部睡眠会话一起上传
        let sleepByDate = Dictionary(grouping: sleepSessions, by: \.date)
        for date in sleepByDate.keys.sorted() {
            guard let daySessions = sleepByDate[date], !daySessions.isEmpty else { continue }
            let key = sleepDayKey(for: date)
            let fp = sleepDayFingerprint(for: daySessions)
            updates[key] = fp
            if !filterUnchanged || existingFingerprints[key] != fp {
                nextSleeps.append(contentsOf: daySessions)
            }
        }

        return FilteredResult(
            dailyMetrics: nextDaily,
            hourlyMetrics: nextHourly,
            sleepSessions: nextSleeps,
            updatedFingerprints: updates
        )
    }

    static func prune(
        _ map: [String: String],
        keepingDays: Int = retentionDays,
        now: Date = Date(),
        calendar: Calendar = .current
    ) -> [String: String] {
        guard !map.isEmpty else { return [:] }
        let cutoffDate = calendar.date(byAdding: .day, value: -keepingDays, to: now)
            ?? now.addingTimeInterval(-Double(keepingDays) * 86_400)
        let fmt = DateFormatter()
        fmt.calendar = Calendar(identifier: .gregorian)
        fmt.locale = Locale(identifier: "en_US_POSIX")
        fmt.timeZone = calendar.timeZone
        fmt.dateFormat = "yyyy-MM-dd"
        let cutoffYmd = fmt.string(from: cutoffDate)

        var kept: [String: String] = [:]
        kept.reserveCapacity(map.count)
        for (key, value) in map {
            let parts = key.split(separator: ":", maxSplits: 2)
            if parts.count >= 2 {
                let ymd = String(parts[1])
                if ymd.count == 10 && ymd < cutoffYmd {
                    continue
                }
            }
            kept[key] = value
        }
        return kept
    }

    private static func fmt(_ value: Double?) -> String {
        guard let value else { return "" }
        return String(format: "%.4f", value)
    }
}
