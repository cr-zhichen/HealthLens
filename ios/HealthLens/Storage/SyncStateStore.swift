import Foundation
import HealthKit

/// 持久化同步配置、各 HealthKit 类型增量 Anchor、离线重试队列、历史回填进度与同步日志。
final class SyncStateStore {
    private let defaults: UserDefaults
    private let prefix: String

    init(defaults: UserDefaults = .standard, prefix: String = "hl_state_") {
        self.defaults = defaults
        self.prefix = prefix
    }

    var onboardingCompleted: Bool {
        get { defaults.bool(forKey: prefix + "onboarding_done") }
        set { defaults.set(newValue, forKey: prefix + "onboarding_done") }
    }

    var deviceName: String {
        get { defaults.string(forKey: prefix + "device_name") ?? "" }
        set { defaults.set(newValue, forKey: prefix + "device_name") }
    }

    var enabledCategories: Set<HealthCategory> {
        get {
            guard let raw = defaults.stringArray(forKey: prefix + "enabled_cats") else {
                return HealthCategory.defaultSet
            }
            return Set(raw.compactMap(HealthCategory.init(rawValue:)))
        }
        set {
            defaults.set(newValue.map(\.rawValue), forKey: prefix + "enabled_cats")
        }
    }

    var lastSyncDate: Date? {
        get {
            let ts = defaults.double(forKey: prefix + "last_sync_ts")
            return ts > 0 ? Date(timeIntervalSince1970: ts) : nil
        }
        set {
            defaults.set(newValue?.timeIntervalSince1970 ?? 0, forKey: prefix + "last_sync_ts")
        }
    }

    var todayUploadedCount: Int {
        get {
            let today = Self.todayYmd()
            guard defaults.string(forKey: prefix + "today_count_date") == today else {
                return 0
            }
            return defaults.integer(forKey: prefix + "today_count")
        }
        set {
            defaults.set(Self.todayYmd(), forKey: prefix + "today_count_date")
            defaults.set(newValue, forKey: prefix + "today_count")
        }
    }

    private static func todayYmd() -> String {
        let fmt = DateFormatter()
        fmt.calendar = Calendar(identifier: .gregorian)
        fmt.locale = Locale(identifier: "en_US_POSIX")
        fmt.timeZone = .current
        fmt.dateFormat = "yyyy-MM-dd"
        return fmt.string(from: Date())
    }

    var backfillDone: Bool {
        get { defaults.bool(forKey: prefix + "history_done") }
        set { defaults.set(newValue, forKey: prefix + "history_done") }
    }

    var backfillAnchorStartDate: Date? {
        get {
            let ts = defaults.double(forKey: prefix + "history_start_ts")
            return ts > 0 ? Date(timeIntervalSince1970: ts) : nil
        }
        set {
            defaults.set(newValue?.timeIntervalSince1970 ?? 0, forKey: prefix + "history_start_ts")
        }
    }

    var backfillCursorDate: Date? {
        get {
            let ts = defaults.double(forKey: prefix + "history_cursor_ts")
            return ts > 0 ? Date(timeIntervalSince1970: ts) : nil
        }
        set {
            defaults.set(newValue?.timeIntervalSince1970 ?? 0, forKey: prefix + "history_cursor_ts")
        }
    }

    var backfillEarliestDate: Date? {
        get {
            let ts = defaults.double(forKey: prefix + "history_earliest_ts")
            return ts > 0 ? Date(timeIntervalSince1970: ts) : nil
        }
        set {
            defaults.set(newValue?.timeIntervalSince1970 ?? 0, forKey: prefix + "history_earliest_ts")
        }
    }

    var backfillProgress: Int {
        if backfillDone { return 100 }
        guard let start = backfillAnchorStartDate,
              let cursor = backfillCursorDate,
              let earliest = backfillEarliestDate else {
            return 0
        }
        let totalSpan = start.timeIntervalSince(earliest)
        guard totalSpan > 0 else { return 100 }
        let covered = max(0, min(totalSpan, start.timeIntervalSince(cursor)))
        return min(99, max(0, Int((covered / totalSpan * 100.0).rounded())))
    }

    var sleepSplitV2Migrated: Bool {
        get { defaults.bool(forKey: prefix + "sleep_split_v2") }
        set { defaults.set(newValue, forKey: prefix + "sleep_split_v2") }
    }

