import Foundation
import HealthKit
import UIKit

enum HealthKitAccessError: LocalizedError {
    case unavailable
    case databaseLocked

    var errorDescription: String? {
        switch self {
        case .unavailable:
            return "当前设备不支持 Apple 健康数据读取"
        case .databaseLocked:
            return "手机处于锁屏状态，暂无法读取健康数据"
        }
    }
}

struct CollectedHealthBatch {
    let batch: SyncUploadBatch
    let pendingAnchors: [String: HKQueryAnchor]
    let pendingFingerprints: [String: String]
}

final class HealthKitManager {
    let store = HKHealthStore()
    private var observerQueries: [HKObserverQuery] = []
    private var observedSampleTypes: Set<HKSampleType> = []

    #if targetEnvironment(simulator)
    /// 仅在模拟器验收中用于模拟设备锁屏触发 HKError.errorDatabaseInaccessible 分支。
    var simulatedLocked = false
    #endif

    var isAvailable: Bool {
        HKHealthStore.isHealthDataAvailable()
    }

    func requestReadAuthorization(
        for categories: Set<HealthCategory>,
        shareTypes: Set<HKSampleType> = []
    ) async throws {
        let readTypes = HealthKitCatalog.readTypes(for: categories)
        guard !readTypes.isEmpty || !shareTypes.isEmpty else { return }
        guard isAvailable else { throw HealthKitAccessError.unavailable }
        try await store.requestAuthorization(toShare: shareTypes, read: readTypes)
    }

    func setupBackgroundDelivery(
        for categories: Set<HealthCategory>,
        onChange: @escaping @Sendable () async -> Void
    ) {
        guard isAvailable else { return }
        for q in observerQueries {
            store.stop(q)
        }
        observerQueries.removeAll()

        var desiredTypes: [HKSampleType] = []
        if categories.contains(.activity), let steps = HKObjectType.quantityType(forIdentifier: .stepCount) {
            desiredTypes.append(steps)
        }
        if categories.contains(.heart) {
            if let hr = HKObjectType.quantityType(forIdentifier: .heartRate) { desiredTypes.append(hr) }
            if let hrv = HKObjectType.quantityType(forIdentifier: .heartRateVariabilitySDNN) { desiredTypes.append(hrv) }
        }
        if categories.contains(.sleep), let sleep = HKObjectType.categoryType(forIdentifier: .sleepAnalysis) {
            desiredTypes.append(sleep)
        }
        if categories.contains(.vitals) {
            if let spo2 = HKObjectType.quantityType(forIdentifier: .oxygenSaturation) { desiredTypes.append(spo2) }
            if let bp = HKObjectType.quantityType(forIdentifier: .bloodPressureSystolic) { desiredTypes.append(bp) }
        }
        if categories.contains(.workouts) {
            desiredTypes.append(HKObjectType.workoutType())
        }
        if categories.contains(.body), let mass = HKObjectType.quantityType(forIdentifier: .bodyMass) {
            desiredTypes.append(mass)
        }
        if categories.contains(.nutrition), let water = HKObjectType.quantityType(forIdentifier: .dietaryWater) {
            desiredTypes.append(water)
        }
        if categories.contains(.hearingMobility), let walk = HKObjectType.quantityType(forIdentifier: .walkingSpeed) {
            desiredTypes.append(walk)
        }
        if categories.contains(.mindfulness), let mindful = HKObjectType.categoryType(forIdentifier: .mindfulSession) {
            desiredTypes.append(mindful)
        }
        if categories.contains(.cycle), let flow = HKObjectType.categoryType(forIdentifier: .menstrualFlow) {
            desiredTypes.append(flow)
        }

        let desiredSet = Set(desiredTypes)
        for removed in observedSampleTypes.subtracting(desiredSet) {
            store.disableBackgroundDelivery(for: removed) { _, _ in }
        }
        observedSampleTypes = desiredSet

        for sampleType in desiredTypes {
            let query = HKObserverQuery(sampleType: sampleType, predicate: nil) { _, completionHandler, error in
                guard error == nil else {
                    completionHandler()
                    return
                }
                Task {
                    await onChange()
                    completionHandler()
                }
            }
            store.execute(query)
            observerQueries.append(query)
            store.enableBackgroundDelivery(for: sampleType, frequency: .immediate) { _, _ in }
        }
    }

    private static let earliestValidHealthDate = Date(timeIntervalSince1970: 1_167_609_600)

