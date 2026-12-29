import Foundation
import HealthKit

struct WearableWriteSummary: Equatable, Sendable {
    let writtenCount: Int
    let skippedUnauthorizedCount: Int
    let failedCount: Int
}

/// 通用第三方穿戴数据 Apple HealthKit 桥接写入器。
/// 仅对苹果允许第三方写入的安全类型申请写权限并幂等落盘，所有样本均附带 SyncIdentifier、HKDevice 及统一第三方来源元数据。
final class WearableHealthKitWriter {
    let store: HKHealthStore

    init(store: HKHealthStore) {
        self.store = store
    }

    /// 严格白名单：仅包含经 HealthKit 验证允许第三方写入的 HKSampleType；
    /// 严禁纳入 appleSleepingWristTemperature、electrocardiogramType、appleExerciseTime、
    /// appleStandTime、medicationDoseEventType 或系统事件类目，避免触发运行时异常。
    static func writeTypes(for categories: Set<HealthCategory>) -> Set<HKSampleType> {
        var types = Set<HKSampleType>()

        if categories.contains(.activity) {
            for id: HKQuantityTypeIdentifier in [
                .stepCount,
                .distanceWalkingRunning,
                .distanceCycling,
                .activeEnergyBurned,
                .basalEnergyBurned,
                .flightsClimbed,
                .timeInDaylight,
            ] {
                if let qt = HKObjectType.quantityType(forIdentifier: id) {
                    types.insert(qt)
                }
            }
        }

        if categories.contains(.heart) {
            for id: HKQuantityTypeIdentifier in [
                .heartRate,
                .restingHeartRate,
                .heartRateVariabilitySDNN,
            ] {
                if let qt = HKObjectType.quantityType(forIdentifier: id) {
                    types.insert(qt)
                }
            }
        }

        if categories.contains(.sleep) {
            if let sleep = HKObjectType.categoryType(forIdentifier: .sleepAnalysis) {
                types.insert(sleep)
            }
            if let rr = HKObjectType.quantityType(forIdentifier: .respiratoryRate) {
                types.insert(rr)
            }
        }

        if categories.contains(.vitals) {
            for id: HKQuantityTypeIdentifier in [
                .oxygenSaturation,
                .respiratoryRate,
                .bodyTemperature,
                .bloodPressureSystolic,
                .bloodPressureDiastolic,
                .bloodGlucose,
            ] {
                if let qt = HKObjectType.quantityType(forIdentifier: id) {
                    types.insert(qt)
                }
            }
        }

        if categories.contains(.body) {
            for id: HKQuantityTypeIdentifier in [
                .bodyMass,
                .bodyFatPercentage,
                .bodyMassIndex,
                .vo2Max,
            ] {
                if let qt = HKObjectType.quantityType(forIdentifier: id) {
                    types.insert(qt)
                }
            }
        }

        if categories.contains(.workouts) {
            types.insert(HKObjectType.workoutType())
            if let energy = HKObjectType.quantityType(forIdentifier: .activeEnergyBurned) {
                types.insert(energy)
            }
            if let dist = HKObjectType.quantityType(forIdentifier: .distanceWalkingRunning) {
                types.insert(dist)
            }
        }

        if categories.contains(.cycle) {
            for id: HKCategoryTypeIdentifier in [.menstrualFlow, .ovulationTestResult] {
                if let ct = HKObjectType.categoryType(forIdentifier: id) {
                    types.insert(ct)
                }
            }
        }

        return types
    }

    func hasUndeterminedWriteTypes(for categories: Set<HealthCategory>) -> Bool {
        guard HKHealthStore.isHealthDataAvailable() else { return false }
        return Self.writeTypes(for: categories).contains {
            store.authorizationStatus(for: $0) == .notDetermined
        }
    }

    /// 裁剪未来结束时间（如当日 00:00→23:59:59 汇总在下午同步时），避免 HealthKit 拒绝未来时间戳导致整批写入失败。
    static func clampInterval(start: Date, end: Date, now: Date = Date()) -> (start: Date, end: Date)? {
        if start > now.addingTimeInterval(60) {
            return nil
        }
        let clampedStart = min(start, now)
        let clampedEnd = max(clampedStart, min(end, now))
        return (clampedStart, clampedEnd)
    }

    func requestWriteAuthorization(for categories: Set<HealthCategory>) async throws {
        guard HKHealthStore.isHealthDataAvailable() else {
            throw HealthKitAccessError.unavailable
        }
        let shareTypes = Self.writeTypes(for: categories)
        guard !shareTypes.isEmpty else { return }
        let readTypes = HealthKitCatalog.readTypes(for: categories).filter { !$0.requiresPerObjectAuthorization() }
        try await store.requestAuthorization(toShare: shareTypes, read: readTypes)
    }

