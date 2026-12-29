import {
	type CallToolResult,
	createMcpHandler,
	McpServer,
} from "@modelcontextprotocol/server";
import * as z from "zod";
import pkg from "../package.json" with { type: "json" };
import {
	analyzeSleep,
	analyzeWorkouts,
	compareTrendsAndBaseline,
	getDailyContextSummary,
	getFreshnessInfo,
	getHealthOverview,
	getWorkoutDetail,
	queryHealthRecords,
	queryMedicationsSummary,
	queryMetricSeries,
} from "./analytics.ts";
import {
	enqueueDeviceCommand,
	getDeviceAlarmsView,
	getScheduleSnapshotView,
} from "./context.ts";
import { formatLocalIso } from "./http.ts";
import { getLocationContext, sanitizeLocationPrecision } from "./location.ts";
import { requestActiveSync } from "./sync.ts";
import {
	CATEGORY_IDS,
	categoryNameOf,
	parseJsonCategories,
} from "./taxonomy.ts";
import type {
	AgentGrantRow,
	AppEnv,
	CategoryId,
	DeviceCommandRow,
	LocationPrecision,
	UserRow,
} from "./types.ts";

const MCP_INSTRUCTIONS = `健康透镜（HealthLens）是用户的自托管个人健康与生活上下文数据中心，所有统计计算均在服务端完成，仅返回当前授权范围内的健康指标、环境天气、日程待办、系统闹钟与场景信号。

使用建议：
1. 优先调用 get_health_overview 了解用户近期整体状态（睡眠与作息规律度、心率/HRV、活动与实时久坐动作、体征、运动、位置与天气、近期日程/待办/闹钟/用药/场景信号及同步新鲜度）。
2. 如需单独查看当前位置、天气/空气质量、近期停留点与每日环境历史，调用 get_location_context（需授权 location 分类；按授权精度返回 area / landmark / exact，未授精确坐标时不返回经纬度）。
3. 如果返回的 freshness.isStale 为 true 且需要最新数据，可调用 request_data_sync 请求手机刷新（仅刷新位置传 ["location"]、仅刷新闹钟传 ["alarms"]，锁屏也可后台完成），随后通过 get_sync_status 查询同步或设备写入指令进度。
4. 查询指标历史用 query_metric_series；深度睡眠与作息规律度用 analyze_sleep；运动列表用 analyze_workouts，单次训练配速分段/心率曲线/轨迹用 get_workout_detail；周期对比与 90 天基线用 compare_trends_and_baseline；离散样本（含心情标签与原因、心电图、听力图、心理量表）用 query_health_records；用药清单与依从率用 query_medications；聚合查询近期日程、待办、场景信号、闹钟与每日环境用 get_daily_context。
5. 若已获授「允许写入日程、待办与系统闹钟」（canWriteDevice），可用 manage_schedule 写入/修改/完成/删除手机原生「日历」与「提醒事项」，用 manage_alarms 创建/修改/取消穿透静音与专注模式的 iOS AlarmKit 系统闹钟与倒计时（AlarmKit 仅管理健康透镜创建的闹钟）。
6. 若某条指标、睡眠、运动或离散记录带有 origin 字段（如 { isThirdParty: true, provider: "oppo", sourceName: "OPPO 健康" }）或 supplementOrigins，表示该数据来自第三方穿戴设备同步，解读时可注明数据来源；其中 hrv_sdnn（Apple Watch 等 SDNN 口径）与 hrv_rmssd（OPPO 等第三方穿戴 RMSSD 口径）生理量纲与基线完全独立，切勿跨口径直接横向比较数值大小。
7. 严格尊重用户的指标授权边界：未授权的分类或写权限不要反复请求。`;

/** 递归移除对象中值为 null / undefined 的空字段，减少大模型读取无数据字段的 Token 消耗。 */
function pruneNulls(value: unknown): unknown {
	if (Array.isArray(value)) {
		return value.map(pruneNulls);
	}
	if (value && typeof value === "object") {
		const out: Record<string, unknown> = {};
		for (const [k, v] of Object.entries(value)) {
			if (v === null || v === undefined) continue;
			out[k] = pruneNulls(v);
		}
		return out;
	}
	return value;
}

function jsonTextResult(data: unknown): CallToolResult {
	return {
		content: [
			{ type: "text", text: JSON.stringify(pruneNulls(data), null, 2) },
		],
	};
}

function errorResult(message: string): CallToolResult {
	return {
		isError: true,
		content: [{ type: "text", text: message }],
	};
}

export function handleMcp(
	request: Request,
	env: AppEnv,
	user: UserRow,
	grant: AgentGrantRow,
): Promise<Response> {
	return createMcpHandler(() => buildMcpServer(env, user, grant)).fetch(
		request,
	);
}