    /// 并发探测已开启健康分类在 Apple Health 中最早的一条有效记录日期（过滤早于 2007-01-01 的异常时间戳）。
    func earliestSampleDate(for categories: Set<HealthCategory>) async throws -> Date? {
        guard isAvailable else { throw HealthKitAccessError.unavailable }
        #if targetEnvironment(simulator)
        if simulatedLocked {
            throw HealthKitAccessError.databaseLocked
        }
        #endif
        let protectedAvailable = await MainActor.run { UIApplication.shared.isProtectedDataAvailable }
        if !protectedAvailable {
            throw HealthKitAccessError.databaseLocked
        }

        let sampleTypes = HealthKitCatalog.readTypes(for: categories).compactMap { $0 as? HKSampleType }
        guard !sampleTypes.isEmpty else { return nil }
        let now = Date()
        let floorDate = Self.earliestValidHealthDate

        var earliest: Date?
        try await withThrowingTaskGroup(of: Date?.self) { group in
            for sampleType in sampleTypes {
                group.addTask { [store] in
                    try await Self.queryEarliestDate(
                        store: store,
                        sampleType: sampleType,
                        floorDate: floorDate,
                        endDate: now
                    )
                }
            }
            for try await candidate in group {
                guard let candidate else { continue }
                if let current = earliest {
                    if candidate < current { earliest = candidate }
                } else {
                    earliest = candidate
                }
            }
        }
        return earliest.map { Calendar.current.startOfDay(for: $0) }
    }

    private static func queryEarliestDate(
        store: HKHealthStore,
        sampleType: HKSampleType,
        floorDate: Date,
        endDate: Date
    ) async throws -> Date? {
        let predicate = HKQuery.predicateForSamples(withStart: floorDate, end: endDate, options: [])
        let sort = NSSortDescriptor(key: HKSampleSortIdentifierStartDate, ascending: true)
        return try await withCheckedThrowingContinuation { continuation in
            let query = HKSampleQuery(
                sampleType: sampleType,
                predicate: predicate,
                limit: 1,
                sortDescriptors: [sort]
            ) { _, results, error in
                if let error = error as NSError?, error.code == HKError.Code.errorDatabaseInaccessible.rawValue {
                    continuation.resume(throwing: HealthKitAccessError.databaseLocked)
                    return
                }
                continuation.resume(returning: results?.first?.startDate)
            }
            store.execute(query)
        }
    }