    @discardableResult
    func write(_ output: WearableSyncOutput, now: Date = Date()) async -> WearableWriteSummary {
        guard HKHealthStore.isHealthDataAvailable() else {
            return WearableWriteSummary(writtenCount: 0, skippedUnauthorizedCount: 0, failedCount: 0)
        }
        let descriptor = output.descriptor
        let device = HKDevice(
            name: descriptor.displayName,
            manufacturer: descriptor.manufacturer,
            model: nil,
            hardwareVersion: nil,
            firmwareVersion: nil,
            softwareVersion: nil,
            localIdentifier: "healthlens.\(descriptor.id)",
            udiDeviceIdentifier: nil
        )

        var objectsBySyncId: [String: HKObject] = [:]
        var orderedSyncIds: [String] = []
        var skippedUnauthorized = 0

        func register(_ obj: HKObject, syncId: String) {
            if objectsBySyncId[syncId] == nil {
                orderedSyncIds.append(syncId)
            }
            objectsBySyncId[syncId] = obj
        }

        for rec in output.quantityRecords {
            guard let qt = HKObjectType.quantityType(forIdentifier: rec.identifier) else { continue }
            guard store.authorizationStatus(for: qt) == .sharingAuthorized else {
                skippedUnauthorized += 1
                continue
            }
            guard let interval = Self.clampInterval(start: rec.start, end: rec.end, now: now) else { continue }
            let sample = HKQuantitySample(
                type: qt,
                quantity: HKQuantity(unit: rec.unit, doubleValue: rec.value),
                start: interval.start,
                end: interval.end,
                device: device,
                metadata: metadata(for: descriptor, syncIdentifier: rec.syncIdentifier, syncVersion: rec.syncVersion)
            )
            register(sample, syncId: rec.syncIdentifier)
        }

        if let bpType = HKObjectType.correlationType(forIdentifier: .bloodPressure),
           let sysType = HKObjectType.quantityType(forIdentifier: .bloodPressureSystolic),
           let diaType = HKObjectType.quantityType(forIdentifier: .bloodPressureDiastolic) {
            let bpAuthorized = store.authorizationStatus(for: sysType) == .sharingAuthorized
                && store.authorizationStatus(for: diaType) == .sharingAuthorized
            if bpAuthorized {
                for bp in output.bloodPressureRecords {
                    guard let interval = Self.clampInterval(start: bp.date, end: bp.date, now: now) else { continue }
                    let meta = metadata(for: descriptor, syncIdentifier: bp.syncIdentifier, syncVersion: bp.syncVersion)
                    let sysSample = HKQuantitySample(
                        type: sysType,
                        quantity: HKQuantity(unit: .millimeterOfMercury(), doubleValue: bp.systolicMmHg),
                        start: interval.start,
                        end: interval.end,
                        device: device,
                        metadata: meta
                    )
                    let diaSample = HKQuantitySample(
                        type: diaType,
                        quantity: HKQuantity(unit: .millimeterOfMercury(), doubleValue: bp.diastolicMmHg),
                        start: interval.start,
                        end: interval.end,
                        device: device,
                        metadata: meta
                    )
                    let corr = HKCorrelation(
                        type: bpType,
                        start: interval.start,
                        end: interval.end,
                        objects: [sysSample, diaSample],
                        device: device,
                        metadata: meta
                    )
                    register(corr, syncId: bp.syncIdentifier)
                }
            } else {
                skippedUnauthorized += output.bloodPressureRecords.count
            }
        }

        for rec in output.categoryRecords {
            guard let ct = HKObjectType.categoryType(forIdentifier: rec.identifier) else { continue }
            guard store.authorizationStatus(for: ct) == .sharingAuthorized else {
                skippedUnauthorized += 1
                continue
            }
            guard let interval = Self.clampInterval(start: rec.start, end: rec.end, now: now) else { continue }
            let sample = HKCategorySample(
                type: ct,
                value: rec.value,
                start: interval.start,
                end: interval.end,
                device: device,
                metadata: metadata(for: descriptor, syncIdentifier: rec.syncIdentifier, syncVersion: rec.syncVersion)
            )
            register(sample, syncId: rec.syncIdentifier)
        }

        let objects = orderedSyncIds.compactMap { objectsBySyncId[$0] }
        var writtenCount = 0
        var failedCount = 0

        // 分批写入（每批 200 条）；若整批失败自动降级逐条保存，避免单条异常阻断整批样本
        let batchSize = 200
        for startIdx in stride(from: 0, to: objects.count, by: batchSize) {
            let slice = Array(objects[startIdx..<min(objects.count, startIdx + batchSize)])
            if await saveObjects(slice) {
                writtenCount += slice.count
            } else {
                for single in slice {
                    if await saveObjects([single]) {
                        writtenCount += 1
                    } else {
                        failedCount += 1
                    }
                }
            }
        }

        // 写入运动记录（按 SyncIdentifier 去重并查重，避免重复写入同一运动）
        var uniqueWorkouts: [String: WearableWorkoutDraft] = [:]
        var workoutOrder: [String] = []
        for draft in output.workoutDrafts {
            if uniqueWorkouts[draft.syncIdentifier] == nil {
                workoutOrder.append(draft.syncIdentifier)
            }
            uniqueWorkouts[draft.syncIdentifier] = draft
        }
        if store.authorizationStatus(for: HKObjectType.workoutType()) == .sharingAuthorized {
            for syncId in workoutOrder {
                guard let draft = uniqueWorkouts[syncId],
                      let interval = Self.clampInterval(start: draft.start, end: draft.end, now: now),
                      interval.end > interval.start else {
                    continue
                }
                if await workoutExists(syncIdentifier: draft.syncIdentifier) {
                    continue
                }
                let clampedDraft = WearableWorkoutDraft(
                    syncIdentifier: draft.syncIdentifier,
                    syncVersion: draft.syncVersion,
                    activityType: draft.activityType,
                    start: interval.start,
                    end: interval.end,
                    durationSec: max(1, interval.end.timeIntervalSince(interval.start)),
                    activeEnergyKcal: draft.activeEnergyKcal,
                    totalDistanceM: draft.totalDistanceM
                )
                if await saveWorkout(clampedDraft, descriptor: descriptor, device: device) {
                    writtenCount += 1
                } else {
                    failedCount += 1
                }
            }
        } else {
            skippedUnauthorized += workoutOrder.count
        }

        return WearableWriteSummary(
            writtenCount: writtenCount,
            skippedUnauthorizedCount: skippedUnauthorized,
            failedCount: failedCount
        )
    }

