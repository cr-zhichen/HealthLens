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
	getFreshnessInfo,
	getHealthOverview,
	queryHealthRecords,
	queryMetricSeries,
} from "./analytics.ts";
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
	LocationPrecision,
	UserRow,
} from "./types.ts";

const MCP_INSTRUCTIONS = `健康透镜（HealthLens）是用户的自托管个人健康数据中心，所有统计计算均在服务端完成，仅返回当前授权范围内的健康指标与可选位置上下文。

使用建议：
1. 优先调用 get_health_overview 了解用户近期整体状态（睡眠、心率/HRV、活动、体征、运动、位置上下文及数据新鲜度）。
2. 如需单独查看当前所在城市、行政区、自定义地点标签、街道地标或近期停留点，调用 get_location_context（需授权 location 分类；按授权精度返回 area / landmark / exact，未授精确坐标时不返回经纬度）。
3. 如果返回的 freshness.isStale 为 true 且需要最新数据，可调用 request_data_sync 请求手机刷新（仅刷新位置可传 categories: ["location"]，锁屏也可后台获取），随后通过 get_sync_status 查询同步是否完成。
4. 查询指标时间序列用 query_metric_series；深度分析睡眠用 analyze_sleep；分析运动训练用 analyze_workouts；对比周期变化与 90 天个人基线用 compare_trends_and_baseline；查看血压/血糖/体成分/症状/正念等离散记录用 query_health_records。
5. 严格尊重用户的指标授权边界：未授权的分类不要反复请求。`;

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
				{ locationPrecision },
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
				"按天或按小时查询一个或多个健康指标的历史数据与服务端统计摘要（均值、最值、较上周期变化及 30 天个人基线）。常用指标：steps、active_energy、hrv_sdnn、resting_heart_rate、heart_rate、sleep_duration、oxygen_saturation、body_mass、body_fat_percentage、vo2_max。",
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
				"查询血压、血糖、身体成分测量、正念、心情状态、身体症状、心律事件或生理周期等离散健康样本（仅返回已授权分类）。",
			inputSchema: z.object({
				category: z
					.enum(CATEGORY_IDS as [CategoryId, ...CategoryId[]])
					.optional()
					.describe("按健康分类筛选"),
				type: z
					.string()
					.optional()
					.describe(
						"按具体记录类型筛选，如 blood_pressure、blood_glucose、state_of_mind",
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
			});
			return jsonTextResult(ctx);
		},
	);

	server.registerTool(
		"get_sync_status",
		{
			title: "查询设备同步状态与刷新进度",
			description:
				"查看用户 iPhone 的上次同步时间、已开启的健康分类、推送通道状态，或按 sync_request_id 查询主动同步请求的最新进展。",
			inputSchema: z.object({
				sync_request_id: z
					.string()
					.optional()
					.describe("request_data_sync 返回的同步请求 ID"),
			}),
			annotations: { readOnlyHint: true, openWorldHint: false },
		},
		async ({ sync_request_id }) => {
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
			const locationFreshness = allowedSet.has("location")
				? (
						await getLocationContext(env.DB, user, {
							precision: "area",
							includeVisits: false,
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
					locationPrecision,
				},
				syncRequest: requestStatus,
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
			try {
				const res = await requestActiveSync(env, {
					user,
					grant,
					initiatorLabel: grant.display_name,
					maxAgeMinutes: max_age_minutes ?? 60,
					categories: targetCategories,
					notifyIfLocked: isLocationOnly ? false : (notify_if_locked ?? true),
					reason:
						reason ??
						(isLocationOnly
							? "AI 查询需要最新位置上下文"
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
