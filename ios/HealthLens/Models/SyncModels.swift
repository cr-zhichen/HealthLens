import Foundation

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
    let deletedIds: [String]
    let reconcileDates: [String]
    let backfillProgress: Int?
    let backfillDone: Bool?

    var totalItemCount: Int {
        dailyMetrics.count + hourlyMetrics.count + sleepSessions.count + workouts.count + samples.count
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
        }

        // 2. 为每个睡眠簇计算去重时长与归属日期
        var byDate: [String: [RawCluster]] = [:]
        for cluster in clusters {
            let sorted = cluster.sorted { $0.start < $1.start }
            let startAt = sorted.map(\.start).min() ?? Date()
            let endAt = sorted.map(\.end).max() ?? startAt

            let deepSec = unionDuration(sorted.filter { $0.stage == .deep })
            let remSec = unionDuration(sorted.filter { $0.stage == .rem })
            let coreSec = unionDuration(sorted.filter { $0.stage == .core || $0.stage == .asleepUnspecified })
            let awakeSec = unionDuration(sorted.filter { $0.stage == .awake })
            let asleepUnion = unionDuration(sorted.filter {
                $0.stage == .deep || $0.stage == .rem || $0.stage == .core || $0.stage == .asleepUnspecified
            })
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
                intervals: intervals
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
                    stages: c.intervals
                ))
            }
        }
        return output.sorted { $0.startAt < $1.startAt }
    }

    static func unionDuration(_ segments: [RawSleepSegment]) -> Int {
        guard !segments.isEmpty else { return 0 }
        let sorted = segments.sorted { $0.start < $1.start }
        var total: TimeInterval = 0
        var curStart = sorted[0].start
        var curEnd = sorted[0].end
        for seg in sorted.dropFirst() {
            if seg.start <= curEnd {
                if seg.end > curEnd { curEnd = seg.end }
            } else {
                total += curEnd.timeIntervalSince(curStart)
                curStart = seg.start
                curEnd = seg.end
            }
        }
        total += curEnd.timeIntervalSince(curStart)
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
        "\(item.unit)|\(fmt(item.sum))|\(fmt(item.avg))|\(fmt(item.min))|\(fmt(item.max))|\(fmt(item.latest))"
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
                return "\(s.id)|\(s.isPrimary ? 1 : 0)|\(s.startAt)|\(s.endAt)|\(s.inBedSec)|\(s.asleepSec)|\(s.deepSec)|\(s.remSec)|\(s.coreSec)|\(s.awakeSec)|\(fmt(s.efficiency))|\(fmt(s.avgHr))|\(fmt(s.minHr))|\(fmt(s.avgHrv))|\(fmt(s.wristTempDelta))|\(fmt(s.respiratoryRate))|\(fmt(s.breathingDisturbances))|\(stagesSig)"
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
