import CoreLocation
import HealthKit
import MapKit
import XCTest
@testable import HealthLens

final class HealthLensCoreTests: XCTestCase {
    func testPairingLinkParserValidatesAndNormalizes() {
        let parsed = PairingLinkParser.parse(
            qrOrText: "healthlens://pair?server=https%3A%2F%2Fhealth.ccrui.cn%2F&code=hl7k9m2p"
        )
        XCTAssertEqual(
            parsed,
            ParsedPairingPayload(serverURL: "https://health.ccrui.cn", code: "HL7K-9M2P")
        )

        XCTAssertNil(PairingLinkParser.parse(qrOrText: "https://example.com"))
        XCTAssertNil(PairingLinkParser.parse(qrOrText: "healthlens://pair?server=https://a.com&code=123"))
        XCTAssertEqual(PairingLinkParser.normalizeServerURL("health.ccrui.cn/"), "https://health.ccrui.cn")
    }

    func testSleepStageMergerDeduplicatesOverlappingDevices() {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = TimeZone(identifier: "Asia/Shanghai")!
        let bedStart = cal.date(from: DateComponents(year: 2026, month: 12, day: 20, hour: 23, minute: 0))!
        let segs = [
            // Apple Watch + iPhone overlapping core sleep segment
            RawSleepSegment(stage: .core, start: bedStart, end: bedStart.addingTimeInterval(3600)),
            RawSleepSegment(stage: .core, start: bedStart.addingTimeInterval(1800), end: bedStart.addingTimeInterval(5400)),
            RawSleepSegment(stage: .deep, start: bedStart.addingTimeInterval(5400), end: bedStart.addingTimeInterval(9000)),
            RawSleepSegment(stage: .rem, start: bedStart.addingTimeInterval(9000), end: bedStart.addingTimeInterval(12600)),
            RawSleepSegment(stage: .awake, start: bedStart.addingTimeInterval(12600), end: bedStart.addingTimeInterval(13500)),
        ]

        let sessions = SleepStageMerger.mergeOvernightSessions(segments: segs, calendar: cal)
        XCTAssertEqual(sessions.count, 1)
        let night = sessions[0]
        XCTAssertTrue(night.isPrimary)
        XCTAssertEqual(night.date, "2026-12-21")
        XCTAssertEqual(night.coreSec, 5400) // 1.5h deduplicated instead of 2h
        XCTAssertEqual(night.deepSec, 3600)
        XCTAssertEqual(night.remSec, 3600)
        XCTAssertEqual(night.awakeSec, 900)
        XCTAssertEqual(night.asleepSec, 12600)
        XCTAssertEqual(night.inBedSec, 13500)
        XCTAssertEqual(night.efficiency, 93.3)
    }

    func testSleepStageMergerSplitsNightSleepAndDaytimeNap() {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = TimeZone(identifier: "Asia/Shanghai")!
        let nightStart = cal.date(from: DateComponents(year: 2026, month: 12, day: 21, hour: 0, minute: 54))!
        let nightEnd = cal.date(from: DateComponents(year: 2026, month: 12, day: 21, hour: 7, minute: 55))!
        let napStart = cal.date(from: DateComponents(year: 2026, month: 12, day: 21, hour: 13, minute: 0))!
        let napEnd = cal.date(from: DateComponents(year: 2026, month: 12, day: 21, hour: 13, minute: 30))!

        let sessions = SleepStageMerger.mergeOvernightSessions(
            segments: [
                RawSleepSegment(stage: .core, start: nightStart, end: nightEnd),
                RawSleepSegment(stage: .asleepUnspecified, start: napStart, end: napEnd),
            ],
            calendar: cal
        )
        XCTAssertEqual(sessions.count, 2)
        let primary = sessions.first(where: \.isPrimary)
        let nap = sessions.first(where: { !$0.isPrimary })
        XCTAssertNotNil(primary)
        XCTAssertNotNil(nap)
        XCTAssertEqual(primary?.date, "2026-12-21")
        XCTAssertEqual(primary?.endAt, Int64(nightEnd.timeIntervalSince1970 * 1000))
        XCTAssertEqual(nap?.date, "2026-12-21")
        XCTAssertEqual(nap?.asleepSec, 1800)
        XCTAssertEqual(nap?.endAt, Int64(napEnd.timeIntervalSince1970 * 1000))
    }

    func testGzipProducesValidRFC1952Header() throws {
        let payload = Data(String(repeating: "{\"metric\":\"steps\",\"sum\":8420}", count: 20).utf8)
        let compressed = try XCTUnwrap(payload.gzipped())
        XCTAssertGreaterThan(compressed.count, 10)
        XCTAssertLessThan(compressed.count, payload.count)
        XCTAssertEqual(compressed[0], 0x1F)
        XCTAssertEqual(compressed[1], 0x8B)
    }

    func testSyncStateStoreRetryQueueDeduplicatesByBatchId() {
        let suiteName = "hl_test_\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let store = SyncStateStore(defaults: defaults, prefix: "t_")
        let b1 = SyncUploadBatch(
            batchId: "b-1",
            syncRequestId: nil,
            categories: ["activity"],
            dailyMetrics: [],
            hourlyMetrics: [],
            sleepSessions: [],
            workouts: [],
            samples: [],
            deletedIds: [],
            reconcileDates: [],
            backfillProgress: 8,
            backfillDone: false
        )
        store.enqueuePendingBatch(b1)
        store.enqueuePendingBatch(b1)
        XCTAssertEqual(store.loadPendingBatches().count, 1)

        let anchorStart = Date(timeIntervalSince1970: 1_798_000_000)
        let earliest = anchorStart.addingTimeInterval(-1000 * 86_400)
        store.backfillEarliestDate = earliest
        store.backfillAnchorStartDate = anchorStart
        store.backfillCursorDate = anchorStart
        XCTAssertEqual(store.backfillProgress, 0)
        XCTAssertFalse(store.backfillDone)

        store.backfillCursorDate = anchorStart.addingTimeInterval(-500 * 86_400)
        XCTAssertEqual(store.backfillProgress, 50)
        XCTAssertFalse(store.backfillDone)

        store.backfillCursorDate = earliest
        store.backfillDone = true
        XCTAssertEqual(store.backfillProgress, 100)
        XCTAssertTrue(store.backfillDone)

        store.resetBackfill()
        XCTAssertEqual(store.backfillProgress, 0)
        XCTAssertFalse(store.backfillDone)
        XCTAssertFalse(store.hasAnyAnchors)
    }

    func testLocationFenceMatcherPicksClosestOverlappingFence() {
        let home = LocationPlaceFence(label: "家", latitude: 31.2304, longitude: 121.4737, radiusMeters: 300)
        let coffee = LocationPlaceFence(label: "楼下咖啡", latitude: 31.2308, longitude: 121.4740, radiusMeters: 150)

        // 紧邻咖啡店中心（同时在两个围栏内），应取中心距离更近的标签
        XCTAssertEqual(
            LocationFenceMatcher.matchLabel(latitude: 31.23082, longitude: 121.47402, fences: [home, coffee]),
            "楼下咖啡"
        )
        // 仅在家的围栏内
        XCTAssertEqual(
            LocationFenceMatcher.matchLabel(latitude: 31.2292, longitude: 121.4737, fences: [home, coffee]),
            "家"
        )
        // 离开围栏时排除刚离开的围栏 ID，避免边界漂移重新命中
        XCTAssertNil(
            LocationFenceMatcher.matchLabel(latitude: 31.2292, longitude: 121.4737, fences: [home, coffee], excludingId: home.id)
        )
        // 远离全部围栏返回 nil
        XCTAssertNil(
            LocationFenceMatcher.matchLabel(latitude: 30.2741, longitude: 120.1551, fences: [home, coffee])
        )
    }

    func testPlacemarkSemanticExtractorHandlesMunicipalityFallback() {
        let shanghai = PlacemarkSemanticExtractor.extract(
            country: "中国",
            administrativeArea: "上海市",
            locality: nil,
            subLocality: "徐汇区",
            areasOfInterest: ["漕河泾开发区"],
            thoroughfare: "宜山路",
            timeZoneIdentifier: "Asia/Shanghai",
            placeLabel: "公司"
        )
        XCTAssertEqual(shanghai.city, "上海市")
        XCTAssertEqual(shanghai.district, "徐汇区")
        XCTAssertEqual(shanghai.street, "宜山路")
        XCTAssertEqual(shanghai.landmark, "漕河泾开发区")
        XCTAssertEqual(shanghai.briefDetail, "漕河泾开发区")
        XCTAssertEqual(shanghai.placeLabel, "公司")
        XCTAssertEqual(shanghai.displaySummary, "上海市 徐汇区 · 公司")
    }