    func resetBackfill() {
        defaults.removeObject(forKey: prefix + "history_done")
        defaults.removeObject(forKey: prefix + "history_start_ts")
        defaults.removeObject(forKey: prefix + "history_cursor_ts")
        defaults.removeObject(forKey: prefix + "history_earliest_ts")
        clearAggregateFingerprints()
    }

    var serverDataEpoch: Int {
        get { defaults.integer(forKey: prefix + "server_data_epoch") }
        set { defaults.set(newValue, forKey: prefix + "server_data_epoch") }
    }

    var aggregateFingerprints: [String: String] {
        get {
            guard let data = defaults.data(forKey: prefix + "agg_fingerprints"),
                  let decoded = try? JSONDecoder().decode([String: String].self, from: data) else {
                return [:]
            }
            return decoded
        }
        set {
            if let data = try? JSONEncoder().encode(newValue) {
                defaults.set(data, forKey: prefix + "agg_fingerprints")
            }
        }
    }

    func mergeAggregateFingerprints(_ updates: [String: String], now: Date = Date()) {
        guard !updates.isEmpty else { return }
        var merged = aggregateFingerprints
        for (key, value) in updates {
            merged[key] = value
        }
        aggregateFingerprints = SyncAggregateFingerprinter.prune(merged, now: now)
    }

    func clearAggregateFingerprints() {
        defaults.removeObject(forKey: prefix + "agg_fingerprints")
    }

    var categoryLastSync: [String: Date] {
        get {
            guard let data = defaults.data(forKey: prefix + "cat_sync_map"),
                  let decoded = try? JSONDecoder().decode([String: Date].self, from: data) else {
                return [:]
            }
            return decoded
        }
        set {
            if let data = try? JSONEncoder().encode(newValue) {
                defaults.set(data, forKey: prefix + "cat_sync_map")
            }
        }
    }

    var syncLogs: [SyncLogEntry] {
        get {
            guard let data = defaults.data(forKey: prefix + "sync_logs"),
                  let decoded = try? JSONDecoder().decode([SyncLogEntry].self, from: data) else {
                return []
            }
            return decoded
        }
        set {
            let trimmed = Array(newValue.prefix(30))
            if let data = try? JSONEncoder().encode(trimmed) {
                defaults.set(data, forKey: prefix + "sync_logs")
            }
        }
    }

    func appendLog(_ entry: SyncLogEntry) {
        var logs = syncLogs
        logs.insert(entry, at: 0)
        syncLogs = logs
    }

    func loadAnchor(for key: String) -> HKQueryAnchor? {
        guard let data = defaults.data(forKey: prefix + "anchor_" + key) else { return nil }
        return try? NSKeyedUnarchiver.unarchivedObject(ofClass: HKQueryAnchor.self, from: data)
    }

    func saveAnchor(_ anchor: HKQueryAnchor, for key: String) {
        if let data = try? NSKeyedArchiver.archivedData(withRootObject: anchor, requiringSecureCoding: true) {
            defaults.set(data, forKey: prefix + "anchor_" + key)
        }
    }

    var hasAnyAnchors: Bool {
        defaults.dictionaryRepresentation().keys.contains { $0.hasPrefix(prefix + "anchor_") }
    }

    func clearAnchors() {
        for key in defaults.dictionaryRepresentation().keys where key.hasPrefix(prefix + "anchor_") {
            defaults.removeObject(forKey: key)
        }
    }

    func loadPendingBatches() -> [SyncUploadBatch] {
        guard let data = defaults.data(forKey: prefix + "retry_queue"),
              let decoded = try? JSONDecoder().decode([SyncUploadBatch].self, from: data) else {
            return []
        }
        return decoded
    }

    func enqueuePendingBatch(_ batch: SyncUploadBatch) {
        var queue = loadPendingBatches()
        guard !queue.contains(where: { $0.batchId == batch.batchId }) else { return }
        queue.append(batch)
        // 最多缓存 20 个失败批次，避免占用过多本地空间
        if queue.count > 20 { queue.removeFirst(queue.count - 20) }
        savePendingBatches(queue)
    }

    func savePendingBatches(_ batches: [SyncUploadBatch]) {
        if let data = try? JSONEncoder().encode(batches) {
            defaults.set(data, forKey: prefix + "retry_queue")
        }
    }

    var recordBriefVisits: Bool {
        get { defaults.bool(forKey: prefix + "loc_record_visits") }
        set { defaults.set(newValue, forKey: prefix + "loc_record_visits") }
    }

