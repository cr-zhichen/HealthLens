import assert from "node:assert/strict";
import { describe, it } from "node:test";
import { ensureSchema, MIGRATIONS } from "../src/db/schema.ts";
import {
	createSignedInUser,
	createSqliteD1,
	createTestHarness,
	parseMcpSseOrJson,
} from "./helpers.ts";

async function pairDevice(
	h: ReturnType<typeof createTestHarness>,
	cookie: string,
	name = "iPhone 17 Pro",
) {
	const pair = (await (
		await h.fetchWorker("/api/devices/pairings", {
			method: "POST",
			headers: { Origin: "https://healthlens.example.com", Cookie: cookie },
		})
	).json()) as { code: string };
	return (await (
		await h.fetchWorker("/api/pair/exchange", {
			method: "POST",
			headers: { "Content-Type": "application/json" },
			body: JSON.stringify({ code: pair.code, deviceName: name }),
		})
	).json()) as { deviceId: string; deviceToken: string };
}

async function createConnector(
	h: ReturnType<typeof createTestHarness>,
	cookie: string,
	allowedCategories: string[],
) {
	const res = await h.fetchWorker("/api/agents/key-url", {
		method: "POST",
		headers: {
			Origin: "https://healthlens.example.com",
			Cookie: cookie,
			"Content-Type": "application/json",
		},
		body: JSON.stringify({
			displayName: "穿戴评测助手",
			allowedCategories,
		}),
	});
	assert.equal(res.status, 200);
	const data = (await res.json()) as { connectorUrl: string };
	return new URL(data.connectorUrl).pathname;
}

async function callMcpTool<T = Record<string, unknown>>(
	h: ReturnType<typeof createTestHarness>,
	mcpPath: string,
	name: string,
	args: Record<string, unknown> = {},
): Promise<T> {
	const res = await h.fetchWorker(mcpPath, {
		method: "POST",
		headers: {
			"Content-Type": "application/json",
			Accept: "application/json, text/event-stream",
		},
		body: JSON.stringify({
			jsonrpc: "2.0",
			id: 1,
			method: "tools/call",
			params: { name, arguments: args },
		}),
	});
	assert.equal(res.status, 200);
	const rpc = await parseMcpSseOrJson(res);
	assert.ok(!rpc.result?.isError, `MCP tool ${name} failed`);
	const text = rpc.result?.content?.[0]?.text ?? "{}";
	return JSON.parse(text) as T;
}

