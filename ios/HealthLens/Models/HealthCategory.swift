import Foundation
import HealthKit

enum HealthCategory: String, CaseIterable, Identifiable, Codable, Hashable {
    case activity
    case heart
    case sleep
    case vitals
    case workouts
    case body
    case nutrition
    case hearingMobility = "hearing_mobility"
    case mindfulness
    case cycle
    case location
    case medications
    case schedule
    case alarms
    case signals

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .activity: return "活动与步数"
        case .heart: return "心脏与心率"
        case .sleep: return "睡眠与恢复"
        case .vitals: return "生命体征"
        case .workouts: return "运动记录"
        case .body: return "身体测量"
        case .nutrition: return "饮食与水分"
        case .hearingMobility: return "听力与步态"
        case .mindfulness: return "身心状态与症状"
        case .cycle: return "生理周期"
        case .location: return "位置与停留"
        case .medications: return "用药与补剂"
        case .schedule: return "日历与提醒事项"
        case .alarms: return "系统闹钟与倒计时"
        case .signals: return "场景信号与随手记"
        }
    }

    var defaultEnabled: Bool {
        switch self {
        case .activity, .heart, .sleep, .vitals, .workouts, .body:
            return true
        case .nutrition, .hearingMobility, .mindfulness, .cycle, .location,
             .medications, .schedule, .alarms, .signals:
            return false
        }
    }

    var isSensitive: Bool {
        switch self {
        case .cycle, .location, .medications, .schedule, .alarms, .signals:
            return true
        default:
            return false
        }
    }

    var isHealthKitBacked: Bool {
        switch self {
        case .location, .schedule, .alarms, .signals:
            return false
        default:
            return true
        }
    }

    var itemLabels: [String] {
        switch self {
        case .activity:
            return ["步数", "活动消耗", "静息消耗", "锻炼时长", "站立时长", "步行与跑步距离", "爬楼层数", "日照时长", "实时动作与锁屏步数"]
        case .heart:
            return ["心率", "静息心率", "心率变异性 HRV", "步行平均心率", "1 分钟心率恢复", "心律异常通知", "心电图记录"]
        case .sleep:
            return ["睡眠阶段（深睡 / REM / 核心 / 清醒）", "在床时长", "夜间手腕温度", "睡眠呼吸紊乱"]
        case .vitals:
            return ["血氧饱和度", "呼吸频率", "体温", "血压（收缩压 / 舒张压）", "血糖"]
        case .workouts:
            return ["全部运动类型", "时长与消耗", "距离与爬升", "运动心率区间", "吃力程度与配速功率", "户外路线"]
        case .body:
            return ["体重", "体脂率", "BMI", "去脂体重", "身高", "腰围", "最大摄氧量"]
        case .nutrition:
            return ["饮水量", "膳食热量", "蛋白质 / 碳水 / 脂肪", "膳食纤维", "咖啡因", "酒精饮品"]
        case .hearingMobility:
            return ["环境音量", "耳机音量", "步行速度", "步长", "步行稳定性", "听力图测试", "噪音超标与步态预警"]
        case .mindfulness:
            return ["正念时长", "每日心情与情绪记录", "身体症状记录", "心理量表自评（PHQ-9 / GAD-7）", "压力指数（第三方穿戴）"]
        case .cycle:
            return ["经期记录", "排卵记录"]
        case .location:
            return ["当前城市与行政区", "停留地点摘要", "自定义地点围栏", "按需刷新当前位置", "实时天气与空气质量", "每日环境历史快照"]
        case .medications:
            return ["在用药物与补剂清单", "每日服用与漏服记录", "剂量与计划时间", "服药依从率统计"]
        case .schedule:
            return ["近期与未来日程快照", "未完成与近期已完成待办", "AI 写入日程与系统提醒"]
        case .alarms:
            return ["穿透静音与专注模式系统闹钟", "灵动岛与锁屏倒计时", "AI 远程设闹钟与取消"]
        case .signals:
            return ["快捷指令自动化状态上报", "专注模式与通勤节点", "Siri 与操作按钮随手记"]
        }
    }

    static var healthKitCases: [HealthCategory] {
        allCases.filter(\.isHealthKitBacked)
    }

    static var contextCases: [HealthCategory] {
        [.location, .schedule, .alarms, .signals]
    }

    static var defaultSet: Set<HealthCategory> {
        Set(allCases.filter(\.defaultEnabled))
    }
}