    /// 采集指定时间窗口内的汇总指标、睡眠、运动与离散样本；支持增量 Anchor、本地聚合指纹过滤及删除同步。
    func collectBatch(
        categories: Set<HealthCategory>,
        startDate: Date,
        endDate: Date,
        stateStore: SyncStateStore,
        useAnchors: Bool,
        syncRequestId: String?,
        includeRecentHourly: Bool = true,
        reconcileDates: [String] = [],
        backfillProgress: Int? = nil,
        backfillDone: Bool? = nil,
        filterUnchangedAggregates: Bool = false
    ) async throws -> CollectedHealthBatch {
        guard isAvailable else { throw HealthKitAccessError.unavailable }
        #if targetEnvironment(simulator)
        if simulatedLocked {
            throw HealthKitAccessError.databaseLocked
        }
        #endif
        let protectedAvailable = await MainActor.run { UIApplication.shared.isProtectedDataAvailable }
        if !protectedAvailable {
            throw HealthKitAccessError.databaseLocked
        }

        var dailyMetrics: [DailyMetricPayload] = []
        var hourlyMetrics: [HourlyMetricPayload] = []
        var sleepSessions: [SleepSessionPayload] = []
        var workouts: [WorkoutPayload] = []
        var samples: [HealthSamplePayload] = []
        var deletedIds: [String] = []
        var pendingAnchors: [String: HKQueryAnchor] = [:]

        // 1. HKStatisticsCollectionQuery 日汇总（HealthKit 自动跨 iPhone + Apple Watch 合并去重）
        let specs = HealthKitCatalog.quantitySpecs(for: categories)
        for spec in specs {
            let daily = try await queryDailyStatistics(spec: spec, startDate: startDate, endDate: endDate)
            dailyMetrics.append(contentsOf: daily)
        }

        // 近 48 小时核心指标小时级聚合（步数、心率），历史回填分片跳过
        if includeRecentHourly {
            let recent48h = max(startDate, endDate.addingTimeInterval(-48 * 3600))
            for spec in specs where spec.key == "steps" || spec.key == "heart_rate" {
                let hourly = try await queryHourlyStatistics(spec: spec, startDate: recent48h, endDate: endDate)
                hourlyMetrics.append(contentsOf: hourly)
            }
        }

        // 2. 睡眠阶段聚合与夜间生命体征补充
        if categories.contains(.sleep) {
            let merged = try await querySleepSessions(startDate: startDate, endDate: endDate)
            sleepSessions.append(contentsOf: merged)
        }

        // 3. 运动记录（Anchored Query 支持增量新增与删除 tombstone）
        if categories.contains(.workouts) {
            let anchorKey = "workouts"
            let anchor = useAnchors ? stateStore.loadAnchor(for: anchorKey) : nil
            let (added, deleted, nextAnchor) = try await queryAnchored(
                sampleType: HKObjectType.workoutType(),
                anchor: anchor,
                startDate: anchor == nil ? startDate : nil,
                endDate: anchor == nil ? endDate : nil
            )
            deletedIds.append(contentsOf: deleted)
            if let nextAnchor { pendingAnchors[anchorKey] = nextAnchor }
            for obj in added {
                if let workout = obj as? HKWorkout {
                    let payload = try await buildWorkoutPayload(workout)
                    workouts.append(payload)
                }
            }
        }

        // 4. 低频离散记录（血压、血糖、身体成分、正念、症状、生理周期、iOS 18 心情状态）
        let discreteResult = try await collectDiscreteSamples(
            categories: categories,
            startDate: startDate,
            endDate: endDate,
            stateStore: stateStore,
            useAnchors: useAnchors
        )
        samples.append(contentsOf: discreteResult.samples)
        deletedIds.append(contentsOf: discreteResult.deletedIds)
        for (k, v) in discreteResult.anchors {
            pendingAnchors[k] = v
        }

        // 正念日汇总分钟数（按完整时间窗口统计，避免增量锚点覆盖同日已有记录）
        if categories.contains(.mindfulness) {
            let mindfulDaily = try await queryMindfulDailyMinutes(startDate: startDate, endDate: endDate)
            dailyMetrics.append(contentsOf: mindfulDaily)
        }

        let filtered = SyncAggregateFingerprinter.filter(
            dailyMetrics: dailyMetrics,
            hourlyMetrics: hourlyMetrics,
            sleepSessions: sleepSessions,
            existingFingerprints: stateStore.aggregateFingerprints,
            filterUnchanged: filterUnchangedAggregates
        )

        let batch = SyncUploadBatch(
            batchId: UUID().uuidString.lowercased(),
            syncRequestId: syncRequestId,
            categories: categories.map(\.rawValue).sorted(),
            dailyMetrics: filtered.dailyMetrics,
            hourlyMetrics: filtered.hourlyMetrics,
            sleepSessions: filtered.sleepSessions,
            workouts: workouts,
            samples: samples,
            deletedIds: Array(Set(deletedIds)),
            reconcileDates: reconcileDates,
            backfillProgress: backfillProgress,
            backfillDone: backfillDone
        )
        return CollectedHealthBatch(
            batch: batch,
            pendingAnchors: pendingAnchors,
            pendingFingerprints: filtered.updatedFingerprints
        )
    }