    var locationFences: [LocationPlaceFence] {
        get {
            guard let data = defaults.data(forKey: prefix + "loc_fences"),
                  let decoded = try? JSONDecoder().decode([LocationPlaceFence].self, from: data) else {
                return []
            }
            return decoded
        }
        set {
            let capped = Array(newValue.prefix(20))
            if let data = try? JSONEncoder().encode(capped) {
                defaults.set(data, forKey: prefix + "loc_fences")
            }
        }
    }

    var lastLocationSummary: String? {
        get { defaults.string(forKey: prefix + "loc_last_summary") }
        set {
            if let newValue {
                defaults.set(newValue, forKey: prefix + "loc_last_summary")
            } else {
                defaults.removeObject(forKey: prefix + "loc_last_summary")
            }
        }
    }

    var lastLocationUpdatedAt: Date? {
        get {
            let ts = defaults.double(forKey: prefix + "loc_last_ts")
            return ts > 0 ? Date(timeIntervalSince1970: ts) : nil
        }
        set {
            defaults.set(newValue?.timeIntervalSince1970 ?? 0, forKey: prefix + "loc_last_ts")
        }
    }

    /// 离线位置待重试单槽：较新的位置会直接覆盖旧快照，避免本地累积历史轨迹。
    var pendingLocationReport: LocationReportRequest? {
        get {
            guard let data = defaults.data(forKey: prefix + "loc_pending_report"),
                  let decoded = try? JSONDecoder().decode(LocationReportRequest.self, from: data) else {
                return nil
            }
            return decoded
        }
        set {
            if let newValue, let data = try? JSONEncoder().encode(newValue) {
                defaults.set(data, forKey: prefix + "loc_pending_report")
            } else {
                defaults.removeObject(forKey: prefix + "loc_pending_report")
            }
        }
    }

    func savePendingLocationReport(_ incoming: LocationReportRequest) {
        let existing = pendingLocationReport
        if incoming.clearVisits == true {
            pendingLocationReport = LocationReportRequest(
                syncRequestId: incoming.syncRequestId ?? existing?.syncRequestId,
                current: incoming.current ?? existing?.current,
                visits: [],
                clearVisits: true
            )
            return
        }
        var mergedVisits: [LocationVisitPayload] = existing?.visits ?? []
        for visit in incoming.visits {
            if let idx = mergedVisits.firstIndex(where: { $0.id == visit.id }) {
                mergedVisits[idx] = visit
            } else {
                mergedVisits.append(visit)
            }
        }
        if mergedVisits.count > 10 {
            mergedVisits.sort { $0.arrivalAt > $1.arrivalAt }
            mergedVisits = Array(mergedVisits.prefix(10))
        }
        let preserveClearVisits: Bool? = (existing?.clearVisits == true && mergedVisits.isEmpty) ? true : nil
        let next = LocationReportRequest(
            syncRequestId: incoming.syncRequestId ?? existing?.syncRequestId,
            current: incoming.current ?? existing?.current,
            visits: mergedVisits,
            clearVisits: preserveClearVisits
        )
        pendingLocationReport = next
    }

    var motionTrackingEnabled: Bool {
        get { defaults.bool(forKey: prefix + "motion_tracking_enabled") }
        set { defaults.set(newValue, forKey: prefix + "motion_tracking_enabled") }
    }

    var syncWorkoutRoutes: Bool {
        get {
            if defaults.object(forKey: prefix + "sync_workout_routes") == nil { return true }
            return defaults.bool(forKey: prefix + "sync_workout_routes")
        }
        set { defaults.set(newValue, forKey: prefix + "sync_workout_routes") }
    }

    var shareDeviceRuntime: Bool {
        get {
            if defaults.object(forKey: prefix + "share_device_runtime") == nil { return true }
            return defaults.bool(forKey: prefix + "share_device_runtime")
        }
        set { defaults.set(newValue, forKey: prefix + "share_device_runtime") }
    }

    var selectedCalendarIds: [String] {
        get { defaults.stringArray(forKey: prefix + "selected_cal_ids") ?? [] }
        set { defaults.set(newValue, forKey: prefix + "selected_cal_ids") }
    }

    var alarmMetadataMap: [String: StoredAlarmMeta] {
        get {
            guard let data = defaults.data(forKey: prefix + "alarm_meta_map"),
                  let decoded = try? JSONDecoder().decode([String: StoredAlarmMeta].self, from: data) else {
                return [:]
            }
            return decoded
        }
        set {
            if let data = try? JSONEncoder().encode(newValue) {
                defaults.set(data, forKey: prefix + "alarm_meta_map")
            }
        }
    }

