import AppIntents
import Foundation

enum SceneSignalKindOption: String, AppEnum {
    case wakeupAlarm = "wakeup_alarm"
    case focusMode = "focus_mode"
    case commute = "commute"
    case placeWifi = "place_wifi"
    case bedtimeCharge = "bedtime_charge"
    case custom = "custom"

    static var typeDisplayRepresentation: TypeDisplayRepresentation = "场景信号类型"

    static var caseDisplayRepresentations: [SceneSignalKindOption: DisplayRepresentation] = [
        .wakeupAlarm: "起床闹钟按停",
        .focusMode: "专注模式切换",
        .commute: "通勤上下车",
        .placeWifi: "到离地点或 Wi-Fi",
        .bedtimeCharge: "睡前插电",
        .custom: "自定义场景",
    ]

    var defaultTitle: String {
        switch self {
        case .wakeupAlarm: return "起床闹钟已按停"
        case .focusMode: return "专注模式切换"
        case .commute: return "通勤状态变化"
        case .placeWifi: return "地点或网络切换"
        case .bedtimeCharge: return "睡前开始充电"
        case .custom: return "场景状态上报"
        }
    }
}

enum QuickNoteTagOption: String, AppEnum {
    case caffeine = "caffeine"
    case symptom = "symptom"
    case diet = "diet"
    case mood = "mood"
    case other = "other"

    static var typeDisplayRepresentation: TypeDisplayRepresentation = "记录分类"

    static var caseDisplayRepresentations: [QuickNoteTagOption: DisplayRepresentation] = [
        .caffeine: "咖啡饮品",
        .symptom: "身体体感",
        .diet: "饮食备注",
        .mood: "情绪压力",
        .other: "其他状态",
    ]
}

/// 供 iOS「快捷指令」个人自动化调用的场景信号上报动作（零后台常驻）。
struct ReportSceneSignalIntent: AppIntent {
    static var title: LocalizedStringResource = "上报场景状态信号"
    static var description = IntentDescription("配合系统快捷指令自动化，上报起床闹钟按停、专注模式切换、上下车或睡前充电等轻量状态。")
    static var openAppWhenRun: Bool = false

    @Parameter(title: "场景类型", default: .focusMode)
    var kind: SceneSignalKindOption

    @Parameter(title: "状态值", description: "例如：开启睡眠模式、连接公司 Wi-Fi、开始驾车")
    var value: String

    @Parameter(title: "备注")
    var note: String?

    func perform() async throws -> some IntentResult & ProvidesDialog {
        let now = Date()
        let ymd = HealthKitManager.ymdFormatter().string(from: now)
        let signal = ContextSignalPayload(
            id: UUID().uuidString.lowercased(),
            source: "shortcut",
            signalKind: kind.rawValue,
            title: kind.defaultTitle,
            valueText: value.trimmingCharacters(in: .whitespacesAndNewlines),
            note: note?.trimmingCharacters(in: .whitespacesAndNewlines),
            recordedAt: Int64(now.timeIntervalSince1970 * 1000),
            localDate: ymd
        )
        let msg = await SignalIntentUploader.submit(signal: signal)
        return .result(dialog: IntentDialog(stringLiteral: msg))
    }
}

/// 供 Siri 或 iPhone 操作按钮调用的一句话随手记动作。
struct QuickLogNoteIntent: AppIntent {
    static var title: LocalizedStringResource = "随手记状态"
    static var description = IntentDescription("快速记录一杯咖啡、身体体感或饮食备注并同步到健康透镜。")
    static var openAppWhenRun: Bool = false

    @Parameter(title: "内容", description: "例如：刚喝了一杯冰美式、下午有点偏头痛")
    var content: String

    @Parameter(title: "分类", default: .other)
    var tag: QuickNoteTagOption

    @Parameter(title: "补充备注")
    var note: String?

    func perform() async throws -> some IntentResult & ProvidesDialog {
        let now = Date()
        let ymd = HealthKitManager.ymdFormatter().string(from: now)
        let cleanTitle = content.trimmingCharacters(in: .whitespacesAndNewlines)
        let signal = ContextSignalPayload(
            id: UUID().uuidString.lowercased(),
            source: "siri",
            signalKind: "note_\(tag.rawValue)",
            title: cleanTitle.isEmpty ? "状态记录" : String(cleanTitle.prefix(160)),
            valueText: tag.rawValue,
            note: note?.trimmingCharacters(in: .whitespacesAndNewlines),
            recordedAt: Int64(now.timeIntervalSince1970 * 1000),
            localDate: ymd
        )
        let msg = await SignalIntentUploader.submit(signal: signal)
        return .result(dialog: IntentDialog(stringLiteral: msg))
    }
}

struct HealthLensShortcuts: AppShortcutsProvider {
    static var appShortcuts: [AppShortcut] {
        AppShortcut(
            intent: QuickLogNoteIntent(),
            phrases: [
                "用\(.applicationName)记一下状态",
                "在\(.applicationName)随手记状态",
            ],
            shortTitle: "随手记状态",
            systemImageName: "note.text.badge.plus"
        )
        AppShortcut(
            intent: ReportSceneSignalIntent(),
            phrases: [
                "用\(.applicationName)上报场景状态",
            ],
            shortTitle: "上报场景状态",
            systemImageName: "bolt.horizontal.circle"
        )
    }
}

/// 供 AppIntent 在 App 未打开时独立执行的轻量上传器（支持离线入队）。
enum SignalIntentUploader {
    static func submit(signal: ContextSignalPayload) async -> String {
        let stateStore = SyncStateStore()
        guard stateStore.enabledCategories.contains(.signals) else {
            return "尚未在健康透镜「指标」页开启场景信号与随手记"
        }
        stateStore.recordRecentSignal(signal)
        guard let credentials = KeychainStore().load() else {
            stateStore.enqueuePendingSignal(signal)
            return "设备尚未配对，状态已暂存本地"
        }
        let api = APIClient()
        do {
            try await api.reportSignals(
                credentials: credentials,
                request: SignalsReportRequest(signals: [signal], clearAll: nil)
            )
            return "已记录：\(signal.title)"
        } catch {
            stateStore.enqueuePendingSignal(signal)
            return "网络暂不可用，已暂存本地等待同步"
        }
    }
}