function buildMcpServer(
	env: AppEnv,
	user: UserRow,
	grant: AgentGrantRow,
): McpServer {
	const server = new McpServer(
		{ name: "healthlens", version: pkg.version },
		{ instructions: MCP_INSTRUCTIONS },
	);

	const allowedCategories = parseJsonCategories(grant.allowed_categories_json);
	const allowedSet = new Set<CategoryId>(allowedCategories);
	const locationPrecision: LocationPrecision = sanitizeLocationPrecision(
		grant.location_precision,
		allowedSet.has("location"),
	);
	const canWriteDevice = grant.can_write_device === 1;

	async function touchUsage(): Promise<void> {
		await env.DB.prepare(
			"UPDATE agent_grants SET last_used_at = ? WHERE id = ?",
		)
			.bind(Date.now(), grant.id)
			.run();
	}

	server.registerTool(
		"get_health_overview",
		{
			title: "获取健康概览",
			description:
				"获取授权范围内的综合健康概览，包含昨晚睡眠与恢复、心率与 HRV（含 30 天个人基线）、今日活动、体征与身体测量、近期运动汇总以及手机同步新鲜度。",
			inputSchema: z.object({
				date: z
					.string()
					.regex(/^\d{4}-\d{2}-\d{2}$/)
					.optional()
					.describe("目标日期（YYYY-MM-DD），默认使用用户所在时区的今天"),
			}),
			annotations: { readOnlyHint: true, openWorldHint: false },
		},
		async ({ date }) => {
			await touchUsage();
			const overview = await getHealthOverview(
				env.DB,
				user,
				allowedCategories,
				date,
				Date.now(),
				{ locationPrecision, env },
			);
			return jsonTextResult({
				authorizedCategories: allowedCategories,
				...overview,
			});
		},
	);

	server.registerTool(
		"query_metric_series",
		{
			title: "查询健康指标历史序列",
			description:
				"按天或按小时查询一个或多个健康指标的历史数据与服务端统计摘要（均值、最值、较上周期变化及 30 天个人基线，第三方穿戴来源指标会附带 origin 标注）。常用指标：steps、active_energy、hrv_sdnn（Apple Watch SDNN）、hrv_rmssd（第三方穿戴 RMSSD）、resting_heart_rate、heart_rate、sleep_duration、sleeping_wrist_temperature、oxygen_saturation、body_mass、body_fat_percentage、vo2_max、stress_score。",
			inputSchema: z.object({
				metrics: z
					.array(z.string().min(1))
					.min(1)
					.max(10)
					.describe("要查询的指标键列表"),
				days: z
					.number()
					.int()
					.min(1)
					.max(3650)
					.optional()
					.describe("向前回溯的天数，默认 30 天"),
				start_date: z
					.string()
					.regex(/^\d{4}-\d{2}-\d{2}$/)
					.optional()
					.describe("起始日期（YYYY-MM-DD）"),
				end_date: z
					.string()
					.regex(/^\d{4}-\d{2}-\d{2}$/)
					.optional()
					.describe("结束日期（YYYY-MM-DD）"),
				granularity: z
					.enum(["daily", "hourly"])
					.optional()
					.describe("时间粒度，默认 daily"),
			}),
			annotations: { readOnlyHint: true, openWorldHint: false },
		},
		async ({ metrics, days, start_date, end_date, granularity }) => {
			await touchUsage();
			const result = await queryMetricSeries(env.DB, user, allowedCategories, {
				metrics,
				days,
				startDate: start_date,
				endDate: end_date,
				granularity,
			});
			if (!result.ok) {
				const deniedNames = result.deniedMetrics
					.map(
						(d) => `${d.metric}（${categoryNameOf(d.category as CategoryId)}）`,
					)
					.join("、");
				return errorResult(
					`无权读取以下未授权的健康指标：${deniedNames}。请提醒用户在健康透镜控制台的「AI 应用」中调整授权范围。`,
				);
			}
			return jsonTextResult(result);
		},
	);

	server.registerTool(
		"analyze_sleep",
		{
			title: "睡眠与恢复分析",
			description:
				"分析指定天数内的每晚睡眠阶段（深睡、REM、核心睡眠、清醒）、睡眠效率及夜间心率/HRV/手腕温度统计。",
			inputSchema: z.object({
				days: z
					.number()
					.int()
					.min(1)
					.max(365)
					.optional()
					.describe("分析天数，默认 14 天"),
				end_date: z
					.string()
					.regex(/^\d{4}-\d{2}-\d{2}$/)
					.optional()
					.describe("截止日期（YYYY-MM-DD）"),
			}),
			annotations: { readOnlyHint: true, openWorldHint: false },
		},
		async ({ days, end_date }) => {
			await touchUsage();
			if (!allowedSet.has("sleep")) {
				return errorResult("当前授权未包含「睡眠与恢复」分类。");
			}
			return jsonTextResult(await analyzeSleep(env.DB, user, days, end_date));
		},
	);

	server.registerTool(
		"analyze_workouts",
		{
			title: "运动训练分析",
			description:
				"汇总指定时间段内的运动次数、总时长、总距离、总活动消耗及各次运动的心率区间分布。",
			inputSchema: z.object({
				days: z
					.number()
					.int()
					.min(1)
					.max(3650)
					.optional()
					.describe("分析天数，默认 30 天"),
				activity_type: z
					.string()
					.optional()
					.describe(
						"可选运动类型过滤，如 running、cycling、traditional_strength_training",
					),
				limit: z
					.number()
					.int()
					.min(1)
					.max(100)
					.optional()
					.describe("返回明细条数上限，默认 30"),
			}),
			annotations: { readOnlyHint: true, openWorldHint: false },
		},
		async ({ days, activity_type, limit }) => {
			await touchUsage();
			if (!allowedSet.has("workouts")) {
				return errorResult("当前授权未包含「运动记录」分类。");
			}
			return jsonTextResult(
				await analyzeWorkouts(env.DB, user, {
					days,
					activityType: activity_type,
					limit,
				}),
			);
		},
	);

	server.registerTool(
		"compare_trends_and_baseline",
		{
			title: "周期对比与个人基线统计",
			description:
				"由服务端直接计算当前周期与上一周期的均值变化、百分比变化，并与 90 天个人基线（P25–P75、标准差与 z-score）对比，大幅节省 Token。",
			inputSchema: z.object({
				metrics: z
					.array(z.string().min(1))
					.max(12)
					.optional()
					.describe("指标列表，省略时自动分析已授权的核心指标"),
				period_days: z
					.number()
					.int()
					.min(3)
					.max(90)
					.optional()
					.describe("对比周期天数，默认 7 天（近 7 天 vs 前 7 天）"),
			}),
			annotations: { readOnlyHint: true, openWorldHint: false },
		},
		async ({ metrics, period_days }) => {
			await touchUsage();
			const res = await compareTrendsAndBaseline(
				env.DB,
				user,
				allowedCategories,
				{ metrics, periodDays: period_days },
			);
			if (!res.ok) {
				return errorResult(
					`以下指标不在当前授权范围内：${res.deniedMetrics.join("、")}。`,
				);
			}
			return jsonTextResult(res);
		},
	);

	server.registerTool(
		"query_health_records",
		{
			title: "查询离散健康记录",
			description:
				"查询血压、血糖、身体成分测量、正念、心情状态、压力记录、鼾声/呼吸暂停摘要、跌倒事件、身体症状、心律事件、心电图或生理周期等离散健康样本（仅返回已授权分类，第三方穿戴来源记录会附带 isThirdParty 与 origin 标注）。",
			inputSchema: z.object({
				category: z
					.enum(CATEGORY_IDS as [CategoryId, ...CategoryId[]])
					.optional()
					.describe("按健康分类筛选"),
				type: z
					.string()
					.optional()
					.describe(
						"按具体记录类型筛选，如 blood_pressure、blood_glucose、state_of_mind、stress_reading、snore_osa_summary、ecg、fall_event",
					),
				days: z
					.number()
					.int()
					.min(1)
					.max(3650)
					.optional()
					.describe("回溯天数，默认 30 天"),
				limit: z
					.number()
					.int()
					.min(1)
					.max(200)
					.optional()
					.describe("最大返回条数，默认 50"),
			}),
			annotations: { readOnlyHint: true, openWorldHint: false },
		},
		async ({ category, type, days, limit }) => {
			await touchUsage();
			const res = await queryHealthRecords(env.DB, user, allowedCategories, {
				category,
				type,
				days,
				limit,
			});
			if (!res.ok) {
				return errorResult(
					`无权读取「${categoryNameOf(res.deniedCategory)}」分类数据。`,
				);
			}
			return jsonTextResult(res);
		},
	);

	server.registerTool(
		"get_location_context",
		{
			title: "获取当前位置与停留上下文",
			description:
				"获取用户最新一次位置（带时区本地时间、新鲜度、国家/省市/区县与自定义地点标签；按授权精度可选包含街道、所在地标及周边 250m 内最近 5 个附近地标，或完整经纬度）及可选的近期简要停留点。未授予精确坐标权限时绝不返回裸经纬度。",
			inputSchema: z.object({
				include_visits: z
					.boolean()
					.optional()
					.describe("是否包含近期简要停留点摘要（默认 true）"),
			}),
			annotations: { readOnlyHint: true, openWorldHint: false },
		},
		async ({ include_visits }) => {
			await touchUsage();
			if (!allowedSet.has("location")) {
				return errorResult(
					"当前授权未包含「位置与停留」分类。请提醒用户在健康透镜控制台的「AI 应用」中开启位置权限。",
				);
			}
			const ctx = await getLocationContext(env.DB, user, {
				precision: locationPrecision,
				includeVisits: include_visits ?? true,
				includeWeather: true,
				env,
			});
			return jsonTextResult(ctx);
		},
	);

	server.registerTool(
		"get_workout_detail",
		{
			title: "获取单次运动深度详情",
			description:
				"按 workout_id 获取单次运动记录的详细元数据（RPE 吃力程度、室内/户外、当时温湿度）以及存储在归档中的每公里分段配速、心率序列与降采样户外路线。",
			inputSchema: z.object({
				workout_id: z
					.string()
					.min(1)
					.describe("analyze_workouts 返回的运动记录 ID"),
			}),
			annotations: { readOnlyHint: true, openWorldHint: false },
		},
		async ({ workout_id }) => {
			await touchUsage();
			if (!allowedSet.has("workouts")) {
				return errorResult("当前授权未包含「运动记录」分类。");
			}
			const res = await getWorkoutDetail(env.DB, env.STORAGE, user, workout_id);
			if (!res) {
				return errorResult("未找到对应的运动记录。");
			}
			return jsonTextResult(res);
		},
	);

	server.registerTool(
		"query_medications",
		{
			title: "查询用药与补剂记录",
			description:
				"查询用户在苹果健康中追踪的药物/补剂清单、近期服用与漏服记录及依从率统计（需授权 medications 分类）。",
			inputSchema: z.object({
				days: z
					.number()
					.int()
					.min(1)
					.max(365)
					.optional()
					.describe("回溯天数，默认 30 天"),
				include_archived: z
					.boolean()
					.optional()
					.describe("是否包含已归档药物，默认 false"),
				limit: z
					.number()
					.int()
					.min(1)
					.max(200)
					.optional()
					.describe("服药记录条数上限，默认 50"),
			}),
			annotations: { readOnlyHint: true, openWorldHint: false },
		},
		async ({ days, include_archived, limit }) => {
			await touchUsage();
			if (!allowedSet.has("medications")) {
				return errorResult("当前授权未包含「用药与补剂」分类。");
			}
			return jsonTextResult(
				await queryMedicationsSummary(env.DB, user, {
					days,
					includeArchived: include_archived,
					limit,
				}),
			);
		},
	);

	server.registerTool(
		"get_daily_context",
		{
			title: "获取日程、待办、闹钟、场景信号与每日环境",
			description:
				"按已授权范围聚合返回近期与未来日程、未完成待办提醒（schedule）、健康透镜系统闹钟（alarms）、快捷指令/随手记生活信号（signals）、实时动作与久坐状态（activity）及每日天气与空气质量历史（location）。",
			inputSchema: z.object({
				past_days: z
					.number()
					.int()
					.min(0)
					.max(30)
					.optional()
					.describe("回溯日程天数，默认 7 天"),
				future_days: z
					.number()
					.int()
					.min(1)
					.max(30)
					.optional()
					.describe("前瞻日程天数，默认 7 天"),
				env_days: z
					.number()
					.int()
					.min(1)
					.max(90)
					.optional()
					.describe("每日环境历史天数，默认 7 天"),
				signal_days: z
					.number()
					.int()
					.min(1)
					.max(90)
					.optional()
					.describe("场景信号回溯天数，默认 7 天"),
			}),
			annotations: { readOnlyHint: true, openWorldHint: false },
		},
		async ({ past_days, future_days, env_days, signal_days }) => {
			await touchUsage();
			const relevant: CategoryId[] = [
				"schedule",
				"alarms",
				"signals",
				"activity",
				"location",
			];
			if (!relevant.some((c) => allowedSet.has(c))) {
				return errorResult(
					"当前授权未包含日程、闹钟、场景信号、活动或位置中的任意分类。",
				);
			}
			return jsonTextResult(
				await getDailyContextSummary(env.DB, user, allowedCategories, {
					pastDays: past_days,
					futureDays: future_days,
					envDays: env_days,
					signalDays: signal_days,
				}),
			);
		},
	);

	server.registerTool(
		"manage_schedule",
		{
			title: "读写手机原生「日历」与「提醒事项」",
			description:
				"查看或通过静默推送向用户 iPhone 原生「日历」和「提醒事项」写入、修改、完成或删除条目（写操作需同时授权 schedule 分类和「允许写入日程、待办与系统闹钟」权限）。",
			inputSchema: z.object({
				action: z
					.enum([
						"list",
						"create_event",
						"update_event",
						"delete_event",
						"create_reminder",
						"update_reminder",
						"complete_reminder",
						"delete_reminder",
					])
					.describe("操作类型"),
				event_id: z.string().optional().describe("修改或删除日历事件时的 ID"),
				reminder_id: z
					.string()
					.optional()
					.describe("修改、完成或删除提醒事项时的 ID"),
				title: z.string().max(200).optional().describe("日程或提醒标题"),
				start_iso: z
					.string()
					.optional()
					.describe(
						"日程开始时间（ISO-8601，含时区偏移如 2026-12-30T10:15:00+09:00）",
					),
				end_iso: z
					.string()
					.optional()
					.describe("日程结束时间（ISO-8601）；省略时默认开始后 1 小时"),
				due_iso: z
					.string()
					.optional()
					.describe(
						"提醒事项到期提醒时间（ISO-8601，可触发系统通知与 Apple Watch 震动）",
					),
				is_all_day: z.boolean().optional().describe("是否全天日程"),
				location: z.string().max(240).optional().describe("地点说明"),
				notes: z.string().max(600).optional().describe("备注"),
				calendar_title: z
					.string()
					.max(120)
					.optional()
					.describe("目标日历名称（省略时用默认日历）"),
				list_title: z
					.string()
					.max(120)
					.optional()
					.describe("目标提醒列表名称（省略时用默认列表）"),
				priority: z
					.number()
					.int()
					.min(0)
					.max(9)
					.optional()
					.describe("提醒优先级（0 无，1 高，5 中，9 低）"),
				completed: z
					.boolean()
					.optional()
					.describe("complete_reminder 时的目标状态，默认 true"),
				past_days: z
					.number()
					.int()
					.min(0)
					.max(30)
					.optional()
					.describe("list 时的回溯天数"),
				future_days: z
					.number()
					.int()
					.min(1)
					.max(30)
					.optional()
					.describe("list 时的前瞻天数"),
			}),
			annotations: { readOnlyHint: false, openWorldHint: false },
		},
		async (args) => {
			await touchUsage();
			if (!allowedSet.has("schedule")) {
				return errorResult("当前授权未包含「日历与提醒事项」分类。");
			}
			if (args.action === "list") {
				return jsonTextResult(
					await getScheduleSnapshotView(env.DB, user, {
						pastDays: args.past_days ?? 7,
						futureDays: args.future_days ?? 7,
					}),
				);
			}
			if (!canWriteDevice) {
				return errorResult(
					"当前应用没有写入日程与提醒事项的权限，请提醒用户在健康透镜控制台「AI 应用」中开启「允许写入日程、待办与系统闹钟」。",
				);
			}

			const parseIso = (iso?: string): number | null => {
				if (!iso) return null;
				const ms = Date.parse(iso);
				return Number.isFinite(ms) ? ms : null;
			};

			try {
				if (args.action === "create_event" || args.action === "update_event") {
					const startAt = parseIso(args.start_iso);
					if (
						args.action === "create_event" &&
						(!args.title?.trim() || startAt === null)
					) {
						return errorResult(
							"创建日程必须提供 title 与有效的 ISO-8601 start_iso。",
						);
					}
					if (args.action === "update_event" && !args.event_id?.trim()) {
						return errorResult("更新日程必须提供 event_id。");
					}
					const endAt =
						parseIso(args.end_iso) ??
						(startAt !== null ? startAt + 3_600_000 : null);
					const res = await enqueueDeviceCommand(env, {
						user,
						grant,
						initiatorLabel: grant.display_name,
						category: "schedule",
						kind: "calendar_upsert",
						payload: {
							...(args.event_id ? { eventId: args.event_id } : {}),
							...(args.title ? { title: args.title.trim() } : {}),
							...(startAt !== null ? { startAt } : {}),
							...(endAt !== null ? { endAt } : {}),
							...(args.is_all_day !== undefined
								? { isAllDay: args.is_all_day }
								: {}),
							...(args.location !== undefined
								? { location: args.location }
								: {}),
							...(args.notes !== undefined ? { notes: args.notes } : {}),
							...(args.calendar_title
								? { calendarTitle: args.calendar_title }
								: {}),
						},
					});
					return jsonTextResult(res);
				}

				if (args.action === "delete_event") {
					if (!args.event_id?.trim()) {
						return errorResult("删除日程必须提供 event_id。");
					}
					const res = await enqueueDeviceCommand(env, {
						user,
						grant,
						initiatorLabel: grant.display_name,
						category: "schedule",
						kind: "calendar_delete",
						payload: { eventId: args.event_id.trim() },
					});
					return jsonTextResult(res);
				}

				if (
					args.action === "create_reminder" ||
					args.action === "update_reminder"
				) {
					if (args.action === "create_reminder" && !args.title?.trim()) {
						return errorResult("创建提醒事项必须提供 title。");
					}
					if (args.action === "update_reminder" && !args.reminder_id?.trim()) {
						return errorResult("更新提醒事项必须提供 reminder_id。");
					}
					const dueAt = parseIso(args.due_iso);
					if (args.due_iso && dueAt === null) {
						return errorResult(
							"due_iso 格式无效，请使用含时区的 ISO-8601 时间。",
						);
					}
					const res = await enqueueDeviceCommand(env, {
						user,
						grant,
						initiatorLabel: grant.display_name,
						category: "schedule",
						kind: "reminder_upsert",
						payload: {
							...(args.reminder_id ? { reminderId: args.reminder_id } : {}),
							...(args.title ? { title: args.title.trim() } : {}),
							...(dueAt !== null ? { dueAt, hasTime: true } : {}),
							...(args.notes !== undefined ? { notes: args.notes } : {}),
							...(args.list_title ? { listTitle: args.list_title } : {}),
							...(args.priority !== undefined
								? { priority: args.priority }
								: {}),
						},
					});
					return jsonTextResult(res);
				}

				if (args.action === "complete_reminder") {
					if (!args.reminder_id?.trim()) {
						return errorResult("完成提醒事项必须提供 reminder_id。");
					}
					const res = await enqueueDeviceCommand(env, {
						user,
						grant,
						initiatorLabel: grant.display_name,
						category: "schedule",
						kind: "reminder_complete",
						payload: {
							reminderId: args.reminder_id.trim(),
							completed: args.completed ?? true,
						},
					});
					return jsonTextResult(res);
				}

				if (!args.reminder_id?.trim()) {
					return errorResult("删除提醒事项必须提供 reminder_id。");
				}
				const res = await enqueueDeviceCommand(env, {
					user,
					grant,
					initiatorLabel: grant.display_name,
					category: "schedule",
					kind: "reminder_delete",
					payload: { reminderId: args.reminder_id.trim() },
				});
				return jsonTextResult(res);
			} catch (err) {
				return errorResult(
					err instanceof Error ? err.message : "下发日程指令失败",
				);
			}
		},
	);

	server.registerTool(
		"manage_alarms",
		{
			title: "管理 iPhone 系统级强闹钟与倒计时（AlarmKit）",
			description:
				"查看、创建、修改或取消由健康透镜管理的 iOS AlarmKit 系统级闹钟与倒计时（可穿透静音和专注模式全音量响铃、显示全屏闹钟与灵动岛实时活动；仅管理健康透镜创建的闹钟，不改动系统自带「时钟」App 闹钟；写操作需授权 alarms 分类和「允许写入日程、待办与系统闹钟」权限）。",
			inputSchema: z.object({
				action: z
					.enum(["list", "create", "update", "cancel"])
					.describe("操作类型"),
				alarm_id: z
					.string()
					.uuid()
					.optional()
					.describe("update / cancel 时的闹钟 UUID；create 时可省略自动生成"),
				title: z
					.string()
					.max(160)
					.optional()
					.describe("闹钟或倒计时标题，如「10:00 退房去机场」"),
				kind: z
					.enum(["fixed", "relative", "timer"])
					.optional()
					.describe(
						"fixed 定点单次闹钟、relative 按时分/每周重复闹钟、timer 倒计时",
					),
				fire_iso: z
					.string()
					.optional()
					.describe("kind=fixed 时的响铃时间（ISO-8601，含时区偏移）"),
				hour: z
					.number()
					.int()
					.min(0)
					.max(23)
					.optional()
					.describe("kind=relative 时的小时（0-23）"),
				minute: z
					.number()
					.int()
					.min(0)
					.max(59)
					.optional()
					.describe("kind=relative 时的分钟（0-59）"),
				weekdays: z
					.array(z.number().int().min(1).max(7))
					.max(7)
					.optional()
					.describe(
						"kind=relative 时的每周重复日（1=周一 … 7=周日；空数组为单次）",
					),
				duration_sec: z
					.number()
					.int()
					.min(5)
					.max(86_400)
					.optional()
					.describe("kind=timer 时的倒计时秒数"),
				snooze_sec: z
					.number()
					.int()
					.min(60)
					.max(3600)
					.optional()
					.describe("可选贪睡间隔秒数（如 540 表示 9 分钟）"),
			}),
			annotations: { readOnlyHint: false, openWorldHint: false },
		},
		async (args) => {
			await touchUsage();
			if (!allowedSet.has("alarms")) {
				return errorResult("当前授权未包含「系统闹钟与倒计时」分类。");
			}
			if (args.action === "list") {
				return jsonTextResult({
					alarms: await getDeviceAlarmsView(env.DB, user),
				});
			}
			if (!canWriteDevice) {
				return errorResult(
					"当前应用没有管理系统闹钟的权限，请提醒用户在健康透镜控制台「AI 应用」中开启「允许写入日程、待办与系统闹钟」。",
				);
			}
			try {
				if (args.action === "cancel") {
					if (!args.alarm_id) {
						return errorResult("取消闹钟必须提供 alarm_id。");
					}
					const res = await enqueueDeviceCommand(env, {
						user,
						grant,
						initiatorLabel: grant.display_name,
						category: "alarms",
						kind: "alarm_cancel",
						payload: { alarmId: args.alarm_id },
					});
					return jsonTextResult(res);
				}

				if (args.action === "update" && !args.alarm_id) {
					return errorResult("更新闹钟必须提供 alarm_id。");
				}
				const kind =
					args.kind ??
					(args.duration_sec ? "timer" : args.fire_iso ? "fixed" : "relative");
				const title = args.title?.trim() || "健康透镜闹钟";
				const alarmId = args.alarm_id ?? crypto.randomUUID();
				let fixedAt: number | null = null;
				if (kind === "fixed") {
					const parsed = args.fire_iso ? Date.parse(args.fire_iso) : Number.NaN;
					if (!Number.isFinite(parsed)) {
						return errorResult(
							"定点闹钟（fixed）必须提供有效的 ISO-8601 fire_iso。",
						);
					}
					fixedAt = parsed;
				} else if (kind === "relative") {
					if (args.hour === undefined || args.minute === undefined) {
						return errorResult(
							"相对时间闹钟（relative）必须提供 hour 与 minute。",
						);
					}
				} else if (kind === "timer") {
					if (!args.duration_sec) {
						return errorResult("倒计时（timer）必须提供 duration_sec。");
					}
				}

				const res = await enqueueDeviceCommand(env, {
					user,
					grant,
					initiatorLabel: grant.display_name,
					category: "alarms",
					kind: "alarm_schedule",
					payload: {
						alarmId,
						title,
						kind,
						...(fixedAt !== null ? { fixedAt } : {}),
						...(args.hour !== undefined ? { hour: args.hour } : {}),
						...(args.minute !== undefined ? { minute: args.minute } : {}),
						...(args.weekdays ? { weekdays: args.weekdays } : {}),
						...(args.duration_sec !== undefined
							? { durationSec: args.duration_sec }
							: {}),
						...(args.snooze_sec !== undefined
							? { snoozeSec: args.snooze_sec }
							: {}),
					},
				});
				return jsonTextResult({ alarmId, ...res });
			} catch (err) {
				return errorResult(
					err instanceof Error ? err.message : "下发闹钟指令失败",
				);
			}
		},
	);

	server.registerTool(
		"get_sync_status",
		{
			title: "查询设备同步状态、刷新进度与指令结果",
			description:
				"查看用户 iPhone 的上次同步时间、已开启的数据分类、设备电源/时区状态、推送通道状态，或按 sync_request_id / command_id 查询主动同步请求或日程/闹钟写入指令的最新进展。",
			inputSchema: z.object({
				sync_request_id: z
					.string()
					.optional()
					.describe("request_data_sync 返回的同步请求 ID"),
				command_id: z
					.string()
					.optional()
					.describe("manage_schedule 或 manage_alarms 返回的指令 ID"),
			}),
			annotations: { readOnlyHint: true, openWorldHint: false },
		},
		async ({ sync_request_id, command_id }) => {
			await touchUsage();
			const freshness = await getFreshnessInfo(env.DB, user.id, Date.now(), {
				timezone: user.timezone,
				allowedCategories,
			});
			let requestStatus: Record<string, unknown> | null = null;
			if (sync_request_id) {
				const row = await env.DB.prepare(
					"SELECT id, status, delivery_mode, uploaded_count, note, created_at, updated_at, completed_at FROM sync_requests WHERE id = ? AND user_id = ?",
				)
					.bind(sync_request_id, user.id)
					.first<{
						id: string;
						status: string;
						delivery_mode: string;
						uploaded_count: number;
						note: string;
						created_at: number;
						updated_at: number;
						completed_at: number | null;
					}>();
				requestStatus = row
					? {
							id: row.id,
							status: row.status,
							deliveryMode: row.delivery_mode,
							uploadedCount: row.uploaded_count,
							note: row.note,
							createdAt: row.created_at,
							createdLocal: formatLocalIso(row.created_at, user.timezone),
							completedAt: row.completed_at,
							completedLocal: formatLocalIso(row.completed_at, user.timezone),
						}
					: { id: sync_request_id, status: "not_found" };
			}
			let commandStatus: Record<string, unknown> | null = null;
			if (command_id) {
				const cmdRow = await env.DB.prepare(
					"SELECT * FROM device_commands WHERE id = ? AND user_id = ?",
				)
					.bind(command_id, user.id)
					.first<DeviceCommandRow>();
				commandStatus = cmdRow
					? {
							id: cmdRow.id,
							category: cmdRow.category,
							kind: cmdRow.kind,
							status: cmdRow.status,
							result: cmdRow.result_json
								? JSON.parse(cmdRow.result_json)
								: null,
							error: cmdRow.error_text,
							createdAt: cmdRow.created_at,
							createdLocal: formatLocalIso(cmdRow.created_at, user.timezone),
							executedAt: cmdRow.executed_at,
							executedLocal: formatLocalIso(cmdRow.executed_at, user.timezone),
						}
					: { id: command_id, status: "not_found" };
			}
			const locationFreshness = allowedSet.has("location")
				? (
						await getLocationContext(env.DB, user, {
							precision: "area",
							includeVisits: false,
							includeWeather: false,
						})
					).freshness
				: null;
			return jsonTextResult({
				freshness,
				locationFreshness,
				permissions: {
					allowedCategories,
					canRequestSync: grant.can_request_sync === 1,
					canNotifyUser: grant.can_notify_user === 1,
					canWriteDevice,
					locationPrecision,
				},
				syncRequest: requestStatus,
				deviceCommand: commandStatus,
			});
		},
	);

	server.registerTool(
		"request_data_sync",
		{
			title: "主动请求手机刷新健康数据或位置",
			description:
				"当健康数据或位置缓存过期时，尝试通过静默推送唤醒用户的 iPhone 刷新最新数据；仅刷新位置可传入 categories: ['location']（锁屏也可后台获取，无需打扰用户）。若同步健康数据时手机锁屏无法读取 HealthKit 且用户允许通知，将按免打扰和冷却规则发送解锁同步提醒。调用后可用 get_sync_status 查询完成状态。",
			inputSchema: z.object({
				categories: z
					.array(z.enum(CATEGORY_IDS as [CategoryId, ...CategoryId[]]))
					.min(1)
					.optional()
					.describe(
						"可选：指定要刷新的已授权分类（如仅刷新位置传 ['location']）；省略时刷新全部已授权分类",
					),
				max_age_minutes: z
					.number()
					.int()
					.min(0)
					.max(1440)
					.optional()
					.describe(
						"可接受的最大数据延迟分钟数（默认 60；传 0 表示强制请求刷新）",
					),
				notify_if_locked: z
					.boolean()
					.optional()
					.describe(
						"手机锁屏无法静默同步健康数据时，是否请求发送可见解锁提醒（默认 true；仅刷新位置时自动忽略）",
					),
				reason: z
					.string()
					.max(120)
					.optional()
					.describe("本次请求同步的简短原因"),
			}),
			annotations: { readOnlyHint: false, openWorldHint: false },
		},
		async ({ categories, max_age_minutes, notify_if_locked, reason }) => {
			await touchUsage();
			if (grant.can_request_sync !== 1) {
				return errorResult(
					"当前应用没有请求手机同步的权限，请提醒用户在健康透镜控制台的「AI 应用」中开启「允许请求同步」。",
				);
			}
			let targetCategories = allowedCategories;
			if (categories?.length) {
				const denied = categories.filter((c) => !allowedSet.has(c));
				if (denied.length > 0) {
					return errorResult(
						`无权请求同步未授权的分类：${denied.map(categoryNameOf).join("、")}。`,
					);
				}
				targetCategories = [...new Set(categories)];
			}
			const isLocationOnly =
				targetCategories.length === 1 && targetCategories[0] === "location";
			const isAlarmsOnly =
				targetCategories.length === 1 && targetCategories[0] === "alarms";
			try {
				const res = await requestActiveSync(env, {
					user,
					grant,
					initiatorLabel: grant.display_name,
					maxAgeMinutes: max_age_minutes ?? 60,
					categories: targetCategories,
					notifyIfLocked:
						isLocationOnly || isAlarmsOnly ? false : (notify_if_locked ?? true),
					reason:
						reason ??
						(isLocationOnly
							? "AI 查询需要最新位置上下文"
							: isAlarmsOnly
								? "AI 查询需要最新系统闹钟状态"
								: "AI 查询需要最新健康数据"),
				});
				return jsonTextResult(res);
			} catch (err) {
				return errorResult(
					err instanceof Error ? err.message : "发起同步请求失败",
				);
			}
		},
	);

	return server;
}