    /// 已执行下行指令幂等记录（commandId -> nativeId），上限 200 条，防止网络重试时重复写入日历或闹钟。
    private struct ExecutedCommandRecord: Codable {
        let commandId: String
        let nativeId: String
    }

    private var executedCommandRecords: [ExecutedCommandRecord] {
        get {
            guard let data = defaults.data(forKey: prefix + "exec_cmd_records"),
                  let decoded = try? JSONDecoder().decode([ExecutedCommandRecord].self, from: data) else {
                return []
            }
            return decoded
        }
        set {
            let capped = Array(newValue.suffix(200))
            if let data = try? JSONEncoder().encode(capped) {
                defaults.set(data, forKey: prefix + "exec_cmd_records")
            }
        }
    }

    func executedNativeId(for commandId: String) -> String? {
        executedCommandRecords.first(where: { $0.commandId == commandId })?.nativeId
    }

    func recordExecutedCommand(commandId: String, nativeId: String) {
        var list = executedCommandRecords
        list.removeAll { $0.commandId == commandId }
        list.append(ExecutedCommandRecord(commandId: commandId, nativeId: nativeId))
        executedCommandRecords = list
    }

    var pendingSignals: [ContextSignalPayload] {
        get {
            guard let data = defaults.data(forKey: prefix + "pending_signals"),
                  let decoded = try? JSONDecoder().decode([ContextSignalPayload].self, from: data) else {
                return []
            }
            return decoded
        }
        set {
            let capped = Array(newValue.suffix(100))
            if let data = try? JSONEncoder().encode(capped) {
                defaults.set(data, forKey: prefix + "pending_signals")
            }
        }
    }

    func enqueuePendingSignal(_ signal: ContextSignalPayload) {
        var list = pendingSignals
        if !list.contains(where: { $0.id == signal.id }) {
            list.append(signal)
            pendingSignals = list
        }
    }

    var recentSignalsCache: [ContextSignalPayload] {
        get {
            guard let data = defaults.data(forKey: prefix + "recent_signals"),
                  let decoded = try? JSONDecoder().decode([ContextSignalPayload].self, from: data) else {
                return []
            }
            return decoded
        }
        set {
            let capped = Array(newValue.prefix(20))
            if let data = try? JSONEncoder().encode(capped) {
                defaults.set(data, forKey: prefix + "recent_signals")
            }
        }
    }

    func recordRecentSignal(_ signal: ContextSignalPayload) {
        var list = recentSignalsCache
        list.removeAll { $0.id == signal.id }
        list.insert(signal, at: 0)
        recentSignalsCache = list
    }

    func loadWearableCursorState(providerId: String) -> WearableDatasetCursorState {
        guard let data = defaults.data(forKey: prefix + "wearable_cursor_" + providerId),
              let decoded = try? JSONDecoder().decode(WearableDatasetCursorState.self, from: data) else {
            return WearableDatasetCursorState()
        }
        return decoded
    }

    func saveWearableCursorState(_ state: WearableDatasetCursorState, providerId: String) {
        if let data = try? JSONEncoder().encode(state) {
            defaults.set(data, forKey: prefix + "wearable_cursor_" + providerId)
        }
    }

    func loadWearableSyncReport(providerId: String) -> WearableSyncReport? {
        guard let data = defaults.data(forKey: prefix + "wearable_report_" + providerId),
              let decoded = try? JSONDecoder().decode(WearableSyncReport.self, from: data) else {
            return nil
        }
        return decoded
    }

    func saveWearableSyncReport(_ report: WearableSyncReport?, providerId: String) {
        let key = prefix + "wearable_report_" + providerId
        if let report, let data = try? JSONEncoder().encode(report) {
            defaults.set(data, forKey: key)
        } else {
            defaults.removeObject(forKey: key)
        }
    }

    func loadWearableCachedSupplements(providerId: String) -> WearableCachedSupplements? {
        guard let data = defaults.data(forKey: prefix + "wearable_supplements_" + providerId),
              let decoded = try? JSONDecoder().decode(WearableCachedSupplements.self, from: data) else {
            return nil
        }
        return decoded
    }