describe("Third-party wearable sources & unified attribution", () => {
	it("persists brand-agnostic wearableSources on device PATCH and exposes them via devices API & MCP freshness", async () => {
		const h = createTestHarness();
		const user = await createSignedInUser(h, "wearable_dev");
		const dev = await pairDevice(h, user.cookie);
		const now = Date.now();

		const patchRes = await h.fetchWorker("/api/devices/current", {
			method: "PATCH",
			headers: {
				Authorization: `Bearer ${dev.deviceToken}`,
				"Content-Type": "application/json",
			},
			body: JSON.stringify({
				wearableSources: [
					{
						provider: "OPPO",
						sourceName: "OPPO 健康",
						accountLabel: "138****1234",
						status: "connected",
						connectedAt: now - 3600_000,
						lastSyncAt: now - 60_000,
					},
					{
						provider: "huawei",
						sourceName: "",
						accountLabel: null,
						status: "expired",
						connectedAt: now - 86_400_000,
						lastSyncAt: null,
					},
				],
			}),
		});
		assert.equal(patchRes.status, 200);
		const patchJson = (await patchRes.json()) as {
			device: {
				wearableSources: Array<{
					provider: string;
					sourceName: string;
					status: string;
				}>;
			};
		};
		assert.equal(patchJson.device.wearableSources.length, 2);
		assert.equal(patchJson.device.wearableSources[0]?.provider, "oppo");
		assert.equal(patchJson.device.wearableSources[0]?.sourceName, "OPPO 健康");
		assert.equal(
			patchJson.device.wearableSources[1]?.sourceName,
			"华为运动健康",
		);
		assert.equal(patchJson.device.wearableSources[1]?.status, "expired");

		const listRes = await h.fetchWorker("/api/devices", {
			headers: { Cookie: user.cookie },
		});
		assert.equal(listRes.status, 200);
		const listJson = (await listRes.json()) as {
			devices: Array<{ wearableSources: Array<{ provider: string }> }>;
		};
		assert.deepEqual(
			listJson.devices[0]?.wearableSources.map((s) => s.provider),
			["oppo", "huawei"],
		);

		const mcpPath = await createConnector(h, user.cookie, ["activity"]);
		const overview = (await callMcpTool(
			h,
			mcpPath,
			"get_health_overview",
			{},
		)) as {
			freshness: {
				wearableSources: Array<{
					provider: string;
					sourceName: string;
					status: string;
				}>;
			};
		};
		assert.equal(overview.freshness.wearableSources.length, 2);
		assert.equal(overview.freshness.wearableSources[0]?.provider, "oppo");
	});

	it("tracks unified origin across Path A & Path B metrics, hybrid sleep supplements, workouts, samples, MCP tools & export", async () => {
		const h = createTestHarness();
		const user = await createSignedInUser(h, "wearable_attr");
		const dev = await pairDevice(h, user.cookie);
		const today = new Intl.DateTimeFormat("en-CA", {
			timeZone: "Asia/Shanghai",
		}).format(new Date());
		const yesterday = new Intl.DateTimeFormat("en-CA", {
			timeZone: "Asia/Shanghai",
		}).format(new Date(Date.now() - 86_400_000));
		const nowMs = Date.now();

		const uploadRes = await h.fetchWorker("/api/sync/upload", {
			method: "POST",
			headers: {
				Authorization: `Bearer ${dev.deviceToken}`,
				"Content-Type": "application/json",
			},
			body: JSON.stringify({
				batchId: "wearable-batch-1",
				categories: [
					"activity",
					"heart",
					"sleep",
					"workouts",
					"mindfulness",
					"hearing_mobility",
				],
				dailyMetrics: [
					// Native Apple Health steps (no sourceProvider)
					{
						date: today,
						metric: "steps",
						category: "activity",
						unit: "步",
						sum: 9200,
						latest: 9200,
						sampleCount: 1,
					},
					// Third-party OPPO resting HR (Path A)
					{
						date: today,
						metric: "resting_heart_rate",
						category: "heart",
						unit: "bpm",
						avg: 58,
						latest: 58,
						sampleCount: 1,
						sourceProvider: "oppo",
						sourceName: "OPPO 健康",
					},
					// Third-party OPPO stress_score (Path B)
					{
						date: today,
						metric: "stress_score",
						category: "mindfulness",
						unit: "分",
						avg: 42,
						min: 25,
						max: 68,
						latest: 38,
						sampleCount: 8,
						sourceProvider: "oppo",
						sourceName: "OPPO 健康",
					},
				],
				sleepSessions: [
					// Hybrid sleep night on today: native sleep stages + OPPO Path B wrist temp & breathing disturbances
					{
						id: `sleep:${today}:primary`,
						date: today,
						isPrimary: true,
						startAt: nowMs - 8 * 3600_000,
						endAt: nowMs - 3600_000,
						inBedSec: 25200,
						asleepSec: 23400,
						deepSec: 5400,
						remSec: 5400,
						coreSec: 12600,
						awakeSec: 1800,
						efficiency: 92.9,
						wristTempDelta: 0.25,
						breathingDisturbances: 3.2,
						supplementSources: {
							wristTempDelta: { provider: "oppo", sourceName: "OPPO 健康" },
							breathingDisturbances: {
								provider: "oppo",
								sourceName: "OPPO 健康",
							},
						},
						stages: [],
					},
					// Fully third-party OPPO sleep night on yesterday -> must propagate origin to derived sleep_duration
					{
						id: `sleep:${yesterday}:primary`,
						date: yesterday,
						isPrimary: true,
						startAt: nowMs - 32 * 3600_000,
						endAt: nowMs - 25 * 3600_000,
						inBedSec: 25200,
						asleepSec: 21600,
						deepSec: 4800,
						remSec: 4800,
						coreSec: 12000,
						awakeSec: 3600,
						efficiency: 85.7,
						sourceProvider: "oppo",
						sourceName: "OPPO 健康",
						stages: [],
					},
				],
				workouts: [
					{
						id: "w-oppo-run-1",
						activityType: "running",
						activityLabel: "户外跑步",
						startAt: nowMs - 7200_000,
						endAt: nowMs - 5400_000,
						localDate: today,
						durationSec: 1800,
						activeEnergyKcal: 260,
						totalDistanceM: 4800,
						avgHr: 148,
						sourceProvider: "oppo",
						sourceName: "OPPO 健康",
					},
				],
				samples: [
					{
						id: "native-mindful-1",
						category: "mindfulness",
						type: "mindful_session",
						startAt: nowMs - 3600_000,
						endAt: nowMs - 3000_000,
						localDate: today,
						valueNum: 10,
						unit: "min",
						sourceName: "Apple Watch",
					},
					{
						id: "oppo_ecg_1",
						category: "heart",
						type: "ecg",
						startAt: nowMs - 1800_000,
						endAt: nowMs - 1770_000,
						localDate: today,
						valueNum: 66,
						valueText: "sinus_rhythm",
						unit: "bpm",
						sourceName: "OPPO 健康",
						sourceProvider: "oppo",
						payload: { classification: "sinus_rhythm" },
					},
					{
						id: "oppo_osa_1",
						category: "sleep",
						type: "snore_osa_summary",
						startAt: nowMs - 3600_000,
						endAt: nowMs - 3600_000,
						localDate: today,
						valueNum: 3.2,
						valueText: "low",
						unit: "次/时",
						sourceName: "OPPO 健康",
						sourceProvider: "oppo",
						payload: { ahi: 3.2 },
					},
				],
			}),
		});
		assert.equal(uploadRes.status, 200);
		const uploadJson = (await uploadRes.json()) as {
			ok: boolean;
			uploadedCount: number;
		};
		assert.equal(uploadJson.ok, true);
		assert.ok(uploadJson.uploadedCount >= 8);

		const mcpPath = await createConnector(h, user.cookie, [
			"activity",
			"heart",
			"sleep",
			"workouts",
			"mindfulness",
			"hearing_mobility",
		]);

		// 1. get_health_overview
		const overview = (await callMcpTool(h, mcpPath, "get_health_overview", {
			date: today,
		})) as Record<string, unknown>;
		const activity = overview.activity as Record<string, unknown>;
		assert.equal(activity.origin, undefined); // native Apple Health
		const heart = overview.heart as Record<string, Record<string, unknown>>;
		assert.deepEqual(heart.latestRestingHr?.origin, {
			isThirdParty: true,
			provider: "oppo",
			sourceName: "OPPO 健康",
		});
		const stress = overview.stress as { latest: Record<string, unknown> };
		assert.equal(stress.latest.value, 42);
		assert.deepEqual(stress.latest.origin, {
			isThirdParty: true,
			provider: "oppo",
			sourceName: "OPPO 健康",
		});
		const sleep = overview.sleep as Record<string, unknown>;
		assert.equal(sleep.origin, undefined); // native sleep stages
		assert.deepEqual(sleep.supplementOrigins, {
			wristTempDelta: {
				isThirdParty: true,
				provider: "oppo",
				sourceName: "OPPO 健康",
			},
			breathingDisturbances: {
				isThirdParty: true,
				provider: "oppo",
				sourceName: "OPPO 健康",
			},
		});
		const workouts = overview.workouts as {
			recentItems: Array<Record<string, unknown>>;
		};
		assert.deepEqual(workouts.recentItems[0]?.origin, {
			isThirdParty: true,
			provider: "oppo",
			sourceName: "OPPO 健康",
		});

		// 2. query_metric_series (verifying sleep_duration propagated OPPO origin on yesterday, native on today)
		const seriesRes = (await callMcpTool(h, mcpPath, "query_metric_series", {
			metrics: ["sleep_duration", "stress_score"],
			days: 7,
		})) as {
			series: Record<
				string,
				{
					origins?: Array<{ provider: string; sourceName: string }>;
					points: Array<{
						date: string;
						origin?: { isThirdParty: boolean; provider: string };
					}>;
				}
			>;
		};
		assert.equal(seriesRes.series.sleep_duration?.origins?.length, 1);
		assert.equal(
			seriesRes.series.sleep_duration?.origins?.[0]?.provider,
			"oppo",
		);
		const yPoint = seriesRes.series.sleep_duration?.points.find(
			(p) => p.date === yesterday,
		);
		const tPoint = seriesRes.series.sleep_duration?.points.find(
			(p) => p.date === today,
		);
		assert.equal(yPoint?.origin?.isThirdParty, true);
		assert.equal(tPoint?.origin, undefined);
		assert.equal(seriesRes.series.stress_score?.origins?.[0]?.provider, "oppo");

		// 3. query_health_records
		const recordsRes = (await callMcpTool(h, mcpPath, "query_health_records", {
			days: 7,
		})) as {
			records: Array<{
				id: string;
				isThirdParty: boolean;
				origin?: { isThirdParty: true; provider: string; sourceName: string };
			}>;
		};
		const nativeRec = recordsRes.records.find(
			(r) => r.id === "native-mindful-1",
		);
		const ecgRec = recordsRes.records.find((r) => r.id === "oppo_ecg_1");
		const osaRec = recordsRes.records.find((r) => r.id === "oppo_osa_1");
		assert.equal(nativeRec?.isThirdParty, false);
		assert.equal(nativeRec?.origin, undefined);
		assert.equal(ecgRec?.isThirdParty, true);
		assert.deepEqual(ecgRec?.origin, {
			isThirdParty: true,
			provider: "oppo",
			sourceName: "OPPO 健康",
		});
		assert.equal(osaRec?.isThirdParty, true);

		// 4. Diff detection when sourceProvider changes on existing metric_daily row
		const updateOriginRes = await h.fetchWorker("/api/sync/upload", {
			method: "POST",
			headers: {
				Authorization: `Bearer ${dev.deviceToken}`,
				"Content-Type": "application/json",
			},
			body: JSON.stringify({
				batchId: "wearable-batch-2",
				categories: ["activity"],
				dailyMetrics: [
					{
						date: today,
						metric: "steps",
						category: "activity",
						unit: "步",
						sum: 9200,
						latest: 9200,
						sampleCount: 1,
						sourceProvider: "oppo",
						sourceName: "OPPO 健康",
					},
				],
			}),
		});
		assert.equal(updateOriginRes.status, 200);
		const updateJson = (await updateOriginRes.json()) as {
			uploadedCount: number;
			unchangedCount: number;
		};
		assert.equal(updateJson.uploadedCount, 1);
		assert.equal(updateJson.unchangedCount, 0);

		// 5. Subsequent HealthKit-only sleep sync (without Path B supplement fields) must NOT wipe existing third-party wristTempDelta/breathingDisturbances
		const preserveSleepRes = await h.fetchWorker("/api/sync/upload", {
			method: "POST",
			headers: {
				Authorization: `Bearer ${dev.deviceToken}`,
				"Content-Type": "application/json",
			},
			body: JSON.stringify({
				batchId: "wearable-batch-3",
				categories: ["sleep"],
				sleepSessions: [
					{
						id: `sleep:${today}:primary`,
						date: today,
						isPrimary: true,
						startAt: nowMs - 8 * 3600_000,
						endAt: nowMs - 3600_000,
						inBedSec: 25200,
						asleepSec: 23400,
						deepSec: 5400,
						remSec: 5400,
						coreSec: 12600,
						awakeSec: 1800,
						efficiency: 92.9,
						wristTempDelta: null,
						breathingDisturbances: null,
						stages: [],
					},
				],
			}),
		});
		assert.equal(preserveSleepRes.status, 200);
		const preserveOverview = (await callMcpTool(
			h,
			mcpPath,
			"get_health_overview",
			{ date: today },
		)) as {
			sleep: {
				wristTempDelta: number | null;
				breathingDisturbances: number | null;
				supplementOrigins?: Record<string, { provider: string }>;
			};
		};
		assert.equal(preserveOverview.sleep.wristTempDelta, 0.25);
		assert.equal(preserveOverview.sleep.breathingDisturbances, 3.2);
		assert.equal(
			preserveOverview.sleep.supplementOrigins?.wristTempDelta?.provider,
			"oppo",
		);

		// 6. CSV export includes source_provider & source_name columns
		const exportRes = await h.fetchWorker("/api/data/export", {
			method: "POST",
			headers: {
				Origin: "https://healthlens.example.com",
				Cookie: user.cookie,
				"Content-Type": "application/json",
			},
			body: JSON.stringify({ range: "30d", format: "csv" }),
		});
		assert.equal(exportRes.status, 200);
		const exportJob = (await exportRes.json()) as { downloadUrl: string };
		const csvRes = await h.fetchWorker(exportJob.downloadUrl);
		const csvText = await csvRes.text();
		assert.ok(csvText.includes("source_provider,source_name"));
		assert.ok(csvText.includes(",oppo,OPPO 健康"));
	});

	it("migrates legacy third-party hrv_sdnn rows to hrv_rmssd in schema v8 while preserving native hrv_sdnn", async () => {
		const db = createSqliteD1();
		await db
			.prepare(
				`CREATE TABLE IF NOT EXISTS schema_migrations (
					version INTEGER PRIMARY KEY,
					applied_at INTEGER NOT NULL
				)`,
			)
			.run();
		for (const m of MIGRATIONS) {
			if (m.version >= 8) continue;
			await db.batch([
				...m.statements.map((sql) => db.prepare(sql)),
				db
					.prepare(
						"INSERT OR IGNORE INTO schema_migrations (version, applied_at) VALUES (?, ?)",
					)
					.bind(m.version, Date.now()),
			]);
		}

		const now = Date.now();
		await db
			.prepare(
				`INSERT INTO users (id, username, password_hash, must_change_password, created_at, updated_at)
				 VALUES ('u1', 'mig_user', 'hash', 0, ?, ?)`,
			)
			.bind(now, now)
			.run();
		await db
			.prepare(
				`INSERT INTO metric_daily (user_id, date, metric, category, unit, avg_value, latest_value, sample_count, updated_at, source_provider, source_name)
				 VALUES ('u1', '2026-12-27', 'hrv_sdnn', 'heart', 'ms', 36.5, 36.5, 4, ?, 'oppo', 'OPPO 健康')`,
			)
			.bind(now)
			.run();
		await db
			.prepare(
				`INSERT INTO metric_daily (user_id, date, metric, category, unit, avg_value, latest_value, sample_count, updated_at, source_provider, source_name)
				 VALUES ('u1', '2026-12-28', 'hrv_sdnn', 'heart', 'ms', 64.2, 64.2, 5, ?, NULL, NULL)`,
			)
			.bind(now)
			.run();

		await ensureSchema(db);

		const rows = (
			await db
				.prepare(
					`SELECT date, metric, avg_value, source_provider, source_name
					 FROM metric_daily WHERE user_id = 'u1' ORDER BY date ASC`,
				)
				.all<{
					date: string;
					metric: string;
					avg_value: number;
					source_provider: string | null;
					source_name: string | null;
				}>()
		).results;

		assert.equal(rows.length, 2);
		assert.deepEqual(rows[0], {
			date: "2026-12-27",
			metric: "hrv_rmssd",
			avg_value: 36.5,
			source_provider: "oppo",
			source_name: "OPPO 健康",
		});
		assert.deepEqual(rows[1], {
			date: "2026-12-28",
			metric: "hrv_sdnn",
			avg_value: 64.2,
			source_provider: null,
			source_name: null,
		});
	});

	it("keeps Apple Watch SDNN and third-party RMSSD baselines isolated across overview, dashboard trends, and MCP", async () => {
		const h = createTestHarness();
		const user = await createSignedInUser(h, "dual_hrv_user");
		const dev = await pairDevice(h, user.cookie);
		const fmt = new Intl.DateTimeFormat("en-CA", {
			timeZone: "Asia/Shanghai",
		});
		const days = Array.from({ length: 5 }, (_, i) =>
			fmt.format(new Date(Date.now() - (4 - i) * 86_400_000)),
		);
		const today = days.at(-1) ?? fmt.format(new Date());
		const nowMs = Date.now();

		const dailyMetrics = [
			// Apple Watch native SDNN (~62-66 ms)
			...days.map((date, idx) => ({
				date,
				metric: "hrv_sdnn",
				category: "heart",
				unit: "ms",
				avg: 62 + idx,
				min: 58 + idx,
				max: 66 + idx,
				latest: 62 + idx,
				sampleCount: 5,
			})),
			// OPPO RMSSD (~35-39 ms)
			...days.map((date, idx) => ({
				date,
				metric: "hrv_rmssd",
				category: "heart",
				unit: "ms",
				avg: 35 + idx,
				min: 31 + idx,
				max: 39 + idx,
				latest: 35 + idx,
				sampleCount: 6,
				sourceProvider: "oppo",
				sourceName: "OPPO 健康",
			})),
		];

		const uploadRes = await h.fetchWorker("/api/sync/upload", {
			method: "POST",
			headers: {
				Authorization: `Bearer ${dev.deviceToken}`,
				"Content-Type": "application/json",
			},
			body: JSON.stringify({
				batchId: "dual-hrv-batch-1",
				categories: ["heart", "sleep"],
				dailyMetrics,
				sleepSessions: [
					{
						id: `sleep:${today}:primary`,
						date: today,
						isPrimary: true,
						startAt: nowMs - 8 * 3600_000,
						endAt: nowMs - 3600_000,
						inBedSec: 25200,
						asleepSec: 23400,
						deepSec: 5400,
						remSec: 5400,
						coreSec: 12600,
						awakeSec: 1800,
						efficiency: 92.9,
						avgHrv: 39,
						supplementSources: {
							avgHrv: { provider: "oppo", sourceName: "OPPO 健康" },
						},
						stages: [],
					},
				],
			}),
		});
		assert.equal(uploadRes.status, 200);

		const mcpPath = await createConnector(h, user.cookie, ["heart", "sleep"]);

		// 1. Overview exposes both variants with completely isolated baselines
		const overview = (await callMcpTool(h, mcpPath, "get_health_overview", {
			date: today,
		})) as {
			heart: {
				defaultHrvMethod: string;
				hrvMethod: string;
				hrvVariants: {
					sdnn: {
						latest: { value: number } | null;
						baseline30d: { mean: number } | null;
					};
					rmssd: {
						latest: {
							value: number;
							origin?: { provider: string; sourceName: string };
						} | null;
						baseline30d: { mean: number } | null;
					};
				};
			};
			sleep: {
				avgHrv: number | null;
				hrvMethod: string | null;
			};
		};
		assert.equal(overview.heart.defaultHrvMethod, "sdnn");
		assert.equal(overview.heart.hrvVariants.sdnn.latest?.value, 66);
		assert.equal(overview.heart.hrvVariants.sdnn.baseline30d?.mean, 64);
		assert.equal(overview.heart.hrvVariants.rmssd.latest?.value, 39);
		assert.equal(overview.heart.hrvVariants.rmssd.baseline30d?.mean, 37);
		assert.equal(
			overview.heart.hrvVariants.rmssd.latest?.origin?.provider,
			"oppo",
		);
		assert.equal(overview.sleep.avgHrv, 39);
		assert.equal(overview.sleep.hrvMethod, "RMSSD");

		// 2. Dashboard trends endpoint returns both SDNN & RMSSD variants for metric=hrv
		const trendRes = await h.fetchWorker(
			"/api/dashboard/trends?metric=hrv&range=30d",
			{ headers: { Cookie: user.cookie } },
		);
		assert.equal(trendRes.status, 200);
		const trendJson = (await trendRes.json()) as {
			hrvVariants?: {
				sdnn: {
					points: Array<{ value: number }>;
					baseline30d?: { mean: number };
				};
				rmssd: {
					points: Array<{ value: number }>;
					baseline30d?: { mean: number };
				};
			};
		};
		assert.equal(trendJson.hrvVariants?.sdnn.points.length, 5);
		assert.equal(trendJson.hrvVariants?.sdnn.baseline30d?.mean, 64);
		assert.equal(trendJson.hrvVariants?.rmssd.points.length, 5);
		assert.equal(trendJson.hrvVariants?.rmssd.baseline30d?.mean, 37);

		// 3. MCP compare_trends_and_baseline compares hrv_sdnn & hrv_rmssd independently
		const cmp = (await callMcpTool(h, mcpPath, "compare_trends_and_baseline", {
			days: 7,
		})) as {
			comparisons: Array<{
				metric: string;
				currentMean: number | null;
			}>;
		};
		const sdnnCmp = cmp.comparisons.find((c) => c.metric === "hrv_sdnn");
		const rmssdCmp = cmp.comparisons.find((c) => c.metric === "hrv_rmssd");
		assert.equal(sdnnCmp?.currentMean, 64);
		assert.equal(rmssdCmp?.currentMean, 37);
	});

	it("purges drifted third-party stress rows in schema v9 and drops future timestamps at upload boundary", async () => {
		const db = createSqliteD1();
		await db
			.prepare(
				`CREATE TABLE IF NOT EXISTS schema_migrations (
					version INTEGER PRIMARY KEY,
					applied_at INTEGER NOT NULL
				)`,
			)
			.run();
		for (const m of MIGRATIONS) {
			if (m.version >= 9) continue;
			await db.batch([
				...m.statements.map((sql) => db.prepare(sql)),
				db
					.prepare(
						"INSERT OR IGNORE INTO schema_migrations (version, applied_at) VALUES (?, ?)",
					)
					.bind(m.version, Date.now()),
			]);
		}

		const now = Date.now();
		await db
			.prepare(
				`INSERT INTO users (id, username, password_hash, must_change_password, created_at, updated_at)
				 VALUES ('u9', 'mig_v9_user', 'hash', 0, ?, ?)`,
			)
			.bind(now, now)
			.run();
		await db
			.prepare(
				`INSERT INTO metric_daily (user_id, date, metric, category, unit, avg_value, latest_value, sample_count, updated_at, source_provider, source_name)
				 VALUES
				   ('u9', '2027-07-04', 'stress_score', 'mindfulness', '分', 66, 66, 1, ?, 'oppo', 'OPPO 健康'),
				   ('u9', '2026-12-29', 'hrv_rmssd', 'heart', 'ms', 39, 39, 5, ?, 'oppo', 'OPPO 健康')`,
			)
			.bind(now, now)
			.run();
		await db
			.prepare(
				`INSERT INTO health_samples (id, user_id, category, type, start_at, end_at, local_date, value_num, value_text, unit, source_name, source_provider, payload_json, updated_at)
				 VALUES
				   ('oppo_stress_future', 'u9', 'mindfulness', 'stress_reading', 1814675400000, 1814675400000, '2027-07-04', 66, '偏高', '分', 'OPPO 健康', 'oppo', '{}', ?),
				   ('oppo_osa_ok', 'u9', 'sleep', 'snore_osa_summary', 1798473600000, 1798473600000, '2026-12-29', 2.1, 'low', '次/时', 'OPPO 健康', 'oppo', '{}', ?)`,
			)
			.bind(now, now)
			.run();

		await ensureSchema(db);

		const remainingMetrics = (
			await db
				.prepare("SELECT metric, date FROM metric_daily WHERE user_id = 'u9'")
				.all<{ metric: string; date: string }>()
		).results;
		assert.deepEqual(remainingMetrics, [
			{ metric: "hrv_rmssd", date: "2026-12-29" },
		]);

		const remainingSamples = (
			await db
				.prepare("SELECT id FROM health_samples WHERE user_id = 'u9'")
				.all<{ id: string }>()
		).results;
		assert.deepEqual(remainingSamples, [{ id: "oppo_osa_ok" }]);

		// Upload boundary must ignore future-dated daily metrics and future-timestamped samples
		const h = createTestHarness();
		const user = await createSignedInUser(h, "future_guard_user");
		const dev = await pairDevice(h, user.cookie);
		const today = new Intl.DateTimeFormat("en-CA", {
			timeZone: "Asia/Shanghai",
		}).format(new Date());
		const nowMs = Date.now();
		const futureMs = nowMs + 3 * 3600_000;

		const uploadRes = await h.fetchWorker("/api/sync/upload", {
			method: "POST",
			headers: {
				Authorization: `Bearer ${dev.deviceToken}`,
				"Content-Type": "application/json",
			},
			body: JSON.stringify({
				batchId: "future-guard-batch-1",
				categories: ["mindfulness"],
				dailyMetrics: [
					{
						date: today,
						metric: "stress_score",
						category: "mindfulness",
						unit: "分",
						avg: 42,
						latest: 42,
						sampleCount: 3,
						sourceProvider: "oppo",
						sourceName: "OPPO 健康",
					},
					{
						date: "2099-01-01",
						metric: "stress_score",
						category: "mindfulness",
						unit: "分",
						avg: 88,
						latest: 88,
						sampleCount: 1,
						sourceProvider: "oppo",
						sourceName: "OPPO 健康",
					},
				],
				samples: [
					{
						id: "oppo_stress_valid",
						category: "mindfulness",
						type: "stress_reading",
						startAt: nowMs - 600_000,
						endAt: nowMs - 600_000,
						localDate: today,
						valueNum: 42,
						valueText: "正常",
						unit: "分",
						sourceName: "OPPO 健康",
						sourceProvider: "oppo",
					},
					{
						id: "oppo_stress_future_3h",
						category: "mindfulness",
						type: "stress_reading",
						startAt: futureMs,
						endAt: futureMs,
						localDate: today,
						valueNum: 88,
						valueText: "较高",
						unit: "分",
						sourceName: "OPPO 健康",
						sourceProvider: "oppo",
					},
				],
			}),
		});
		assert.equal(uploadRes.status, 200);
		const mcpPath = await createConnector(h, user.cookie, ["mindfulness"]);
		const records = (await callMcpTool(h, mcpPath, "query_health_records", {
			days: 7,
		})) as { records: Array<{ id: string }> };
		assert.deepEqual(
			records.records.map((r) => r.id),
			["oppo_stress_valid"],
		);
	});
});
