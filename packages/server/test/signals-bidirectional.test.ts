import assert from "node:assert/strict";
import { describe, it } from "node:test";
import { computeSleepRegularity } from "../src/analytics.ts";
import {
	enqueueDeviceCommand,
	handleDeviceCommandResult,
} from "../src/context.ts";
import { getLocationContext } from "../src/location.ts";
import {
	buildApnsRequest,
	type PushMessage,
	type PushProvider,
	type PushTarget,
} from "../src/push.ts";
import type { UserRow } from "../src/types.ts";
import {
	clearWeatherCacheForTests,
	fetchWeatherForLocation,
} from "../src/weather.ts";
import {
	createSignedInUser,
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
	opts: {
		displayName: string;
		allowedCategories: string[];
		canWriteDevice?: boolean;
		canRequestSync?: boolean;
		canNotifyUser?: boolean;
		locationPrecision?: "area" | "landmark" | "exact";
	},
) {
	const res = await h.fetchWorker("/api/agents/key-url", {
		method: "POST",
		headers: {
			Origin: "https://healthlens.example.com",
			Cookie: cookie,
			"Content-Type": "application/json",
		},
		body: JSON.stringify({
			displayName: opts.displayName,
			allowedCategories: opts.allowedCategories,
			canRequestSync: opts.canRequestSync ?? true,
			canNotifyUser: opts.canNotifyUser ?? true,
			canWriteDevice: opts.canWriteDevice ?? false,
			locationPrecision: opts.locationPrecision ?? "area",
		}),
	});
	assert.equal(res.status, 200);
	const data = (await res.json()) as { id: string; connectorUrl: string };
	return {
		id: data.id,
		path: new URL(data.connectorUrl).pathname,
	};
}

async function callMcpTool(
	h: ReturnType<typeof createTestHarness>,
	mcpPath: string,
	name: string,
	args: Record<string, unknown> = {},
) {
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
	return parseMcpSseOrJson(res);
}