    func saveWearableCachedSupplements(_ cache: WearableCachedSupplements?, providerId: String) {
        let key = prefix + "wearable_supplements_" + providerId
        if let cache, let data = try? JSONEncoder().encode(cache) {
            defaults.set(data, forKey: key)
        } else {
            defaults.removeObject(forKey: key)
        }
    }

    func clearWearableState(providerId: String) {
        defaults.removeObject(forKey: prefix + "wearable_cursor_" + providerId)
        defaults.removeObject(forKey: prefix + "wearable_report_" + providerId)
        defaults.removeObject(forKey: prefix + "wearable_supplements_" + providerId)
    }

    var bridgeHrvToHealthKit: Bool {
        get { defaults.bool(forKey: prefix + "bridge_hrv_to_hk") }
        set { defaults.set(newValue, forKey: prefix + "bridge_hrv_to_hk") }
    }

    var wearableHrvDefaultCleaned: Bool {
        get { defaults.bool(forKey: prefix + "wearable_hrv_default_cleaned") }
        set { defaults.set(newValue, forKey: prefix + "wearable_hrv_default_cleaned") }
    }

    var wearableSleepUnitsV2Cleaned: Bool {
        get { defaults.bool(forKey: prefix + "wearable_sleep_v2_cleaned") }
        set { defaults.set(newValue, forKey: prefix + "wearable_sleep_v2_cleaned") }
    }

    var wearableStressOffsetV2Cleaned: Bool {
        get { defaults.bool(forKey: prefix + "wearable_stress_offset_v2_cleaned") }
        set { defaults.set(newValue, forKey: prefix + "wearable_stress_offset_v2_cleaned") }
    }

    var pendingWearableDeletedSampleIds: [String] {
        get { defaults.stringArray(forKey: prefix + "pending_wearable_deleted_sample_ids") ?? [] }
        set {
            if newValue.isEmpty {
                defaults.removeObject(forKey: prefix + "pending_wearable_deleted_sample_ids")
            } else {
                defaults.set(newValue, forKey: prefix + "pending_wearable_deleted_sample_ids")
            }
        }
    }

    /// 清理本地穿戴补充缓存、聚合指纹与离线待重试队列中旧版错误偏移产生的压力记录，返回待通知服务端清理的旧样本 ID。
    func purgeCachedStressSupplements(providerId: String) -> [String] {
        var removedSampleIds: [String] = []
        if var cached = loadWearableCachedSupplements(providerId: providerId) {
            removedSampleIds = cached.samples.filter { $0.type == "stress_reading" }.map(\.id)
            cached.dailyMetrics.removeAll { $0.metric == "stress_score" }
            cached.samples.removeAll { $0.type == "stress_reading" }
            saveWearableCachedSupplements(cached, providerId: providerId)
        }

        var fp = aggregateFingerprints
        let before = fp.count
        fp = fp.filter { key, _ in !key.hasSuffix(":stress_score") }
        if fp.count != before {
            aggregateFingerprints = fp
        }

        let pending = loadPendingBatches()
        if !pending.isEmpty {
            let scrubbed = pending.map { batch in
                SyncUploadBatch(
                    batchId: batch.batchId,
                    syncRequestId: batch.syncRequestId,
                    categories: batch.categories,
                    dailyMetrics: batch.dailyMetrics.filter { $0.metric != "stress_score" },
                    hourlyMetrics: batch.hourlyMetrics,
                    sleepSessions: batch.sleepSessions,
                    workouts: batch.workouts,
                    samples: batch.samples.filter { $0.type != "stress_reading" },
                    medications: batch.medications,
                    medicationLogs: batch.medicationLogs,
                    deletedIds: batch.deletedIds,
                    reconcileDates: batch.reconcileDates,
                    workoutDetails: batch.workoutDetails,
                    backfillProgress: batch.backfillProgress,
                    backfillDone: batch.backfillDone
                )
            }
            savePendingBatches(scrubbed)
        }
        return removedSampleIds
    }

    func clearSleepAndHrvFingerprints() {
        var fp = aggregateFingerprints
        let before = fp.count
        fp = fp.filter { key, _ in
            if key.hasPrefix("s:") { return false }
            if key.hasSuffix(":hrv_sdnn") || key.hasSuffix(":hrv_rmssd") { return false }
            return true
        }
        if fp.count != before {
            aggregateFingerprints = fp
        }
    }

    func resetAll() {
        for key in defaults.dictionaryRepresentation().keys where key.hasPrefix(prefix) {
            defaults.removeObject(forKey: key)
        }
    }
}
