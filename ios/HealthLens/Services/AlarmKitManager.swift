import Foundation
import SwiftUI
#if canImport(AlarmKit)
import AlarmKit
#endif

enum AlarmKitAccessError: LocalizedError {
    case unsupportedOS
    case notAuthorized
    case invalidCommand(String)

    var errorDescription: String? {
        switch self {
        case .unsupportedOS:
            return "当前系统版本不支持系统闹钟（需要 iOS 26 及以上）"
        case .notAuthorized:
            return "未开启系统闹钟权限，请在系统设置中允许健康透镜管理闹钟"
        case .invalidCommand(let msg):
            return msg
        }
    }
}

#if canImport(AlarmKit)
@available(iOS 26.0, *)
struct HealthLensAlarmMetadata: AlarmMetadata {
    var title: String
    var commandId: String?
}
#endif

/// 系统级 AlarmKit 闹钟与倒计时管理器（iOS 26+）：
/// 创建可穿透静音与专注模式的原生全屏闹钟与灵动岛倒计时，并向服务端同步健康透镜创建的闹钟状态。
/// 边界：仅读写健康透镜自身创建的闹钟，不读取或修改苹果自带「时钟」App 里的闹钟。
@MainActor
final class AlarmKitManager: ObservableObject {
    @Published private(set) var isSupported: Bool
    @Published private(set) var isAuthorized: Bool = false
    @Published private(set) var activeAlarms: [DeviceAlarmPayload] = []