    private func queryDailyStatistics(
        spec: QuantityMetricSpec,
        startDate: Date,
        endDate: Date
    ) async throws -> [DailyMetricPayload] {
        guard let quantityType = HKQuantityType.quantityType(forIdentifier: spec.identifier) else {
            return []
        }
        let calendar = Calendar.current
        let anchorDate = calendar.startOfDay(for: startDate)
        let options: HKStatisticsOptions = spec.isCumulative
            ? [.cumulativeSum]
            : [.discreteAverage, .discreteMin, .discreteMax, .mostRecent]
        let predicate = HKQuery.predicateForSamples(withStart: anchorDate, end: endDate, options: .strictStartDate)

        return try await withCheckedThrowingContinuation { continuation in
            let query = HKStatisticsCollectionQuery(
                quantityType: quantityType,
                quantitySamplePredicate: predicate,
                options: options,
                anchorDate: anchorDate,
                intervalComponents: DateComponents(day: 1)
            )
            query.initialResultsHandler = { _, collection, error in
                if let error = error as NSError?, error.code == HKError.Code.errorDatabaseInaccessible.rawValue {
                    continuation.resume(throwing: HealthKitAccessError.databaseLocked)
                    return
                }
                guard let collection else {
                    continuation.resume(returning: [])
                    return
                }
                var out: [DailyMetricPayload] = []
                let fmt = Self.ymdFormatter()
                collection.enumerateStatistics(from: anchorDate, to: endDate) { stats, _ in
                    let sumVal = stats.sumQuantity()?.doubleValue(for: spec.unit).scaled(spec.scale)
                    let avgVal = stats.averageQuantity()?.doubleValue(for: spec.unit).scaled(spec.scale)
                    let minVal = stats.minimumQuantity()?.doubleValue(for: spec.unit).scaled(spec.scale)
                    let maxVal = stats.maximumQuantity()?.doubleValue(for: spec.unit).scaled(spec.scale)
                    let latestVal = stats.mostRecentQuantity()?.doubleValue(for: spec.unit).scaled(spec.scale)
                    guard sumVal != nil || avgVal != nil || latestVal != nil else { return }
                    out.append(DailyMetricPayload(
                        date: fmt.string(from: stats.startDate),
                        metric: spec.key,
                        category: spec.category.rawValue,
                        unit: spec.unitLabel,
                        sum: sumVal?.rounded(2),
                        avg: avgVal?.rounded(2),
                        min: minVal?.rounded(2),
                        max: maxVal?.rounded(2),
                        latest: (latestVal ?? avgVal ?? sumVal)?.rounded(2),
                        sampleCount: 1
                    ))
                }
                continuation.resume(returning: out)
            }
            self.store.execute(query)
        }
    }

    private func queryHourlyStatistics(
        spec: QuantityMetricSpec,
        startDate: Date,
        endDate: Date
    ) async throws -> [HourlyMetricPayload] {
        guard let quantityType = HKQuantityType.quantityType(forIdentifier: spec.identifier) else {
            return []
        }
        let calendar = Calendar.current
        let comps = calendar.dateComponents([.year, .month, .day, .hour], from: startDate)
        let anchorDate = calendar.date(from: comps) ?? startDate
        let options: HKStatisticsOptions = spec.isCumulative
            ? [.cumulativeSum]
            : [.discreteAverage, .discreteMin, .discreteMax]
        let predicate = HKQuery.predicateForSamples(withStart: anchorDate, end: endDate, options: .strictStartDate)

        return try await withCheckedThrowingContinuation { continuation in
            let query = HKStatisticsCollectionQuery(
                quantityType: quantityType,
                quantitySamplePredicate: predicate,
                options: options,
                anchorDate: anchorDate,
                intervalComponents: DateComponents(hour: 1)
            )
            query.initialResultsHandler = { _, collection, error in
                if let error = error as NSError?, error.code == HKError.Code.errorDatabaseInaccessible.rawValue {
                    continuation.resume(throwing: HealthKitAccessError.databaseLocked)
                    return
                }
                guard let collection else {
                    continuation.resume(returning: [])
                    return
                }
                var out: [HourlyMetricPayload] = []
                let fmt = Self.ymdFormatter()
                collection.enumerateStatistics(from: anchorDate, to: endDate) { stats, _ in
                    let sumVal = stats.sumQuantity()?.doubleValue(for: spec.unit).scaled(spec.scale)
                    let avgVal = stats.averageQuantity()?.doubleValue(for: spec.unit).scaled(spec.scale)
                    let minVal = stats.minimumQuantity()?.doubleValue(for: spec.unit).scaled(spec.scale)
                    let maxVal = stats.maximumQuantity()?.doubleValue(for: spec.unit).scaled(spec.scale)
                    guard sumVal != nil || avgVal != nil else { return }
                    out.append(HourlyMetricPayload(
                        hourStart: Int64(stats.startDate.timeIntervalSince1970 * 1000),
                        localDate: fmt.string(from: stats.startDate),
                        metric: spec.key,
                        category: spec.category.rawValue,
                        unit: spec.unitLabel,
                        sum: sumVal?.rounded(2),
                        avg: avgVal?.rounded(2),
                        min: minVal?.rounded(2),
                        max: maxVal?.rounded(2),
                        sampleCount: 1
                    ))
                }
                continuation.resume(returning: out)
            }
            self.store.execute(query)
        }
    }

