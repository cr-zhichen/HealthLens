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
}