struct QuantityMetricSpec {
    let key: String
    let category: HealthCategory
    let identifier: HKQuantityTypeIdentifier
    let unit: HKUnit
    let unitLabel: String
    let isCumulative: Bool
    let scale: Double

    init(
        key: String,
        category: HealthCategory,
        identifier: HKQuantityTypeIdentifier,
        unit: HKUnit,
        unitLabel: String,
        isCumulative: Bool,
        scale: Double = 1.0
    ) {
        self.key = key
        self.category = category
        self.identifier = identifier
        self.unit = unit
        self.unitLabel = unitLabel
        self.isCumulative = isCumulative
        self.scale = scale
    }
}

enum HealthKitCatalog {
    static func quantitySpecs(for categories: Set<HealthCategory>) -> [QuantityMetricSpec] {
        var specs: [QuantityMetricSpec] = []
        let bpm = HKUnit.count().unitDivided(by: .minute())
        let mmolPerL = HKUnit.moleUnit(with: .milli, molarMass: HKUnitMolarMassBloodGlucose).unitDivided(by: .liter())
        let vo2Unit = HKUnit.literUnit(with: .milli)
            .unitDivided(by: HKUnit.gramUnit(with: .kilo).unitMultiplied(by: .minute()))

        if categories.contains(.activity) {
            specs.append(contentsOf: [
                QuantityMetricSpec(key: "steps", category: .activity, identifier: .stepCount, unit: .count(), unitLabel: "步", isCumulative: true),
                QuantityMetricSpec(key: "active_energy", category: .activity, identifier: .activeEnergyBurned, unit: .kilocalorie(), unitLabel: "kcal", isCumulative: true),
                QuantityMetricSpec(key: "basal_energy", category: .activity, identifier: .basalEnergyBurned, unit: .kilocalorie(), unitLabel: "kcal", isCumulative: true),
                QuantityMetricSpec(key: "exercise_time", category: .activity, identifier: .appleExerciseTime, unit: .minute(), unitLabel: "min", isCumulative: true),
                QuantityMetricSpec(key: "stand_time", category: .activity, identifier: .appleStandTime, unit: .minute(), unitLabel: "min", isCumulative: true),
                QuantityMetricSpec(key: "distance_walking_running", category: .activity, identifier: .distanceWalkingRunning, unit: .meter(), unitLabel: "m", isCumulative: true),
                QuantityMetricSpec(key: "distance_cycling", category: .activity, identifier: .distanceCycling, unit: .meter(), unitLabel: "m", isCumulative: true),
                QuantityMetricSpec(key: "flights_climbed", category: .activity, identifier: .flightsClimbed, unit: .count(), unitLabel: "层", isCumulative: true),
                QuantityMetricSpec(key: "time_in_daylight", category: .activity, identifier: .timeInDaylight, unit: .minute(), unitLabel: "min", isCumulative: true),
            ])
        }

        if categories.contains(.heart) {
            specs.append(contentsOf: [
                QuantityMetricSpec(key: "heart_rate", category: .heart, identifier: .heartRate, unit: bpm, unitLabel: "bpm", isCumulative: false),
                QuantityMetricSpec(key: "resting_heart_rate", category: .heart, identifier: .restingHeartRate, unit: bpm, unitLabel: "bpm", isCumulative: false),
                QuantityMetricSpec(key: "hrv_sdnn", category: .heart, identifier: .heartRateVariabilitySDNN, unit: .secondUnit(with: .milli), unitLabel: "ms", isCumulative: false),
                QuantityMetricSpec(key: "walking_heart_rate_average", category: .heart, identifier: .walkingHeartRateAverage, unit: bpm, unitLabel: "bpm", isCumulative: false),
                QuantityMetricSpec(key: "heart_rate_recovery_one_minute", category: .heart, identifier: .heartRateRecoveryOneMinute, unit: bpm, unitLabel: "bpm", isCumulative: false),
            ])
        }

        if categories.contains(.sleep) {
            specs.append(QuantityMetricSpec(key: "sleeping_wrist_temperature", category: .sleep, identifier: .appleSleepingWristTemperature, unit: .degreeCelsius(), unitLabel: "°C", isCumulative: false))
            if #available(iOS 18.0, *) {
                specs.append(QuantityMetricSpec(key: "sleeping_breathing_disturbances", category: .sleep, identifier: .appleSleepingBreathingDisturbances, unit: .count(), unitLabel: "次/时", isCumulative: false))
            }
        }