    private func querySleepSessions(startDate: Date, endDate: Date) async throws -> [SleepSessionPayload] {
        guard let sleepType = HKCategoryType.categoryType(forIdentifier: .sleepAnalysis) else {
            return []
        }
        let predicate = HKQuery.predicateForSamples(withStart: startDate.addingTimeInterval(-12 * 3600), end: endDate, options: [])
        let samples: [HKCategorySample] = try await withCheckedThrowingContinuation { continuation in
            let q = HKSampleQuery(sampleType: sleepType, predicate: predicate, limit: HKObjectQueryNoLimit, sortDescriptors: nil) { _, results, error in
                if let error = error as NSError?, error.code == HKError.Code.errorDatabaseInaccessible.rawValue {
                    continuation.resume(throwing: HealthKitAccessError.databaseLocked)
                    return
                }
                continuation.resume(returning: (results as? [HKCategorySample]) ?? [])
            }
            self.store.execute(q)
        }

        let segments: [RawSleepSegment] = samples.compactMap { s in
            guard let kind = Self.mapSleepStage(s.value) else { return nil }
            return RawSleepSegment(stage: kind, start: s.startDate, end: s.endDate)
        }
        var sessions = SleepStageMerger.mergeOvernightSessions(segments: segments)

        // 为每晚睡眠补充夜间心率与 HRV
        for i in sessions.indices {
            let s = sessions[i]
            let sStart = Date(timeIntervalSince1970: Double(s.startAt) / 1000.0)
            let sEnd = Date(timeIntervalSince1970: Double(s.endAt) / 1000.0)
            let hr = await queryWindowStats(identifier: .heartRate, unit: HKUnit.count().unitDivided(by: .minute()), start: sStart, end: sEnd)
            let hrv = await queryWindowStats(identifier: .heartRateVariabilitySDNN, unit: .secondUnit(with: .milli), start: sStart, end: sEnd)
            let wrist = await queryWindowStats(identifier: .appleSleepingWristTemperature, unit: .degreeCelsius(), start: sStart, end: sEnd)
            sessions[i] = SleepSessionPayload(
                id: s.id,
                date: s.date,
                isPrimary: s.isPrimary,
                startAt: s.startAt,
                endAt: s.endAt,
                inBedSec: s.inBedSec,
                asleepSec: s.asleepSec,
                deepSec: s.deepSec,
                remSec: s.remSec,
                coreSec: s.coreSec,
                awakeSec: s.awakeSec,
                efficiency: s.efficiency,
                avgHr: hr.avg?.rounded(0),
                minHr: hr.min?.rounded(0),
                avgHrv: hrv.avg?.rounded(0),
                wristTempDelta: wrist.avg?.rounded(2),
                respiratoryRate: s.respiratoryRate,
                breathingDisturbances: s.breathingDisturbances,
                stages: s.stages
            )
        }
        return sessions
    }

    private func queryWindowStats(
        identifier: HKQuantityTypeIdentifier,
        unit: HKUnit,
        start: Date,
        end: Date
    ) async -> (avg: Double?, min: Double?, max: Double?) {
        guard let qt = HKQuantityType.quantityType(forIdentifier: identifier) else {
            return (nil, nil, nil)
        }
        let predicate = HKQuery.predicateForSamples(withStart: start, end: end, options: .strictStartDate)
        return await withCheckedContinuation { continuation in
            let q = HKStatisticsQuery(quantityType: qt, quantitySamplePredicate: predicate, options: [.discreteAverage, .discreteMin, .discreteMax]) { _, stats, _ in
                continuation.resume(returning: (
                    stats?.averageQuantity()?.doubleValue(for: unit),
                    stats?.minimumQuantity()?.doubleValue(for: unit),
                    stats?.maximumQuantity()?.doubleValue(for: unit)
                ))
            }
            self.store.execute(q)
        }
    }

