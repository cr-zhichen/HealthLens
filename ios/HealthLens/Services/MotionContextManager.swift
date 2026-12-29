import CoreMotion
import Foundation

struct MotionActivitySample: Equatable {
    let startDate: Date
    let activity: String // stationary, walking, running, cycling, automotive, unknown
    let confidence: String // low, medium, high
}

struct MotionActivitySummary: Equatable {
    let currentActivity: String
    let confidence: String
    let stationarySince: Date?
    let stationaryMinutes: Int?
    let automotiveMinutes24h: Int
    let walkingMinutes24h: Int
}

/// 纯逻辑动作状态聚合器：计算当前动作、连续久坐分钟数（过滤 <2 分钟短暂噪点）与近 24 小时步行/乘车累计时长。
enum MotionActivitySummarizer {
    static let minimumBreakSeconds: TimeInterval = 120

    static func summarize(samples: [MotionActivitySample], now: Date) -> MotionActivitySummary {
        let sorted = samples
            .filter { $0.startDate <= now }
            .sorted { $0.startDate < $1.startDate }
        guard let latest = sorted.last else {
            return MotionActivitySummary(
                currentActivity: "unknown",
                confidence: "low",
                stationarySince: nil,
                stationaryMinutes: nil,
                automotiveMinutes24h: 0,
                walkingMinutes24h: 0
            )
        }

        // 统计各时间段时长（截至下一条样本或 now）
        var automotiveSec: TimeInterval = 0
        var walkingSec: TimeInterval = 0
        var segments: [(sample: MotionActivitySample, end: Date, duration: TimeInterval)] = []
        segments.reserveCapacity(sorted.count)

        for i in sorted.indices {
            let s = sorted[i]
            let end = (i + 1 < sorted.count) ? sorted[i + 1].startDate : now
            let dur = max(0, end.timeIntervalSince(s.startDate))
            segments.append((s, end, dur))
            if s.activity == "automotive" {
                automotiveSec += dur
            } else if s.activity == "walking" || s.activity == "running" {
                walkingSec += dur
            }
        }

        // 若当前为静止状态，向前回溯计算连续久坐起点：忽略持续 <2 分钟或低置信度的短暂晃动
        var stationarySince: Date?
        var stationaryMin: Int?
        if latest.activity == "stationary" {
            var anchor = latest.startDate
            for seg in segments.dropLast().reversed() {
                if seg.sample.activity == "stationary" || seg.sample.activity == "unknown" {
                    anchor = seg.sample.startDate
                } else if seg.duration < minimumBreakSeconds || seg.sample.confidence == "low" {
                    anchor = seg.sample.startDate
                } else {
                    break
                }
            }
            stationarySince = anchor
            stationaryMin = max(0, Int((now.timeIntervalSince(anchor) / 60.0).rounded()))
        }

        return MotionActivitySummary(
            currentActivity: latest.activity,
            confidence: latest.confidence,
            stationarySince: stationarySince,
            stationaryMinutes: stationaryMin,
            automotiveMinutes24h: Int((automotiveSec / 60.0).rounded()),
            walkingMinutes24h: Int((walkingSec / 60.0).rounded())
        )
    }
}

/// CoreMotion 轻量动作与协处理器步数管理器（强持有 CMPedometer 与 CMMotionActivityManager，借后台唤醒窗口单次拉取）。
@MainActor
final class MotionContextManager: ObservableObject {
    private let pedometer = CMPedometer()
    private let activityManager = CMMotionActivityManager()

    @Published private(set) var authorizationStatus: CMAuthorizationStatus

    init() {
        self.authorizationStatus = CMMotionActivityManager.authorizationStatus()
    }

    var isAvailable: Bool {
        CMPedometer.isStepCountingAvailable() || CMMotionActivityManager.isActivityAvailable()
    }

    var isAuthorized: Bool {
        authorizationStatus == .authorized
    }

    var statusDescription: String {
        switch authorizationStatus {
        case .authorized: return "已开启实时动作与锁屏步数"
        case .denied, .restricted: return "运动与健身权限已关闭"
        case .notDetermined: return "尚未授权运动与健身"
        @unknown default: return "未知权限状态"
        }
    }

    func refreshAuthorizationStatus() {
        authorizationStatus = CMMotionActivityManager.authorizationStatus()
    }

    /// 通过一次轻量查询触发系统「运动与健身」权限弹窗。
    func requestAuthorization() async -> Bool {
        guard isAvailable else { return false }
        let now = Date()
        let start = now.addingTimeInterval(-300)
        _ = await queryPedometer(from: start, to: now)
        refreshAuthorizationStatus()
        return isAuthorized
    }

    func captureSnapshot(syncRequestId: String? = nil, now: Date = Date()) async -> MotionReportPayload? {
        refreshAuthorizationStatus()
        guard isAvailable, isAuthorized else { return nil }

        let dayStart = Calendar.current.startOfDay(for: now)
        let pedData = await queryPedometer(from: dayStart, to: now)
        let actSamples = await queryActivities(from: now.addingTimeInterval(-24 * 3600), to: now)
        let summary = MotionActivitySummarizer.summarize(samples: actSamples, now: now)

        if pedData == nil && actSamples.isEmpty {
            return nil
        }

        return MotionReportPayload(
            syncRequestId: syncRequestId,
            recordedAt: Int64(now.timeIntervalSince1970 * 1000),
            currentActivity: summary.currentActivity,
            confidence: summary.confidence,
            stationarySince: summary.stationarySince.map { Int64($0.timeIntervalSince1970 * 1000) },
            stationaryMinutes: summary.stationaryMinutes,
            todaySteps: pedData?.numberOfSteps.intValue,
            todayDistanceM: pedData?.distance.map { ($0.doubleValue * 10).rounded() / 10 },
            todayFloors: pedData?.floorsAscended?.intValue,
            automotiveMinutes24h: summary.automotiveMinutes24h,
            walkingMinutes24h: summary.walkingMinutes24h
        )
    }

    private func queryPedometer(from start: Date, to end: Date) async -> CMPedometerData? {
        guard CMPedometer.isStepCountingAvailable() else { return nil }
        return await withCheckedContinuation { continuation in
            pedometer.queryPedometerData(from: start, to: end) { data, _ in
                continuation.resume(returning: data)
            }
        }
    }

    private func queryActivities(from start: Date, to end: Date) async -> [MotionActivitySample] {
        guard CMMotionActivityManager.isActivityAvailable() else { return [] }
        return await withCheckedContinuation { continuation in
            activityManager.queryActivityStarting(from: start, to: end, to: .main) { activities, _ in
                let mapped: [MotionActivitySample] = (activities ?? []).map { a in
                    let act: String
                    if a.automotive { act = "automotive" }
                    else if a.cycling { act = "cycling" }
                    else if a.running { act = "running" }
                    else if a.walking { act = "walking" }
                    else if a.stationary { act = "stationary" }
                    else { act = "unknown" }

                    let conf: String
                    switch a.confidence {
                    case .high: conf = "high"
                    case .medium: conf = "medium"
                    case .low: conf = "low"
                    @unknown default: conf = "low"
                    }
                    return MotionActivitySample(startDate: a.startDate, activity: act, confidence: conf)
                }
                continuation.resume(returning: mapped)
            }
        }
    }
}
