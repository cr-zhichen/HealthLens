#if targetEnvironment(simulator)
import Foundation
import HealthKit

/// 仅在 iOS 模拟器验收环境编译，用于向真实 HKHealthStore 写入生理一致的示例健康数据、
/// 写入增量新样本及删除运动记录，以便端到端验证 HealthKit 采集与删除同步。
/// 仅请求 Apple HealthKit 允许第三方写入的类型（系统计算型只读指标如 appleExerciseTime/restingHeartRate 仅请求读取）。
enum SimulatorSampleSeeder {
    static var writeTypes: Set<HKSampleType> {
        var types = Set<HKSampleType>()
        let qIds: [HKQuantityTypeIdentifier] = [
            .stepCount, .activeEnergyBurned, .basalEnergyBurned,
            .distanceWalkingRunning, .distanceCycling, .flightsClimbed,
            .heartRate, .heartRateVariabilitySDNN,
            .oxygenSaturation, .respiratoryRate, .bloodPressureSystolic, .bloodPressureDiastolic,
            .bloodGlucose, .bodyMass, .bodyFatPercentage, .bodyMassIndex,
        ]
        for id in qIds {
            if let qt = HKObjectType.quantityType(forIdentifier: id) { types.insert(qt) }
        }
        if let sleep = HKObjectType.categoryType(forIdentifier: .sleepAnalysis) { types.insert(sleep) }
        types.insert(HKObjectType.workoutType())
        return types
    }

    static func seedInitial30Days(store: HKHealthStore) async throws {
        let calendar = Calendar.current
        let now = Date()
        let bpm = HKUnit.count().unitDivided(by: .minute())
        let mmolPerL = HKUnit.moleUnit(with: .milli, molarMass: HKUnitMolarMassBloodGlucose).unitDivided(by: .liter())

        var objects: [HKObject] = []

        // 1. 过去 14 天每日核心健康指标
        for dayOffset in 0..<14 {
            guard let dayStart = calendar.date(byAdding: .day, value: -dayOffset, to: calendar.startOfDay(for: now)) else { continue }
            let midday = dayStart.addingTimeInterval(12 * 3600)
            let morning = dayStart.addingTimeInterval(8 * 3600)

            let steps = Double(7800 + ((14 - dayOffset) % 5) * 620)
            let activeKcal = Double(420 + (dayOffset % 4) * 45)
            let distM = steps * 0.76
            let hr = Double(62 + (dayOffset % 4))
            let hrv = Double(58 + ((14 - dayOffset) % 6) * 2)
            let weight = 68.4 + Double(dayOffset) * 0.05

            objects.append(HKQuantitySample(type: HKQuantityType(.stepCount), quantity: HKQuantity(unit: .count(), doubleValue: steps), start: morning, end: midday))
            objects.append(HKQuantitySample(type: HKQuantityType(.activeEnergyBurned), quantity: HKQuantity(unit: .kilocalorie(), doubleValue: activeKcal), start: morning, end: midday))
            objects.append(HKQuantitySample(type: HKQuantityType(.basalEnergyBurned), quantity: HKQuantity(unit: .kilocalorie(), doubleValue: 1580), start: morning, end: midday))
            objects.append(HKQuantitySample(type: HKQuantityType(.distanceWalkingRunning), quantity: HKQuantity(unit: .meter(), doubleValue: distM), start: morning, end: midday))
            objects.append(HKQuantitySample(type: HKQuantityType(.flightsClimbed), quantity: HKQuantity(unit: .count(), doubleValue: 9), start: morning, end: midday))
            objects.append(HKQuantitySample(type: HKQuantityType(.heartRateVariabilitySDNN), quantity: HKQuantity(unit: .secondUnit(with: .milli), doubleValue: hrv), start: morning, end: morning))
            objects.append(HKQuantitySample(type: HKQuantityType(.heartRate), quantity: HKQuantity(unit: bpm, doubleValue: hr), start: midday, end: midday))
            objects.append(HKQuantitySample(type: HKQuantityType(.oxygenSaturation), quantity: HKQuantity(unit: .percent(), doubleValue: 0.98), start: morning, end: morning))
            objects.append(HKQuantitySample(type: HKQuantityType(.respiratoryRate), quantity: HKQuantity(unit: bpm, doubleValue: 14.5), start: morning, end: morning))
            objects.append(HKQuantitySample(type: HKQuantityType(.bodyMass), quantity: HKQuantity(unit: .gramUnit(with: .kilo), doubleValue: weight), start: morning, end: morning))
            objects.append(HKQuantitySample(type: HKQuantityType(.bodyFatPercentage), quantity: HKQuantity(unit: .percent(), doubleValue: 0.168), start: morning, end: morning))
            objects.append(HKQuantitySample(type: HKQuantityType(.bodyMassIndex), quantity: HKQuantity(unit: .count(), doubleValue: 21.6), start: morning, end: morning))
            if dayOffset == 0 {
                objects.append(HKQuantitySample(type: HKQuantityType(.bloodGlucose), quantity: HKQuantity(unit: mmolPerL, doubleValue: 5.1), start: morning, end: morning))
                let sys = HKQuantitySample(type: HKQuantityType(.bloodPressureSystolic), quantity: HKQuantity(unit: .millimeterOfMercury(), doubleValue: 116), start: morning, end: morning)
                let dia = HKQuantitySample(type: HKQuantityType(.bloodPressureDiastolic), quantity: HKQuantity(unit: .millimeterOfMercury(), doubleValue: 74), start: morning, end: morning)
                objects.append(HKCorrelation(type: HKCorrelationType(.bloodPressure), start: morning, end: morning, objects: [sys, dia]))
            }

            // 夜间多阶段睡眠样本
            if dayOffset < 7, let sleepType = HKCategoryType.categoryType(forIdentifier: .sleepAnalysis) {
                let bedStart = dayStart.addingTimeInterval(-42 * 60) // 23:18
                let stages: [(HKCategoryValueSleepAnalysis, TimeInterval)] = [
                    (.asleepCore, 90 * 60),
                    (.asleepDeep, 98 * 60),
                    (.asleepCore, 92 * 60),
                    (.asleepREM, 112 * 60),
                    (.awake, 14 * 60),
                    (.asleepCore, 70 * 60),
                ]
                var cursor = bedStart
                for (val, dur) in stages {
                    let next = cursor.addingTimeInterval(dur)
                    objects.append(HKCategorySample(type: sleepType, value: val.rawValue, start: cursor, end: next))
                    cursor = next
                }
                objects.append(HKQuantitySample(type: HKQuantityType(.heartRate), quantity: HKQuantity(unit: bpm, doubleValue: 51), start: bedStart.addingTimeInterval(7200), end: bedStart.addingTimeInterval(7200)))
            }
        }

        try await store.save(objects)

        // 2. 写入 3 条真实运动记录（户外跑步、力量训练、室内骑行）
        try await saveWorkout(store: store, activity: .running, daysAgo: 1, durationMin: 32, kcal: 412, distanceM: 6240, avgHr: 154)
        try await saveWorkout(store: store, activity: .traditionalStrengthTraining, daysAgo: 2, durationMin: 48, kcal: 335, distanceM: nil, avgHr: 126)
        try await saveWorkout(store: store, activity: .cycling, daysAgo: 4, durationMin: 40, kcal: 390, distanceM: 18400, avgHr: 142)
    }