        if categories.contains(.vitals) {
            specs.append(contentsOf: [
                QuantityMetricSpec(key: "oxygen_saturation", category: .vitals, identifier: .oxygenSaturation, unit: .percent(), unitLabel: "%", isCumulative: false, scale: 100.0),
                QuantityMetricSpec(key: "respiratory_rate", category: .vitals, identifier: .respiratoryRate, unit: bpm, unitLabel: "次/分", isCumulative: false),
                QuantityMetricSpec(key: "body_temperature", category: .vitals, identifier: .bodyTemperature, unit: .degreeCelsius(), unitLabel: "°C", isCumulative: false),
                QuantityMetricSpec(key: "blood_pressure_systolic", category: .vitals, identifier: .bloodPressureSystolic, unit: .millimeterOfMercury(), unitLabel: "mmHg", isCumulative: false),
                QuantityMetricSpec(key: "blood_pressure_diastolic", category: .vitals, identifier: .bloodPressureDiastolic, unit: .millimeterOfMercury(), unitLabel: "mmHg", isCumulative: false),
                QuantityMetricSpec(key: "blood_glucose", category: .vitals, identifier: .bloodGlucose, unit: mmolPerL, unitLabel: "mmol/L", isCumulative: false),
            ])
        }

        if categories.contains(.body) {
            specs.append(contentsOf: [
                QuantityMetricSpec(key: "body_mass", category: .body, identifier: .bodyMass, unit: .gramUnit(with: .kilo), unitLabel: "kg", isCumulative: false),
                QuantityMetricSpec(key: "body_fat_percentage", category: .body, identifier: .bodyFatPercentage, unit: .percent(), unitLabel: "%", isCumulative: false, scale: 100.0),
                QuantityMetricSpec(key: "bmi", category: .body, identifier: .bodyMassIndex, unit: .count(), unitLabel: "", isCumulative: false),
                QuantityMetricSpec(key: "lean_body_mass", category: .body, identifier: .leanBodyMass, unit: .gramUnit(with: .kilo), unitLabel: "kg", isCumulative: false),
                QuantityMetricSpec(key: "height", category: .body, identifier: .height, unit: .meterUnit(with: .centi), unitLabel: "cm", isCumulative: false),
                QuantityMetricSpec(key: "waist_circumference", category: .body, identifier: .waistCircumference, unit: .meterUnit(with: .centi), unitLabel: "cm", isCumulative: false),
                QuantityMetricSpec(key: "vo2_max", category: .body, identifier: .vo2Max, unit: vo2Unit, unitLabel: "mL/kg/min", isCumulative: false),
            ])
        }

        if categories.contains(.nutrition) {
            specs.append(contentsOf: [
                QuantityMetricSpec(key: "dietary_water", category: .nutrition, identifier: .dietaryWater, unit: .literUnit(with: .milli), unitLabel: "mL", isCumulative: true),
                QuantityMetricSpec(key: "dietary_energy", category: .nutrition, identifier: .dietaryEnergyConsumed, unit: .kilocalorie(), unitLabel: "kcal", isCumulative: true),
                QuantityMetricSpec(key: "dietary_protein", category: .nutrition, identifier: .dietaryProtein, unit: .gram(), unitLabel: "g", isCumulative: true),
                QuantityMetricSpec(key: "dietary_carbohydrates", category: .nutrition, identifier: .dietaryCarbohydrates, unit: .gram(), unitLabel: "g", isCumulative: true),
                QuantityMetricSpec(key: "dietary_fat_total", category: .nutrition, identifier: .dietaryFatTotal, unit: .gram(), unitLabel: "g", isCumulative: true),
                QuantityMetricSpec(key: "dietary_fiber", category: .nutrition, identifier: .dietaryFiber, unit: .gram(), unitLabel: "g", isCumulative: true),
                QuantityMetricSpec(key: "dietary_caffeine", category: .nutrition, identifier: .dietaryCaffeine, unit: .gramUnit(with: .milli), unitLabel: "mg", isCumulative: true),
                QuantityMetricSpec(key: "alcoholic_beverages", category: .nutrition, identifier: .numberOfAlcoholicBeverages, unit: .count(), unitLabel: "杯", isCumulative: true),
            ])
        }