describe("Weather, environment_daily, workout R2 detail, sleep regularity, medications & runtime", () => {
	it("fetches weather with 30m cache, degrades gracefully on error, persists environment_daily and keeps area precision coord-free", async () => {
		clearWeatherCacheForTests();
		const h = createTestHarness();
		const user = await createSignedInUser(h, "weather_u");
		const dev = await pairDevice(h, user.cookie);
		const now = Date.parse("2026-12-29T02:00:00Z");

		const reportRes = await h.fetchWorker("/api/location/report", {
			method: "POST",
			headers: {
				Authorization: `Bearer ${dev.deviceToken}`,
				"Content-Type": "application/json",
			},
			body: JSON.stringify({
				current: {
					recordedAt: now,
					source: "manual",
					latitude: 31.2304,
					longitude: 121.4737,
					city: "上海市",
					district: "徐汇区",
					locationTimezone: "Asia/Shanghai",
				},
			}),
		});
		assert.equal(reportRes.status, 200);

		let calls = 0;
		const mockFetcher: typeof fetch = async (input) => {
			calls++;
			const url = String(input);
			if (url.includes("air-quality")) {
				return Response.json({
					current: { us_aqi: 78, pm2_5: 24.3, pm10: 41.2 },
				});
			}
			return Response.json({
				elevation: 8,
				current: {
					time: "2026-12-29T10:00",
					temperature_2m: 12.4,
					apparent_temperature: 10.8,
					relative_humidity_2m: 62,
					precipitation: 0,
					surface_pressure: 1024.5,
					weather_code: 2,
					is_day: 1,
				},
				hourly: {
					time: ["2026-12-29T10:00", "2026-12-29T11:00", "2026-12-29T12:00"],
					temperature_2m: [12.4, 13.5, 14.2],
					precipitation_probability: [10, 25, 15],
					precipitation: [0, 0.2, 0],
					weather_code: [2, 61, 2],
				},
				daily: {
					temperature_2m_min: [6.1],
					temperature_2m_max: [14.8],
					uv_index_max: [3.2],
					sunrise: ["2026-12-29T06:51"],
					sunset: ["2026-12-29T17:02"],
				},
			});
		};

		const userRow = (await h.env.DB.prepare("SELECT * FROM users WHERE id = ?")
			.bind(user.userId)
			.first<UserRow>()) as UserRow;

		const ctx1 = await getLocationContext(h.env.DB, userRow, {
			precision: "area",
			includeWeather: true,
			weatherFetcher: mockFetcher,
			nowMs: now,
		});
		assert.equal(calls, 2);
		assert.equal(ctx1.current?.latitude, undefined);
		assert.equal(ctx1.weather?.current.tempC, 12.4);
		assert.equal(ctx1.weather?.current.weatherText, "多云");
		assert.equal(ctx1.weather?.airQuality?.usAqi, 78);
		assert.equal(ctx1.weather?.airQuality?.levelText, "良");
		assert.equal(ctx1.recentDailyEnvironment?.length, 1);
		assert.equal(ctx1.recentDailyEnvironment?.[0]?.city, "上海市");

		// 第二次在 30 分钟缓存期内直接命中缓存，不再发外部 HTTP 请求
		const ctx2 = await getLocationContext(h.env.DB, userRow, {
			precision: "area",
			includeWeather: true,
			weatherFetcher: mockFetcher,
			nowMs: now + 5 * 60_000,
		});
		assert.equal(calls, 2);
		assert.equal(ctx2.weather?.current.tempC, 12.4);

		// 外部接口失败时静默降级返回 null，不抛错
		const failedWeather = await fetchWeatherForLocation({
			latitude: 35.67,
			longitude: 139.65,
			timezone: "Asia/Tokyo",
			fetcher: async () => new Response("upstream error", { status: 503 }),
			nowMs: now,
		});
		assert.equal(failedWeather, null);

		// 删除 location 分类时同步清空 environment_daily
		const wipeRes = await h.fetchWorker("/api/data/categories/location", {
			method: "DELETE",
			headers: {
				Origin: "https://healthlens.example.com",
				Cookie: user.cookie,
			},
		});
		assert.equal(wipeRes.status, 200);
		const envCount = await h.env.DB.prepare(
			"SELECT COUNT(*) AS cnt FROM environment_daily WHERE user_id = ?",
		)
			.bind(user.userId)
			.first<{ cnt: number }>();
		assert.equal(envCount?.cnt, 0);
	});

	it("computes cross-midnight sleep regularity without wrap-around distortion", () => {
		const nights = [
			// 工作日：23:45 -> 07:15，跨午夜 00:15 -> 07:45
			{
				date: "2026-12-21",
				startAt: Date.parse("2026-12-20T23:45:00+08:00"),
				endAt: Date.parse("2026-12-21T07:15:00+08:00"),
			},
			{
				date: "2026-12-22",
				startAt: Date.parse("2026-12-22T00:15:00+08:00"),
				endAt: Date.parse("2026-12-22T07:45:00+08:00"),
			},
			{
				date: "2026-12-23",
				startAt: Date.parse("2026-12-22T23:55:00+08:00"),
				endAt: Date.parse("2026-12-23T07:25:00+08:00"),
			},
			// 周末（周六早晨醒来）：晚睡 1.5 小时
			{
				date: "2026-12-26",
				startAt: Date.parse("2026-12-26T01:30:00+08:00"),
				endAt: Date.parse("2026-12-26T09:00:00+08:00"),
			},
		];
		const reg = computeSleepRegularity(nights, "Asia/Shanghai");
		assert.ok(reg);
		// 跨午夜 23:45 / 00:15 / 23:55 / 01:30 的标准差应在 ~45 分钟量级，绝不会跳成几百分钟
		assert.ok(
			(reg.bedtimeStdDevMin ?? 999) < 80,
			`unexpected stdDev: ${reg.bedtimeStdDevMin}`,
		);
		assert.ok(
			(reg.socialJetlagMin ?? 0) >= 80 && (reg.socialJetlagMin ?? 0) <= 105,
			`unexpected socialJetlagMin: ${reg.socialJetlagMin}`,
		);
	});

	it("uploads workoutDetails to R2, serves get_workout_detail, tracks medications/state_of_mind/motion and protects deviceTimezone without location grant", async () => {
		const h = createTestHarness();
		const user = await createSignedInUser(h, "rich_u");
		const dev = await pairDevice(h, user.cookie);
		const now = Date.now();
		const today = new Date(now + 8 * 3600_000).toISOString().slice(0, 10);

		// 设备瞬态状态（模拟飞到韩国首尔 +09:00，相对上海 +08:00 时差 +1h）
		const patchRes = await h.fetchWorker("/api/devices/current", {
			method: "PATCH",
			headers: {
				Authorization: `Bearer ${dev.deviceToken}`,
				"Content-Type": "application/json",
			},
			body: JSON.stringify({
				deviceTimezone: "Asia/Seoul",
				batteryLevel: 35,
				batteryState: "unplugged",
				lowPowerMode: true,
				audioRoute: "headphones",
				enabledCategories: [
					"activity",
					"workouts",
					"mindfulness",
					"medications",
				],
			}),
		});
		assert.equal(patchRes.status, 200);

		// 上报 CoreMotion 实时动作与锁屏步数
		const motionRes = await h.fetchWorker("/api/motion/report", {
			method: "POST",
			headers: {
				Authorization: `Bearer ${dev.deviceToken}`,
				"Content-Type": "application/json",
			},
			body: JSON.stringify({
				recordedAt: now,
				currentActivity: "stationary",
				confidence: "high",
				stationarySince: now - 95 * 60_000,
				stationaryMinutes: 95,
				todaySteps: 4320,
				todayFloors: 5,
				automotiveMinutes24h: 40,
				walkingMinutes24h: 35,
			}),
		});
		assert.equal(motionRes.status, 200);

		// 上传运动+R2详情、带情绪标签的心情样本、用药与服药事件
		const uploadRes = await h.fetchWorker("/api/sync/upload", {
			method: "POST",
			headers: {
				Authorization: `Bearer ${dev.deviceToken}`,
				"Content-Type": "application/json",
			},
			body: JSON.stringify({
				batchId: "batch-rich-1",
				categories: ["workouts", "mindfulness", "medications"],
				workouts: [
					{
						id: "wk-1",
						activityType: "running",
						activityLabel: "户外跑步",
						startAt: now - 3_600_000,
						endAt: now - 1_800_000,
						localDate: today,
						durationSec: 1800,
						activeEnergyKcal: 360,
						totalDistanceM: 5200,
						elevationAscendedM: 48,
						avgHr: 156,
						maxHr: 174,
						avgPaceSecPerKm: 346,
						avgPowerW: 268,
						hrZones: [5, 15, 45, 30, 5],
						metadata: {
							isIndoor: false,
							effortScore: 7,
							effortSource: "manual",
							weatherTempC: 11.5,
							hasRoute: true,
						},
					},
				],
				workoutDetails: {
					"wk-1": {
						splits: [
							{
								index: 1,
								distanceM: 1000,
								durationSec: 340,
								paceSecPerKm: 340,
								avgHr: 148,
							},
						],
						heartRateSeries: [{ tSec: 0, bpm: 120 }],
						routePoints: [{ lat: 31.23, lon: 121.47, eleM: 12, tSec: 0 }],
					},
				},
				samples: [
					{
						id: "som-1",
						category: "mindfulness",
						type: "state_of_mind",
						startAt: now - 600_000,
						endAt: now - 600_000,
						localDate: today,
						valueNum: -0.45,
						valueText: "momentary_emotion",
						unit: "valence",
						sourceName: "Apple Watch",
						payload: {
							labels: ["stressed", "drained"],
							associations: ["work", "sleep"],
							valenceClassification: "unpleasant",
						},
					},
				],
				medications: [
					{
						id: "med_melatonin",
						displayName: "褪黑素",
						nickname: "助眠",
						generalForm: "tablet",
						isArchived: false,
						hasSchedule: true,
					},
				],
				medicationLogs: [
					{
						id: "medlog-1",
						medicationId: "med_melatonin",
						medicationName: "褪黑素（助眠）",
						status: "taken",
						scheduleType: "schedule",
						loggedAt: now - 10_000,
						localDate: today,
						doseQuantity: 1,
						unit: "tablet",
					},
					{
						id: "medlog-2",
						medicationId: "med_melatonin",
						medicationName: "褪黑素（助眠）",
						status: "skipped",
						scheduleType: "schedule",
						loggedAt: now - 86_400_000,
						localDate: today,
						doseQuantity: 0,
						unit: "tablet",
					},
				],
			}),
		});
		assert.equal(uploadRes.status, 200);

		// 连接器未授 location，仅授 workouts / activity / mindfulness / medications
		const conn = await createConnector(h, user.cookie, {
			displayName: "HealthBot",
			allowedCategories: ["activity", "workouts", "mindfulness", "medications"],
		});

		// 1. 验证 R2 运动详情可读取
		const wkDetailRpc = await callMcpTool(h, conn.path, "get_workout_detail", {
			workout_id: "wk-1",
		});
		assert.notEqual(wkDetailRpc.result.isError, true);
		const wkDetail = JSON.parse(wkDetailRpc.result.content[0]?.text ?? "{}");
		assert.equal(wkDetail.workout.effortScore, 7);
		assert.equal(wkDetail.detail.splits.length, 1);
		assert.equal(wkDetail.detail.routePoints.length, 1);

		// 2. 验证心情标签与原因通过 query_health_records 返回
		const somRpc = await callMcpTool(h, conn.path, "query_health_records", {
			category: "mindfulness",
			type: "state_of_mind",
		});
		const somData = JSON.parse(somRpc.result.content[0]?.text ?? "{}");
		assert.deepEqual(somData.records[0].details.labels, [
			"stressed",
			"drained",
		]);
		assert.deepEqual(somData.records[0].details.associations, [
			"work",
			"sleep",
		]);

		// 3. 验证用药查询与依从率统计，以及删除 tombstone
		const medRpc = await callMcpTool(h, conn.path, "query_medications", {
			days: 30,
		});
		const medData = JSON.parse(medRpc.result.content[0]?.text ?? "{}");
		assert.equal(medData.summary.activeCount, 1);
		assert.equal(medData.summary.adherencePct, 50);

		// 4. 验证概览包含实时久坐动作、用药，且未授 location 时隐藏 deviceTimezone 城市名但保留时差偏移
		const ovRpc = await callMcpTool(h, conn.path, "get_health_overview");
		const ov = JSON.parse(ovRpc.result.content[0]?.text ?? "{}");
		assert.equal(ov.activity.liveMotion.stationaryMinutes, 95);
		assert.equal(ov.freshness.deviceRuntime.utcOffsetDeltaHours, 1);
		assert.equal(ov.freshness.deviceRuntime.isTravelingAcrossTimezones, true);
		assert.equal(ov.freshness.deviceRuntime.deviceTimezone, undefined);
		assert.equal(ov.freshness.deviceRuntime.lowPowerMode, true);
		assert.equal(ov.mood.recentItems.length, 1);
		assert.deepEqual(ov.mood.recentItems[0].labels, ["stressed", "drained"]);
		assert.deepEqual(ov.mood.recentItems[0].associations, ["work", "sleep"]);
	});
});

