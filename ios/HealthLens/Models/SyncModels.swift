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
    let date: String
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
    let deletedCount: Int?
    let todayUploadedCount: Int?
    let lastSyncAt: Int64?
}

struct PendingSyncRequestItem: Codable, Identifiable {
    let id: String
    let initiator: String
    let categories: [String]
    let reason: String
    let status: String
    let deliveryMode: String
    let createdAt: Int64
}

struct PendingSyncResponse: Codable {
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

/// 将来自多设备（Apple Watch / iPhone）的重叠睡眠分段按夜间窗口归并去重。
enum SleepStageMerger {
    static func mergeOvernightSessions(
        segments: [RawSleepSegment],
        calendar: Calendar = .current
    ) -> [SleepSessionPayload] {
        guard !segments.isEmpty else { return [] }

        // 按醒来日归属：18:00 及以后入睡计入次日早晨醒来日期，18:00 之前计入当天
        var grouped: [String: [RawSleepSegment]] = [:]
        let formatter = DateFormatter()
        formatter.calendar = calendar
        formatter.timeZone = calendar.timeZone
        formatter.dateFormat = "yyyy-MM-dd"

        for seg in segments where seg.end > seg.start {
            let hour = calendar.component(.hour, from: seg.end)
            let targetDate: Date
            if hour >= 18 {
                targetDate = calendar.date(byAdding: .day, value: 1, to: seg.end) ?? seg.end
            } else {
                targetDate = seg.end
            }
            let key = formatter.string(from: targetDate)
            grouped[key, default: []].append(seg)
        }

        return grouped.keys.sorted().compactMap { dateKey -> SleepSessionPayload? in
            guard let nightSegs = grouped[dateKey], !nightSegs.isEmpty else { return nil }
            let sorted = nightSegs.sorted { $0.start < $1.start }
            let startAt = sorted.map(\.start).min() ?? Date()
            let endAt = sorted.map(\.end).max() ?? startAt

            let deepSec = unionDuration(sorted.filter { $0.stage == .deep })
            let remSec = unionDuration(sorted.filter { $0.stage == .rem })
            let coreSec = unionDuration(sorted.filter { $0.stage == .core || $0.stage == .asleepUnspecified })
            let awakeSec = unionDuration(sorted.filter { $0.stage == .awake })
            let asleepUnion = unionDuration(sorted.filter { $0.stage == .deep || $0.stage == .rem || $0.stage == .core || $0.stage == .asleepUnspecified })
            let inBedUnion = unionDuration(sorted)
            let inBedSec = max(inBedUnion, asleepUnion + awakeSec)
            guard inBedSec > 0 else { return nil }

            let efficiency = min(100.0, (Double(asleepUnion) / Double(inBedSec)) * 100.0)
            let intervals = sorted.map {
                SleepStageInterval(
                    stage: $0.stage.rawValue,
                    startAt: Int64($0.start.timeIntervalSince1970 * 1000),
                    endAt: Int64($0.end.timeIntervalSince1970 * 1000)
                )
            }

            return SleepSessionPayload(
                date: dateKey,
                startAt: Int64(startAt.timeIntervalSince1970 * 1000),
                endAt: Int64(endAt.timeIntervalSince1970 * 1000),
                inBedSec: inBedSec,
                asleepSec: asleepUnion,
                deepSec: deepSec,
                remSec: remSec,
                coreSec: coreSec,
                awakeSec: awakeSec,
                efficiency: (efficiency * 10).rounded() / 10,
                avgHr: nil,
                minHr: nil,
                avgHrv: nil,
                wristTempDelta: nil,
                respiratoryRate: nil,
                breathingDisturbances: nil,
                stages: intervals
            )
        }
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