    private func buildWorkoutPayload(_ workout: HKWorkout) async throws -> WorkoutPayload {
        let bpm = HKUnit.count().unitDivided(by: .minute())
        let hr = await queryWindowStats(identifier: .heartRate, unit: bpm, start: workout.startDate, end: workout.endDate)
        let hrZones = await queryWorkoutHrZones(start: workout.startDate, end: workout.endDate)
        let energyKcal = workout.statistics(for: HKQuantityType(.activeEnergyBurned))?
            .sumQuantity()?.doubleValue(for: .kilocalorie())
        let distM = workout.totalDistance?.doubleValue(for: .meter())
        let paceSecPerKm: Double? = (distM ?? 0) > 100 ? (workout.duration / ((distM ?? 1) / 1000.0)) : nil
        let (typeKey, label) = Self.mapWorkoutActivity(workout.workoutActivityType)

        return WorkoutPayload(
            id: workout.uuid.uuidString.lowercased(),
            activityType: typeKey,
            activityLabel: label,
            startAt: Int64(workout.startDate.timeIntervalSince1970 * 1000),
            endAt: Int64(workout.endDate.timeIntervalSince1970 * 1000),
            localDate: Self.ymdFormatter().string(from: workout.startDate),
            durationSec: workout.duration.rounded(),
            activeEnergyKcal: energyKcal?.rounded(1),
            totalDistanceM: distM?.rounded(1),
            elevationAscendedM: nil,
            avgHr: hr.avg?.rounded(0),
            maxHr: hr.max?.rounded(0),
            avgPaceSecPerKm: paceSecPerKm?.rounded(0),
            avgPowerW: nil,
            hrZones: hrZones
        )
    }

    private func queryWorkoutHrZones(start: Date, end: Date) async -> [Double] {
        guard let hrType = HKQuantityType.quantityType(forIdentifier: .heartRate) else {
            return [0, 0, 0, 0, 0]
        }
        let predicate = HKQuery.predicateForSamples(withStart: start, end: end, options: .strictStartDate)
        let samples: [HKQuantitySample] = await withCheckedContinuation { continuation in
            let q = HKSampleQuery(sampleType: hrType, predicate: predicate, limit: 2000, sortDescriptors: nil) { _, res, _ in
                continuation.resume(returning: (res as? [HKQuantitySample]) ?? [])
            }
            self.store.execute(q)
        }
        guard !samples.isEmpty else { return [0, 0, 0, 0, 0] }
        let bpm = HKUnit.count().unitDivided(by: .minute())
        var buckets = [0, 0, 0, 0, 0]
        for s in samples {
            let v = s.quantity.doubleValue(for: bpm)
            if v < 115 { buckets[0] += 1 }
            else if v < 135 { buckets[1] += 1 }
            else if v < 155 { buckets[2] += 1 }
            else if v < 172 { buckets[3] += 1 }
            else { buckets[4] += 1 }
        }
        let total = Double(samples.count)
        return buckets.map { (Double($0) / total * 100.0).rounded() }
    }