describe("Bidirectional EventKit schedule/reminders, AlarmKit alarms, signals & write permission guard", () => {
	it("enforces canWriteDevice on manage_schedule/manage_alarms and completes full APNs command lifecycle", async () => {
		const h = createTestHarness();
		const user = await createSignedInUser(h, "cmd_u");
		const dev = await pairDevice(h, user.cookie);
		const now = Date.now();

		// 注册推送令牌并开启 schedule / alarms / signals
		await h.fetchWorker("/api/devices/current", {
			method: "PATCH",
			headers: {
				Authorization: `Bearer ${dev.deviceToken}`,
				"Content-Type": "application/json",
			},
			body: JSON.stringify({
				apnsToken:
					"abcdef0123456789abcdef0123456789abcdef0123456789abcdef0123456789",
				apnsEnv: "sandbox",
				notificationAuth: "granted",
				enabledCategories: ["schedule", "alarms", "signals"],
			}),
		});

		// 上行同步日历、待办与场景信号
		const schedRes = await h.fetchWorker("/api/schedule/sync", {
			method: "POST",
			headers: {
				Authorization: `Bearer ${dev.deviceToken}`,
				"Content-Type": "application/json",
			},
			body: JSON.stringify({
				events: [
					{
						id: "ev-1",
						calendarTitle: "韩国之行",
						title: "釜山海云台晚餐",
						location: "海云台",
						startAt: now + 3_600_000,
						endAt: now + 7_200_000,
						localDate: "2026-12-29",
						isAllDay: false,
						availability: "busy",
					},
				],
				reminders: [
					{
						id: "rem-1",
						listTitle: "出行清单",
						title: "带转换插头",
						dueAt: now + 1800_000,
						hasTime: true,
						priority: 1,
						isCompleted: false,
					},
				],
			}),
		});
		assert.equal(schedRes.status, 200);

		const sigRes = await h.fetchWorker("/api/signals/report", {
			method: "POST",
			headers: {
				Authorization: `Bearer ${dev.deviceToken}`,
				"Content-Type": "application/json",
			},
			body: JSON.stringify({
				signals: [
					{
						id: "sig-1",
						source: "shortcut",
						signalKind: "wakeup_alarm",
						title: "起床闹钟已按停",
						valueText: "07:12",
						recordedAt: now - 600_000,
					},
				],
			}),
		});
		assert.equal(sigRes.status, 200);

		// 1. 只读连接器（canWriteDevice=false）：可读日程和闹钟，但写操作必须被拦截
		const readOnlyConn = await createConnector(h, user.cookie, {
			displayName: "只读助手",
			allowedCategories: ["schedule", "alarms", "signals"],
			canWriteDevice: false,
		});
		const listRpc = await callMcpTool(h, readOnlyConn.path, "manage_schedule", {
			action: "list",
		});
		assert.notEqual(listRpc.result.isError, true);
		const listData = JSON.parse(listRpc.result.content[0]?.text ?? "{}");
		assert.equal(listData.events.length, 1);
		assert.equal(listData.reminders.length, 1);

		const deniedWrite = await callMcpTool(
			h,
			readOnlyConn.path,
			"manage_schedule",
			{
				action: "create_reminder",
				title: "不应成功",
			},
		);
		assert.equal(deniedWrite.result.isError, true);

		const deniedAlarm = await callMcpTool(
			h,
			readOnlyConn.path,
			"manage_alarms",
			{
				action: "create",
				kind: "timer",
				title: "不应成功",
				duration_sec: 300,
			},
		);
		assert.equal(deniedAlarm.result.isError, true);

		// 2. 可写连接器（canWriteDevice=true）：下发日程与闹钟指令，验证 APNs collapse-id 与指令闭环
		const writeConn = await createConnector(h, user.cookie, {
			displayName: "韩国之行助手",
			allowedCategories: ["schedule", "alarms", "signals"],
			canWriteDevice: true,
		});

		const createAlarmRpc = await callMcpTool(
			h,
			writeConn.path,
			"manage_alarms",
			{
				action: "create",
				kind: "fixed",
				title: "10:00 退房去金海机场",
				fire_iso: "2026-12-30T10:00:00+09:00",
				snooze_sec: 540,
			},
		);
		assert.notEqual(createAlarmRpc.result.isError, true);
		const createdAlarm = JSON.parse(
			createAlarmRpc.result.content[0]?.text ?? "{}",
		);
		assert.ok(createdAlarm.commandId);
		assert.ok(createdAlarm.alarmId);

		// 验证 APNs command 推送头使用了独立的 apns-collapse-id: hl-device-cmd
		const apnsReq = buildApnsRequest(
			{ token: "abcd".repeat(16), apnsEnv: "sandbox" },
			{
				kind: "command",
				commandId: createdAlarm.commandId,
				category: "alarms",
				initiator: "韩国之行助手",
				ttlSeconds: 600,
			},
			"jwt-token",
			"cn.ccrui.healthlens",
		);
		assert.equal(
			(apnsReq.init.headers as Record<string, string>)["apns-collapse-id"],
			"hl-device-cmd",
		);
		assert.equal(
			(apnsReq.init.headers as Record<string, string>)["apns-push-type"],
			"background",
		);

		// 同时用 mock push provider 测试 enqueueDeviceCommand 发送 silent push
		const sentMessages: Array<{ target: PushTarget; msg: PushMessage }> = [];
		const mockProvider: PushProvider = {
			async send(target, msg) {
				sentMessages.push({ target, msg });
				return { outcome: "ok", payload: { ok: true } };
			},
		};
		const userRow = (await h.env.DB.prepare("SELECT * FROM users WHERE id = ?")
			.bind(user.userId)
			.first<UserRow>()) as UserRow;
		const schedCmd = await enqueueDeviceCommand(h.env, {
			user: userRow,
			grant: null,
			initiatorLabel: "待办管家",
			category: "schedule",
			kind: "reminder_upsert",
			payload: { title: "10:15 退房去金海机场", dueAt: now + 7200_000 },
			pushProvider: mockProvider,
		});
		assert.equal(schedCmd.status, "pushed");
		assert.equal(sentMessages.length, 1);
		assert.equal(sentMessages[0]?.msg.kind, "command");

		// 模拟手机端拉取待执行指令
		const pendingRes = await h.fetchWorker("/api/commands/pending", {
			method: "GET",
			headers: { Authorization: `Bearer ${dev.deviceToken}` },
		});
		assert.equal(pendingRes.status, 200);
		const pendingData = (await pendingRes.json()) as {
			commands: Array<{ id: string; kind: string }>;
		};
		assert.equal(pendingData.commands.length, 2);

		// 模拟日程指令首次遇锁屏上报 locked_pending，然后解锁后上报 executed
		const lockReq = new Request(
			`https://healthlens.example.com/api/commands/${schedCmd.commandId}/result`,
			{
				method: "POST",
				headers: {
					Authorization: `Bearer ${dev.deviceToken}`,
					"Content-Type": "application/json",
				},
				body: JSON.stringify({ status: "locked_pending" }),
			},
		);
		const lockResp = await handleDeviceCommandResult(
			lockReq,
			h.env,
			schedCmd.commandId,
			mockProvider,
		);
		assert.equal(lockResp.status, 200);

		const doneSchedRes = await h.fetchWorker(
			`/api/commands/${schedCmd.commandId}/result`,
			{
				method: "POST",
				headers: {
					Authorization: `Bearer ${dev.deviceToken}`,
					"Content-Type": "application/json",
				},
				body: JSON.stringify({
					status: "executed",
					result: { nativeId: "ek-rem-99" },
				}),
			},
		);
		assert.equal(doneSchedRes.status, 200);

		const doneAlarmRes = await h.fetchWorker(
			`/api/commands/${createdAlarm.commandId}/result`,
			{
				method: "POST",
				headers: {
					Authorization: `Bearer ${dev.deviceToken}`,
					"Content-Type": "application/json",
				},
				body: JSON.stringify({
					status: "executed",
					result: { nativeId: createdAlarm.alarmId, state: "scheduled" },
				}),
			},
		);
		assert.equal(doneAlarmRes.status, 200);

		// AI 通过 get_sync_status(command_id) 与 get_daily_context 核验结果
		const statusRpc = await callMcpTool(h, writeConn.path, "get_sync_status", {
			command_id: createdAlarm.commandId,
		});
		const statusData = JSON.parse(statusRpc.result.content[0]?.text ?? "{}");
		assert.equal(statusData.deviceCommand.status, "executed");
		assert.equal(statusData.permissions.canWriteDevice, true);

		const ctxRpc = await callMcpTool(h, writeConn.path, "get_daily_context");
		const ctxData = JSON.parse(ctxRpc.result.content[0]?.text ?? "{}");
		assert.equal(ctxData.alarms.length, 1);
		assert.equal(ctxData.alarms[0].state, "scheduled");
		assert.equal(ctxData.signals.length, 1);
		assert.ok(
			ctxData.schedule.reminders.some(
				(r: { id: string }) => r.id === "ek-rem-99",
			),
		);

		// 3. 验证 manage_alarms(action=update) 缺少 alarm_id 时拒绝，不创建重复闹钟
		const badAlarmUpdate = await callMcpTool(
			h,
			writeConn.path,
			"manage_alarms",
			{
				action: "update",
				kind: "relative",
				title: "缺少 ID 不应创建",
				hour: 9,
				minute: 0,
			},
		);
		assert.equal(badAlarmUpdate.result.isError, true);

		// 4. 验证部分字段更新日程时，服务端投影保留未改动的时间与地点
		const partialUpdate = await callMcpTool(
			h,
			writeConn.path,
			"manage_schedule",
			{
				action: "update_event",
				event_id: "ev-1",
				title: "改名后的团队周会",
			},
		);
		assert.notEqual(partialUpdate.result.isError, true);
		const partialCmd = JSON.parse(
			partialUpdate.result.content[0]?.text ?? "{}",
		);
		const donePartialRes = await h.fetchWorker(
			`/api/commands/${partialCmd.commandId}/result`,
			{
				method: "POST",
				headers: {
					Authorization: `Bearer ${dev.deviceToken}`,
					"Content-Type": "application/json",
				},
				body: JSON.stringify({
					status: "executed",
					result: { nativeId: "ev-1" },
				}),
			},
		);
		assert.equal(donePartialRes.status, 200);
		const updatedEvRow = await h.env.DB.prepare(
			"SELECT title, calendar_title, location, start_at, end_at FROM calendar_events WHERE user_id = ? AND id = 'ev-1'",
		)
			.bind(user.userId)
			.first<{
				title: string;
				calendar_title: string;
				location: string | null;
				start_at: number;
				end_at: number;
			}>();
		assert.equal(updatedEvRow?.title, "改名后的团队周会");
		assert.equal(updatedEvRow?.calendar_title, "韩国之行");
		assert.equal(updatedEvRow?.location, "海云台");
		assert.equal(updatedEvRow?.start_at, now + 3_600_000);
		assert.equal(updatedEvRow?.end_at, now + 7_200_000);

		// 5. 验证 Web 指令端点边界校验：拒绝分类与操作不匹配
		const badWebCmd = await h.fetchWorker("/api/context/commands", {
			method: "POST",
			headers: {
				Cookie: user.cookie,
				Origin: "https://healthlens.example.com",
				"Content-Type": "application/json",
			},
			body: JSON.stringify({
				category: "alarms",
				kind: "calendar_delete",
				payload: { eventId: "ev-1" },
			}),
		});
		assert.equal(badWebCmd.status, 400);
	});
});