    static func seedFreshUnlockSamples(store: HKHealthStore) async throws {
        let now = Date()
        let bpm = HKUnit.count().unitDivided(by: .minute())
        let samples: [HKObject] = [
            HKQuantitySample(type: HKQuantityType(.stepCount), quantity: HKQuantity(unit: .count(), doubleValue: 680), start: now.addingTimeInterval(-300), end: now),
            HKQuantitySample(type: HKQuantityType(.heartRateVariabilitySDNN), quantity: HKQuantity(unit: .secondUnit(with: .milli), doubleValue: 74), start: now, end: now),
            HKQuantitySample(type: HKQuantityType(.heartRate), quantity: HKQuantity(unit: bpm, doubleValue: 68), start: now, end: now),
        ]
        try await store.save(samples)
    }

    static func deleteLatestWorkout(store: HKHealthStore) async throws -> String? {
        let sort = NSSortDescriptor(key: HKSampleSortIdentifierStartDate, ascending: false)
        let workout: HKWorkout? = try await withCheckedThrowingContinuation { cont in
            let q = HKSampleQuery(sampleType: HKObjectType.workoutType(), predicate: nil, limit: 1, sortDescriptors: [sort]) { _, res, err in
                if let err { cont.resume(throwing: err); return }
                cont.resume(returning: res?.first as? HKWorkout)
            }
            store.execute(q)
        }
        guard let workout else { return nil }
        try await store.delete(workout)
        return workout.uuid.uuidString.lowercased()
    }

    private static func saveWorkout(
        store: HKHealthStore,
        activity: HKWorkoutActivityType,
        daysAgo: Int,
        durationMin: Int,
        kcal: Double,
        distanceM: Double?,
        avgHr: Double
    ) async throws {
        let end = Date().addingTimeInterval(-Double(daysAgo) * 86400)
        let start = end.addingTimeInterval(-Double(durationMin) * 60)
        let config = HKWorkoutConfiguration()
        config.activityType = activity
        config.locationType = activity == .running ? .outdoor : .indoor

        let builder = HKWorkoutBuilder(healthStore: store, configuration: config, device: .local())
        try await builder.beginCollection(at: start)

        var samples: [HKSample] = [
            HKQuantitySample(type: HKQuantityType(.activeEnergyBurned), quantity: HKQuantity(unit: .kilocalorie(), doubleValue: kcal), start: start, end: end)
        ]
        if let distanceM {
            let distType: HKQuantityTypeIdentifier = activity == .cycling ? .distanceCycling : .distanceWalkingRunning
            samples.append(HKQuantitySample(type: HKQuantityType(distType), quantity: HKQuantity(unit: .meter(), doubleValue: distanceM), start: start, end: end))
        }
        let bpm = HKUnit.count().unitDivided(by: .minute())
        for i in 0..<5 {
            let t = start.addingTimeInterval(Double(i) * Double(durationMin) * 12)
            let hrVal = avgHr + Double(i - 2) * 8
            samples.append(HKQuantitySample(type: HKQuantityType(.heartRate), quantity: HKQuantity(unit: bpm, doubleValue: hrVal), start: t, end: t))
        }
        try await builder.addSamples(samples)
        try await builder.endCollection(at: end)
        _ = try await builder.finishWorkout()
    }
}
#endif