    init() {
        #if canImport(AlarmKit)
        if #available(iOS 26.0, *) {
            self.isSupported = true
            self.isAuthorized = AlarmManager.shared.authorizationState == .authorized
        } else {
            self.isSupported = false
        }
        #else
        self.isSupported = false
        #endif
    }

    var statusDescription: String {
        guard isSupported else { return "需要 iOS 26 及以上版本" }
        #if canImport(AlarmKit)
        if #available(iOS 26.0, *) {
            switch AlarmManager.shared.authorizationState {
            case .authorized:
                return activeAlarms.isEmpty ? "已授权（暂无生效闹钟）" : "已授权 · \(activeAlarms.count) 个闹钟"
            case .denied:
                return "闹钟权限已关闭"
            case .notDetermined:
                return "尚未授权闹钟"
            @unknown default:
                return "未知闹钟状态"
            }
        }
        #endif
        return "需要 iOS 26 及以上版本"
    }

    func refreshAuthorizationStatus() {
        #if canImport(AlarmKit)
        if #available(iOS 26.0, *) {
            isAuthorized = AlarmManager.shared.authorizationState == .authorized
        }
        #endif
    }

    func requestAuthorization() async -> Bool {
        #if canImport(AlarmKit)
        if #available(iOS 26.0, *) {
            do {
                let state = try await AlarmManager.shared.requestAuthorization()
                isAuthorized = (state == .authorized)
                return isAuthorized
            } catch {
                refreshAuthorizationStatus()
                return isAuthorized
            }
        }
        #endif
        return false
    }

    func loadCurrentAlarms(stateStore: SyncStateStore) -> [DeviceAlarmPayload] {
        #if canImport(AlarmKit)
        if #available(iOS 26.0, *) {
            refreshAuthorizationStatus()
            guard let alarms = try? AlarmManager.shared.alarms else {
                activeAlarms = []
                return []
            }
            var metaMap = stateStore.alarmMetadataMap
            var out: [DeviceAlarmPayload] = []
            var liveIds = Set<String>()
            for alarm in alarms {
                let idStr = alarm.id.uuidString.lowercased()
                liveIds.insert(idStr)
                let meta = metaMap[idStr]
                let mappedState: String
                switch alarm.state {
                case .scheduled: mappedState = "scheduled"
                case .countdown: mappedState = "countdown"
                case .paused: mappedState = "paused"
                case .alerting: mappedState = "alerting"
                @unknown default: mappedState = "scheduled"
                }

                var kind = meta?.kind ?? "fixed"
                var fixedAt = meta?.fixedAt
                var hour = meta?.hour
                var minute = meta?.minute
                var weekdays = meta?.weekdays ?? []
                if let schedule = alarm.schedule {
                    switch schedule {
                    case .fixed(let dt):
                        kind = "fixed"
                        fixedAt = Int64(dt.timeIntervalSince1970 * 1000)
                    case .relative(let rel):
                        kind = "relative"
                        hour = rel.time.hour
                        minute = rel.time.minute
                        if case .weekly(let days) = rel.repeats {
                            weekdays = days.compactMap(Self.weekdayToIsoInt)
                        } else {
                            weekdays = []
                        }
                    @unknown default:
                        break
                    }
                } else if alarm.countdownDuration?.preAlert != nil {
                    kind = "timer"
                }

                let durSec: Int? = alarm.countdownDuration?.preAlert.map { Int($0.rounded()) } ?? meta?.durationSec
                let snoozeSec: Int? = alarm.countdownDuration?.postAlert.map { Int($0.rounded()) } ?? meta?.snoozeSec

                out.append(DeviceAlarmPayload(
                    id: idStr,
                    title: meta?.title ?? "健康透镜闹钟",
                    kind: kind,
                    state: mappedState,
                    fixedAt: fixedAt,
                    hour: hour,
                    minute: minute,
                    weekdays: weekdays,
                    durationSec: durSec,
                    snoozeSec: snoozeSec
                ))
            }
            // 清理已触发结束或被取消的旧元数据键
            metaMap = metaMap.filter { liveIds.contains($0.key) }
            stateStore.alarmMetadataMap = metaMap
            activeAlarms = out
            return out
        }
        #endif
        activeAlarms = []
        return []
    }

    func cancelAlarm(idString: String, stateStore: SyncStateStore) throws {
        #if canImport(AlarmKit)
        if #available(iOS 26.0, *) {
            guard let uuid = UUID(uuidString: idString) else {
                throw AlarmKitAccessError.invalidCommand("无效的闹钟 ID")
            }
            try? AlarmManager.shared.cancel(id: uuid)
            try? AlarmManager.shared.stop(id: uuid)
            var metaMap = stateStore.alarmMetadataMap
            metaMap.removeValue(forKey: uuid.uuidString.lowercased())
            stateStore.alarmMetadataMap = metaMap
            _ = loadCurrentAlarms(stateStore: stateStore)
            return
        }
        #endif
        throw AlarmKitAccessError.unsupportedOS
    }

    func executeCommand(
        _ cmd: PendingDeviceCommand,
        stateStore: SyncStateStore
    ) async throws -> (nativeId: String, extra: [String: AnyCodableValue]) {
        #if canImport(AlarmKit)
        if #available(iOS 26.0, *) {
            refreshAuthorizationStatus()
            guard isAuthorized else {
                throw AlarmKitAccessError.notAuthorized
            }
            let p = cmd.payload
            if cmd.kind == "alarm_cancel" {
                guard let idStr = p["alarmId"]?.stringValue else {
                    throw AlarmKitAccessError.invalidCommand("取消闹钟缺少闹钟标识")
                }
                try cancelAlarm(idString: idStr, stateStore: stateStore)
                return (idStr.lowercased(), ["nativeId": .string(idStr.lowercased()), "cancelled": .bool(true)])
            }

            guard cmd.kind == "alarm_schedule" else {
                throw AlarmKitAccessError.invalidCommand("不支持的闹钟操作")
            }

            let uuid = p["alarmId"]?.stringValue.flatMap(UUID.init(uuidString:)) ?? UUID()
            let idStr = uuid.uuidString.lowercased()
            let title = p["title"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines)
            let cleanTitle = (title?.isEmpty == false ? title! : "健康透镜闹钟")
            let kind = p["kind"]?.stringValue ?? "fixed"
            let snoozeSec = p["snoozeSec"]?.intValue

            // 若同 UUID 已存在旧闹钟（更新场景），先取消旧调度
            try? AlarmManager.shared.cancel(id: uuid)

            let alertPresentation: AlarmPresentation.Alert
            let snoozeButton: AlarmButton? = snoozeSec != nil
                ? AlarmButton(text: "稍后提醒", textColor: .white, systemImageName: "zzz")
                : nil
            let secondaryBehavior: AlarmPresentation.Alert.SecondaryButtonBehavior? = snoozeSec != nil ? .countdown : nil

            if #available(iOS 26.1, *) {
                alertPresentation = AlarmPresentation.Alert(
                    title: LocalizedStringResource(stringLiteral: cleanTitle),
                    secondaryButton: snoozeButton,
                    secondaryButtonBehavior: secondaryBehavior
                )
            } else {
                let stopBtn = AlarmButton(text: "停止", textColor: .white, systemImageName: "stop.fill")
                alertPresentation = AlarmPresentation.Alert(
                    title: LocalizedStringResource(stringLiteral: cleanTitle),
                    stopButton: stopBtn,
                    secondaryButton: snoozeButton,
                    secondaryButtonBehavior: secondaryBehavior
                )
            }

            let countdownPresentation = AlarmPresentation.Countdown(
                title: LocalizedStringResource(stringLiteral: cleanTitle),
                pauseButton: AlarmButton(text: "暂停", textColor: .white, systemImageName: "pause.fill")
            )
            let pausedPresentation = AlarmPresentation.Paused(
                title: LocalizedStringResource(stringLiteral: cleanTitle),
                resumeButton: AlarmButton(text: "继续", textColor: .white, systemImageName: "play.fill")
            )
            let presentation = AlarmPresentation(
                alert: alertPresentation,
                countdown: countdownPresentation,
                paused: pausedPresentation
            )
            let attributes = AlarmAttributes<HealthLensAlarmMetadata>(
                presentation: presentation,
                metadata: HealthLensAlarmMetadata(title: cleanTitle, commandId: cmd.id),
                tintColor: .orange
            )

            let scheduled: Alarm
            var meta = StoredAlarmMeta(
                title: cleanTitle,
                kind: kind,
                fixedAt: p["fixedAt"]?.int64Value,
                hour: p["hour"]?.intValue,
                minute: p["minute"]?.intValue,
                weekdays: p["weekdays"]?.intArrayValue ?? [],
                durationSec: p["durationSec"]?.intValue,
                snoozeSec: snoozeSec
            )

            if kind == "timer" {
                guard let dur = p["durationSec"]?.intValue, dur >= 5 else {
                    throw AlarmKitAccessError.invalidCommand("倒计时时长至少需要 5 秒")
                }
                let config = AlarmManager.AlarmConfiguration<HealthLensAlarmMetadata>.timer(
                    duration: TimeInterval(dur),
                    attributes: attributes
                )
                scheduled = try await AlarmManager.shared.schedule(id: uuid, configuration: config)
            } else {
                let schedule: Alarm.Schedule
                if kind == "relative" {
                    guard let h = p["hour"]?.intValue, let m = p["minute"]?.intValue else {
                        throw AlarmKitAccessError.invalidCommand("重复闹钟缺少响铃时间")
                    }
                    let days = (p["weekdays"]?.intArrayValue ?? []).compactMap(Self.isoIntToWeekday)
                    let recurrence: Alarm.Schedule.Relative.Recurrence = days.isEmpty ? .never : .weekly(days)
                    schedule = .relative(.init(time: .init(hour: h, minute: m), repeats: recurrence))
                } else {
                    guard let fixedMs = p["fixedAt"]?.int64Value else {
                        throw AlarmKitAccessError.invalidCommand("定点闹钟缺少响铃时间")
                    }
                    let fireDate = Date(timeIntervalSince1970: Double(fixedMs) / 1000.0)
                    schedule = .fixed(fireDate)
                    meta = StoredAlarmMeta(
                        title: cleanTitle,
                        kind: "fixed",
                        fixedAt: fixedMs,
                        hour: nil,
                        minute: nil,
                        weekdays: [],
                        durationSec: nil,
                        snoozeSec: snoozeSec
                    )
                }
                let countdownDur: Alarm.CountdownDuration? = snoozeSec.map {
                    Alarm.CountdownDuration(preAlert: nil, postAlert: TimeInterval($0))
                }
                let config = AlarmManager.AlarmConfiguration<HealthLensAlarmMetadata>(
                    countdownDuration: countdownDur,
                    schedule: schedule,
                    attributes: attributes
                )
                scheduled = try await AlarmManager.shared.schedule(id: uuid, configuration: config)
            }

            var metaMap = stateStore.alarmMetadataMap
            metaMap[idStr] = meta
            stateStore.alarmMetadataMap = metaMap
            _ = loadCurrentAlarms(stateStore: stateStore)

            let stateText: String = switch scheduled.state {
            case .countdown: "countdown"
            case .paused: "paused"
            case .alerting: "alerting"
            default: "scheduled"
            }
            return (idStr, ["nativeId": .string(idStr), "state": .string(stateText), "title": .string(cleanTitle)])
        }
        #endif
        throw AlarmKitAccessError.unsupportedOS
    }

    private static func isoIntToWeekday(_ iso: Int) -> Locale.Weekday? {
        switch iso {
        case 1: return .monday
        case 2: return .tuesday
        case 3: return .wednesday
        case 4: return .thursday
        case 5: return .friday
        case 6: return .saturday
        case 7: return .sunday
        default: return nil
        }
    }

    private static func weekdayToIsoInt(_ day: Locale.Weekday) -> Int? {
        switch day {
        case .monday: return 1
        case .tuesday: return 2
        case .wednesday: return 3
        case .thursday: return 4
        case .friday: return 5
        case .saturday: return 6
        case .sunday: return 7
        @unknown default: return nil
        }
    }
}