        if categories.contains(.hearingMobility) {
            specs.append(contentsOf: [
                QuantityMetricSpec(key: "environmental_audio_exposure", category: .hearingMobility, identifier: .environmentalAudioExposure, unit: .decibelAWeightedSoundPressureLevel(), unitLabel: "dB", isCumulative: false),
                QuantityMetricSpec(key: "headphone_audio_exposure", category: .hearingMobility, identifier: .headphoneAudioExposure, unit: .decibelAWeightedSoundPressureLevel(), unitLabel: "dB", isCumulative: false),
                QuantityMetricSpec(key: "walking_speed", category: .hearingMobility, identifier: .walkingSpeed, unit: HKUnit.meter().unitDivided(by: .second()), unitLabel: "m/s", isCumulative: false),
                QuantityMetricSpec(key: "walking_step_length", category: .hearingMobility, identifier: .walkingStepLength, unit: .meterUnit(with: .centi), unitLabel: "cm", isCumulative: false),
                QuantityMetricSpec(key: "walking_asymmetry_percentage", category: .hearingMobility, identifier: .walkingAsymmetryPercentage, unit: .percent(), unitLabel: "%", isCumulative: false, scale: 100.0),
                QuantityMetricSpec(key: "walking_double_support_percentage", category: .hearingMobility, identifier: .walkingDoubleSupportPercentage, unit: .percent(), unitLabel: "%", isCumulative: false, scale: 100.0),
                QuantityMetricSpec(key: "apple_walking_steadiness", category: .hearingMobility, identifier: .appleWalkingSteadiness, unit: .percent(), unitLabel: "%", isCumulative: false, scale: 100.0),
                QuantityMetricSpec(key: "six_minute_walk_test_distance", category: .hearingMobility, identifier: .sixMinuteWalkTestDistance, unit: .meter(), unitLabel: "m", isCumulative: false),
            ])
        }