    private func metadata(
        for descriptor: WearableProviderDescriptor,
        syncIdentifier: String,
        syncVersion: Int
    ) -> [String: Any] {
        [
            HKMetadataKeySyncIdentifier: syncIdentifier,
            HKMetadataKeySyncVersion: syncVersion,
            WearableMetadataKey.providerId: descriptor.id,
            WearableMetadataKey.providerName: descriptor.displayName,
        ]
    }

    private func saveObjects(_ objects: [HKObject]) async -> Bool {
        guard !objects.isEmpty else { return true }
        return await withCheckedContinuation { continuation in
            store.save(objects) { ok, _ in
                continuation.resume(returning: ok)
            }
        }
    }

    private func workoutExists(syncIdentifier: String) async -> Bool {
        let pred = HKQuery.predicateForObjects(
            withMetadataKey: HKMetadataKeySyncIdentifier,
            allowedValues: [syncIdentifier]
        )
        return await withCheckedContinuation { continuation in
            let q = HKSampleQuery(
                sampleType: HKObjectType.workoutType(),
                predicate: pred,
                limit: 1,
                sortDescriptors: nil
            ) { _, results, _ in
                continuation.resume(returning: !(results?.isEmpty ?? true))
            }
            self.store.execute(q)
        }
    }

    private func saveWorkout(
        _ draft: WearableWorkoutDraft,
        descriptor: WearableProviderDescriptor,
        device: HKDevice
    ) async -> Bool {
        let config = HKWorkoutConfiguration()
        config.activityType = draft.activityType
        let builder = HKWorkoutBuilder(healthStore: store, configuration: config, device: device)
        do {
            try await builder.beginCollection(at: draft.start)
            var samples: [HKSample] = []
            let meta = metadata(for: descriptor, syncIdentifier: draft.syncIdentifier, syncVersion: draft.syncVersion)
            if let kcal = draft.activeEnergyKcal, kcal > 0,
               let energyType = HKObjectType.quantityType(forIdentifier: .activeEnergyBurned),
               store.authorizationStatus(for: energyType) == .sharingAuthorized {
                samples.append(HKQuantitySample(
                    type: energyType,
                    quantity: HKQuantity(unit: .kilocalorie(), doubleValue: kcal),
                    start: draft.start,
                    end: draft.end,
                    device: device,
                    metadata: meta
                ))
            }
            if let distM = draft.totalDistanceM, distM > 0,
               let distType = HKObjectType.quantityType(forIdentifier: .distanceWalkingRunning),
               store.authorizationStatus(for: distType) == .sharingAuthorized {
                samples.append(HKQuantitySample(
                    type: distType,
                    quantity: HKQuantity(unit: .meter(), doubleValue: distM),
                    start: draft.start,
                    end: draft.end,
                    device: device,
                    metadata: meta
                ))
            }
            if !samples.isEmpty {
                try await builder.addSamples(samples)
            }
            try await builder.addMetadata(meta)
            try await builder.endCollection(at: draft.end)
            _ = try await builder.finishWorkout()
            return true
        } catch {
            return false
        }
    }
}