    private func collectDiscreteSamples(
        categories: Set<HealthCategory>,
        startDate: Date,
        endDate: Date,
        stateStore: SyncStateStore,
        useAnchors: Bool
    ) async throws -> (samples: [HealthSamplePayload], deletedIds: [String], anchors: [String: HKQueryAnchor]) {
        var samples: [HealthSamplePayload] = []
        var deletedIds: [String] = []
        var anchors: [String: HKQueryAnchor] = [:]
        let fmt = Self.ymdFormatter()

        // 血压 Correlation
        if categories.contains(.vitals), let bpType = HKCorrelationType.correlationType(forIdentifier: .bloodPressure) {
            let key = "corr_bp"
            let anchor = useAnchors ? stateStore.loadAnchor(for: key) : nil
            let (added, deleted, next) = try await queryAnchored(
                sampleType: bpType,
                anchor: anchor,
                startDate: anchor == nil ? startDate : nil,
                endDate: anchor == nil ? endDate : nil
            )
            deletedIds.append(contentsOf: deleted)
            if let next { anchors[key] = next }
            let sysType = HKQuantityType(.bloodPressureSystolic)
            let diaType = HKQuantityType(.bloodPressureDiastolic)
            for case let corr as HKCorrelation in added {
                let sys = (corr.objects(for: sysType).first as? HKQuantitySample)?.quantity.doubleValue(for: .millimeterOfMercury())
                let dia = (corr.objects(for: diaType).first as? HKQuantitySample)?.quantity.doubleValue(for: .millimeterOfMercury())
                samples.append(HealthSamplePayload(
                    id: corr.uuid.uuidString.lowercased(),
                    category: HealthCategory.vitals.rawValue,
                    type: "blood_pressure",
                    startAt: Int64(corr.startDate.timeIntervalSince1970 * 1000),
                    endAt: Int64(corr.endDate.timeIntervalSince1970 * 1000),
                    localDate: fmt.string(from: corr.startDate),
                    valueNum: sys?.rounded(0),
                    valueNum2: dia?.rounded(0),
                    valueText: nil,
                    unit: "mmHg",
                    sourceName: corr.sourceRevision.source.name
                ))
            }
        }

        // 类别型离散样本（正念、症状、生理周期、心律事件）
        var catQueries: [(HealthCategory, String, HKCategoryTypeIdentifier)] = []
        if categories.contains(.heart) {
            catQueries.append((.heart, "high_heart_rate_event", .highHeartRateEvent))
            catQueries.append((.heart, "low_heart_rate_event", .lowHeartRateEvent))
            catQueries.append((.heart, "irregular_heart_rhythm_event", .irregularHeartRhythmEvent))
        }
        if categories.contains(.mindfulness) {
            catQueries.append((.mindfulness, "mindful_session", .mindfulSession))
            catQueries.append((.mindfulness, "symptom_fatigue", .fatigue))
            catQueries.append((.mindfulness, "symptom_headache", .headache))
            catQueries.append((.mindfulness, "symptom_fever", .fever))
            catQueries.append((.mindfulness, "symptom_coughing", .coughing))
            catQueries.append((.mindfulness, "symptom_sore_throat", .soreThroat))
            catQueries.append((.mindfulness, "symptom_nausea", .nausea))
            catQueries.append((.mindfulness, "symptom_shortness_of_breath", .shortnessOfBreath))
        }
        if categories.contains(.cycle) {
            catQueries.append((.cycle, "menstrual_flow", .menstrualFlow))
            catQueries.append((.cycle, "intermenstrual_bleeding", .intermenstrualBleeding))
            catQueries.append((.cycle, "ovulation_test_result", .ovulationTestResult))
            catQueries.append((.cycle, "cervical_mucus_quality", .cervicalMucusQuality))
        }

        for (cat, typeName, identifier) in catQueries {
            guard let ct = HKCategoryType.categoryType(forIdentifier: identifier) else { continue }
            let key = "cat_\(typeName)"
            let anchor = useAnchors ? stateStore.loadAnchor(for: key) : nil
            let (added, deleted, next) = try await queryAnchored(
                sampleType: ct,
                anchor: anchor,
                startDate: anchor == nil ? startDate : nil,
                endDate: anchor == nil ? endDate : nil
            )
            deletedIds.append(contentsOf: deleted)
            if let next { anchors[key] = next }
            for case let s as HKCategorySample in added {
                let durMin = s.endDate.timeIntervalSince(s.startDate) / 60.0
                samples.append(HealthSamplePayload(
                    id: s.uuid.uuidString.lowercased(),
                    category: cat.rawValue,
                    type: typeName,
                    startAt: Int64(s.startDate.timeIntervalSince1970 * 1000),
                    endAt: Int64(s.endDate.timeIntervalSince1970 * 1000),
                    localDate: fmt.string(from: s.startDate),
                    valueNum: typeName == "mindful_session" ? durMin.rounded(1) : Double(s.value),
                    valueNum2: nil,
                    valueText: "\(s.value)",
                    unit: typeName == "mindful_session" ? "min" : "",
                    sourceName: s.sourceRevision.source.name
                ))
            }
        }

        // iOS 18+ 心情状态（HKStateOfMind）
        if #available(iOS 18.0, *), categories.contains(.mindfulness) {
            let key = "state_of_mind"
            let anchor = useAnchors ? stateStore.loadAnchor(for: key) : nil
            let (added, deleted, next) = try await queryAnchored(
                sampleType: HKObjectType.stateOfMindType(),
                anchor: anchor,
                startDate: anchor == nil ? startDate : nil,
                endDate: anchor == nil ? endDate : nil
            )
            deletedIds.append(contentsOf: deleted)
            if let next { anchors[key] = next }
            for case let som as HKStateOfMind in added {
                samples.append(HealthSamplePayload(
                    id: som.uuid.uuidString.lowercased(),
                    category: HealthCategory.mindfulness.rawValue,
                    type: "state_of_mind",
                    startAt: Int64(som.startDate.timeIntervalSince1970 * 1000),
                    endAt: Int64(som.endDate.timeIntervalSince1970 * 1000),
                    localDate: fmt.string(from: som.startDate),
                    valueNum: som.valence.rounded(2),
                    valueNum2: nil,
                    valueText: som.kind == .dailyMood ? "daily_mood" : "momentary_emotion",
                    unit: "valence",
                    sourceName: som.sourceRevision.source.name
                ))
            }
        }