    func testNearbyPlaceExtractorFiltersRoundsSortsAndCapsAtFive() {
        let centerLat = 31.1712
        let centerLon = 121.4012
        // 约 1° 纬度 ≈ 111,000m，每 0.0001° ≈ 11.1m
        let candidates: [NearbyPlaceExtractor.RawCandidate] = [
            .init(name: "漕河泾开发区", category: .park, latitude: centerLat, longitude: centerLon), // 与当前 landmark 同名，应排除
            .init(name: "   ", category: .store, latitude: centerLat + 0.0001, longitude: centerLon), // 空名，应排除
            .init(name: "超远商场", category: .store, latitude: centerLat + 0.0030, longitude: centerLon), // > 250m (~333m)，应排除
            .init(name: "宜山路站", category: .publicTransport, latitude: centerLat + 0.00075, longitude: centerLon), // ~83m -> 80m
            .init(name: "宜山路站", category: .publicTransport, latitude: centerLat + 0.00140, longitude: centerLon), // 同名较远，应去重
            .init(name: "星巴克", category: .cafe, latitude: centerLat + 0.00035, longitude: centerLon), // ~39m -> 40m
            .init(name: "漕河泾公园", category: .park, latitude: centerLat + 0.00110, longitude: centerLon), // ~122m -> 120m
            .init(name: "华鑫天地", category: .store, latitude: centerLat + 0.00160, longitude: centerLon), // ~178m -> 180m
            .init(name: "运动馆", category: .fitnessCenter, latitude: centerLat + 0.00190, longitude: centerLon), // ~211m -> 210m
            .init(name: "第六个地标", category: nil, latitude: centerLat + 0.00210, longitude: centerLon), // ~233m，超过上限 5 条被截断
        ]

        let places = NearbyPlaceExtractor.extract(
            from: candidates,
            centerLatitude: centerLat,
            centerLongitude: centerLon,
            excludingLandmark: "漕河泾开发区"
        )
        XCTAssertEqual(places.count, 5)
        XCTAssertEqual(places.map(\.name), ["星巴克", "宜山路站", "漕河泾公园", "华鑫天地", "运动馆"])
        XCTAssertEqual(places.map(\.distanceM), [40, 80, 120, 180, 210])
        XCTAssertEqual(places[0].category, "咖啡茶饮")
        XCTAssertEqual(places[1].category, "公共交通")
        XCTAssertEqual(places[2].category, "公园")
        XCTAssertEqual(places[4].category, "运动健身")
        XCTAssertNil(NearbyPlaceExtractor.localizedCategory(for: nil))
    }

    func testSyncAggregateFingerprinterFiltersUnchangedAndGroupsSleepAtomicallyByDate() {
        let d1 = DailyMetricPayload(date: "2026-12-21", metric: "steps", category: "activity", unit: "步", sum: 9000, avg: nil, min: nil, max: nil, latest: 9000, sampleCount: 1)
        let d2 = DailyMetricPayload(date: "2026-12-22", metric: "steps", category: "activity", unit: "步", sum: 3200, avg: nil, min: nil, max: nil, latest: 3200, sampleCount: 1)
        let h1 = HourlyMetricPayload(hourStart: 1_798_000_000_000, localDate: "2026-12-22", metric: "steps", category: "activity", unit: "步", sum: 400, avg: nil, min: nil, max: nil, sampleCount: 1)
        let primarySleep = SleepSessionPayload(
            id: "sleep:2026-12-22:primary",
            date: "2026-12-22",
            isPrimary: true,
            startAt: 1000,
            endAt: 2000,
            inBedSec: 25200,
            asleepSec: 24000,
            deepSec: 5000,
            remSec: 5000,
            coreSec: 14000,
            awakeSec: 1200,
            efficiency: 95.2,
            avgHr: 55,
            minHr: 48,
            avgHrv: 60,
            wristTempDelta: nil,
            respiratoryRate: nil,
            breathingDisturbances: nil,
            stages: []
        )
        let napSleep = SleepSessionPayload(
            id: "sleep:2026-12-22:nap:3000",
            date: "2026-12-22",
            isPrimary: false,
            startAt: 3000,
            endAt: 4000,
            inBedSec: 1800,
            asleepSec: 1800,
            deepSec: 0,
            remSec: 0,
            coreSec: 1800,
            awakeSec: 0,
            efficiency: 100,
            avgHr: 64,
            minHr: 60,
            avgHrv: nil,
            wristTempDelta: nil,
            respiratoryRate: nil,
            breathingDisturbances: nil,
            stages: []
        )

        // 首次采集全部保留
        let first = SyncAggregateFingerprinter.filter(
            dailyMetrics: [d1, d2],
            hourlyMetrics: [h1],
            sleepSessions: [primarySleep],
            existingFingerprints: [:],
            filterUnchanged: true
        )
        XCTAssertEqual(first.dailyMetrics.count, 2)
        XCTAssertEqual(first.hourlyMetrics.count, 1)
        XCTAssertEqual(first.sleepSessions.count, 1)

        // 完全未变化时全部过滤为 0
        let second = SyncAggregateFingerprinter.filter(
            dailyMetrics: [d1, d2],
            hourlyMetrics: [h1],
            sleepSessions: [primarySleep],
            existingFingerprints: first.updatedFingerprints,
            filterUnchanged: true
        )
        XCTAssertTrue(second.dailyMetrics.isEmpty)
        XCTAssertTrue(second.hourlyMetrics.isEmpty)
        XCTAssertTrue(second.sleepSessions.isEmpty)

        // 当天步数变化 + 同日新增午睡：仅传变化步数 + 该日完整主睡眠与午睡（原子整天），未变昨日步数跳过
        let d2Updated = DailyMetricPayload(date: "2026-12-22", metric: "steps", category: "activity", unit: "步", sum: 3650, avg: nil, min: nil, max: nil, latest: 3650, sampleCount: 1)
        let third = SyncAggregateFingerprinter.filter(
            dailyMetrics: [d1, d2Updated],
            hourlyMetrics: [h1],
            sleepSessions: [primarySleep, napSleep],
            existingFingerprints: first.updatedFingerprints,
            filterUnchanged: true
        )
        XCTAssertEqual(third.dailyMetrics.map(\.date), ["2026-12-22"])
        XCTAssertTrue(third.hourlyMetrics.isEmpty)
        XCTAssertEqual(third.sleepSessions.count, 2)

        // 过期键裁剪：超过 45 天的旧日期指纹自动淘汰
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = TimeZone(identifier: "Asia/Shanghai")!
        let refNow = cal.date(from: DateComponents(year: 2026, month: 12, day: 22))!
        let pruned = SyncAggregateFingerprinter.prune(
            [
                "d:2026-10-01:steps": "old",
                "d:2026-12-20:steps": "fresh",
                "s:2026-10-15": "old_sleep",
                "s:2026-12-22": "fresh_sleep",
            ],
            keepingDays: 45,
            now: refNow,
            calendar: cal
        )
        XCTAssertEqual(Set(pruned.keys), ["d:2026-12-20:steps", "s:2026-12-22"])
    }

    func testLocationReportDeduplicatorThrottlesSignificantChangeOnly() {
        let t0 = Date(timeIntervalSince1970: 1_798_000_000)

        // 60 秒内同位置（<150m）且标签未变的 significant_change 应跳过
        XCTAssertFalse(
            LocationReportDeduplicator.shouldUpload(
                source: .significantChange,
                latitude: 31.23041,
                longitude: 121.47371,
                placeLabel: "家",
                recordedAt: t0.addingTimeInterval(60),
                lastUploadedLatitude: 31.2304,
                lastUploadedLongitude: 121.4737,
                lastUploadedPlaceLabel: "家",
                lastUploadedAt: t0
            )
        )
        // 标签变化时立即放行
        XCTAssertTrue(
            LocationReportDeduplicator.shouldUpload(
                source: .significantChange,
                latitude: 31.23041,
                longitude: 121.47371,
                placeLabel: nil,
                recordedAt: t0.addingTimeInterval(60),
                lastUploadedLatitude: 31.2304,
                lastUploadedLongitude: 121.4737,
                lastUploadedPlaceLabel: "家",
                lastUploadedAt: t0
            )
        )
        // 按需静默刷新始终放行
        XCTAssertTrue(
            LocationReportDeduplicator.shouldUpload(
                source: .onDemand,
                latitude: 31.23041,
                longitude: 121.47371,
                placeLabel: "家",
                recordedAt: t0.addingTimeInterval(10),
                lastUploadedLatitude: 31.2304,
                lastUploadedLongitude: 121.4737,
                lastUploadedPlaceLabel: "家",
                lastUploadedAt: t0
            )
        )
    }

    func testLocationStateStoreSingleSlotAndHealthKitExclusion() {
        XCTAssertFalse(HealthCategory.defaultSet.contains(.location))
        XCTAssertTrue(HealthKitCatalog.readTypes(for: [.location]).isEmpty)

        let suiteName = "hl_loc_test_\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let store = SyncStateStore(defaults: defaults, prefix: "t_")
        XCTAssertFalse(store.recordBriefVisits)

        let snap1 = LocationSnapshotPayload(
            recordedAt: 1000,
            source: .significantChange,
            latitude: 31.23,
            longitude: 121.47,
            horizontalAccuracyM: 30,
            country: "中国",
            region: "上海市",
            city: "上海市",
            district: "黄浦区",
            street: nil,
            landmark: nil,
            nearbyPlaces: nil,
            placeLabel: nil,
            locationTimezone: "Asia/Shanghai"
        )
        let snap2 = LocationSnapshotPayload(
            recordedAt: 2000,
            source: .significantChange,
            latitude: 30.27,
            longitude: 120.15,
            horizontalAccuracyM: 25,
            country: "中国",
            region: "浙江省",
            city: "杭州市",
            district: "西湖区",
            street: nil,
            landmark: nil,
            nearbyPlaces: nil,
            placeLabel: nil,
            locationTimezone: "Asia/Shanghai"
        )
        store.savePendingLocationReport(LocationReportRequest(syncRequestId: nil, current: snap1, visits: [], clearVisits: nil))
        store.savePendingLocationReport(LocationReportRequest(syncRequestId: nil, current: snap2, visits: [], clearVisits: nil))

        // 单槽覆盖只保留最新快照
        XCTAssertEqual(store.pendingLocationReport?.current?.city, "杭州市")
        XCTAssertEqual(store.pendingLocationReport?.current?.recordedAt, 2000)

        // 离线关闭停留点后，既保留待传最新位置，又不被后续空停留上报冲掉 clearVisits
        store.savePendingLocationReport(LocationReportRequest(syncRequestId: nil, current: nil, visits: [], clearVisits: true))
        XCTAssertEqual(store.pendingLocationReport?.clearVisits, true)
        XCTAssertEqual(store.pendingLocationReport?.current?.city, "杭州市")
        store.savePendingLocationReport(LocationReportRequest(syncRequestId: nil, current: snap1, visits: [], clearVisits: nil))
        XCTAssertEqual(store.pendingLocationReport?.clearVisits, true)
        XCTAssertEqual(store.pendingLocationReport?.current?.city, "上海市")

        store.resetAll()
        XCTAssertNil(store.pendingLocationReport)
    }