        return specs
    }

    static func readTypes(for categories: Set<HealthCategory>) -> Set<HKObjectType> {
        var types = Set<HKObjectType>()
        for spec in quantitySpecs(for: categories) {
            if let qt = HKObjectType.quantityType(forIdentifier: spec.identifier) {
                types.insert(qt)
            }
        }
        if categories.contains(.heart) {
            let ids: [HKCategoryTypeIdentifier] = [
                .highHeartRateEvent, .lowHeartRateEvent, .irregularHeartRhythmEvent, .lowCardioFitnessEvent,
            ]
            for id in ids {
                if let ct = HKObjectType.categoryType(forIdentifier: id) { types.insert(ct) }
            }
            if #available(iOS 26.2, *), let ht = HKObjectType.categoryType(forIdentifier: .hypertensionEvent) {
                types.insert(ht)
            }
            types.insert(HKObjectType.electrocardiogramType())
        }
        if categories.contains(.sleep) {
            if let ct = HKObjectType.categoryType(forIdentifier: .sleepAnalysis) { types.insert(ct) }
            if let rr = HKObjectType.quantityType(forIdentifier: .respiratoryRate) { types.insert(rr) }
            if #available(iOS 18.0, *), let apnea = HKObjectType.categoryType(forIdentifier: .sleepApneaEvent) {
                types.insert(apnea)
            }
        }
        if categories.contains(.workouts) {
            types.insert(HKObjectType.workoutType())
            types.insert(HKSeriesType.workoutRoute())
            let workoutQIds: [HKQuantityTypeIdentifier] = [
                .heartRate, .runningPower, .cyclingPower, .runningStrideLength, .runningSpeed,
            ]
            for id in workoutQIds {
                if let qt = HKObjectType.quantityType(forIdentifier: id) { types.insert(qt) }
            }
            if #available(iOS 18.0, *) {
                if let effort = HKObjectType.quantityType(forIdentifier: .workoutEffortScore) {
                    types.insert(effort)
                }
                if let estEffort = HKObjectType.quantityType(forIdentifier: .estimatedWorkoutEffortScore) {
                    types.insert(estEffort)
                }
            }
        }
        if categories.contains(.hearingMobility) {
            types.insert(HKObjectType.audiogramSampleType())
            let ids: [HKCategoryTypeIdentifier] = [
                .environmentalAudioExposureEvent, .headphoneAudioExposureEvent, .appleWalkingSteadinessEvent,
            ]
            for id in ids {
                if let ct = HKObjectType.categoryType(forIdentifier: id) { types.insert(ct) }
            }
        }
        if categories.contains(.mindfulness) {
            let ids: [HKCategoryTypeIdentifier] = [
                .mindfulSession,
                .fatigue, .headache, .fever, .coughing, .soreThroat, .nausea, .shortnessOfBreath,
                .rapidPoundingOrFlutteringHeartbeat, .skippedHeartbeat, .chestTightnessOrPain,
                .dizziness, .abdominalCramps, .bloating, .diarrhea, .constipation, .heartburn,
                .lowerBackPain, .generalizedBodyAche, .chills, .runnyNose, .sinusCongestion,
                .sleepChanges, .appetiteChanges, .moodChanges, .nightSweats,
            ]
            for id in ids {
                if let ct = HKObjectType.categoryType(forIdentifier: id) { types.insert(ct) }
            }
            if #available(iOS 18.0, *) {
                types.insert(HKObjectType.stateOfMindType())
                types.insert(HKScoredAssessmentType(.GAD7))
                types.insert(HKScoredAssessmentType(.PHQ9))
            }
        }
        if categories.contains(.cycle) {
            let ids: [HKCategoryTypeIdentifier] = [.menstrualFlow, .intermenstrualBleeding, .ovulationTestResult, .cervicalMucusQuality]
            for id in ids {
                if let ct = HKObjectType.categoryType(forIdentifier: id) { types.insert(ct) }
            }
        }
        if categories.contains(.medications) {
            if #available(iOS 26.0, *) {
                // HKMedicationDoseEventType 禁止显式传入 HealthKit 授权接口（readingAuthorizationAllowed == false），
                // 仅需对 HKUserAnnotatedMedicationType 申请逐项授权，对应的服药记录读取权限会自动继承。
                types.insert(HKObjectType.userAnnotatedMedicationType())
            }
        }
        return types
    }

    /// 返回可用于 HKSampleQuery 探测历史起点的样本类型（包含不直接传入授权接口、但可正常查询的用药剂量事件）。
    static func queryableSampleTypes(for categories: Set<HealthCategory>) -> [HKSampleType] {
        var sampleTypes = readTypes(for: categories).compactMap { $0 as? HKSampleType }
        if categories.contains(.medications) {
            if #available(iOS 26.0, *) {
                sampleTypes.append(HKObjectType.medicationDoseEventType())
            }
        }
        return sampleTypes
    }
}

struct ParsedPairingPayload: Equatable {
    let serverURL: String
    let code: String
}

enum PairingLinkParser {
    static func parse(qrOrText raw: String) -> ParsedPairingPayload? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let components = URLComponents(string: trimmed),
              components.scheme?.lowercased() == "healthlens",
              components.host?.lowercased() == "pair" else {
            return nil
        }
        let server = components.queryItems?.first(where: { $0.name == "server" })?.value?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let code = components.queryItems?.first(where: { $0.name == "code" })?.value
        guard let server, !server.isEmpty,
              let normalizedCode = normalizeCode(code ?? "") else {
            return nil
        }
        return ParsedPairingPayload(serverURL: normalizeServerURL(server), code: normalizedCode)
    }

    static func normalizeServerURL(_ raw: String) -> String {
        var s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if !s.contains("://") {
            s = "https://" + s
        }
        while s.hasSuffix("/") {
            s.removeLast()
        }
        return s
    }

    static func normalizeCode(_ raw: String) -> String? {
        let cleaned = raw.uppercased().filter { $0.isLetter || $0.isNumber }
        guard cleaned.count == 8 else { return nil }
        let idx = cleaned.index(cleaned.startIndex, offsetBy: 4)
        return "\(cleaned[..<idx])-\(cleaned[idx...])"
    }
}
