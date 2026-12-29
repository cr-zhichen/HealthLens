import CoreLocation
import CryptoKit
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
        shareTypes: Set<HKSampleType> = [],
        promptPerObject: Bool = false
    ) async throws {
        let readTypes = HealthKitCatalog.readTypes(for: categories)
        guard !readTypes.isEmpty || !shareTypes.isEmpty else { return }
        guard isAvailable else { throw HealthKitAccessError.unavailable }
        let standardTypes = readTypes.filter { !$0.requiresPerObjectAuthorization() }
        let perObjectTypes = readTypes.filter { $0.requiresPerObjectAuthorization() }
        if !standardTypes.isEmpty || !shareTypes.isEmpty {
            try await store.requestAuthorization(toShare: shareTypes, read: standardTypes)
        }
        if promptPerObject {
            for objType in perObjectTypes {
                try? await store.requestPerObjectReadAuthorization(for: objType, predicate: nil)
            }
        }
    }

    /// 显式拉起苹果逐项药物授权选择器，仅在用户开启用药分类或点击「选择允许同步的药物」时调用。
    func requestMedicationObjectAuthorization() async throws {
        guard isAvailable else { throw HealthKitAccessError.unavailable }
        if #available(iOS 26.0, *) {
            try await store.requestPerObjectReadAuthorization(
                for: HKObjectType.userAnnotatedMedicationType(),
                predicate: nil
            )
        }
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
        if categories.contains(.medications) {
            if #available(iOS 26.0, *) {
                desiredTypes.append(HKObjectType.medicationDoseEventType())
            }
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

        let sampleTypes = HealthKitCatalog.queryableSampleTypes(for: categories)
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

    /// 采集指定时间窗口内的汇总指标、睡眠、运动与离散样本；支持增量 Anchor、本地聚合指纹过滤、删除同步及第三方穿戴来源归属与直传补充合并。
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
        filterUnchangedAggregates: Bool = false,
        wearableSupplements: [WearableSyncOutput] = []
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
        var workoutDetails: [String: WorkoutDetailPayload] = [:]
        var samples: [HealthSamplePayload] = []
        var medications: [MedicationPayload] = []
        var medicationLogs: [MedicationLogPayload] = []
        var deletedIds: [String] = []
        var pendingAnchors: [String: HKQueryAnchor] = [:]

        // 1. HKStatisticsCollectionQuery 日汇总（HealthKit 自动跨 iPhone + Apple Watch 合并去重）
        let specs = HealthKitCatalog.quantitySpecs(for: categories)
        for spec in specs {
            let daily = try await queryDailyStatistics(
                spec: spec,
                startDate: startDate,
                endDate: endDate
            )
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

        // 3. 运动记录（Anchored Query 支持增量新增、删除 tombstone 及近 90 天运动分段/路线详情）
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
            let detailCutoff = Date().addingTimeInterval(-90 * 86_400)
            let includeRoutes = stateStore.syncWorkoutRoutes
            for obj in added {
                if let workout = obj as? HKWorkout {
                    let shouldCollectDetail = includeRecentHourly && workout.startDate >= detailCutoff
                    let (payload, detail) = try await buildWorkoutPayload(
                        workout,
                        collectDetail: shouldCollectDetail,
                        includeRoute: includeRoutes
                    )
                    workouts.append(payload)
                    if let detail {
                        workoutDetails[payload.id] = detail
                    }
                }
            }
        }

        // 4. 低频离散记录（血压、心电图、听力图、正念、症状、生理周期、iOS 18 心情状态与心理量表）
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

        // 5. 用药与补剂（iOS 26+ 原生 Medications API）
        if categories.contains(.medications) {
            if #available(iOS 26.0, *) {
                let medResult = try await collectMedications(
                    startDate: startDate,
                    endDate: endDate,
                    stateStore: stateStore,
                    useAnchors: useAnchors
                )
                medications.append(contentsOf: medResult.medications)
                medicationLogs.append(contentsOf: medResult.logs)
                deletedIds.append(contentsOf: medResult.deletedIds)
                if let nextAnchor = medResult.nextAnchor {
                    pendingAnchors["med_doses"] = nextAnchor
                }
            }
        }

        // 正念日汇总分钟数（按完整时间窗口统计，避免增量锚点覆盖同日已有记录）
        if categories.contains(.mindfulness) {
            let mindfulDaily = try await queryMindfulDailyMinutes(startDate: startDate, endDate: endDate)
            dailyMetrics.append(contentsOf: mindfulDaily)
        }

        // 6. 合并第三方穿戴直传补充数据（Path B：苹果禁写/私有指标，永不覆盖原生 Apple Watch 已有读数）
        if !wearableSupplements.isEmpty {
            let merged = Self.mergeWearableSupplements(
                dailyMetrics: dailyMetrics,
                sleepSessions: sleepSessions,
                samples: samples,
                supplements: wearableSupplements
            )
            dailyMetrics = merged.dailyMetrics
            sleepSessions = merged.sleepSessions
            samples = merged.samples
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
            medications: medications,
            medicationLogs: medicationLogs,
            deletedIds: Array(Set(deletedIds)),
            reconcileDates: reconcileDates,
            workoutDetails: workoutDetails.isEmpty ? nil : workoutDetails,
            backfillProgress: backfillProgress,
            backfillDone: backfillDone
        )
        return CollectedHealthBatch(
            batch: batch,
            pendingAnchors: pendingAnchors,
            pendingFingerprints: filtered.updatedFingerprints
        )
    }

    static func thirdPartyOrigin(from sample: HKSample) -> (provider: String, sourceName: String)? {
        guard let provider = sample.metadata?[WearableMetadataKey.providerId] as? String,
              !provider.isEmpty else {
            return nil
        }
        let name = (sample.metadata?[WearableMetadataKey.providerName] as? String)
            .flatMap { $0.isEmpty ? nil : $0 } ?? provider
        return (provider, name)
    }

    /// 合并第三方穿戴 Path B 直传补充数据：原生 Apple Watch / Apple Health 已有值优先，绝不覆盖。
    static func mergeWearableSupplements(
        dailyMetrics: [DailyMetricPayload],
        sleepSessions: [SleepSessionPayload],
        samples: [HealthSamplePayload],
        supplements: [WearableSyncOutput]
    ) -> (
        dailyMetrics: [DailyMetricPayload],
        sleepSessions: [SleepSessionPayload],
        samples: [HealthSamplePayload]
    ) {
        var mergedDaily = dailyMetrics
        var existingDailyKeys = Set(dailyMetrics.map { "\($0.date)::\($0.metric)" })

        var sleepSuppByDate: [String: WearableSleepSupplement] = [:]
        var mergedSamples = samples
        var existingSampleIds = Set(samples.map(\.id))

        for supp in supplements {
            for metric in supp.supplementDailyMetrics {
                let key = "\(metric.date)::\(metric.metric)"
                if !existingDailyKeys.contains(key) {
                    existingDailyKeys.insert(key)
                    mergedDaily.append(metric)
                }
            }
            for (date, s) in supp.supplementSleepFields {
                if let prev = sleepSuppByDate[date] {
                    sleepSuppByDate[date] = WearableSleepSupplement(
                        date: date,
                        wristTempDelta: prev.wristTempDelta ?? s.wristTempDelta,
                        breathingDisturbances: prev.breathingDisturbances ?? s.breathingDisturbances,
                        avgHrv: prev.avgHrv ?? s.avgHrv,
                        provider: prev.provider,
                        sourceName: prev.sourceName
                    )
                } else {
                    sleepSuppByDate[date] = s
                }
            }
            for sample in supp.supplementSamples {
                if !existingSampleIds.contains(sample.id) {
                    existingSampleIds.insert(sample.id)
                    mergedSamples.append(sample)
                }
            }
        }

        var mergedSleeps = sleepSessions
        for i in mergedSleeps.indices {
            let s = mergedSleeps[i]
            guard s.isPrimary, let supp = sleepSuppByDate[s.date] else { continue }
            var nextTemp = s.wristTempDelta
            var nextBreathing = s.breathingDisturbances
            var nextHrv = s.avgHrv
            var suppSources = s.supplementSources ?? [:]
            var touched = false

            if nextTemp == nil, let suppTemp = supp.wristTempDelta {
                nextTemp = suppTemp
                suppSources["wristTempDelta"] = SupplementSourcePayload(
                    provider: supp.provider,
                    sourceName: supp.sourceName
                )
                touched = true
            }
            if nextBreathing == nil, let suppBreathing = supp.breathingDisturbances {
                nextBreathing = suppBreathing
                suppSources["breathingDisturbances"] = SupplementSourcePayload(
                    provider: supp.provider,
                    sourceName: supp.sourceName
                )
                touched = true
            }
            if nextHrv == nil, let suppHrv = supp.avgHrv {
                nextHrv = suppHrv
                suppSources["avgHrv"] = SupplementSourcePayload(
                    provider: supp.provider,
                    sourceName: supp.sourceName
                )
                touched = true
            }
            if touched {
                mergedSleeps[i] = SleepSessionPayload(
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
                    avgHr: s.avgHr,
                    minHr: s.minHr,
                    avgHrv: nextHrv,
                    wristTempDelta: nextTemp,
                    respiratoryRate: s.respiratoryRate,
                    breathingDisturbances: nextBreathing,
                    stages: s.stages,
                    sourceProvider: s.sourceProvider,
                    sourceName: s.sourceName,
                    supplementSources: suppSources
                )
            }
        }

        return (mergedDaily, mergedSleeps, mergedSamples)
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
            ? [.cumulativeSum, .separateBySource]
            : [.discreteAverage, .discreteMin, .discreteMax, .mostRecent, .separateBySource]
        let ownBundleId = Bundle.main.bundleIdentifier
        let predicate = HKQuery.predicateForSamples(withStart: anchorDate, end: endDate, options: .strictStartDate)

        struct RawDayStat {
            let startDate: Date
            let endDate: Date
            let dateKey: String
            let sum: Double?
            let avg: Double?
            let min: Double?
            let max: Double?
            let latest: Double?
            let bridgedOwnSources: [HKSource]?
        }

        let rawDays: [RawDayStat] = try await withCheckedThrowingContinuation { continuation in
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
                var out: [RawDayStat] = []
                let fmt = Self.ymdFormatter()
                collection.enumerateStatistics(from: anchorDate, to: endDate) { stats, _ in
                    var sumVal = stats.sumQuantity()?.doubleValue(for: spec.unit).scaled(spec.scale)
                    var avgVal = stats.averageQuantity()?.doubleValue(for: spec.unit).scaled(spec.scale)
                    var minVal = stats.minimumQuantity()?.doubleValue(for: spec.unit).scaled(spec.scale)
                    var maxVal = stats.maximumQuantity()?.doubleValue(for: spec.unit).scaled(spec.scale)
                    var latestVal = stats.mostRecentQuantity()?.doubleValue(for: spec.unit).scaled(spec.scale)

                    // hrv_sdnn 严格排除本 App 桥接写入的第三方 RMSSD 样本（即使开启了可选写入系统「健康」开关），避免与原生 SDNN 混算
                    if spec.key == "hrv_sdnn", let ownBundleId, let sources = stats.sources, !sources.isEmpty {
                        let ownSources = sources.filter { $0.bundleIdentifier == ownBundleId }
                        if !ownSources.isEmpty {
                            let nativeSources = sources.filter { $0.bundleIdentifier != ownBundleId }
                            guard !nativeSources.isEmpty else { return }
                            let avgs = nativeSources.compactMap { stats.averageQuantity(for: $0)?.doubleValue(for: spec.unit).scaled(spec.scale) }
                            let mins = nativeSources.compactMap { stats.minimumQuantity(for: $0)?.doubleValue(for: spec.unit).scaled(spec.scale) }
                            let maxs = nativeSources.compactMap { stats.maximumQuantity(for: $0)?.doubleValue(for: spec.unit).scaled(spec.scale) }
                            let latests = nativeSources.compactMap { stats.mostRecentQuantity(for: $0)?.doubleValue(for: spec.unit).scaled(spec.scale) }
                            avgVal = avgs.isEmpty ? nil : (avgs.reduce(0, +) / Double(avgs.count))
                            minVal = mins.min()
                            maxVal = maxs.max()
                            latestVal = latests.last ?? avgVal
                            sumVal = nil
                        }
                    }

                    guard sumVal != nil || avgVal != nil || latestVal != nil else { return }

                    var bridgedOwn: [HKSource]?
                    if spec.key != "hrv_sdnn", let ownBundleId, let sources = stats.sources, !sources.isEmpty {
                        let ownSources = sources.filter { $0.bundleIdentifier == ownBundleId }
                        let hasOtherSource = sources.contains { $0.bundleIdentifier != ownBundleId }
                        if !ownSources.isEmpty {
                            if !hasOtherSource {
                                bridgedOwn = ownSources
                            } else if spec.isCumulative, let totalSum = sumVal, totalSum > 0 {
                                let ownSum = ownSources.reduce(0.0) { acc, src in
                                    acc + (stats.sumQuantity(for: src)?.doubleValue(for: spec.unit).scaled(spec.scale) ?? 0.0)
                                }
                                if ownSum / totalSum >= 0.5 {
                                    bridgedOwn = ownSources
                                }
                            }
                        }
                    }

                    out.append(RawDayStat(
                        startDate: stats.startDate,
                        endDate: stats.endDate,
                        dateKey: fmt.string(from: stats.startDate),
                        sum: sumVal?.rounded(2),
                        avg: avgVal?.rounded(2),
                        min: minVal?.rounded(2),
                        max: maxVal?.rounded(2),
                        latest: (latestVal ?? avgVal ?? sumVal)?.rounded(2),
                        bridgedOwnSources: bridgedOwn
                    ))
                }
                continuation.resume(returning: out)
            }
            self.store.execute(query)
        }

        // 仅对含本 App 桥接样本的日期，从真实样本元数据读取 HLThirdPartyProviderId/Name（支持多品牌及过期/断开后持久归属）
        var payloads: [DailyMetricPayload] = []
        payloads.reserveCapacity(rawDays.count)
        for day in rawDays {
            let origin: (provider: String, sourceName: String)?
            if let ownSources = day.bridgedOwnSources {
                origin = await queryThirdPartyOrigin(
                    for: quantityType,
                    sources: Set(ownSources),
                    start: day.startDate,
                    end: day.endDate
                )
            } else {
                origin = nil
            }
            payloads.append(DailyMetricPayload(
                date: day.dateKey,
                metric: spec.key,
                category: spec.category.rawValue,
                unit: spec.unitLabel,
                sum: day.sum,
                avg: day.avg,
                min: day.min,
                max: day.max,
                latest: day.latest,
                sampleCount: 1,
                sourceProvider: origin?.provider,
                sourceName: origin?.sourceName
            ))
        }
        return payloads
    }

    private func queryThirdPartyOrigin(
        for sampleType: HKSampleType,
        sources: Set<HKSource>,
        start: Date,
        end: Date
    ) async -> (provider: String, sourceName: String)? {
        let timePred = HKQuery.predicateForSamples(withStart: start, end: end, options: [])
        let srcPred = HKQuery.predicateForObjects(from: sources)
        let pred = NSCompoundPredicate(andPredicateWithSubpredicates: [timePred, srcPred])
        let sort = NSSortDescriptor(key: HKSampleSortIdentifierStartDate, ascending: false)
        return await withCheckedContinuation { continuation in
            let q = HKSampleQuery(
                sampleType: sampleType,
                predicate: pred,
                limit: 1,
                sortDescriptors: [sort]
            ) { _, results, _ in
                guard let sample = results?.first else {
                    continuation.resume(returning: nil)
                    return
                }
                continuation.resume(returning: Self.thirdPartyOrigin(from: sample))
            }
            self.store.execute(q)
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
            let origin = Self.thirdPartyOrigin(from: s)
            return RawSleepSegment(
                stage: kind,
                start: s.startDate,
                end: s.endDate,
                sourceProvider: origin?.provider,
                sourceName: origin?.sourceName
            )
        }
        var sessions = SleepStageMerger.mergeOvernightSessions(segments: segments)

        // 为每晚睡眠补充夜间心率、HRV、手腕温度与呼吸指标
        let perMin = HKUnit.count().unitDivided(by: .minute())
        for i in sessions.indices {
            let s = sessions[i]
            let sStart = Date(timeIntervalSince1970: Double(s.startAt) / 1000.0)
            let sEnd = Date(timeIntervalSince1970: Double(s.endAt) / 1000.0)
            let hr = await queryWindowStats(identifier: .heartRate, unit: perMin, start: sStart, end: sEnd)
            let hrv = await queryWindowStats(
                identifier: .heartRateVariabilitySDNN,
                unit: .secondUnit(with: .milli),
                start: sStart,
                end: sEnd,
                excludeOwnAppSource: true
            )
            let wrist = await queryWindowStats(identifier: .appleSleepingWristTemperature, unit: .degreeCelsius(), start: sStart, end: sEnd)
            let resp = await queryWindowStats(identifier: .respiratoryRate, unit: perMin, start: sStart, end: sEnd)
            var disturbances: Double? = s.breathingDisturbances
            if #available(iOS 18.0, *) {
                let bd = await queryWindowStats(identifier: .appleSleepingBreathingDisturbances, unit: .count(), start: sStart, end: sEnd)
                if let val = bd.avg { disturbances = val.rounded(1) }
            }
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
                respiratoryRate: resp.avg?.rounded(1),
                breathingDisturbances: disturbances,
                stages: s.stages,
                sourceProvider: s.sourceProvider,
                sourceName: s.sourceName,
                supplementSources: s.supplementSources
            )
        }
        return sessions
    }

    private func queryWindowStats(
        identifier: HKQuantityTypeIdentifier,
        unit: HKUnit,
        start: Date,
        end: Date,
        excludeOwnAppSource: Bool = false
    ) async -> (avg: Double?, min: Double?, max: Double?) {
        guard let qt = HKQuantityType.quantityType(forIdentifier: identifier) else {
            return (nil, nil, nil)
        }
        let predicate = HKQuery.predicateForSamples(withStart: start, end: end, options: .strictStartDate)
        let ownBundleId = Bundle.main.bundleIdentifier
        let opts: HKStatisticsOptions = excludeOwnAppSource
            ? [.discreteAverage, .discreteMin, .discreteMax, .separateBySource]
            : [.discreteAverage, .discreteMin, .discreteMax]
        return await withCheckedContinuation { continuation in
            let q = HKStatisticsQuery(quantityType: qt, quantitySamplePredicate: predicate, options: opts) { _, stats, _ in
                if excludeOwnAppSource, let ownBundleId, let sources = stats?.sources, !sources.isEmpty {
                    let nativeSources = sources.filter { $0.bundleIdentifier != ownBundleId }
                    guard !nativeSources.isEmpty else {
                        continuation.resume(returning: (nil, nil, nil))
                        return
                    }
                    let avgs = nativeSources.compactMap { stats?.averageQuantity(for: $0)?.doubleValue(for: unit) }
                    let mins = nativeSources.compactMap { stats?.minimumQuantity(for: $0)?.doubleValue(for: unit) }
                    let maxs = nativeSources.compactMap { stats?.maximumQuantity(for: $0)?.doubleValue(for: unit) }
                    let avg = avgs.isEmpty ? nil : (avgs.reduce(0, +) / Double(avgs.count))
                    continuation.resume(returning: (avg, mins.min(), maxs.max()))
                    return
                }
                continuation.resume(returning: (
                    stats?.averageQuantity()?.doubleValue(for: unit),
                    stats?.minimumQuantity()?.doubleValue(for: unit),
                    stats?.maximumQuantity()?.doubleValue(for: unit)
                ))
            }
            self.store.execute(q)
        }
    }

    private func buildWorkoutPayload(
        _ workout: HKWorkout,
        collectDetail: Bool,
        includeRoute: Bool
    ) async throws -> (WorkoutPayload, WorkoutDetailPayload?) {
        let bpm = HKUnit.count().unitDivided(by: .minute())
        let hr = await queryWindowStats(identifier: .heartRate, unit: bpm, start: workout.startDate, end: workout.endDate)
        let hrSamples = await queryWorkoutHeartRateSamples(start: workout.startDate, end: workout.endDate)
        let hrZones = Self.computeHrZones(from: hrSamples)
        let energyKcal = workout.statistics(for: HKQuantityType(.activeEnergyBurned))?
            .sumQuantity()?.doubleValue(for: .kilocalorie())
        let distM = workout.totalDistance?.doubleValue(for: .meter())
        let paceSecPerKm: Double? = (distM ?? 0) > 100 ? (workout.duration / ((distM ?? 1) / 1000.0)) : nil
        let (typeKey, label) = Self.mapWorkoutActivity(workout.workoutActivityType)

        var metadata: [String: AnyCodableValue] = [:]
        if let isIndoor = workout.metadata?[HKMetadataKeyIndoorWorkout] as? Bool {
            metadata["isIndoor"] = .bool(isIndoor)
        }
        var elevationM: Double?
        if let eleQty = workout.metadata?[HKMetadataKeyElevationAscended] as? HKQuantity {
            elevationM = eleQty.doubleValue(for: .meter()).rounded(1)
        }
        if let tempQty = workout.metadata?[HKMetadataKeyWeatherTemperature] as? HKQuantity {
            metadata["weatherTempC"] = .number(tempQty.doubleValue(for: .degreeCelsius()).rounded(1))
        }
        if let humQty = workout.metadata?[HKMetadataKeyWeatherHumidity] as? HKQuantity {
            let rawHum = humQty.doubleValue(for: .percent())
            let pct = rawHum <= 1.0 ? rawHum * 100.0 : rawHum
            metadata["weatherHumidityPct"] = .number(pct.rounded(0))
        }

        // 跑步/骑行功率、步幅与速度
        let powerId: HKQuantityTypeIdentifier = workout.workoutActivityType == .cycling ? .cyclingPower : .runningPower
        let powerStats = await queryWindowStats(identifier: powerId, unit: .watt(), start: workout.startDate, end: workout.endDate)
        let strideStats = await queryWindowStats(identifier: .runningStrideLength, unit: .meter(), start: workout.startDate, end: workout.endDate)
        if let stride = strideStats.avg {
            metadata["avgStrideLengthM"] = .number(stride.rounded(2))
            let speedStats = await queryWindowStats(identifier: .runningSpeed, unit: HKUnit.meter().unitDivided(by: .second()), start: workout.startDate, end: workout.endDate)
            if let speed = speedStats.avg, stride > 0.2 {
                let cadence = (speed / stride * 60.0).rounded(0)
                metadata["avgCadenceSpm"] = .number(cadence)
            }
        }

        // iOS 18+ 训练吃力程度评分（优先手动打分，其次系统估算）
        if #available(iOS 18.0, *) {
            if let effort = await queryWorkoutEffortScore(for: workout) {
                metadata["effortScore"] = .number(effort.score.rounded(1))
                metadata["effortSource"] = .string(effort.source)
            }
        }

        var detailPayload: WorkoutDetailPayload?
        if collectDetail {
            let routeLocations = includeRoute ? await queryWorkoutRouteLocations(for: workout) : []
            if !routeLocations.isEmpty {
                metadata["hasRoute"] = .bool(true)
            }
            let splits = WorkoutSplitCalculator.computeKmSplits(
                locations: routeLocations,
                heartRates: hrSamples
            )
            let routePoints = WorkoutRouteDownsampler.downsample(
                locations: routeLocations,
                workoutStart: workout.startDate,
                maxPoints: 300
            )
            let hrSeries = Self.downsampleHeartRateSeries(samples: hrSamples, workoutStart: workout.startDate, maxPoints: 120)
            if !splits.isEmpty || !hrSeries.isEmpty || !routePoints.isEmpty {
                detailPayload = WorkoutDetailPayload(
                    splits: splits,
                    heartRateSeries: hrSeries,
                    routePoints: routePoints
                )
            }
        }

        let workoutOrigin = Self.thirdPartyOrigin(from: workout)
        let payload = WorkoutPayload(
            id: workout.uuid.uuidString.lowercased(),
            activityType: typeKey,
            activityLabel: label,
            startAt: Int64(workout.startDate.timeIntervalSince1970 * 1000),
            endAt: Int64(workout.endDate.timeIntervalSince1970 * 1000),
            localDate: Self.ymdFormatter().string(from: workout.startDate),
            durationSec: workout.duration.rounded(),
            activeEnergyKcal: energyKcal?.rounded(1),
            totalDistanceM: distM?.rounded(1),
            elevationAscendedM: elevationM,
            avgHr: hr.avg?.rounded(0),
            maxHr: hr.max?.rounded(0),
            avgPaceSecPerKm: paceSecPerKm?.rounded(0),
            avgPowerW: powerStats.avg?.rounded(0),
            hrZones: hrZones,
            metadata: metadata,
            sourceProvider: workoutOrigin?.provider,
            sourceName: workoutOrigin?.sourceName
        )
        return (payload, detailPayload)
    }

    @available(iOS 18.0, *)
    private func queryWorkoutEffortScore(for workout: HKWorkout) async -> (score: Double, source: String)? {
        let predicate = HKQuery.predicateForObject(with: workout.uuid)
        let store = self.store
        return await withCheckedContinuation { continuation in
            var resumed = false
            let q = HKWorkoutEffortRelationshipQuery(
                predicate: predicate,
                anchor: nil,
                options: .mostRelevant
            ) { query, relationships, _, _ in
                // HKWorkoutEffortRelationshipQuery 为长运行查询，首次回调必须立即 stop 避免泄漏
                store.stop(query)
                guard !resumed else { return }
                resumed = true
                let samples = relationships?.first?.samples?.compactMap { $0 as? HKQuantitySample } ?? []
                let manualType = HKQuantityType(.workoutEffortScore)
                let estType = HKQuantityType(.estimatedWorkoutEffortScore)
                let unit = HKUnit.appleEffortScore()
                if let manual = samples.first(where: { $0.quantityType == manualType }) {
                    continuation.resume(returning: (manual.quantity.doubleValue(for: unit), "manual"))
                } else if let est = samples.first(where: { $0.quantityType == estType }) {
                    continuation.resume(returning: (est.quantity.doubleValue(for: unit), "estimated"))
                } else {
                    continuation.resume(returning: nil)
                }
            }
            store.execute(q)
        }
    }

    private func queryWorkoutRouteLocations(for workout: HKWorkout) async -> [CLLocation] {
        let routeType = HKSeriesType.workoutRoute()
        let predicate = HKQuery.predicateForObjects(from: workout)
        let routes: [HKWorkoutRoute] = await withCheckedContinuation { continuation in
            let q = HKSampleQuery(sampleType: routeType, predicate: predicate, limit: 10, sortDescriptors: nil) { _, res, _ in
                continuation.resume(returning: (res as? [HKWorkoutRoute]) ?? [])
            }
            self.store.execute(q)
        }
        guard !routes.isEmpty else { return [] }
        var all: [CLLocation] = []
        for route in routes {
            let descriptor = HKWorkoutRouteQueryDescriptor(route)
            do {
                for try await loc in descriptor.results(for: store) {
                    all.append(loc)
                }
            } catch {
                continue
            }
        }
        return all.sorted { $0.timestamp < $1.timestamp }
    }

    private func queryWorkoutHeartRateSamples(start: Date, end: Date) async -> [(date: Date, bpm: Double)] {
        guard let hrType = HKQuantityType.quantityType(forIdentifier: .heartRate) else {
            return []
        }
        let predicate = HKQuery.predicateForSamples(withStart: start, end: end, options: .strictStartDate)
        let sort = NSSortDescriptor(key: HKSampleSortIdentifierStartDate, ascending: true)
        let samples: [HKQuantitySample] = await withCheckedContinuation { continuation in
            let q = HKSampleQuery(sampleType: hrType, predicate: predicate, limit: 3000, sortDescriptors: [sort]) { _, res, _ in
                continuation.resume(returning: (res as? [HKQuantitySample]) ?? [])
            }
            self.store.execute(q)
        }
        let bpm = HKUnit.count().unitDivided(by: .minute())
        return samples.map { ($0.startDate, $0.quantity.doubleValue(for: bpm)) }
    }

    private static func computeHrZones(from samples: [(date: Date, bpm: Double)]) -> [Double] {
        guard !samples.isEmpty else { return [0, 0, 0, 0, 0] }
        var buckets = [0, 0, 0, 0, 0]
        for s in samples {
            let v = s.bpm
            if v < 115 { buckets[0] += 1 }
            else if v < 135 { buckets[1] += 1 }
            else if v < 155 { buckets[2] += 1 }
            else if v < 172 { buckets[3] += 1 }
            else { buckets[4] += 1 }
        }
        let total = Double(samples.count)
        return buckets.map { (Double($0) / total * 100.0).rounded() }
    }

    private static func downsampleHeartRateSeries(
        samples: [(date: Date, bpm: Double)],
        workoutStart: Date,
        maxPoints: Int = 120
    ) -> [WorkoutHeartRatePoint] {
        guard !samples.isEmpty, maxPoints > 0 else { return [] }
        let selected: [(date: Date, bpm: Double)]
        if samples.count <= maxPoints {
            selected = samples
        } else {
            var out: [(date: Date, bpm: Double)] = []
            out.reserveCapacity(maxPoints)
            let lastIdx = samples.count - 1
            for i in 0..<maxPoints {
                let idx = Int((Double(i) * Double(lastIdx) / Double(maxPoints - 1)).rounded())
                out.append(samples[min(lastIdx, max(0, idx))])
            }
            selected = out
        }
        return selected.map {
            WorkoutHeartRatePoint(
                tSec: max(0, Int($0.date.timeIntervalSince(workoutStart).rounded())),
                bpm: $0.bpm.rounded()
            )
        }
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
                let bpOrigin = Self.thirdPartyOrigin(from: corr)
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
                    sourceName: bpOrigin?.sourceName ?? corr.sourceRevision.source.name,
                    sourceProvider: bpOrigin?.provider
                ))
            }
        }

        // 类别型离散样本（正念、症状、生理周期、心律与有氧预警、听力/步态预警）
        var catQueries: [(HealthCategory, String, HKCategoryTypeIdentifier)] = []
        if categories.contains(.heart) {
            catQueries.append((.heart, "high_heart_rate_event", .highHeartRateEvent))
            catQueries.append((.heart, "low_heart_rate_event", .lowHeartRateEvent))
            catQueries.append((.heart, "irregular_heart_rhythm_event", .irregularHeartRhythmEvent))
            catQueries.append((.heart, "low_cardio_fitness_event", .lowCardioFitnessEvent))
            if #available(iOS 26.2, *) {
                catQueries.append((.heart, "hypertension_event", .hypertensionEvent))
            }
        }
        if categories.contains(.sleep) {
            if #available(iOS 18.0, *) {
                catQueries.append((.sleep, "sleep_apnea_event", .sleepApneaEvent))
            }
        }
        if categories.contains(.hearingMobility) {
            catQueries.append((.hearingMobility, "environmental_audio_exposure_event", .environmentalAudioExposureEvent))
            catQueries.append((.hearingMobility, "headphone_audio_exposure_event", .headphoneAudioExposureEvent))
            catQueries.append((.hearingMobility, "walking_steadiness_event", .appleWalkingSteadinessEvent))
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
            catQueries.append((.mindfulness, "symptom_palpitations", .rapidPoundingOrFlutteringHeartbeat))
            catQueries.append((.mindfulness, "symptom_skipped_heartbeat", .skippedHeartbeat))
            catQueries.append((.mindfulness, "symptom_chest_tightness", .chestTightnessOrPain))
            catQueries.append((.mindfulness, "symptom_dizziness", .dizziness))
            catQueries.append((.mindfulness, "symptom_abdominal_cramps", .abdominalCramps))
            catQueries.append((.mindfulness, "symptom_bloating", .bloating))
            catQueries.append((.mindfulness, "symptom_diarrhea", .diarrhea))
            catQueries.append((.mindfulness, "symptom_constipation", .constipation))
            catQueries.append((.mindfulness, "symptom_heartburn", .heartburn))
            catQueries.append((.mindfulness, "symptom_lower_back_pain", .lowerBackPain))
            catQueries.append((.mindfulness, "symptom_body_ache", .generalizedBodyAche))
            catQueries.append((.mindfulness, "symptom_chills", .chills))
            catQueries.append((.mindfulness, "symptom_runny_nose", .runnyNose))
            catQueries.append((.mindfulness, "symptom_sinus_congestion", .sinusCongestion))
            catQueries.append((.mindfulness, "symptom_sleep_changes", .sleepChanges))
            catQueries.append((.mindfulness, "symptom_appetite_changes", .appetiteChanges))
            catQueries.append((.mindfulness, "symptom_mood_changes", .moodChanges))
            catQueries.append((.mindfulness, "symptom_night_sweats", .nightSweats))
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
                let catOrigin = Self.thirdPartyOrigin(from: s)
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
                    sourceName: catOrigin?.sourceName ?? s.sourceRevision.source.name,
                    sourceProvider: catOrigin?.provider
                ))
            }
        }

        // 心电图摘要（HKElectrocardiogram，仅提取分类、平均心率与症状标记，不传原始电压波形）
        if categories.contains(.heart) {
            let key = "ecg"
            let anchor = useAnchors ? stateStore.loadAnchor(for: key) : nil
            let (added, deleted, next) = try await queryAnchored(
                sampleType: HKObjectType.electrocardiogramType(),
                anchor: anchor,
                startDate: anchor == nil ? startDate : nil,
                endDate: anchor == nil ? endDate : nil
            )
            deletedIds.append(contentsOf: deleted)
            if let next { anchors[key] = next }
            let bpm = HKUnit.count().unitDivided(by: .minute())
            for case let ecg as HKElectrocardiogram in added {
                let clsText = Self.mapEcgClassification(ecg.classification)
                let symText = Self.mapEcgSymptoms(ecg.symptomsStatus)
                let avgHr = ecg.averageHeartRate?.doubleValue(for: bpm).rounded(0)
                var detail: [String: AnyCodableValue] = [
                    "classification": .string(clsText),
                    "symptomsStatus": .string(symText),
                ]
                if let avgHr { detail["avgHeartRateBpm"] = .number(avgHr) }
                samples.append(HealthSamplePayload(
                    id: ecg.uuid.uuidString.lowercased(),
                    category: HealthCategory.heart.rawValue,
                    type: "ecg",
                    startAt: Int64(ecg.startDate.timeIntervalSince1970 * 1000),
                    endAt: Int64(ecg.endDate.timeIntervalSince1970 * 1000),
                    localDate: fmt.string(from: ecg.startDate),
                    valueNum: avgHr,
                    valueNum2: nil,
                    valueText: clsText,
                    unit: "bpm",
                    sourceName: ecg.sourceRevision.source.name,
                    payload: detail
                ))
            }
        }

        // 听力图测试摘要（HKAudiogramSample）
        if categories.contains(.hearingMobility) {
            let key = "audiogram"
            let anchor = useAnchors ? stateStore.loadAnchor(for: key) : nil
            let (added, deleted, next) = try await queryAnchored(
                sampleType: HKObjectType.audiogramSampleType(),
                anchor: anchor,
                startDate: anchor == nil ? startDate : nil,
                endDate: anchor == nil ? endDate : nil
            )
            deletedIds.append(contentsOf: deleted)
            if let next { anchors[key] = next }
            let hzUnit = HKUnit.hertz()
            let dbhlUnit = HKUnit.decibelHearingLevel()
            for case let audio as HKAudiogramSample in added {
                var leftVals: [Double] = []
                var rightVals: [Double] = []
                var pointsOut: [AnyCodableValue] = []
                for pt in audio.sensitivityPoints {
                    let freqHz = pt.frequency.doubleValue(for: hzUnit).rounded(0)
                    var leftDb: Double?
                    var rightDb: Double?
                    if #available(iOS 18.1, *) {
                        for test in pt.tests {
                            let val = test.sensitivity.doubleValue(for: dbhlUnit).rounded(1)
                            if test.side == .left { leftDb = val }
                            else if test.side == .right { rightDb = val }
                        }
                    } else {
                        leftDb = pt.leftEarSensitivity?.doubleValue(for: dbhlUnit).rounded(1)
                        rightDb = pt.rightEarSensitivity?.doubleValue(for: dbhlUnit).rounded(1)
                    }
                    if let l = leftDb { leftVals.append(l) }
                    if let r = rightDb { rightVals.append(r) }
                    var obj: [String: AnyCodableValue] = ["freqHz": .number(freqHz)]
                    if let l = leftDb { obj["leftDbhl"] = .number(l) }
                    if let r = rightDb { obj["rightDbhl"] = .number(r) }
                    pointsOut.append(.object(obj))
                }
                let leftAvg = leftVals.isEmpty ? nil : (leftVals.reduce(0, +) / Double(leftVals.count)).rounded(1)
                let rightAvg = rightVals.isEmpty ? nil : (rightVals.reduce(0, +) / Double(rightVals.count)).rounded(1)
                var detail: [String: AnyCodableValue] = ["points": .array(pointsOut)]
                if let leftAvg { detail["leftEarAvgDbhl"] = .number(leftAvg) }
                if let rightAvg { detail["rightEarAvgDbhl"] = .number(rightAvg) }
                samples.append(HealthSamplePayload(
                    id: audio.uuid.uuidString.lowercased(),
                    category: HealthCategory.hearingMobility.rawValue,
                    type: "audiogram",
                    startAt: Int64(audio.startDate.timeIntervalSince1970 * 1000),
                    endAt: Int64(audio.endDate.timeIntervalSince1970 * 1000),
                    localDate: fmt.string(from: audio.startDate),
                    valueNum: leftAvg,
                    valueNum2: rightAvg,
                    valueText: "audiogram",
                    unit: "dBHL",
                    sourceName: audio.sourceRevision.source.name,
                    payload: detail
                ))
            }
        }

        // iOS 18+ 心情状态（HKStateOfMind，含完整情绪标签与生活关联原因）与心理自评量表（GAD-7 / PHQ-9）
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
                let labels = som.labels.map(Self.mapStateOfMindLabel)
                let associations = som.associations.map(Self.mapStateOfMindAssociation)
                let valenceClass = Self.mapValenceClassification(som.valenceClassification)
                var detail: [String: AnyCodableValue] = [
                    "valenceClassification": .string(valenceClass),
                ]
                if !labels.isEmpty {
                    detail["labels"] = .array(labels.map { .string($0) })
                }
                if !associations.isEmpty {
                    detail["associations"] = .array(associations.map { .string($0) })
                }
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
                    sourceName: som.sourceRevision.source.name,
                    payload: detail
                ))
            }

            // GAD-7 焦虑自评量表
            let gadKey = "assessment_gad7"
            let gadAnchor = useAnchors ? stateStore.loadAnchor(for: gadKey) : nil
            let (gadAdded, gadDel, gadNext) = try await queryAnchored(
                sampleType: HKScoredAssessmentType(.GAD7),
                anchor: gadAnchor,
                startDate: gadAnchor == nil ? startDate : nil,
                endDate: gadAnchor == nil ? endDate : nil
            )
            deletedIds.append(contentsOf: gadDel)
            if let gadNext { anchors[gadKey] = gadNext }
            for case let gad as HKGAD7Assessment in gadAdded {
                let riskText = Self.mapGad7Risk(gad.risk)
                samples.append(HealthSamplePayload(
                    id: gad.uuid.uuidString.lowercased(),
                    category: HealthCategory.mindfulness.rawValue,
                    type: "gad7_assessment",
                    startAt: Int64(gad.startDate.timeIntervalSince1970 * 1000),
                    endAt: Int64(gad.endDate.timeIntervalSince1970 * 1000),
                    localDate: fmt.string(from: gad.startDate),
                    valueNum: Double(gad.score),
                    valueNum2: nil,
                    valueText: riskText,
                    unit: "分",
                    sourceName: gad.sourceRevision.source.name,
                    payload: [
                        "risk": .string(riskText),
                        "answers": .array(gad.answers.map { .number(Double($0.rawValue)) }),
                    ]
                ))
            }

            // PHQ-9 抑郁自评量表
            let phqKey = "assessment_phq9"
            let phqAnchor = useAnchors ? stateStore.loadAnchor(for: phqKey) : nil
            let (phqAdded, phqDel, phqNext) = try await queryAnchored(
                sampleType: HKScoredAssessmentType(.PHQ9),
                anchor: phqAnchor,
                startDate: phqAnchor == nil ? startDate : nil,
                endDate: phqAnchor == nil ? endDate : nil
            )
            deletedIds.append(contentsOf: phqDel)
            if let phqNext { anchors[phqKey] = phqNext }
            for case let phq as HKPHQ9Assessment in phqAdded {
                let riskText = Self.mapPhq9Risk(phq.risk)
                samples.append(HealthSamplePayload(
                    id: phq.uuid.uuidString.lowercased(),
                    category: HealthCategory.mindfulness.rawValue,
                    type: "phq9_assessment",
                    startAt: Int64(phq.startDate.timeIntervalSince1970 * 1000),
                    endAt: Int64(phq.endDate.timeIntervalSince1970 * 1000),
                    localDate: fmt.string(from: phq.startDate),
                    valueNum: Double(phq.score),
                    valueNum2: nil,
                    valueText: riskText,
                    unit: "分",
                    sourceName: phq.sourceRevision.source.name,
                    payload: [
                        "risk": .string(riskText),
                        "answers": .array(phq.answers.map { .number(Double($0.rawValue)) }),
                    ]
                ))
            }
        }

        return (samples, deletedIds, anchors)
    }

    @available(iOS 26.0, *)
    private func collectMedications(
        startDate: Date,
        endDate: Date,
        stateStore: SyncStateStore,
        useAnchors: Bool
    ) async throws -> (
        medications: [MedicationPayload],
        logs: [MedicationLogPayload],
        deletedIds: [String],
        nextAnchor: HKQueryAnchor?
    ) {
        let annotated = (try? await HKUserAnnotatedMedicationQueryDescriptor().result(for: store)) ?? []
        var byConcept: [HKHealthConceptIdentifier: (id: String, name: String)] = [:]
        var medPayloads: [MedicationPayload] = []

        for item in annotated {
            let conceptId = item.medication.identifier
            let stableId = Self.stableMedicationId(for: conceptId, fallbackName: item.medication.displayText)
            let displayName = item.medication.displayText
            byConcept[conceptId] = (stableId, item.nickname?.isEmpty == false ? "\(displayName)（\(item.nickname!)）" : displayName)
            medPayloads.append(MedicationPayload(
                id: stableId,
                displayName: displayName,
                nickname: item.nickname,
                generalForm: item.medication.generalForm.rawValue,
                isArchived: item.isArchived,
                hasSchedule: item.hasSchedule
            ))
        }

        let anchor = useAnchors ? stateStore.loadAnchor(for: "med_doses") : nil
        let (added, deleted, nextAnchor) = try await queryAnchored(
            sampleType: HKObjectType.medicationDoseEventType(),
            anchor: anchor,
            startDate: anchor == nil ? startDate : nil,
            endDate: anchor == nil ? endDate : nil
        )

        let fmt = Self.ymdFormatter()
        var logs: [MedicationLogPayload] = []
        for case let ev as HKMedicationDoseEvent in added {
            let info = byConcept[ev.medicationConceptIdentifier]
            let medId = info?.id ?? Self.stableMedicationId(for: ev.medicationConceptIdentifier, fallbackName: "unknown")
            let medName = info?.name ?? "已记录药物"
            logs.append(MedicationLogPayload(
                id: ev.uuid.uuidString.lowercased(),
                medicationId: medId,
                medicationName: medName,
                status: Self.mapMedicationLogStatus(ev.logStatus),
                scheduleType: ev.scheduleType == .schedule ? "schedule" : "as_needed",
                scheduledAt: ev.scheduledDate.map { Int64($0.timeIntervalSince1970 * 1000) },
                loggedAt: Int64(ev.startDate.timeIntervalSince1970 * 1000),
                localDate: fmt.string(from: ev.startDate),
                doseQuantity: ev.doseQuantity,
                scheduledQuantity: ev.scheduledDoseQuantity,
                unit: ev.unit.unitString
            ))
        }
        return (medPayloads, logs, deleted, nextAnchor)
    }

    @available(iOS 26.0, *)
    private static func stableMedicationId(
        for identifier: HKHealthConceptIdentifier,
        fallbackName: String
    ) -> String {
        let rawData: Data
        if let archived = try? NSKeyedArchiver.archivedData(withRootObject: identifier, requiringSecureCoding: true) {
            rawData = archived
        } else {
            rawData = Data("\(identifier.domain.rawValue):\(fallbackName)".utf8)
        }
        let digest = SHA256.hash(data: rawData)
        let hex = digest.prefix(12).map { String(format: "%02x", $0) }.joined()
        return "med_\(hex)"
    }

    @available(iOS 26.0, *)
    private static func mapMedicationLogStatus(_ status: HKMedicationDoseEvent.LogStatus) -> String {
        switch status {
        case .taken: return "taken"
        case .skipped: return "skipped"
        case .snoozed: return "snoozed"
        case .notInteracted: return "not_interacted"
        case .notificationNotSent: return "notification_not_sent"
        case .notLogged: return "not_logged"
        @unknown default: return "unknown"
        }
    }

    private static func mapEcgClassification(_ cls: HKElectrocardiogram.Classification) -> String {
        switch cls {
        case .sinusRhythm: return "sinus_rhythm"
        case .atrialFibrillation: return "atrial_fibrillation"
        case .inconclusiveLowHeartRate: return "inconclusive_low_hr"
        case .inconclusiveHighHeartRate: return "inconclusive_high_hr"
        case .inconclusivePoorReading: return "inconclusive_poor_reading"
        case .inconclusiveOther: return "inconclusive_other"
        case .notSet: return "not_set"
        case .unrecognized: return "unrecognized"
        @unknown default: return "unknown"
        }
    }

    private static func mapEcgSymptoms(_ status: HKElectrocardiogram.SymptomsStatus) -> String {
        switch status {
        case .none: return "none"
        case .present: return "present"
        case .notSet: return "not_set"
        @unknown default: return "unknown"
        }
    }

    @available(iOS 18.0, *)
    private static func mapValenceClassification(_ cls: HKStateOfMind.ValenceClassification) -> String {
        switch cls {
        case .veryUnpleasant: return "very_unpleasant"
        case .unpleasant: return "unpleasant"
        case .slightlyUnpleasant: return "slightly_unpleasant"
        case .neutral: return "neutral"
        case .slightlyPleasant: return "slightly_pleasant"
        case .pleasant: return "pleasant"
        case .veryPleasant: return "very_pleasant"
        @unknown default: return "neutral"
        }
    }

    @available(iOS 18.0, *)
    private static func mapStateOfMindLabel(_ label: HKStateOfMind.Label) -> String {
        switch label {
        case .amazed: return "amazed"
        case .amused: return "amused"
        case .angry: return "angry"
        case .anxious: return "anxious"
        case .ashamed: return "ashamed"
        case .brave: return "brave"
        case .calm: return "calm"
        case .content: return "content"
        case .disappointed: return "disappointed"
        case .discouraged: return "discouraged"
        case .disgusted: return "disgusted"
        case .embarrassed: return "embarrassed"
        case .excited: return "excited"
        case .frustrated: return "frustrated"
        case .grateful: return "grateful"
        case .guilty: return "guilty"
        case .happy: return "happy"
        case .hopeless: return "hopeless"
        case .irritated: return "irritated"
        case .jealous: return "jealous"
        case .joyful: return "joyful"
        case .lonely: return "lonely"
        case .passionate: return "passionate"
        case .peaceful: return "peaceful"
        case .proud: return "proud"
        case .relieved: return "relieved"
        case .sad: return "sad"
        case .scared: return "scared"
        case .stressed: return "stressed"
        case .surprised: return "surprised"
        case .worried: return "worried"
        case .annoyed: return "annoyed"
        case .confident: return "confident"
        case .drained: return "drained"
        case .hopeful: return "hopeful"
        case .indifferent: return "indifferent"
        case .overwhelmed: return "overwhelmed"
        case .satisfied: return "satisfied"
        @unknown default: return "label_\(label.rawValue)"
        }
    }

    @available(iOS 18.0, *)
    private static func mapStateOfMindAssociation(_ assoc: HKStateOfMind.Association) -> String {
        switch assoc {
        case .community: return "community"
        case .currentEvents: return "current_events"
        case .dating: return "dating"
        case .education: return "education"
        case .family: return "family"
        case .fitness: return "fitness"
        case .friends: return "friends"
        case .health: return "health"
        case .hobbies: return "hobbies"
        case .identity: return "identity"
        case .money: return "money"
        case .partner: return "partner"
        case .selfCare: return "self_care"
        case .spirituality: return "spirituality"
        case .tasks: return "tasks"
        case .travel: return "travel"
        case .work: return "work"
        case .weather: return "weather"
        @unknown default: return "association_\(assoc.rawValue)"
        }
    }

    @available(iOS 18.0, *)
    private static func mapGad7Risk(_ risk: HKGAD7Assessment.Risk) -> String {
        switch risk {
        case .noneToMinimal: return "none_to_minimal"
        case .mild: return "mild"
        case .moderate: return "moderate"
        case .severe: return "severe"
        @unknown default: return "unknown"
        }
    }

    @available(iOS 18.0, *)
    private static func mapPhq9Risk(_ risk: HKPHQ9Assessment.Risk) -> String {
        switch risk {
        case .noneToMinimal: return "none_to_minimal"
        case .mild: return "mild"
        case .moderate: return "moderate"
        case .moderatelySevere: return "moderately_severe"
        case .severe: return "severe"
        @unknown default: return "unknown"
        }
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