    func testChinaCoordinateConverterAlignsMainlandAndSkipsOutsideRegions() {
        // 中国大陆（上海、深圳）：存在 200~1000m 合法偏移，且反解精度 < 0.5 米
        let mainlandPoints: [(Double, Double)] = [
            (31.2304, 121.4737), // 上海
            (22.5431, 114.0579), // 深圳福田
        ]
        for (lat, lon) in mainlandPoints {
            let gcj = ChinaCoordinateConverter.wgs84ToGcj02(latitude: lat, longitude: lon)
            let shift = CLLocation(latitude: lat, longitude: lon)
                .distance(from: CLLocation(latitude: gcj.latitude, longitude: gcj.longitude))
            XCTAssertGreaterThan(shift, 200)
            XCTAssertLessThan(shift, 1000)

            let recovered = ChinaCoordinateConverter.gcj02ToWgs84(latitude: gcj.latitude, longitude: gcj.longitude)
            let errorMeters = CLLocation(latitude: lat, longitude: lon)
                .distance(from: CLLocation(latitude: recovered.latitude, longitude: recovered.longitude))
            XCTAssertLessThan(errorMeters, 0.5)
        }

        // 港澳台与海外：不施加 GCJ-02 偏移
        let outsidePoints: [(Double, Double)] = [
            (22.3193, 114.1694),  // 香港
            (25.0330, 121.5654),  // 台北
            (35.6762, 139.6503),  // 东京
            (37.5665, 126.9780),  // 首尔
            (37.7749, -122.4194), // 旧金山
        ]
        for (lat, lon) in outsidePoints {
            let out = ChinaCoordinateConverter.wgs84ToGcj02(latitude: lat, longitude: lon)
            XCTAssertEqual(out.latitude, lat, accuracy: 1e-9)
            XCTAssertEqual(out.longitude, lon, accuracy: 1e-9)
        }

        // 显式 isoCountryCode 优先于粗略经纬度框
        let hkBorder = ChinaCoordinateConverter.gcj02ToWgs84(latitude: 22.52, longitude: 114.10, isoCountryCode: "HK")
        XCTAssertEqual(hkBorder.latitude, 22.52, accuracy: 1e-9)
        let cnBorder = ChinaCoordinateConverter.wgs84ToGcj02(latitude: 22.52, longitude: 114.10, isoCountryCode: "CN")
        XCTAssertNotEqual(cnBorder.latitude, 22.52)
    }

    func testMotionActivitySummarizerComputesSedentaryMinutesIgnoringBriefJitter() {
        let base = Date(timeIntervalSince1970: 1_798_500_000)
        // 0m 步行 10 分钟 -> 10m 静止 40 分钟 -> 50m 短暂晃动 45 秒（噪点不应重置久坐）-> 50m45s 静止至今（90m）
        let samples = [
            MotionActivitySample(startDate: base, activity: "walking", confidence: "high"),
            MotionActivitySample(startDate: base.addingTimeInterval(600), activity: "stationary", confidence: "high"),
            MotionActivitySample(startDate: base.addingTimeInterval(3000), activity: "walking", confidence: "medium"),
            MotionActivitySample(startDate: base.addingTimeInterval(3045), activity: "stationary", confidence: "high"),
        ]
        let now = base.addingTimeInterval(5400) // 90 分钟后
        let summary = MotionActivitySummarizer.summarize(samples: samples, now: now)
        XCTAssertEqual(summary.currentActivity, "stationary")
        // 连续久坐从 t=10m 到 t=90m 应为 80 分钟
        XCTAssertEqual(summary.stationaryMinutes, 80)
        XCTAssertEqual(summary.walkingMinutes24h, 11)
        XCTAssertEqual(summary.automotiveMinutes24h, 0)
    }

    func testWorkoutRouteDownsamplerAndSplitCalculator() {
        let start = Date(timeIntervalSince1970: 1_798_500_000)
        var locs: [CLLocation] = []
        // 模拟 400 个航点，每点向北移动 ~6.5 米（总计约 2.6 公里）
        for i in 0..<400 {
            let lat = 31.2300 + Double(i) * 0.0000585
            locs.append(CLLocation(
                coordinate: CLLocationCoordinate2D(latitude: lat, longitude: 121.4737),
                altitude: 10.0 + Double(i) * 0.05,
                horizontalAccuracy: 5,
                verticalAccuracy: 5,
                timestamp: start.addingTimeInterval(Double(i) * 2.0)
            ))
        }
        let downsampled = WorkoutRouteDownsampler.downsample(locations: locs, workoutStart: start, maxPoints: 300)
        XCTAssertEqual(downsampled.count, 300)
        XCTAssertEqual(downsampled.first?.tSec, 0)
        XCTAssertEqual(downsampled.last?.tSec, 798)

        let splits = WorkoutSplitCalculator.computeKmSplits(
            locations: locs,
            heartRates: [(start.addingTimeInterval(150), 152), (start.addingTimeInterval(500), 162)]
        )
        XCTAssertEqual(splits.count, 3) // 2 个整公里 + 1 个约 0.6km 余段
        XCTAssertEqual(splits[0].index, 1)
        XCTAssertEqual(splits[0].avgHr, 152)
    }

    func testCategoryPartitioningAndCommandIdempotencyStore() {
        let hkCases = Set(HealthCategory.healthKitCases)
        XCTAssertTrue(hkCases.contains(.medications))
        XCTAssertFalse(hkCases.contains(.location))
        XCTAssertFalse(hkCases.contains(.schedule))
        XCTAssertFalse(hkCases.contains(.alarms))
        XCTAssertFalse(hkCases.contains(.signals))
        XCTAssertTrue(HealthKitCatalog.readTypes(for: [.location, .schedule, .alarms, .signals]).isEmpty)

        let suiteName = "hl_cmd_test_\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let store = SyncStateStore(defaults: defaults, prefix: "t_")
        store.recordExecutedCommand(commandId: "cmd-1", nativeId: "native-1")
        XCTAssertEqual(store.executedNativeId(for: "cmd-1"), "native-1")

        // 超过 100 条离线信号自动保留最新 100 条
        for i in 0..<110 {
            store.enqueuePendingSignal(ContextSignalPayload(
                id: "sig-\(i)",
                source: "shortcut",
                signalKind: "custom",
                title: "t-\(i)",
                valueText: nil,
                note: nil,
                recordedAt: Int64(1000 + i),
                localDate: "2026-12-29"
            ))
        }
        XCTAssertEqual(store.pendingSignals.count, 100)
        XCTAssertEqual(store.pendingSignals.first?.id, "sig-10")

        // EventKit 原生 eventIdentifier 含冒号，提取基础 ID 时不得截断冒号前后的原生段，仅剥离 #occ: 后缀
        XCTAssertEqual(
            ScheduleManager.baseEventIdentifier(from: "STORE-123:EVENT-456"),
            "STORE-123:EVENT-456"
        )
        XCTAssertEqual(
            ScheduleManager.baseEventIdentifier(from: "STORE-123:EVENT-456#occ:1767000000000"),
            "STORE-123:EVENT-456"
        )
    }

    func testHealthKitAuthorizationValidationAcceptsAllCategories() async throws {
        guard HKHealthStore.isHealthDataAvailable() else { return }
        let store = HKHealthStore()

        // 验证每个健康分类单独以及全部 11 类合并时，均不向标准授权接口传入禁止授权的类型（如 HKMedicationDoseEventType）
        let casesToCheck: [Set<HealthCategory>] = HealthCategory.healthKitCases.map { [$0] }
            + [Set(HealthCategory.healthKitCases)]

        for categorySet in casesToCheck {
            let readTypes = HealthKitCatalog.readTypes(for: categorySet)
            let standardTypes = readTypes.filter { !$0.requiresPerObjectAuthorization() }
            let perObjectTypes = readTypes.filter { $0.requiresPerObjectAuthorization() }

            if #available(iOS 26.0, *) {
                XCTAssertFalse(
                    standardTypes.contains(HKObjectType.medicationDoseEventType()),
                    "HKMedicationDoseEventType 不得传入标准授权请求"
                )
                XCTAssertFalse(
                    perObjectTypes.contains(HKObjectType.medicationDoseEventType()),
                    "HKMedicationDoseEventType 不得传入逐项授权请求"
                )
                if categorySet.contains(.medications) {
                    XCTAssertEqual(perObjectTypes, [HKObjectType.userAnnotatedMedicationType()])
                }
            }

            if !standardTypes.isEmpty {
                // 调用真实 HealthKit 校验路径（与 requestAuthorization 共用 _validateAuthorizationRequestWithShareTypes:readTypes:）
                _ = try await store.statusForAuthorizationRequest(toShare: [], read: standardTypes)
            }
        }