        return (samples, deletedIds, anchors)
    }

    private func queryMindfulDailyMinutes(startDate: Date, endDate: Date) async throws -> [DailyMetricPayload] {
        guard let mindfulType = HKCategoryType.categoryType(forIdentifier: .mindfulSession) else { return [] }
        let (added, _, _) = try await queryAnchored(
            sampleType: mindfulType,
            anchor: nil,
            startDate: startDate,
            endDate: endDate
        )
        let fmt = Self.ymdFormatter()
        var totals: [String: (mins: Double, count: Int)] = [:]
        for case let s as HKCategorySample in added {
            let day = fmt.string(from: s.startDate)
            let durMin = max(0, s.endDate.timeIntervalSince(s.startDate) / 60.0)
            let cur = totals[day] ?? (0, 0)
            totals[day] = (cur.mins + durMin, cur.count + 1)
        }
        return totals.map { date, entry in
            DailyMetricPayload(
                date: date,
                metric: "mindful_minutes",
                category: HealthCategory.mindfulness.rawValue,
                unit: "min",
                sum: entry.mins.rounded(1),
                avg: nil,
                min: nil,
                max: nil,
                latest: entry.mins.rounded(1),
                sampleCount: entry.count
            )
        }
    }

    private func queryAnchored(
        sampleType: HKSampleType,
        anchor: HKQueryAnchor?,
        startDate: Date?,
        endDate: Date?
    ) async throws -> (added: [HKSample], deleted: [String], newAnchor: HKQueryAnchor?) {
        let predicate: NSPredicate? = (startDate != nil || endDate != nil)
            ? HKQuery.predicateForSamples(withStart: startDate, end: endDate, options: [])
            : nil

        return try await withCheckedThrowingContinuation { continuation in
            let query = HKAnchoredObjectQuery(
                type: sampleType,
                predicate: predicate,
                anchor: anchor,
                limit: HKObjectQueryNoLimit
            ) { _, added, deleted, nextAnchor, error in
                if let error = error as NSError?, error.code == HKError.Code.errorDatabaseInaccessible.rawValue {
                    continuation.resume(throwing: HealthKitAccessError.databaseLocked)
                    return
                }
                let deletedUUIDs = (deleted ?? []).map { $0.uuid.uuidString.lowercased() }
                continuation.resume(returning: (added ?? [], deletedUUIDs, nextAnchor))
            }
            self.store.execute(query)
        }
    }

    private static func mapSleepStage(_ value: Int) -> SleepStageKind? {
        guard let stage = HKCategoryValueSleepAnalysis(rawValue: value) else { return nil }
        switch stage {
        case .inBed: return .inBed
        case .awake: return .awake
        case .asleepCore: return .core
        case .asleepDeep: return .deep
        case .asleepREM: return .rem
        case .asleepUnspecified: return .asleepUnspecified
        @unknown default: return nil
        }
    }

    private static func mapWorkoutActivity(_ type: HKWorkoutActivityType) -> (String, String) {
        switch type {
        case .running: return ("running", "户外跑步")
        case .walking: return ("walking", "步行")
        case .cycling: return ("cycling", "骑行")
        case .traditionalStrengthTraining: return ("traditional_strength_training", "力量训练")
        case .functionalStrengthTraining: return ("functional_strength_training", "功能性力量训练")
        case .swimming: return ("swimming", "游泳")
        case .highIntensityIntervalTraining: return ("hiit", "高强度间歇训练")
        case .yoga: return ("yoga", "瑜伽")
        case .hiking: return ("hiking", "徒步")
        case .rowing: return ("rowing", "划船")
        case .badminton: return ("badminton", "羽毛球")
        case .basketball: return ("basketball", "篮球")
        case .tennis: return ("tennis", "网球")
        default: return ("other", "其他运动")
        }
    }

    static func ymdFormatter() -> DateFormatter {
        let fmt = DateFormatter()
        fmt.calendar = Calendar.current
        fmt.timeZone = TimeZone.current
        fmt.dateFormat = "yyyy-MM-dd"
        return fmt
    }
}

private extension Double {
    func scaled(_ factor: Double) -> Double {
        self * factor
    }

    func rounded(_ places: Int) -> Double {
        let p = pow(10.0, Double(places))
        return (self * p).rounded() / p
    }
}
