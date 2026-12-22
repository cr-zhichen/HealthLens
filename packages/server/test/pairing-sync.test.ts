import assert from "node:assert/strict";
import { describe, it } from "node:test";
import { gzipBytes } from "../src/crypto.ts";
import { createSignedInUser, createTestHarness } from "./helpers.ts";

describe("Device pairing, HealthKit sync, deletion, and export", () => {
	it("pairs once per code, ingests gzipped HealthKit batch idempotently, archives to R2, syncs deletions, and exports data", async () => {
		const h = createTestHarness();
		const user = await createSignedInUser(h, "zgccrui");

		// 1. Create pairing code on Web
		const pairRes = await h.fetchWorker("/api/devices/pairings", {
			method: "POST",
			headers: {
				Origin: "https://healthlens.example.com",
				Cookie: user.cookie,
			},
		});
		assert.equal(pairRes.status, 200);
		const pair = (await pairRes.json()) as {
			pairingId: string;
			code: string;
			pairUri: string;
			qrSvg: string;
		};
		assert.match(pair.code, /^[A-Z2-9]{4}-[A-Z2-9]{4}$/);
		assert.match(pair.qrSvg, /<svg/);
		assert.match(pair.pairUri, /^healthlens:\/\/pair\?/);

		// 2. Exchange pairing code from iOS
		const exchangeRes = await h.fetchWorker("/api/pair/exchange", {
			method: "POST",
			headers: { "Content-Type": "application/json" },
			body: JSON.stringify({
				code: pair.code.toLowerCase().replace("-", ""),
				deviceName: "iPhone 18 Pro",
				systemVersion: "27.0",
			}),
		});
		assert.equal(exchangeRes.status, 200);
		const exchanged = (await exchangeRes.json()) as {
			deviceId: string;
			deviceToken: string;
			username: string;
		};
		assert.equal(exchanged.username, "zgccrui");
		assert.match(exchanged.deviceToken, /^hl_dev_/);

		// Reusing same pairing code fails
		const reuseRes = await h.fetchWorker("/api/pair/exchange", {
			method: "POST",
			headers: { "Content-Type": "application/json" },
			body: JSON.stringify({ code: pair.code, deviceName: "Second iPhone" }),
		});
		assert.equal(reuseRes.status, 401);

		// Pairing status polling reports paired = true
		const pollRes = await h.fetchWorker(
			`/api/devices/pairings/${pair.pairingId}`,
			{ headers: { Cookie: user.cookie } },
		);
		const poll = (await pollRes.json()) as {
			paired: boolean;
			deviceName: string;
		};
		assert.equal(poll.paired, true);
		assert.equal(poll.deviceName, "iPhone 18 Pro");

		// 3. Upload gzipped batch
		const now = Date.now();
		const batch = {
			batchId: "batch-001",
			categories: ["activity", "heart", "sleep", "workouts", "body", "vitals"],
			dailyMetrics: [
				{
					date: "2026-12-21",
					metric: "steps",
					unit: "步",
					sum: 8420,
					sampleCount: 42,
				},
				{
					date: "2026-12-21",
					metric: "hrv_sdnn",
					unit: "ms",
					avg: 62,
					min: 55,
					max: 68,
					sampleCount: 8,
				},
				{
					date: "2026-12-21",
					metric: "resting_heart_rate",
					unit: "bpm",
					avg: 53,
					sampleCount: 1,
				},
				{
					date: "2026-12-21",
					metric: "body_mass",
					unit: "kg",
					avg: 68.4,
					sampleCount: 1,
				},
			],
			sleepSessions: [
				{
					date: "2026-12-21",
					startAt: now - 9 * 3600_000,
					endAt: now - 1 * 3600_000,
					inBedSec: 28800,
					asleepSec: 27720,
					deepSec: 5880,
					remSec: 6720,
					coreSec: 15120,
					awakeSec: 840,
					efficiency: 94.2,
					avgHr: 52,
					minHr: 46,
					avgHrv: 64,
					wristTempDelta: 0.1,
					stages: [],
				},
			],
			workouts: [
				{
					id: "workout-run-1",
					activityType: "running",
					startAt: now - 24 * 3600_000,
					endAt: now - 24 * 3600_000 + 1920_000,
					localDate: "2026-12-20",
					durationSec: 1920,
					activeEnergyKcal: 412,
					totalDistanceM: 6240,
					avgHr: 154,
					maxHr: 174,
					avgPaceSecPerKm: 308,
					hrZones: [6, 18, 44, 26, 6],
				},
			],
			samples: [
				{
					id: "bp-1",
					category: "vitals",
					type: "blood_pressure",
					startAt: now - 3600_000,
					endAt: now - 3600_000,
					localDate: "2026-12-21",
					valueNum: 116,
					valueNum2: 74,
					unit: "mmHg",
					sourceName: "Omron",
				},
			],
		};

		const gzipped = await gzipBytes(
			new TextEncoder().encode(JSON.stringify(batch)),
		);
		const uploadRes = await h.fetchWorker("/api/sync/upload", {
			method: "POST",
			headers: {
				Authorization: `Bearer ${exchanged.deviceToken}`,
				"Content-Type": "application/json",
				"Content-Encoding": "gzip",
			},
			body: gzipped as unknown as BodyInit,
		});
		assert.equal(uploadRes.status, 200);
		const uploaded = (await uploadRes.json()) as {
			ok: boolean;
			deduplicated: boolean;
			uploadedCount: number;
		};
		assert.equal(uploaded.deduplicated, false);
		assert.equal(uploaded.uploadedCount, 7);

		// Confirm R2 raw archive exists
		assert.equal(
			[...h.r2.objects.keys()].some((k) => k.includes("batch-001.json.gz")),
			true,
		);

		// Retry same batchId is deduplicated
		const retryRes = await h.fetchWorker("/api/sync/upload", {
			method: "POST",
			headers: {
				Authorization: `Bearer ${exchanged.deviceToken}`,
				"Content-Type": "application/json",
			},
			body: JSON.stringify(batch),
		});
		const retried = (await retryRes.json()) as { deduplicated: boolean };
		assert.equal(retried.deduplicated, true);

		// Verify dashboard overview shows synced records
		const ovRes = await h.fetchWorker(
			"/api/dashboard/overview?date=2026-12-21",
			{
				headers: { Cookie: user.cookie },
			},
		);
		interface TestOverview {
			freshness: { lastSyncLocal: string | null };
			activity: { steps: number };
			sleep: {
				asleepMin: number;
				startLocal: string | null;
				endLocal: string | null;
				avgHr?: number | null;
				minHr?: number | null;
				naps?: Array<{
					asleepMin: number;
					startLocal: string | null;
					endLocal: string | null;
					avgHr?: number | null;
					minHr?: number | null;
				}>;
			};
			workouts: { recentItems: Array<{ startLocal: string | null }> };
			bodyAndVitals: {
				weightKg: { value: number } | null;
				bloodPressure: { systolic: number; diastolic: number } | null;
			};
		}
		const ov = (await ovRes.json()) as TestOverview;
		assert.equal(ov.activity.steps, 8420);
		assert.equal(ov.sleep.asleepMin, 462);
		assert.match(ov.sleep.startLocal ?? "", /\+08:00$/);
		assert.match(ov.freshness.lastSyncLocal ?? "", /\+08:00$/);
		assert.equal(ov.workouts.recentItems.length, 1);
		assert.match(ov.workouts.recentItems[0]?.startLocal ?? "", /\+08:00$/);
		assert.equal(ov.bodyAndVitals.bloodPressure?.systolic, 116);

		// 4. Deletion sync removes workout tombstone
		const delBatchRes = await h.fetchWorker("/api/sync/upload", {
			method: "POST",
			headers: {
				Authorization: `Bearer ${exchanged.deviceToken}`,
				"Content-Type": "application/json",
			},
			body: JSON.stringify({
				batchId: "batch-del-002",
				categories: ["workouts"],
				deletedIds: ["workout-run-1"],
			}),
		});
		assert.equal(delBatchRes.status, 200);

		const ovAfterDel = (await (
			await h.fetchWorker("/api/dashboard/overview?date=2026-12-21", {
				headers: { Cookie: user.cookie },
			})
		).json()) as TestOverview;
		assert.equal(ovAfterDel.workouts.recentItems.length, 0);

		// 5. Export CSV & Full Backup download
		const expRes = await h.fetchWorker("/api/data/export", {
			method: "POST",
			headers: {
				Origin: "https://healthlens.example.com",
				Cookie: user.cookie,
				"Content-Type": "application/json",
			},
			body: JSON.stringify({ range: "30d", format: "csv" }),
		});
		assert.equal(expRes.status, 200);
		const exp = (await expRes.json()) as { downloadUrl: string };
		const csvRes = await h.fetchWorker(exp.downloadUrl);
		assert.equal(csvRes.status, 200);
		const csvText = await csvRes.text();
		assert.match(csvText, /2026-12-21,activity,steps/);

		const bakRes = await h.fetchWorker("/api/data/backup", {
			method: "POST",
			headers: {
				Origin: "https://healthlens.example.com",
				Cookie: user.cookie,
			},
		});
		assert.equal(bakRes.status, 200);
		const bak = (await bakRes.json()) as { downloadUrl: string };
		const bakFile = await h.fetchWorker(bak.downloadUrl);
		assert.equal(bakFile.status, 200);
		assert.match(
			bakFile.headers.get("content-type") ?? "",
			/application\/gzip/,
		);

		// 6. Per-category wipe only clears target category
		const wipeCat = await h.fetchWorker("/api/data/categories/body", {
			method: "DELETE",
			headers: {
				Origin: "https://healthlens.example.com",
				Cookie: user.cookie,
			},
		});
		assert.equal(wipeCat.status, 200);
		const ovAfterWipe = (await (
			await h.fetchWorker("/api/dashboard/overview?date=2026-12-21", {
				headers: { Cookie: user.cookie },
			})
		).json()) as TestOverview;
		assert.equal(ovAfterWipe.bodyAndVitals.weightKg, null);
		assert.equal(ovAfterWipe.activity.steps, 8420);

		// 7. Multi-year (> 1 year) history uploads and queries via trends range=all
		const oldYearRes = await h.fetchWorker("/api/sync/upload", {
			method: "POST",
			headers: {
				Authorization: `Bearer ${exchanged.deviceToken}`,
				"Content-Type": "application/json",
			},
			body: JSON.stringify({
				batchId: "batch-history-2023",
				categories: ["heart"],
				dailyMetrics: [
					{
						date: "2023-06-15",
						metric: "hrv_sdnn",
						unit: "ms",
						avg: 52,
						sampleCount: 3,
					},
				],
				backfillProgress: 100,
				backfillDone: true,
			}),
		});
		assert.equal(oldYearRes.status, 200);
		const allTrends = (await (
			await h.fetchWorker("/api/dashboard/trends?metric=hrv_sdnn&range=all", {
				headers: { Cookie: user.cookie },
			})
		).json()) as {
			series: { points: Array<{ date: string; value: number | null }> };
		};
		assert.ok(
			allTrends.series.points.some(
				(p) => p.date === "2023-06-15" && p.value === 52,
			),
			"range=all should include multi-year historical points",
		);

		// 8. Legacy merged overnight + lunch nap stages automatically split into primary + naps
		const nightStart = Date.parse("2026-12-22T00:54:00+08:00");
		const nightEnd = Date.parse("2026-12-22T07:55:00+08:00");
		const napStart = Date.parse("2026-12-22T13:00:00+08:00");
		const napEnd = Date.parse("2026-12-22T13:30:00+08:00");
		const splitRes = await h.fetchWorker("/api/sync/upload", {
			method: "POST",
			headers: {
				Authorization: `Bearer ${exchanged.deviceToken}`,
				"Content-Type": "application/json",
			},
			body: JSON.stringify({
				batchId: "batch-sleep-split-20261222",
				categories: ["sleep"],
				sleepSessions: [
					{
						date: "2026-12-22",
						startAt: nightStart,
						endAt: napEnd,
						inBedSec: 27060,
						asleepSec: 27060,
						coreSec: 27060,
						efficiency: 100,
						avgHr: 68,
						stages: [
							{ stage: "core", startAt: nightStart, endAt: nightEnd },
							{ stage: "asleep", startAt: napStart, endAt: napEnd },
						],
					},
				],
			}),
		});
		assert.equal(splitRes.status, 200);
		const ovSplit = (await (
			await h.fetchWorker("/api/dashboard/overview?date=2026-12-22", {
				headers: { Cookie: user.cookie },
			})
		).json()) as TestOverview;
		assert.equal(ovSplit.sleep.endLocal, "2026-12-22T07:55:00+08:00");
		assert.equal(ovSplit.sleep.naps?.length, 1);
		assert.equal(ovSplit.sleep.naps?.[0]?.asleepMin, 30);
		assert.equal(
			ovSplit.sleep.naps?.[0]?.endLocal,
			"2026-12-22T13:30:00+08:00",
		);
		// 旧版单行回溯拆分的小睡不继承整日混算心率
		assert.equal(ovSplit.sleep.naps?.[0]?.avgHr, null);

		// 9. Split primary + nap rows preserve independent heart rates
		const splitV2Res = await h.fetchWorker("/api/sync/upload", {
			method: "POST",
			headers: {
				Authorization: `Bearer ${exchanged.deviceToken}`,
				"Content-Type": "application/json",
			},
			body: JSON.stringify({
				batchId: "batch-sleep-split-v2-20261222",
				categories: ["sleep"],
				sleepSessions: [
					{
						id: "sleep:2026-12-22:primary",
						date: "2026-12-22",
						isPrimary: true,
						startAt: nightStart,
						endAt: nightEnd,
						inBedSec: 25260,
						asleepSec: 25260,
						coreSec: 25260,
						efficiency: 100,
						avgHr: 60,
						minHr: 52,
						stages: [{ stage: "core", startAt: nightStart, endAt: nightEnd }],
					},
					{
						id: "sleep:2026-12-22:nap:1",
						date: "2026-12-22",
						isPrimary: false,
						startAt: napStart,
						endAt: napEnd,
						inBedSec: 1800,
						asleepSec: 1800,
						coreSec: 1800,
						efficiency: 100,
						avgHr: 66,
						minHr: 61,
						stages: [{ stage: "asleep", startAt: napStart, endAt: napEnd }],
					},
				],
			}),
		});
		assert.equal(splitV2Res.status, 200);
		const ovV2 = (await (
			await h.fetchWorker("/api/dashboard/overview?date=2026-12-22", {
				headers: { Cookie: user.cookie },
			})
		).json()) as TestOverview;
		assert.equal(ovV2.sleep.avgHr, 60);
		assert.equal(ovV2.sleep.minHr, 52);
		assert.equal(ovV2.sleep.naps?.length, 1);
		assert.equal(ovV2.sleep.naps?.[0]?.avgHr, 66);
		assert.equal(ovV2.sleep.naps?.[0]?.minHr, 61);
	});

	it("skips unchanged rows on server diff, avoids empty R2 archives, counts only real deltas, and bumps dataEpoch on wipe", async () => {
		const h = createTestHarness();
		const user = await createSignedInUser(h, "diffuser");
		const pair = (await (
			await h.fetchWorker("/api/devices/pairings", {
				method: "POST",
				headers: {
					Origin: "https://healthlens.example.com",
					Cookie: user.cookie,
				},
			})
		).json()) as { code: string };
		const dev = (await (
			await h.fetchWorker("/api/pair/exchange", {
				method: "POST",
				headers: { "Content-Type": "application/json" },
				body: JSON.stringify({ code: pair.code, deviceName: "iPhone Diff" }),
			})
		).json()) as { deviceId: string; deviceToken: string };

		const now = Date.now();
		const hourStart = Math.floor(now / 3_600_000) * 3_600_000;
		const initialPayload = {
			categories: ["activity", "heart", "sleep"],
			dailyMetrics: [
				{
					date: "2026-12-22",
					metric: "steps",
					unit: "步",
					sum: 5200,
					sampleCount: 1,
				},
				{
					date: "2026-12-21",
					metric: "steps",
					unit: "步",
					sum: 9100,
					sampleCount: 1,
				},
			],
			hourlyMetrics: [
				{
					hourStart,
					localDate: "2026-12-22",
					metric: "steps",
					unit: "步",
					sum: 420,
					sampleCount: 1,
				},
			],
			sleepSessions: [
				{
					id: "sleep:2026-12-22:primary",
					date: "2026-12-22",
					isPrimary: true,
					startAt: now - 8 * 3600_000,
					endAt: now - 1 * 3600_000,
					inBedSec: 25200,
					asleepSec: 24000,
					coreSec: 24000,
					efficiency: 95.2,
					stages: [],
				},
			],
		};

		// 1. First upload writes all 4 records and creates 1 R2 archive + 1 sync_batches row
		const res1 = (await (
			await h.fetchWorker("/api/sync/upload", {
				method: "POST",
				headers: {
					Authorization: `Bearer ${dev.deviceToken}`,
					"Content-Type": "application/json",
				},
				body: JSON.stringify({ batchId: "diff-b1", ...initialPayload }),
			})
		).json()) as {
			uploadedCount: number;
			unchangedCount: number;
			todayUploadedCount: number;
			dataEpoch: number;
		};
		assert.equal(res1.uploadedCount, 4);
		assert.equal(res1.unchangedCount, 0);
		assert.equal(res1.todayUploadedCount, 4);
		assert.equal(res1.dataEpoch, 1);
		const r2AfterFirst = h.r2.objects.size;
		const batchesAfterFirst = (
			await h.env.DB.prepare(
				"SELECT COUNT(*) AS cnt FROM sync_batches WHERE user_id = ?",
			)
				.bind(user.userId)
				.first<{ cnt: number }>()
		)?.cnt;
		assert.equal(r2AfterFirst, 1);
		assert.equal(batchesAfterFirst, 1);

		// 2. Re-uploading identical data under a brand-new batchId writes 0 records, 0 R2 objects, 0 sync_batches
		const res2 = (await (
			await h.fetchWorker("/api/sync/upload", {
				method: "POST",
				headers: {
					Authorization: `Bearer ${dev.deviceToken}`,
					"Content-Type": "application/json",
				},
				body: JSON.stringify({ batchId: "diff-b2", ...initialPayload }),
			})
		).json()) as {
			uploadedCount: number;
			unchangedCount: number;
			todayUploadedCount: number;
			lastSyncAt: number;
		};
		assert.equal(res2.uploadedCount, 0);
		assert.equal(res2.unchangedCount, 4);
		assert.equal(res2.todayUploadedCount, 4);
		assert.ok(res2.lastSyncAt > 0);
		assert.equal(h.r2.objects.size, r2AfterFirst);
		const batchesAfterSecond = (
			await h.env.DB.prepare(
				"SELECT COUNT(*) AS cnt FROM sync_batches WHERE user_id = ?",
			)
				.bind(user.userId)
				.first<{ cnt: number }>()
		)?.cnt;
		assert.equal(batchesAfterSecond, 1);

		// 3. Uploading with ONLY today's steps changed counts uploadedCount=1, unchangedCount=3, and writes 1 new R2 delta
		const res3 = (await (
			await h.fetchWorker("/api/sync/upload", {
				method: "POST",
				headers: {
					Authorization: `Bearer ${dev.deviceToken}`,
					"Content-Type": "application/json",
				},
				body: JSON.stringify({
					batchId: "diff-b3",
					...initialPayload,
					dailyMetrics: [
						{ ...initialPayload.dailyMetrics[0], sum: 5450 },
						initialPayload.dailyMetrics[1],
					],
				}),
			})
		).json()) as {
			uploadedCount: number;
			unchangedCount: number;
			todayUploadedCount: number;
		};
		assert.equal(res3.uploadedCount, 1);
		assert.equal(res3.unchangedCount, 3);
		assert.equal(res3.todayUploadedCount, 5);
		assert.equal(h.r2.objects.size, r2AfterFirst + 1);

		// 4. Reconciling unchanged dates preserves server-derived sleep_duration and writes 0 new R2 archives
		const r2BeforeReconcile = h.r2.objects.size;
		const resReconcile = (await (
			await h.fetchWorker("/api/sync/upload", {
				method: "POST",
				headers: {
					Authorization: `Bearer ${dev.deviceToken}`,
					"Content-Type": "application/json",
				},
				body: JSON.stringify({
					batchId: "diff-reconcile-4",
					...initialPayload,
					dailyMetrics: [
						{ ...initialPayload.dailyMetrics[0], sum: 5450 },
						initialPayload.dailyMetrics[1],
					],
					reconcileDates: ["2026-12-22"],
				}),
			})
		).json()) as {
			uploadedCount: number;
			deletedCount: number;
			unchangedCount: number;
		};
		assert.equal(resReconcile.uploadedCount, 0);
		assert.equal(resReconcile.deletedCount, 0);
		assert.equal(h.r2.objects.size, r2BeforeReconcile);
		const sleepDurRow = await h.env.DB.prepare(
			"SELECT sum_value FROM metric_daily WHERE user_id = ? AND date = '2026-12-22' AND metric = 'sleep_duration'",
		)
			.bind(user.userId)
			.first<{ sum_value: number }>();
		assert.equal(sleepDurRow?.sum_value, 6.67);

		// 5. Empty heartbeat batch writes 0 R2 objects and still returns latest dataEpoch
		const resEmpty = (await (
			await h.fetchWorker("/api/sync/upload", {
				method: "POST",
				headers: {
					Authorization: `Bearer ${dev.deviceToken}`,
					"Content-Type": "application/json",
				},
				body: JSON.stringify({
					batchId: "diff-empty-5",
					categories: ["activity"],
				}),
			})
		).json()) as { uploadedCount: number; dataEpoch: number };
		assert.equal(resEmpty.uploadedCount, 0);
		assert.equal(resEmpty.dataEpoch, 1);
		assert.equal(h.r2.objects.size, r2BeforeReconcile);

		// 6. Wiping a health category increments dataEpoch so mobile clients invalidate local fingerprints
		const wipeRes = await h.fetchWorker("/api/data/categories/activity", {
			method: "DELETE",
			headers: {
				Origin: "https://healthlens.example.com",
				Cookie: user.cookie,
			},
		});
		assert.equal(wipeRes.status, 200);

		const pendingRes = (await (
			await h.fetchWorker("/api/sync/pending", {
				headers: { Authorization: `Bearer ${dev.deviceToken}` },
			})
		).json()) as { dataEpoch: number };
		assert.equal(pendingRes.dataEpoch, 2);

		const resAfterWipe = (await (
			await h.fetchWorker("/api/sync/upload", {
				method: "POST",
				headers: {
					Authorization: `Bearer ${dev.deviceToken}`,
					"Content-Type": "application/json",
				},
				body: JSON.stringify({
					batchId: "diff-after-wipe-5",
					categories: ["activity"],
					dailyMetrics: [initialPayload.dailyMetrics[1]],
				}),
			})
		).json()) as { uploadedCount: number; dataEpoch: number };
		assert.equal(resAfterWipe.dataEpoch, 2);
		assert.equal(resAfterWipe.uploadedCount, 1);
	});
});