        if #available(iOS 26.0, *) {
            let medSampleTypes = HealthKitCatalog.queryableSampleTypes(for: [.medications])
            XCTAssertTrue(medSampleTypes.contains(HKObjectType.medicationDoseEventType()))
        }
    }

    func testOppoHealthSignerAndAccountCryptoWorkDeterministically() throws {
        let secret = OppoHealthSigner.deriveHttpSecret()
        XCTAssertFalse(secret.isEmpty)

        let body = #"{"startTimestamp":1767000000000,"endTimestamp":1767086399999}"#
        let h1 = OppoHealthSigner.buildSignedHeaders(
            token: "tok_test",
            tokenAuthId: "auth_test",
            body: body,
            nonce: "0123456789abcdef0123456789abcdef",
            timestampMs: 1_767_000_000_000
        )
        let h2 = OppoHealthSigner.buildSignedHeaders(
            token: "tok_test",
            tokenAuthId: "auth_test",
            body: body,
            nonce: "0123456789abcdef0123456789abcdef",
            timestampMs: 1_767_000_000_000
        )
        XCTAssertEqual(h1["signature"], h2["signature"])
        XCTAssertFalse((h1["signature"] ?? "").isEmpty)
        XCTAssertEqual(h1["appid"], OppoHealthSigner.appId)
        XCTAssertEqual(h1["risk-sign"], "2")

        // AES-CTR + RSA-OAEP-SHA1 envelope round-trip for both web (16B) and native (32B) keys
        let sampleJson = #"{"hello":"healthlens","n":42}"#
        for keySize in [16, 32] {
            let env = try OppoAccountCrypto.makeEnvelope(plainText: sampleJson, keySize: keySize)
            XCTAssertEqual(env.envelope.split(separator: ".").count, 3)
            let opened = try OppoAccountCrypto.openEnvelope(envelope: env.envelope, key: env.key, iv: env.iv)
            XCTAssertEqual(String(data: opened, encoding: .utf8), sampleJson)
        }

        let gz = try OppoAccountCrypto.gzipCompress(Data(sampleJson.utf8))
        XCTAssertGreaterThan(gz.count, 10)
        XCTAssertEqual(gz[0], 0x1F)
        XCTAssertEqual(gz[1], 0x8B)
    }

    func testOppoPayloadParserUnitConversionsExpiryAndUnifiedBadge() {
        XCTAssertEqual(
            WearableSourceLabel.badgeText(for: WearableProviderDescriptor.oppo.displayName),
            "来自 OPPO 健康"
        )
        XCTAssertTrue(OppoPayloadParser.isTokenExpired(response: ["errorCode": 10101]))
        XCTAssertFalse(OppoPayloadParser.isTokenExpired(response: ["errorCode": 0]))

        // 步数卡路里毫千卡 -> 千卡
        let stepRecs = OppoPayloadParser.parseSteps([
            [
                "startTimestamp": 1_767_000_000_000,
                "endTimestamp": 1_767_003_600_000,
                "steps": 1200,
                "distance": 860,
                "calories": 54_000,
            ],
        ])
        XCTAssertEqual(stepRecs.first { $0.identifier == .stepCount }?.value, 1200)
        XCTAssertEqual(stepRecs.first { $0.identifier == .distanceWalkingRunning }?.value, 860)
        XCTAssertEqual(stepRecs.first { $0.identifier == .activeEnergyBurned }?.value, 54.0)

        // 体重克 -> 千克
        let weightRecs = OppoPayloadParser.parseWeight([
            ["measurementTime": 1_767_000_000_000, "weight": 68_500, "bodyFatRate": 18.5, "bmi": 22.1],
        ])
        XCTAssertEqual(weightRecs.first { $0.identifier == .bodyMass }?.value, 68.5)
        XCTAssertEqual(weightRecs.first { $0.identifier == .bodyFatPercentage }?.value, 0.185)
        XCTAssertEqual(weightRecs.first { $0.identifier == .bodyMassIndex }?.value, 22.1)

        // 血氧 98 -> 0.98
        let spo2Recs = OppoPayloadParser.parseBloodOxygen([
            ["dataCreatedTimestamp": 1_767_000_000_000, "bloodOxygenSaturationValue": 98],
        ])
        XCTAssertEqual(spo2Recs.first?.value, 0.98)

        // physical_mental_detail 内嵌 HRV 与压力兜底解析（startTimeOffset 单位为毫秒：1_800_000 = 30 分钟）
        let pmBaseMs: Int64 = 1_767_000_000_000
        let pmItems: [[String: Any]] = [
            [
                "startTimestamp": pmBaseMs,
                "dataList": [
                    ["startTimeOffset": 0, "hrv": 52, "stress": 45],
                    ["startTimeOffset": 1_800_000, "hrv": 60, "stress": 65],
                ],
            ],
        ]
        let hrvRecs = OppoPayloadParser.parseHrv([], physicalMentalItems: pmItems)
        XCTAssertEqual(hrvRecs.count, 2)
        XCTAssertEqual(hrvRecs[0].value, 52)
        XCTAssertEqual(
            hrvRecs[1].start.timeIntervalSince1970,
            Double(pmBaseMs + 1_800_000) / 1000.0,
            accuracy: 0.001
        )
        let stressParsed = OppoPayloadParser.parseStress(
            detailItems: [
                // 与 physical_mental_detail 相同时间戳的读数应按时间戳去重，不双计
                ["dataCreatedTimestamp": pmBaseMs, "stressValue": 45],
                // 超过当前时间 +15 分钟的异常未来时间戳应被丢弃
                ["dataCreatedTimestamp": Int64(Date().timeIntervalSince1970 * 1000) + 3_600_000, "stressValue": 99],
            ],
            statItems: [],
            physicalMentalItems: pmItems
        )
        XCTAssertEqual(stressParsed.daily.count, 1)
        XCTAssertEqual(stressParsed.daily[0].metric, "stress_score")
        XCTAssertEqual(stressParsed.daily[0].sampleCount, 2)
        XCTAssertEqual(stressParsed.daily[0].avg, 55)
        XCTAssertEqual(stressParsed.daily[0].sourceProvider, "oppo")
        XCTAssertEqual(stressParsed.daily[0].sourceName, "OPPO 健康")
        XCTAssertEqual(stressParsed.samples.map(\.startAt).sorted(), [pmBaseMs, pmBaseMs + 1_800_000])

        // 腕温绝对值 -> 相对个人均值温差
        let wristParsed = OppoPayloadParser.parseWristTemperature([
            ["startTimestamp": 1_767_000_000_000, "avgTemperature": 36.2],
            ["startTimestamp": 1_767_086_400_000, "avgTemperature": 36.8],
        ])
        XCTAssertEqual(wristParsed.daily.count, 2)
        XCTAssertEqual(wristParsed.daily[0].avg, -0.3)
        XCTAssertEqual(wristParsed.daily[1].avg, 0.3)
    }

    func testWearableSupplementMergePreservesNativeAppleWatchValues() {
        let nativeDaily = DailyMetricPayload(
            date: "2026-12-29",
            metric: "sleeping_wrist_temperature",
            category: "sleep",
            unit: "°C",
            sum: nil,
            avg: 0.15,
            min: 0.15,
            max: 0.15,
            latest: 0.15,
            sampleCount: 1
        )
        let nativeSleep = SleepSessionPayload(
            id: "sleep:2026-12-29:primary",
            date: "2026-12-29",
            isPrimary: true,
            startAt: 1000,
            endAt: 2000,
            inBedSec: 25200,
            asleepSec: 23400,
            deepSec: 5000,
            remSec: 5000,
            coreSec: 13400,
            awakeSec: 1800,
            efficiency: 92.9,
            avgHr: 55,
            minHr: 48,
            avgHrv: 62,
            wristTempDelta: 0.15, // Apple Watch 已有腕温
            respiratoryRate: 14.5,
            breathingDisturbances: nil, // 缺失，应由 OPPO 补充
            stages: []
        )

        var supp = WearableSyncOutput.empty(for: .oppo)
        supp.supplementDailyMetrics = [
            // 与原生同日同指标 -> 不应覆盖
            DailyMetricPayload(
                date: "2026-12-29",
                metric: "sleeping_wrist_temperature",
                category: "sleep",
                unit: "°C",
                sum: nil,
                avg: 0.99,
                min: 0.99,
                max: 0.99,
                latest: 0.99,
                sampleCount: 1,
                sourceProvider: "oppo",
                sourceName: "OPPO 健康"
            ),
            // 原生缺失的 stress_score -> 应补入
            DailyMetricPayload(
                date: "2026-12-29",
                metric: "stress_score",
                category: "mindfulness",
                unit: "分",
                sum: nil,
                avg: 44,
                min: 30,
                max: 60,
                latest: 40,
                sampleCount: 5,
                sourceProvider: "oppo",
                sourceName: "OPPO 健康"
            ),
        ]
        supp.supplementSleepFields["2026-12-29"] = WearableSleepSupplement(
            date: "2026-12-29",
            wristTempDelta: 0.99,
            breathingDisturbances: 2.8,
            provider: "oppo",
            sourceName: "OPPO 健康"
        )

        let merged = HealthKitManager.mergeWearableSupplements(
            dailyMetrics: [nativeDaily],
            sleepSessions: [nativeSleep],
            samples: [],
            supplements: [supp]
        )

        XCTAssertEqual(merged.dailyMetrics.count, 2)
        XCTAssertEqual(merged.dailyMetrics.first { $0.metric == "sleeping_wrist_temperature" }?.avg, 0.15)
        XCTAssertNil(merged.dailyMetrics.first { $0.metric == "sleeping_wrist_temperature" }?.sourceProvider)
        XCTAssertEqual(merged.dailyMetrics.first { $0.metric == "stress_score" }?.sourceProvider, "oppo")

        let mergedSleep = merged.sleepSessions[0]
        XCTAssertEqual(mergedSleep.wristTempDelta, 0.15) // 原生 Apple Watch 腕温未被覆盖
        XCTAssertEqual(mergedSleep.breathingDisturbances, 2.8) // 缺失的呼吸紊乱已由 OPPO 补齐
        XCTAssertNil(mergedSleep.supplementSources?["wristTempDelta"])
        XCTAssertEqual(mergedSleep.supplementSources?["breathingDisturbances"]?.provider, "oppo")
        XCTAssertEqual(mergedSleep.supplementSources?["breathingDisturbances"]?.sourceName, "OPPO 健康")
    }

    func testWearableHealthKitWriteTypesValidatedByRealHealthKit() async throws {
        guard HKHealthStore.isHealthDataAvailable() else { return }
        let store = HKHealthStore()

        let allWriteTypes = WearableHealthKitWriter.writeTypes(for: Set(HealthCategory.healthKitCases))
        XCTAssertFalse(allWriteTypes.isEmpty)

        // 严禁包含任何苹果禁止第三方写入的类型
        if let wristTemp = HKObjectType.quantityType(forIdentifier: .appleSleepingWristTemperature) {
            XCTAssertFalse(allWriteTypes.contains(wristTemp))
        }
        XCTAssertFalse(allWriteTypes.contains(HKObjectType.electrocardiogramType()))
        if let exTime = HKObjectType.quantityType(forIdentifier: .appleExerciseTime) {
            XCTAssertFalse(allWriteTypes.contains(exTime))
        }
        if let standTime = HKObjectType.quantityType(forIdentifier: .appleStandTime) {
            XCTAssertFalse(allWriteTypes.contains(standTime))
        }
        if #available(iOS 26.0, *) {
            XCTAssertFalse(allWriteTypes.contains(HKObjectType.medicationDoseEventType()))
        }

        // 血压收缩压与舒张压必须成对出现
        let vitalsWrite = WearableHealthKitWriter.writeTypes(for: [.vitals])
        let sys = try XCTUnwrap(HKObjectType.quantityType(forIdentifier: .bloodPressureSystolic))
        let dia = try XCTUnwrap(HKObjectType.quantityType(forIdentifier: .bloodPressureDiastolic))
        XCTAssertTrue(vitalsWrite.contains(sys))
        XCTAssertTrue(vitalsWrite.contains(dia))

        // 逐个分类及全量合并均通过真实 HealthKit 写权限校验
        let casesToCheck: [Set<HealthCategory>] = HealthCategory.healthKitCases.map { [$0] }
            + [Set(HealthCategory.healthKitCases)]
        for catSet in casesToCheck {
            let shareTypes = WearableHealthKitWriter.writeTypes(for: catSet)
            let readTypes = HealthKitCatalog.readTypes(for: catSet).filter { !$0.requiresPerObjectAuthorization() }
            if !shareTypes.isEmpty || !readTypes.isEmpty {
                _ = try await store.statusForAuthorizationRequest(toShare: shareTypes, read: readTypes)
            }
        }
    }

    func testOppoCloudEnvelopeParsingAndIntervalClamping() throws {
        // 1. extractRecords 支持自定义列表键与 recordList，且空壳元信息字典不误判为单条记录
        let customKeyBody: [String: Any] = [
            "heartRateDataList": [
                ["dataCreatedTimestamp": 1_767_000_000, "heartRateValue": 72],
            ],
            "lastTimestamp": 1_767_000_000_000,
        ]
        let extractedCustom = OppoPayloadParser.extractRecords(from: customKeyBody)
        XCTAssertEqual(extractedCustom.count, 1)

        let recordListBody: [String: Any] = [
            "recordList": [
                ["startTimestamp": 1_767_000_000_000, "steps": 500],
            ],
        ]
        XCTAssertEqual(OppoPayloadParser.extractRecords(from: recordListBody).count, 1)
        XCTAssertTrue(OppoPayloadParser.extractRecords(from: ["hasMore": false, "lastTimestamp": 0]).isEmpty)

        // 2. 心率 heartRateValue + 10 位 Unix 秒时间戳规范化
        let hrRecs = OppoPayloadParser.parseHeartRates([
            ["dataCreatedTimestamp": 1_767_000_000, "heartRateValue": 72, "heartRateType": 0],
            ["dataCreatedTimestamp": 1_767_000_600, "heartRateValue": 58, "heartRateType": 1],
        ])
        XCTAssertEqual(hrRecs.count, 2)
        XCTAssertEqual(hrRecs[0].identifier, .heartRate)
        XCTAssertEqual(hrRecs[0].value, 72)
        XCTAssertEqual(hrRecs[0].start.timeIntervalSince1970, 1_767_000_000, accuracy: 0.001)
        XCTAssertEqual(hrRecs[1].identifier, .restingHeartRate)
        XCTAssertEqual(hrRecs[1].value, 58)

        // 3. 运动版本列表提取 modifiedTime 数组
        let versions = OppoPayloadParser.extractVersionValues(from: [
            "modifiedTime": [1_767_000_000_000, 1_767_003_600_000],
        ])
        XCTAssertEqual(versions, [1_767_000_000_000, 1_767_003_600_000])

        // 4. 步数同一时间段多运动模式合并累加，保证唯一 syncIdentifier 且兼容 YYYYMMDD date 兜底
        let mergedSteps = OppoPayloadParser.parseSteps([
            [
                "startTimestamp": 1_767_000_000_000,
                "endTimestamp": 1_767_003_600_000,
                "sportMode": 1,
                "steps": 600,
                "distance": 420,
                "calories": 25_000,
            ],
            [
                "startTimestamp": 1_767_000_000_000,
                "endTimestamp": 1_767_003_600_000,
                "sportMode": 2,
                "steps": 400,
                "distance": 300,
                "calories": 20_000,
            ],
        ])
        let stepOnly = mergedSteps.filter { $0.identifier == .stepCount }
        XCTAssertEqual(stepOnly.count, 1)
        XCTAssertEqual(stepOnly[0].value, 1000)
        XCTAssertEqual(mergedSteps.first { $0.identifier == .distanceWalkingRunning }?.value, 720)
        XCTAssertEqual(mergedSteps.first { $0.identifier == .activeEnergyBurned }?.value, 45.0)

        let ymdSteps = OppoPayloadParser.parseSteps([["date": 20261229, "totalSteps": 5432]])
        XCTAssertEqual(ymdSteps.first { $0.identifier == .stepCount }?.value, 5432)

        // 5. 睡眠日统计兼容仅返回 YYYYMMDD + totalSleepTime，且同日保留最大总睡眠时长
        var sleepRecsMap: [Int: Int] = [:]
        let sleepRecs = OppoPayloadParser.parseSleep(
            dayStatItems: [
                ["date": 20261229, "totalSleepTime": 240, "totalDeepSleepTime": 60, "totalREMSleepTime": 60, "totalLightSleepTime": 120],
                ["date": 20261229, "totalSleepTime": 420, "totalDeepSleepTime": 100, "totalREMSleepTime": 90, "totalLightSleepTime": 230],
            ],
            stageMap: &sleepRecsMap
        )
        let totalMinutes = sleepRecs.reduce(0.0) { $0 + $1.end.timeIntervalSince($1.start) / 60.0 }
        XCTAssertEqual(totalMinutes, 420, accuracy: 0.1)

        // 6. HealthKit 写入时间窗口裁剪：当日 23:59:59 结束时间自动截断到 now，未来起点直接跳过
        let now = Date(timeIntervalSince1970: 1_767_040_000)
        let dayStart = now.addingTimeInterval(-36_000)
        let dayEndFuture = now.addingTimeInterval(36_000)
        let clamped = try XCTUnwrap(WearableHealthKitWriter.clampInterval(start: dayStart, end: dayEndFuture, now: now))
        XCTAssertEqual(clamped.start, dayStart)
        XCTAssertEqual(clamped.end, now)
        XCTAssertNil(WearableHealthKitWriter.clampInterval(start: now.addingTimeInterval(120), end: now.addingTimeInterval(3600), now: now))
    }

    func testSleepCalibrationReplacesOnlyConfirmedSegments() {
        let base: Int64 = 1_767_000_000_000
        var segments: [OppoPayloadParser.SleepSegment] = []
        var stats: [[String: Any]] = []
        for night in 0..<2 {
            let start = base + Int64(night) * 86_400_000
            var cursor = start
            for (code, minutes) in [(4, 100), (2, 80), (4, 130 + night), (1, 95), (3, 5)] {
                let end = cursor + Int64(minutes) * 60_000
                segments += OppoPayloadParser.sleepSegments([[
                    "startTimestamp": cursor, "endTimestamp": end, "sleepStatus": code,
                ]])
                cursor = end
            }
            stats.append([
                "startTimestamp": start, "endTimestamp": cursor, "totalSleepTime": 405 + night,
                "totalLightSleepTime": 230 + night, "totalDeepSleepTime": 80,
                "totalREMSleepTime": 95, "totalAwakeTime": 5,
            ])
        }
        var map: [Int: Int] = [:]
        let uncertain = OppoPayloadParser.parseSleep(segments: segments, dayStatItems: [stats[0]], stageMap: &map)
        XCTAssertTrue(uncertain.isEmpty)
        XCTAssertFalse(OppoPayloadParser.hasCalibratedCoreSleepStages(map))
        let result = OppoPayloadParser.parseSleep(segments: segments + segments, dayStatItems: stats, stageMap: &map)
        XCTAssertTrue(OppoPayloadParser.hasCalibratedCoreSleepStages(map))
        XCTAssertEqual(result.count, 10)
        XCTAssertEqual(result.first?.syncIdentifier, "oppo:sleep:1767000000000:1767006000000:4")
        XCTAssertEqual(result.first?.syncVersion, 2)
        XCTAssertEqual(result.prefix(5).map(\.value), [
            HKCategoryValueSleepAnalysis.asleepCore.rawValue, HKCategoryValueSleepAnalysis.asleepDeep.rawValue,
            HKCategoryValueSleepAnalysis.asleepCore.rawValue, HKCategoryValueSleepAnalysis.asleepREM.rawValue,
            HKCategoryValueSleepAnalysis.awake.rawValue,
        ])
        let nap = OppoPayloadParser.SleepSegment(startMs: base, endMs: base + 1_200_000, code: 4)
        let unknown = OppoPayloadParser.SleepSegment(startMs: nap.endMs, endMs: nap.endMs + 60_000, code: 99)
        let incremental = OppoPayloadParser.parseSleep(segments: [nap, unknown], dayStatItems: [], stageMap: &map)
        XCTAssertEqual(incremental.map(\.value), [HKCategoryValueSleepAnalysis.asleepCore.rawValue])
        XCTAssertTrue(OppoPayloadParser.hasCalibratedCoreSleepStages(map))

        // 含额外状态码（如 30 秒短暂清醒/辅助态）且分段与日统计有 2 分钟舍入差时，仍应稳定校准出深/浅/REM 核心分期
        var noisySegments: [OppoPayloadParser.SleepSegment] = []
        var noisyStats: [[String: Any]] = []
        for night in 0..<2 {
            let start = base + Int64(night + 5) * 86_400_000
            var cursor = start
            // code 4=浅睡 228m(差2m), 1=深睡 82m(差2m), 3=REM 94m(差1m), 0=30s额外状态码(未入日统计)
            let blocks: [(Int, Int64)] = [
                (4, 100 * 60_000), (1, 82 * 60_000), (0, 30_000),
                (4, Int64(128 + night) * 60_000), (3, 94 * 60_000),
            ]
            for (code, durMs) in blocks {
                let end = cursor + durMs
                noisySegments.append(.init(startMs: cursor, endMs: end, code: code))
                cursor = end
            }
            noisyStats.append([
                "startTimestamp": start, "endTimestamp": cursor, "totalSleepTime": 405 + night,
                "totalLightSleepTime": 230 + night, "totalDeepSleepTime": 80,
                "totalREMSleepTime": 95, "totalAwakeTime": 0,
            ])
        }
        var noisyMap: [Int: Int] = [:]
        let noisyOut = OppoPayloadParser.parseSleep(segments: noisySegments, dayStatItems: noisyStats, stageMap: &noisyMap)
        XCTAssertTrue(OppoPayloadParser.hasCalibratedCoreSleepStages(noisyMap))
        XCTAssertEqual(noisyMap[4], HKCategoryValueSleepAnalysis.asleepCore.rawValue)
        XCTAssertEqual(noisyMap[1], HKCategoryValueSleepAnalysis.asleepDeep.rawValue)
        XCTAssertEqual(noisyMap[3], HKCategoryValueSleepAnalysis.asleepREM.rawValue)
        XCTAssertNil(noisyMap[0])
        XCTAssertEqual(noisyOut.count, 8)
    }

    func testWearableSyncReportMergingDropsStaleFutureDates() {
        let nowMs: Int64 = 1_798_645_200_000 // 2026-12-30 UTC
        let prev = WearableSyncReport(
            providerId: "oppo_health",
            sourceName: "OPPO 健康",
            syncedAtMs: nowMs - 3_600_000,
            historyComplete: false,
            earliestDate: "2025-04-03",
            latestDate: "2029-07-22",
            totalWrittenToHealthKit: 100,
            totalDirectSupplements: 10,
            totalUnauthorizedSkipped: 0,
            lastRunWrittenCount: 100,
            lastRunSupplementCount: 10,
            groups: [
                WearableMetricGroupSummary(
                    id: WearableMetricGroupId.supplements.rawValue,
                    title: "其他补充指标",
                    destination: "direct",
                    fetchedCount: 10,
                    writtenCount: 10,
                    unauthorizedCount: 0,
                    earliestDate: "2025-04-03",
                    latestDate: "2029-07-22"
                ),
            ]
        )
        let current = WearableSyncReport(
            providerId: "oppo_health",
            sourceName: "OPPO 健康",
            syncedAtMs: nowMs,
            historyComplete: true,
            earliestDate: "2026-12-29",
            latestDate: "2026-12-30",
            totalWrittenToHealthKit: 5,
            totalDirectSupplements: 10,
            totalUnauthorizedSkipped: 0,
            lastRunWrittenCount: 5,
            lastRunSupplementCount: 0,
            groups: [
                WearableMetricGroupSummary(
                    id: WearableMetricGroupId.supplements.rawValue,
                    title: "其他补充指标",
                    destination: "direct",
                    fetchedCount: 10,
                    writtenCount: 10,
                    unauthorizedCount: 0,
                    earliestDate: "2026-12-29",
                    latestDate: "2026-12-30"
                ),
            ]
        )
        let merged = WearableSyncReport.merging(previous: prev, currentRun: current, resetHistory: false)
        XCTAssertEqual(merged.earliestDate, "2025-04-03")
        XCTAssertEqual(merged.latestDate, "2026-12-30")
        XCTAssertEqual(merged.groups.first?.latestDate, "2026-12-30")
    }

    func testOppoDebugSanitizerRedactsSensitiveFieldsAndCollectsKeys() {
        let raw: [String: Any] = [
            "ssoid": "user-secret-1",
            "deviceId": "dev-secret-2",
            "wristTempOffset": -30,
            "dataList": [
                ["tempValue": 36.4, "user_tag_id": "tag-secret"],
                ["tempValue": 36.5],
                ["tempValue": 36.6],
                ["tempValue": 36.7],
            ],
        ]
        let sanitized = OppoPayloadParser.sanitizeDebugValue(raw, maxArrayItems: 3) as? [String: Any]
        XCTAssertEqual(sanitized?["ssoid"] as? String, "<redacted>")
        XCTAssertEqual(sanitized?["deviceId"] as? String, "<redacted>")
        XCTAssertEqual(sanitized?["wristTempOffset"] as? Int, -30)
        let list = sanitized?["dataList"] as? [Any]
        XCTAssertEqual(list?.count, 4)
        let firstItem = list?.first as? [String: Any]
        XCTAssertEqual(firstItem?["user_tag_id"] as? String, "<redacted>")
        XCTAssertEqual(firstItem?["tempValue"] as? Double, 36.4)
        XCTAssertEqual(list?.last as? String, "<truncated 1 more items>")

        let keys = OppoPayloadParser.collectDebugKeys(from: [raw])
        XCTAssertTrue(keys.contains("wristTempOffset"))
        XCTAssertTrue(keys.contains("dataList[].tempValue"))
    }

    func testOppoHistoricalDeduplicationReportMergingAndSupplementSlicing() throws {
        // 1. 步数防双计：已被精细步数覆盖的日期跳过日统计，更早历史日期保留日统计兜底
        let intraday = OppoPayloadParser.parseStepsWithDays([
            ["date": 20261229, "steps": 6200, "distance": 4300, "calories": 210_000],
        ], excludingDays: [])
        XCTAssertEqual(intraday.coveredDays, ["2026-12-29"])

        let statFallback = OppoPayloadParser.parseStepsWithDays([
            ["date": 20261229, "totalSteps": 6200],
            ["date": 20250614, "totalSteps": 8450],
        ], excludingDays: intraday.coveredDays)
        let fallbackStepValues = statFallback.records.filter { $0.identifier == .stepCount }.map(\.value)
        XCTAssertEqual(fallbackStepValues, [8450])

        // 2. 睡眠跨分块防重复：已由 sleep_status 覆盖的日期跳过后续日统计兜底
        var sleepFallbackMap: [Int: Int] = [:]
        let sleepFallback = OppoPayloadParser.parseSleep(
            dayStatItems: [
                ["date": 20261229, "totalSleepTime": 420, "totalDeepSleepTime": 100, "totalREMSleepTime": 90, "totalLightSleepTime": 230],
                ["date": 20261228, "totalSleepTime": 390, "totalDeepSleepTime": 90, "totalREMSleepTime": 80, "totalLightSleepTime": 220],
            ],
            excludingCoveredDays: ["2026-12-29"],
            stageMap: &sleepFallbackMap
        )
        let sleepMinutes = sleepFallback.reduce(0.0) { $0 + $1.end.timeIntervalSince($1.start) / 60.0 }
        XCTAssertEqual(sleepMinutes, 390, accuracy: 0.1)

        // 3. 历史汇总与增量同步合并：增量同步保留历史最早日期并累加 HRV 计数，重置历史时全新替换
        let fullRun = WearableSyncReport(
            providerId: "oppo",
            sourceName: "OPPO 健康",
            syncedAtMs: 1_000,
            historyComplete: true,
            earliestDate: "2025-06-14",
            latestDate: "2026-12-29",
            totalWrittenToHealthKit: 120,
            totalDirectSupplements: 30,
            totalUnauthorizedSkipped: 0,
            lastRunWrittenCount: 120,
            lastRunSupplementCount: 30,
            groups: [
                WearableMetricGroupSummary(
                    id: WearableMetricGroupId.hrv.rawValue,
                    title: WearableMetricGroupId.hrv.title,
                    destination: "healthkit",
                    fetchedCount: 120,
                    writtenCount: 120,
                    unauthorizedCount: 0,
                    earliestDate: "2025-06-14",
                    latestDate: "2026-12-29"
                ),
            ]
        )
        let incrementalRun = WearableSyncReport(
            providerId: "oppo",
            sourceName: "OPPO 健康",
            syncedAtMs: 2_000,
            historyComplete: true,
            earliestDate: "2026-12-30",
            latestDate: "2026-12-30",
            totalWrittenToHealthKit: 8,
            totalDirectSupplements: 32,
            totalUnauthorizedSkipped: 0,
            lastRunWrittenCount: 8,
            lastRunSupplementCount: 2,
            groups: [
                WearableMetricGroupSummary(
                    id: WearableMetricGroupId.hrv.rawValue,
                    title: WearableMetricGroupId.hrv.title,
                    destination: "healthkit",
                    fetchedCount: 8,
                    writtenCount: 8,
                    unauthorizedCount: 0,
                    earliestDate: "2026-12-30",
                    latestDate: "2026-12-30"
                ),
            ]
        )
        let merged = WearableSyncReport.merging(previous: fullRun, currentRun: incrementalRun, resetHistory: false)
        XCTAssertEqual(merged.earliestDate, "2025-06-14")
        XCTAssertEqual(merged.latestDate, "2026-12-30")
        XCTAssertEqual(merged.totalWrittenToHealthKit, 128)
        XCTAssertEqual(merged.lastRunWrittenCount, 8)
        XCTAssertEqual(merged.groups.first?.earliestDate, "2025-06-14")
        XCTAssertEqual(merged.groups.first?.latestDate, "2026-12-30")
        XCTAssertEqual(merged.groups.first?.writtenCount, 128)

        let resetMerged = WearableSyncReport.merging(previous: fullRun, currentRun: incrementalRun, resetHistory: true)
        XCTAssertEqual(resetMerged.earliestDate, "2026-12-30")
        XCTAssertEqual(resetMerged.totalWrittenToHealthKit, 8)

        // 4. Path B 历史补充缓存按 30 天回填分片精准切片，不泄露窗口外日期
        let cal = Calendar.current
        let dOld = cal.date(from: DateComponents(year: 2025, month: 8, day: 10))!
        let dWinStart = cal.date(from: DateComponents(year: 2025, month: 9, day: 1))!
        let dWinEnd = cal.date(from: DateComponents(year: 2025, month: 9, day: 30))!

        let cache = WearableCachedSupplements(
            providerId: "oppo",
            sourceName: "OPPO 健康",
            dailyMetrics: [
                DailyMetricPayload(date: "2025-08-10", metric: "stress_score", category: "mindfulness", unit: "分", sum: nil, avg: 40, min: 30, max: 50, latest: 40, sampleCount: 3, sourceProvider: "oppo", sourceName: "OPPO 健康"),
                DailyMetricPayload(date: "2025-09-15", metric: "stress_score", category: "mindfulness", unit: "分", sum: nil, avg: 48, min: 35, max: 62, latest: 45, sampleCount: 4, sourceProvider: "oppo", sourceName: "OPPO 健康"),
            ],
            sleepFields: [
                "2025-08-10": WearableSleepSupplement(date: "2025-08-10", wristTempDelta: -0.2, breathingDisturbances: nil, provider: "oppo", sourceName: "OPPO 健康"),
                "2025-09-15": WearableSleepSupplement(date: "2025-09-15", wristTempDelta: 0.3, breathingDisturbances: 1.5, provider: "oppo", sourceName: "OPPO 健康"),
            ],
            samples: [
                HealthSamplePayload(id: "s-old", category: "mindfulness", type: "stress_reading", startAt: Int64(dOld.timeIntervalSince1970 * 1000), endAt: Int64(dOld.timeIntervalSince1970 * 1000), localDate: "2025-08-10", valueNum: 40, valueNum2: nil, valueText: "正常", unit: "分", sourceName: "OPPO 健康", sourceProvider: "oppo"),
                HealthSamplePayload(id: "s-in", category: "mindfulness", type: "stress_reading", startAt: Int64(dWinStart.timeIntervalSince1970 * 1000), endAt: Int64(dWinStart.timeIntervalSince1970 * 1000), localDate: "2025-09-15", valueNum: 48, valueNum2: nil, valueText: "正常", unit: "分", sourceName: "OPPO 健康", sourceProvider: "oppo"),
            ]
        )
        let sliced = cache.toSyncOutput(descriptor: .oppo, from: dWinStart, to: dWinEnd)
        XCTAssertEqual(sliced.supplementDailyMetrics.map(\.date), ["2025-09-15"])
        XCTAssertEqual(Array(sliced.supplementSleepFields.keys), ["2025-09-15"])
        XCTAssertEqual(sliced.supplementSamples.map(\.id), ["s-in"])
    }

    func testHrvMethodologyIsolationSleepUnitFixAndStageOverlapDeduplication() throws {
        // 1. 默认不向 Apple Health 写入 HRV SDNN，仅在用户开启可选开关时包含
        let hrvType = try XCTUnwrap(HKObjectType.quantityType(forIdentifier: .heartRateVariabilitySDNN))
        let defaultHeartWrites = WearableHealthKitWriter.writeTypes(for: [.heart], includeHrv: false)
        let bridgedHeartWrites = WearableHealthKitWriter.writeTypes(for: [.heart], includeHrv: true)
        XCTAssertFalse(defaultHeartWrites.contains(hrvType))
        XCTAssertTrue(bridgedHeartWrites.contains(hrvType))

        // 2. OPPO RMSSD 独立聚合为 hrv_rmssd，并将 22:00 后及次日 09:30 前读数归入醒来日夜间 HRV
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = TimeZone.current
        let nightStart = cal.date(from: DateComponents(year: 2026, month: 12, day: 28, hour: 23, minute: 15))!
        let earlyMorning = cal.date(from: DateComponents(year: 2026, month: 12, day: 29, hour: 4, minute: 30))!
        let afternoon = cal.date(from: DateComponents(year: 2026, month: 12, day: 29, hour: 15, minute: 0))!
        let msUnit = HKUnit.secondUnit(with: .milli)
        let agg = OppoPayloadParser.aggregateDailyHrvRmssd([
            WearableQuantityRecord(syncIdentifier: "oppo:hrv:1", identifier: .heartRateVariabilitySDNN, value: 36, unit: msUnit, start: nightStart),
            WearableQuantityRecord(syncIdentifier: "oppo:hrv:2", identifier: .heartRateVariabilitySDNN, value: 44, unit: msUnit, start: earlyMorning),
            WearableQuantityRecord(syncIdentifier: "oppo:hrv:3", identifier: .heartRateVariabilitySDNN, value: 30, unit: msUnit, start: afternoon),
        ])
        let day29 = try XCTUnwrap(agg.daily.first { $0.date == "2026-12-29" })
        XCTAssertEqual(day29.metric, "hrv_rmssd")
        XCTAssertEqual(day29.sourceProvider, "oppo")
        XCTAssertEqual(day29.avg, 37.0) // (44 + 30) / 2
        XCTAssertEqual(agg.sleepAvgByDate["2026-12-29"], 40.0) // (36 + 44) / 2

        // 3. 睡眠整行秒/分钟识别：totalSleepTime=26040s 与 totalAwakeTime=259s 统一按秒换算（清醒约 4 分钟而非 4 小时 19 分）
        let sleepStartMs: Int64 = 1_767_000_000_000
        let sleepEndMs: Int64 = sleepStartMs + (26_040 + 259) * 1000
        var secSleepMap: [Int: Int] = [:]
        let secSleep = OppoPayloadParser.parseSleep(
            dayStatItems: [[
                "startTimestamp": sleepStartMs,
                "endTimestamp": sleepEndMs,
                "totalSleepTime": 26_040,
                "totalDeepSleepTime": 4_620,
                "totalREMSleepTime": 4_260,
                "totalLightSleepTime": 17_160,
                "totalAwakeTime": 259,
            ]],
            stageMap: &secSleepMap
        )
        let awakeMins = secSleep
            .filter { $0.value == HKCategoryValueSleepAnalysis.awake.rawValue }
            .reduce(0.0) { $0 + $1.end.timeIntervalSince($1.start) / 60.0 }
        let asleepMins = secSleep
            .filter { $0.value != HKCategoryValueSleepAnalysis.awake.rawValue }
            .reduce(0.0) { $0 + $1.end.timeIntervalSince($1.start) / 60.0 }
        XCTAssertEqual(awakeMins, 4.0, accuracy: 1.0)
        XCTAssertEqual(asleepMins, 434.0, accuracy: 2.0)

        // 短小睡 22 分钟若字段为秒数 1320（<= 1440），依据起止时间跨度识别为秒，不会放大成 22 小时
        let napStartMs: Int64 = 1_767_030_000_000
        let napEndMs: Int64 = napStartMs + 22 * 60 * 1000
        var napRecsMap: [Int: Int] = [:]
        let napRecs = OppoPayloadParser.parseSleep(
            dayStatItems: [[
                "startTimestamp": napStartMs,
                "endTimestamp": napEndMs,
                "totalSleepTime": 1_320,
                "totalLightSleepTime": 1_320,
            ]],
            stageMap: &napRecsMap
        )
        let napMins = napRecs.reduce(0.0) { $0 + $1.end.timeIntervalSince($1.start) / 60.0 }
        XCTAssertEqual(napMins, 22.0, accuracy: 1.0)

        // 4. SleepStageMerger 互斥裁剪重叠阶段，且同夜同时存在原生 Apple Watch 与第三方片段时优先原生不双计
        let t0 = cal.date(from: DateComponents(year: 2026, month: 12, day: 29, hour: 1, minute: 0))!
        let t1 = t0.addingTimeInterval(3600) // +1h
        let t2 = t0.addingTimeInterval(7200) // +2h
        let t3 = t0.addingTimeInterval(10800) // +3h
        let mergedOverlap = SleepStageMerger.mergeOvernightSessions(segments: [
            RawSleepSegment(stage: .core, start: t0, end: t2, sourceProvider: "oppo", sourceName: "OPPO 健康"),
            RawSleepSegment(stage: .deep, start: t0, end: t1, sourceProvider: "oppo", sourceName: "OPPO 健康"),
            RawSleepSegment(stage: .rem, start: t1, end: t2, sourceProvider: "oppo", sourceName: "OPPO 健康"),
        ])
        XCTAssertEqual(mergedOverlap.count, 1)
        XCTAssertEqual(mergedOverlap[0].asleepSec, 7200)
        XCTAssertEqual(mergedOverlap[0].deepSec, 3600)
        XCTAssertEqual(mergedOverlap[0].remSec, 3600)
        XCTAssertEqual(mergedOverlap[0].coreSec, 0)

        let mergedMixed = SleepStageMerger.mergeOvernightSessions(segments: [
            RawSleepSegment(stage: .core, start: t0, end: t2, sourceProvider: nil, sourceName: nil),
            RawSleepSegment(stage: .deep, start: t0, end: t3, sourceProvider: "oppo", sourceName: "OPPO 健康"),
        ])
        XCTAssertEqual(mergedMixed.count, 1)
        XCTAssertNil(mergedMixed[0].sourceProvider)
        XCTAssertEqual(mergedMixed[0].asleepSec, 7200)
        XCTAssertEqual(mergedMixed[0].deepSec, 0)
        XCTAssertEqual(mergedMixed[0].coreSec, 7200)
    }

    func testCancellationDetectionAndInflatedPartialReportReset() {
        let cancelErr = CancellationError()
        let urlCancel = URLError(.cancelled)
        let nsCancel = NSError(domain: NSURLErrorDomain, code: NSURLErrorCancelled)
        let offlineErr = URLError(.notConnectedToInternet)

        XCTAssertTrue(SyncEngine.isCancellationError(cancelErr))
        XCTAssertTrue(SyncEngine.isCancellationError(urlCancel))
        XCTAssertTrue(SyncEngine.isCancellationError(nsCancel))
        XCTAssertFalse(SyncEngine.isCancellationError(offlineErr))

        XCTAssertTrue(OppoHealthProvider.isCancellation(cancelErr))
        XCTAssertTrue(OppoHealthProvider.isCancellation(urlCancel))
        XCTAssertTrue(OppoHealthProvider.isCancellation(nsCancel))
        XCTAssertFalse(OppoHealthProvider.isCancellation(offlineErr))

        // 当此前尚未完成任何版本化数据集时（如旧版中断导致的虚增部分报告），首次完整同步应重置为真实统计
        let inflatedPartial = WearableSyncReport(
            providerId: "oppo",
            sourceName: "OPPO 健康",
            syncedAtMs: 1_000,
            historyComplete: false,
            earliestDate: "2026-12-23",
            latestDate: "2026-12-29",
            totalWrittenToHealthKit: 43_434,
            totalDirectSupplements: 0,
            totalUnauthorizedSkipped: 0,
            lastRunWrittenCount: 4_826,
            lastRunSupplementCount: 0,
            groups: []
        )
        let cleanFull = WearableSyncReport(
            providerId: "oppo",
            sourceName: "OPPO 健康",
            syncedAtMs: 2_000,
            historyComplete: true,
            earliestDate: "2024-06-01",
            latestDate: "2026-12-29",
            totalWrittenToHealthKit: 6_200,
            totalDirectSupplements: 480,
            totalUnauthorizedSkipped: 0,
            lastRunWrittenCount: 6_200,
            lastRunSupplementCount: 480,
            groups: []
        )
        let replaced = WearableSyncReport.merging(
            previous: inflatedPartial,
            currentRun: cleanFull,
            resetHistory: true
        )
        XCTAssertEqual(replaced.totalWrittenToHealthKit, 6_200)
        XCTAssertEqual(replaced.earliestDate, "2024-06-01")
        XCTAssertTrue(replaced.historyComplete)

        // 清理本地缓存中的漂移压力数据应仅移除 stress_score/stress_reading，保留 hrv_rmssd 与 snore_osa_summary
        let suiteName = "healthlens.test.stresspurge.\(UUID().uuidString)"
        let testDefaults = UserDefaults(suiteName: suiteName)!
        defer { testDefaults.removePersistentDomain(forName: suiteName) }
        let store = SyncStateStore(defaults: testDefaults)
        store.saveWearableCachedSupplements(
            WearableCachedSupplements(
                providerId: "oppo",
                sourceName: "OPPO 健康",
                dailyMetrics: [
                    DailyMetricPayload(date: "2027-07-04", metric: "stress_score", category: "mindfulness", unit: "分", sum: nil, avg: 66, min: 66, max: 66, latest: 66, sampleCount: 1, sourceProvider: "oppo", sourceName: "OPPO 健康"),
                    DailyMetricPayload(date: "2026-12-29", metric: "hrv_rmssd", category: "heart", unit: "ms", sum: nil, avg: 39, min: 35, max: 43, latest: 39, sampleCount: 5, sourceProvider: "oppo", sourceName: "OPPO 健康"),
                ],
                sleepFields: [:],
                samples: [
                    HealthSamplePayload(id: "oppo_stress_1814675400000", category: "mindfulness", type: "stress_reading", startAt: 1_814_675_400_000, endAt: 1_814_675_400_000, localDate: "2027-07-04", valueNum: 66, valueNum2: nil, valueText: "偏高", unit: "分", sourceName: "OPPO 健康", sourceProvider: "oppo"),
                    HealthSamplePayload(id: "oppo_osa_1", category: "sleep", type: "snore_osa_summary", startAt: 1_798_473_600_000, endAt: 1_798_473_600_000, localDate: "2026-12-29", valueNum: 2.1, valueNum2: 12, valueText: "low", unit: "次/时", sourceName: "OPPO 健康", sourceProvider: "oppo"),
                ]
            ),
            providerId: "oppo"
        )
        store.mergeAggregateFingerprints([
            "d:2026-12-29:stress_score": "fp_stress",
            "d:2026-12-29:hrv_rmssd": "fp_hrv",
        ])

        let removedIds = store.purgeCachedStressSupplements(providerId: "oppo")
        XCTAssertEqual(removedIds, ["oppo_stress_1814675400000"])
        let remainingCache = store.loadWearableCachedSupplements(providerId: "oppo")
        XCTAssertEqual(remainingCache?.dailyMetrics.map(\.metric), ["hrv_rmssd"])
        XCTAssertEqual(remainingCache?.samples.map(\.id), ["oppo_osa_1"])
        XCTAssertNil(store.aggregateFingerprints["d:2026-12-29:stress_score"])
        XCTAssertEqual(store.aggregateFingerprints["d:2026-12-29:hrv_rmssd"], "fp_hrv")
    }

    func testOppoParseWristTemperatureCentiDegreesAndDetailFallback() {
        // 1. 真实腕温统计结构：×100 摄氏度 + 官方基线 + date 优先于次日 modifiedTimestamp
        let statItems: [[String: Any]] = [
            [
                "date": 20261230,
                "modifiedTimestamp": 1_798_669_811_358, // UTC+8 为 2026-12-31 06:30，不应覆盖 date
                "wristTemperature": 3451,
                "dateBaseLineWristTemperature": 3403,
                "confidence": 1,
            ],
            [
                "date": 20261229,
                "modifiedTimestamp": 1_798_583_400_000,
                "wristTemperature": 0, // 无有效测量值应跳过
                "dateBaseLineWristTemperature": 3403,
                "confidence": 0,
            ],
        ]
        let parsedStat = OppoPayloadParser.parseWristTemperature(statItems)
        XCTAssertEqual(parsedStat.daily.count, 1)
        XCTAssertEqual(parsedStat.daily.first?.date, "2026-12-30")
        XCTAssertEqual(parsedStat.daily.first?.metric, "sleeping_wrist_temperature")
        XCTAssertEqual(parsedStat.daily.first?.avg ?? -99, 0.48, accuracy: 0.001)
        XCTAssertEqual(parsedStat.sleepSupplements["2026-12-30"]?.wristTempDelta ?? -99, 0.48, accuracy: 0.001)

        // 2. 腕温明细嵌套结构（回退路径）：忽略 confidence <= 0，按同批次均值算相对温差
        let detailItems: [[String: Any]] = [
            [
                "startTimestamp": 1_798_473_600_000, // 2026-12-29
                "wristTemperatures": [
                    ["wristTemperature": 3380, "baseLineWristTemperature": 0, "confidence": 1],
                    ["wristTemperature": 3400, "baseLineWristTemperature": 0, "confidence": 1],
                    ["wristTemperature": 3999, "baseLineWristTemperature": 0, "confidence": 0],
                ],
            ],
            [
                "startTimestamp": 1_798_560_000_000, // 2026-12-30
                "wristTemperatures": [
                    ["wristTemperature": 3430, "baseLineWristTemperature": 0, "confidence": 1],
                ],
            ],
        ]
        let parsedDetail = OppoPayloadParser.parseWristTemperature(detailItems)
        XCTAssertEqual(parsedDetail.daily.count, 2)
        // 两天均值：(33.90 + 34.30) / 2 = 34.10 -> -0.20 与 +0.20
        XCTAssertEqual(parsedDetail.daily[0].avg ?? -99, -0.20, accuracy: 0.001)
        XCTAssertEqual(parsedDetail.daily[1].avg ?? -99, 0.20, accuracy: 0.001)
    }
}
