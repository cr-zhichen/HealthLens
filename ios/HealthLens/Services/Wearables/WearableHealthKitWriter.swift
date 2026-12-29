import Foundation
import HealthKit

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
    func write(_ output: WearableSyncOutput) async -> Int {
        guard HKHealthStore.isHealthDataAvailable() else { return 0 }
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

        var objects: [HKObject] = []
        objects.reserveCapacity(
            output.quantityRecords.count
                + output.bloodPressureRecords.count
                + output.categoryRecords.count
        )

        for rec in output.quantityRecords {
            guard let qt = HKObjectType.quantityType(forIdentifier: rec.identifier),
                  store.authorizationStatus(for: qt) == .sharingAuthorized else {
                continue
            }
            let sample = HKQuantitySample(
                type: qt,
                quantity: HKQuantity(unit: rec.unit, doubleValue: rec.value),
                start: rec.start,
                end: rec.end,
                device: device,
                metadata: metadata(for: descriptor, syncIdentifier: rec.syncIdentifier, syncVersion: rec.syncVersion)
            )
            objects.append(sample)
        }

        if let bpType = HKObjectType.correlationType(forIdentifier: .bloodPressure),
           let sysType = HKObjectType.quantityType(forIdentifier: .bloodPressureSystolic),
           let diaType = HKObjectType.quantityType(forIdentifier: .bloodPressureDiastolic),
           store.authorizationStatus(for: sysType) == .sharingAuthorized,
           store.authorizationStatus(for: diaType) == .sharingAuthorized {
            for bp in output.bloodPressureRecords {
                let meta = metadata(for: descriptor, syncIdentifier: bp.syncIdentifier, syncVersion: bp.syncVersion)
                let sysSample = HKQuantitySample(
                    type: sysType,
                    quantity: HKQuantity(unit: .millimeterOfMercury(), doubleValue: bp.systolicMmHg),
                    start: bp.date,
                    end: bp.date,
                    device: device,
                    metadata: meta
                )
                let diaSample = HKQuantitySample(
                    type: diaType,
                    quantity: HKQuantity(unit: .millimeterOfMercury(), doubleValue: bp.diastolicMmHg),
                    start: bp.date,
                    end: bp.date,
                    device: device,
                    metadata: meta
                )
                let corr = HKCorrelation(
                    type: bpType,
                    start: bp.date,
                    end: bp.date,
                    objects: [sysSample, diaSample],
                    device: device,
                    metadata: meta
                )
                objects.append(corr)
            }
        }

        for rec in output.categoryRecords {
            guard let ct = HKObjectType.categoryType(forIdentifier: rec.identifier),
                  store.authorizationStatus(for: ct) == .sharingAuthorized else {
                continue
            }
            let sample = HKCategorySample(
                type: ct,
                value: rec.value,
                start: rec.start,
                end: rec.end,
                device: device,
                metadata: metadata(for: descriptor, syncIdentifier: rec.syncIdentifier, syncVersion: rec.syncVersion)
            )
            objects.append(sample)
        }

        var writtenCount = 0
        // 分批写入（每批 200 条），单批失败不阻断其余样本
        let batchSize = 200
        for startIdx in stride(from: 0, to: objects.count, by: batchSize) {
            let slice = Array(objects[startIdx..<min(objects.count, startIdx + batchSize)])
            if await saveObjects(slice) {
                writtenCount += slice.count
            }
        }

        // 写入运动记录（先按 SyncIdentifier 查重，避免重复写入同一运动）
        if store.authorizationStatus(for: HKObjectType.workoutType()) == .sharingAuthorized {
            for draft in output.workoutDrafts {
                if await workoutExists(syncIdentifier: draft.syncIdentifier) {
                    continue
                }
                if await saveWorkout(draft, descriptor: descriptor, device: device) {
                    writtenCount += 1
                }
            }
        }

        return writtenCount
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
