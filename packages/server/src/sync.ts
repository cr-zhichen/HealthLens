import * as z from "zod";
import { requireSession } from "./auth.ts";
import { gzipBytes, readPossiblyGzippedJson } from "./crypto.ts";
import { authenticateDevice } from "./devices.ts";
import {
	formatRelativeAge,
	isInDndWindow,
	isSameOrigin,
	jsonError,
	localDateInTimezone,
	readJson,
} from "./http.ts";
import {
	buildPushPayload,
	type PushProvider,
	pushProviderFor,
} from "./push.ts";
import {
	ACTIVITY_LABELS,
	CATEGORY_IDS,
	isCategoryId,
	metricCategoryOf,
	normalizeProviderSlug,
	parseJsonCategories,
	parseSupplementOrigins,
	sanitizeCategories,
} from "./taxonomy.ts";
import type {
	AgentGrantRow,
	AppEnv,
	CategoryId,
	DeviceRow,
	SyncRequestRow,
	SyncRequestStatus,
	UserRow,
} from "./types.ts";

const DailyMetricInput = z.object({
	date: z.string().regex(/^\d{4}-\d{2}-\d{2}$/),
	metric: z.string().min(1).max(80),
	category: z.string().optional(),
	unit: z.string().max(32).default(""),
	sum: z.number().nullable().optional(),
	avg: z.number().nullable().optional(),
	min: z.number().nullable().optional(),
	max: z.number().nullable().optional(),
	latest: z.number().nullable().optional(),
	sampleCount: z.number().int().min(0).default(1),
	sourceProvider: z.string().max(32).nullable().optional(),
	sourceName: z.string().max(120).nullable().optional(),
});

const HourlyMetricInput = z.object({
	hourStart: z.number().int(),
	localDate: z.string().regex(/^\d{4}-\d{2}-\d{2}$/),
	metric: z.string().min(1).max(80),
	category: z.string().optional(),
	unit: z.string().max(32).default(""),
	sum: z.number().nullable().optional(),
	avg: z.number().nullable().optional(),
	min: z.number().nullable().optional(),
	max: z.number().nullable().optional(),
	sampleCount: z.number().int().min(0).default(1),
});

const SleepSessionInput = z.object({
	id: z.string().min(1).max(128).optional(),
	date: z.string().regex(/^\d{4}-\d{2}-\d{2}$/),
	isPrimary: z.boolean().optional(),
	startAt: z.number().int(),
	endAt: z.number().int(),
	inBedSec: z.number().int().min(0),
	asleepSec: z.number().int().min(0),
	deepSec: z.number().int().min(0).default(0),
	remSec: z.number().int().min(0).default(0),
	coreSec: z.number().int().min(0).default(0),
	awakeSec: z.number().int().min(0).default(0),
	efficiency: z.number().min(0).max(100),
	avgHr: z.number().nullable().optional(),
	minHr: z.number().nullable().optional(),
	avgHrv: z.number().nullable().optional(),
	wristTempDelta: z.number().nullable().optional(),
	respiratoryRate: z.number().nullable().optional(),
	breathingDisturbances: z.number().nullable().optional(),
	sourceProvider: z.string().max(32).nullable().optional(),
	sourceName: z.string().max(120).nullable().optional(),
	supplementSources: z
		.record(
			z.string(),
			z.object({
				provider: z.string().min(1).max(32),
				sourceName: z.string().max(120).nullable().optional(),
			}),
		)
		.optional(),
	stages: z
		.array(
			z.object({
				stage: z.string(),
				startAt: z.number().int(),
				endAt: z.number().int(),
			}),
		)
		.default([]),
});

const WorkoutInput = z.object({
	id: z.string().min(1).max(128),
	activityType: z.string().min(1).max(64),
	activityLabel: z.string().max(64).optional(),
	startAt: z.number().int(),
	endAt: z.number().int(),
	localDate: z.string().regex(/^\d{4}-\d{2}-\d{2}$/),
	durationSec: z.number().min(0),
	activeEnergyKcal: z.number().nullable().optional(),
	totalDistanceM: z.number().nullable().optional(),
	elevationAscendedM: z.number().nullable().optional(),
	avgHr: z.number().nullable().optional(),
	maxHr: z.number().nullable().optional(),
	avgPaceSecPerKm: z.number().nullable().optional(),
	avgPowerW: z.number().nullable().optional(),
	hrZones: z.array(z.number()).length(5).default([0, 0, 0, 0, 0]),
	metadata: z.record(z.string(), z.unknown()).default({}),
	sourceProvider: z.string().max(32).nullable().optional(),
	sourceName: z.string().max(120).nullable().optional(),
});

const HealthSampleInput = z.object({
	id: z.string().min(1).max(128),
	category: z.string(),
	type: z.string().min(1).max(80),
	startAt: z.number().int(),
	endAt: z.number().int(),
	localDate: z.string().regex(/^\d{4}-\d{2}-\d{2}$/),
	valueNum: z.number().nullable().optional(),
	valueNum2: z.number().nullable().optional(),
	valueText: z.string().max(256).nullable().optional(),
	unit: z.string().max(32).default(""),
	sourceName: z.string().max(120).default(""),
	sourceProvider: z.string().max(32).nullable().optional(),
	payload: z.record(z.string(), z.unknown()).default({}),
});

const MedicationInput = z.object({
	id: z.string().min(1).max(128),
	displayName: z.string().min(1).max(160),
	nickname: z.string().max(120).nullable().optional(),
	generalForm: z.string().max(64).default("unknown"),
	isArchived: z.boolean().default(false),
	hasSchedule: z.boolean().default(false),
});

const MedicationLogInput = z.object({
	id: z.string().min(1).max(128),
	medicationId: z.string().min(1).max(128),
	medicationName: z.string().min(1).max(160),
	status: z.string().min(1).max(32),
	scheduleType: z.string().min(1).max(32).default("schedule"),
	scheduledAt: z.number().int().nullable().optional(),
	loggedAt: z.number().int(),
	localDate: z.string().regex(/^\d{4}-\d{2}-\d{2}$/),
	doseQuantity: z.number().nullable().optional(),
	scheduledQuantity: z.number().nullable().optional(),
	unit: z.string().max(32).default(""),
});

const SyncUploadSchema = z.object({
	batchId: z.string().min(4).max(128),
	syncRequestId: z.string().min(1).max(128).nullable().optional(),
	categories: z.array(z.string()).default([]),
	dailyMetrics: z.array(DailyMetricInput).default([]),
	hourlyMetrics: z.array(HourlyMetricInput).default([]),
	sleepSessions: z.array(SleepSessionInput).default([]),
	workouts: z.array(WorkoutInput).default([]),
	samples: z.array(HealthSampleInput).default([]),
	medications: z.array(MedicationInput).default([]),
	medicationLogs: z.array(MedicationLogInput).default([]),
	deletedIds: z.array(z.string().min(1).max(128)).default([]),
	reconcileDates: z.array(z.string().regex(/^\d{4}-\d{2}-\d{2}$/)).default([]),
	workoutDetails: z.record(z.string(), z.unknown()).optional(),
	backfillProgress: z.number().int().min(0).max(100).optional(),
	backfillDone: z.boolean().optional(),
});

function sameNum(
	a: number | null | undefined,
	b: number | null | undefined,
	eps = 1e-6,
): boolean {
	const na = a ?? null;
	const nb = b ?? null;
	if (na === null && nb === null) return true;
	if (na === null || nb === null) return false;
	return Math.abs(na - nb) <= eps;
}

function sameText(
	a: string | null | undefined,
	b: string | null | undefined,
): boolean {
	return (a ?? null) === (b ?? null);
}

function resolveOriginFields(
	provider: string | null | undefined,
	sourceName: string | null | undefined,
): { sourceProvider: string | null; sourceName: string | null } {
	const slug = normalizeProviderSlug(provider);
	if (!slug) return { sourceProvider: null, sourceName: null };
	const cleanName = sourceName?.trim().slice(0, 120) || null;
	return { sourceProvider: slug, sourceName: cleanName };
}

function normalizeSupplementSourcesJson(
	input:
		| Record<string, { provider: string; sourceName?: string | null }>
		| undefined,
): string {
	if (!input) return "{}";
	const keys = Object.keys(input).sort();
	const out: Record<string, { provider: string; sourceName?: string }> = {};
	for (const key of keys) {
		const val = input[key];
		if (!val) continue;
		const slug = normalizeProviderSlug(val.provider);
		if (!slug) continue;
		const cleanName = val.sourceName?.trim().slice(0, 120);
		out[key] = cleanName
			? { provider: slug, sourceName: cleanName }
			: { provider: slug };
	}
	return JSON.stringify(out);
}

function chunkArray<T>(items: readonly T[], size = 80): T[][] {
	const out: T[][] = [];
	for (let i = 0; i < items.length; i += size) {
		out.push(items.slice(i, i + size));
	}
	return out;
}

async function runChunked(
	db: D1Database,
	statements: D1PreparedStatement[],
	chunkSize = 150,
): Promise<void> {
	for (let i = 0; i < statements.length; i += chunkSize) {
		await db.batch(statements.slice(i, i + chunkSize));
	}
}

export async function handleSyncUpload(
	request: Request,
	env: AppEnv,
): Promise<Response> {
	if (request.method !== "POST") {
		return jsonError("不支持的请求方式", 405);
	}
	const auth = await authenticateDevice(request, env.DB);
	if (auth instanceof Response) return auth;
	const { device, user } = auth;

	let rawBody: unknown;
	try {
		rawBody = await readPossiblyGzippedJson(request);
	} catch {
		return jsonError("同步数据格式无效，请重试", 400);
	}
	const parsed = SyncUploadSchema.safeParse(rawBody);
	if (!parsed.success) {
		return jsonError("同步数据字段校验失败，请更新客户端后重试", 400);
	}
	const payload = parsed.data;
	const now = Date.now();
	const maxAllowedEpochMs = now + 15 * 60_000;
	const maxAllowedLocalDate = localDateInTimezone(now + 26 * 3_600_000, "UTC");

	// 批次幂等：网络重试同一个 batchId 时直接返回成功，不重复写入
	const existingBatch = await env.DB.prepare(
		"SELECT id, record_count FROM sync_batches WHERE id = ? AND user_id = ?",
	)
		.bind(payload.batchId, user.id)
		.first<{ id: string; record_count: number }>();
	if (existingBatch) {
		return Response.json({
			ok: true,
			deduplicated: true,
			uploadedCount: existingBatch.record_count,
			unchangedCount: 0,
			dataEpoch: user.data_epoch,
		});
	}

	// 如有高频运动详情（心率序列/户外路线），写入 R2
	const detailKeys = new Map<string, string>();
	if (payload.workoutDetails) {
		for (const [workoutId, detail] of Object.entries(payload.workoutDetails)) {
			const wKey = `workouts/${user.id}/${workoutId}.json.gz`;
			const wCompressed = await gzipBytes(
				new TextEncoder().encode(JSON.stringify(detail)),
			);
			await env.STORAGE.put(wKey, wCompressed, {
				httpMetadata: {
					contentType: "application/json",
					contentEncoding: "gzip",
				},
			});
			detailKeys.set(workoutId, wKey);
		}
	}

	const stmts: D1PreparedStatement[] = [];
	const categories = sanitizeCategories(payload.categories);
	let unchangedCount = 0;
	let reconcileDeletedCount = 0;

	// 核对模式：清理被核对日期里不在本次完整上传列表中的旧日汇总、睡眠、运动与离散样本
	if (payload.reconcileDates.length > 0 && categories.length > 0) {
		const dailyIncluded = new Set(
			payload.dailyMetrics.map((m) => `${m.date}::${m.metric}`),
		);
		// sleep_duration 由服务端根据主睡眠派生写入，核对时须保留有效主睡眠日的该项汇总
		for (const s of payload.sleepSessions) {
			if (s.isPrimary !== false) {
				dailyIncluded.add(`${s.date}::sleep_duration`);
			}
		}
		const sleepDatesIncluded = new Set(
			payload.sleepSessions.map((s) => s.date),
		);
		const workoutIdsIncluded = new Set(payload.workouts.map((w) => w.id));
		const sampleIdsIncluded = new Set(payload.samples.map((s) => s.id));
		const medLogIdsIncluded = new Set(payload.medicationLogs.map((l) => l.id));

		for (const date of payload.reconcileDates) {
			for (const cat of categories) {
				if (cat === "medications") {
					const existingMedLogs = await env.DB.prepare(
						"SELECT id FROM medication_logs WHERE user_id = ? AND local_date = ? AND deleted_at IS NULL",
					)
						.bind(user.id, date)
						.all<{ id: string }>();
					for (const row of existingMedLogs.results) {
						if (!medLogIdsIncluded.has(row.id)) {
							reconcileDeletedCount++;
							stmts.push(
								env.DB.prepare(
									"UPDATE medication_logs SET deleted_at = ?, updated_at = ? WHERE user_id = ? AND id = ?",
								).bind(now, now, user.id, row.id),
							);
						}
					}
				}
				if (cat === "sleep" && !sleepDatesIncluded.has(date)) {
					const existingSleep = await env.DB.prepare(
						"SELECT COUNT(*) AS cnt FROM sleep_sessions WHERE user_id = ? AND date = ? AND deleted_at IS NULL",
					)
						.bind(user.id, date)
						.first<{ cnt: number }>();
					if ((existingSleep?.cnt ?? 0) > 0) {
						reconcileDeletedCount += existingSleep?.cnt ?? 0;
						stmts.push(
							env.DB.prepare(
								"UPDATE sleep_sessions SET deleted_at = ?, updated_at = ? WHERE user_id = ? AND date = ? AND deleted_at IS NULL",
							).bind(now, now, user.id, date),
						);
					}
				}
				if (cat === "workouts") {
					const existingWorkouts = await env.DB.prepare(
						"SELECT id FROM workouts WHERE user_id = ? AND local_date = ? AND deleted_at IS NULL",
					)
						.bind(user.id, date)
						.all<{ id: string }>();
					for (const row of existingWorkouts.results) {
						if (!workoutIdsIncluded.has(row.id)) {
							reconcileDeletedCount++;
							stmts.push(
								env.DB.prepare(
									"UPDATE workouts SET deleted_at = ?, updated_at = ? WHERE user_id = ? AND id = ?",
								).bind(now, now, user.id, row.id),
							);
						}
					}
				}
				const existingSamples = await env.DB.prepare(
					"SELECT id FROM health_samples WHERE user_id = ? AND category = ? AND local_date = ? AND deleted_at IS NULL",
				)
					.bind(user.id, cat, date)
					.all<{ id: string }>();
				for (const row of existingSamples.results) {
					if (!sampleIdsIncluded.has(row.id)) {
						reconcileDeletedCount++;
						stmts.push(
							env.DB.prepare(
								"UPDATE health_samples SET deleted_at = ?, updated_at = ? WHERE user_id = ? AND id = ?",
							).bind(now, now, user.id, row.id),
						);
					}
				}
				const existingMetrics = await env.DB.prepare(
					"SELECT metric FROM metric_daily WHERE user_id = ? AND category = ? AND date = ?",
				)
					.bind(user.id, cat, date)
					.all<{ metric: string }>();
				for (const row of existingMetrics.results) {
					if (!dailyIncluded.has(`${date}::${row.metric}`)) {
						reconcileDeletedCount++;
						stmts.push(
							env.DB.prepare(
								"DELETE FROM metric_daily WHERE user_id = ? AND date = ? AND metric = ?",
							).bind(user.id, date, row.metric),
						);
					}
				}
			}
		}
	}

	// 1. Diff & Upsert metric_daily（先读后写，跳过无变化行以节省 D1 写入与统计失真）
	const dedupDaily = new Map<
		string,
		{ item: z.infer<typeof DailyMetricInput>; cat: CategoryId }
	>();
	for (const m of payload.dailyMetrics) {
		if (m.date > maxAllowedLocalDate) continue;
		const cat =
			(m.category && isCategoryId(m.category) ? m.category : null) ??
			metricCategoryOf(m.metric);
		if (!cat) continue;
		dedupDaily.set(`${m.date}::${m.metric}`, { item: m, cat });
	}
	const changedDaily: Array<z.infer<typeof DailyMetricInput>> = [];
	if (dedupDaily.size > 0) {
		const dates = [...dedupDaily.values()].map((e) => e.item.date).sort();
		const existingDailyRows = await env.DB.prepare(
			`SELECT date, metric, unit, sum_value, avg_value, min_value, max_value, latest_value, source_provider, source_name
			 FROM metric_daily
			 WHERE user_id = ? AND date >= ? AND date <= ?`,
		)
			.bind(user.id, dates[0], dates[dates.length - 1])
			.all<{
				date: string;
				metric: string;
				unit: string;
				sum_value: number | null;
				avg_value: number | null;
				min_value: number | null;
				max_value: number | null;
				latest_value: number | null;
				source_provider: string | null;
				source_name: string | null;
			}>();
		const existingDailyMap = new Map(
			existingDailyRows.results.map((r) => [`${r.date}::${r.metric}`, r]),
		);
		for (const [key, { item: m, cat }] of dedupDaily) {
			const resolvedLatest = m.latest ?? m.avg ?? m.sum ?? null;
			const origin = resolveOriginFields(m.sourceProvider, m.sourceName);
			const prev = existingDailyMap.get(key);
			if (
				prev &&
				prev.unit === m.unit &&
				sameNum(prev.sum_value, m.sum) &&
				sameNum(prev.avg_value, m.avg) &&
				sameNum(prev.min_value, m.min) &&
				sameNum(prev.max_value, m.max) &&
				sameNum(prev.latest_value, resolvedLatest) &&
				sameText(prev.source_provider, origin.sourceProvider) &&
				sameText(prev.source_name, origin.sourceName)
			) {
				unchangedCount++;
				continue;
			}
			changedDaily.push(m);
			stmts.push(
				env.DB.prepare(
					`INSERT INTO metric_daily (
						user_id, date, metric, category, unit, sum_value, avg_value, min_value, max_value, latest_value, sample_count, source_provider, source_name, updated_at
					) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
					ON CONFLICT(user_id, date, metric) DO UPDATE SET
						unit = excluded.unit,
						sum_value = excluded.sum_value,
						avg_value = excluded.avg_value,
						min_value = excluded.min_value,
						max_value = excluded.max_value,
						latest_value = excluded.latest_value,
						sample_count = excluded.sample_count,
						source_provider = excluded.source_provider,
						source_name = excluded.source_name,
						updated_at = excluded.updated_at`,
				).bind(
					user.id,
					m.date,
					m.metric,
					cat,
					m.unit,
					m.sum ?? null,
					m.avg ?? null,
					m.min ?? null,
					m.max ?? null,
					resolvedLatest,
					m.sampleCount,
					origin.sourceProvider,
					origin.sourceName,
					now,
				),
			);
		}
	}

	// 2. Diff & Upsert metric_hourly
	const dedupHourly = new Map<
		string,
		{ item: z.infer<typeof HourlyMetricInput>; cat: CategoryId }
	>();
	for (const h of payload.hourlyMetrics) {
		const cat =
			(h.category && isCategoryId(h.category) ? h.category : null) ??
			metricCategoryOf(h.metric);
		if (!cat) continue;
		dedupHourly.set(`${h.hourStart}::${h.metric}`, { item: h, cat });
	}
	const changedHourly: Array<z.infer<typeof HourlyMetricInput>> = [];
	if (dedupHourly.size > 0) {
		let minHour = Number.POSITIVE_INFINITY;
		let maxHour = Number.NEGATIVE_INFINITY;
		for (const { item } of dedupHourly.values()) {
			if (item.hourStart < minHour) minHour = item.hourStart;
			if (item.hourStart > maxHour) maxHour = item.hourStart;
		}
		const existingHourlyRows = await env.DB.prepare(
			`SELECT hour_start, metric, unit, sum_value, avg_value, min_value, max_value
			 FROM metric_hourly
			 WHERE user_id = ? AND hour_start >= ? AND hour_start <= ?`,
		)
			.bind(user.id, minHour, maxHour)
			.all<{
				hour_start: number;
				metric: string;
				unit: string;
				sum_value: number | null;
				avg_value: number | null;
				min_value: number | null;
				max_value: number | null;
			}>();
		const existingHourlyMap = new Map(
			existingHourlyRows.results.map((r) => [
				`${r.hour_start}::${r.metric}`,
				r,
			]),
		);
		for (const [key, { item: h, cat }] of dedupHourly) {
			const prev = existingHourlyMap.get(key);
			if (
				prev &&
				prev.unit === h.unit &&
				sameNum(prev.sum_value, h.sum) &&
				sameNum(prev.avg_value, h.avg) &&
				sameNum(prev.min_value, h.min) &&
				sameNum(prev.max_value, h.max)
			) {
				unchangedCount++;
				continue;
			}
			changedHourly.push(h);
			stmts.push(
				env.DB.prepare(
					`INSERT INTO metric_hourly (
						user_id, hour_start, local_date, metric, category, unit, sum_value, avg_value, min_value, max_value, sample_count, updated_at
					) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
					ON CONFLICT(user_id, hour_start, metric) DO UPDATE SET
						unit = excluded.unit,
						sum_value = excluded.sum_value,
						avg_value = excluded.avg_value,
						min_value = excluded.min_value,
						max_value = excluded.max_value,
						sample_count = excluded.sample_count,
						updated_at = excluded.updated_at`,
				).bind(
					user.id,
					h.hourStart,
					h.localDate,
					h.metric,
					cat,
					h.unit,
					h.sum ?? null,
					h.avg ?? null,
					h.min ?? null,
					h.max ?? null,
					h.sampleCount,
					now,
				),
			);
		}
	}

	// 3. Diff & Upsert sleep_sessions（按归属日期整天原子比对，支持主睡眠+小睡拆分且跳过无变化天）
	const sleepByDate = new Map<
		string,
		Array<z.infer<typeof SleepSessionInput>>
	>();
	for (const s of payload.sleepSessions) {
		const list = sleepByDate.get(s.date) ?? [];
		list.push(s);
		sleepByDate.set(s.date, list);
	}
	const changedSleeps: Array<z.infer<typeof SleepSessionInput>> = [];
	if (sleepByDate.size > 0) {
		const sleepDates = [...sleepByDate.keys()].sort();
		const [existingSleepRows, existingSleepDurRows] = await Promise.all([
			env.DB.prepare(
				`SELECT id, date, is_primary, start_at, end_at, in_bed_sec, asleep_sec, deep_sec, rem_sec, core_sec, awake_sec,
				        efficiency, avg_hr, min_hr, avg_hrv, wrist_temp_delta, respiratory_rate, breathing_disturbances,
				        stages_json, source_provider, source_name, supplement_sources_json
				 FROM sleep_sessions
				 WHERE user_id = ? AND date >= ? AND date <= ? AND deleted_at IS NULL`,
			)
				.bind(user.id, sleepDates[0], sleepDates[sleepDates.length - 1])
				.all<{
					id: string;
					date: string;
					is_primary: number;
					start_at: number;
					end_at: number;
					in_bed_sec: number;
					asleep_sec: number;
					deep_sec: number;
					rem_sec: number;
					core_sec: number;
					awake_sec: number;
					efficiency: number;
					avg_hr: number | null;
					min_hr: number | null;
					avg_hrv: number | null;
					wrist_temp_delta: number | null;
					respiratory_rate: number | null;
					breathing_disturbances: number | null;
					stages_json: string;
					source_provider: string | null;
					source_name: string | null;
					supplement_sources_json: string;
				}>(),
			env.DB.prepare(
				`SELECT date, sum_value, source_provider, source_name FROM metric_daily
				 WHERE user_id = ? AND metric = 'sleep_duration' AND date >= ? AND date <= ?`,
			)
				.bind(user.id, sleepDates[0], sleepDates[sleepDates.length - 1])
				.all<{
					date: string;
					sum_value: number | null;
					source_provider: string | null;
					source_name: string | null;
				}>(),
		]);
		const existingSleepByDate = new Map<
			string,
			typeof existingSleepRows.results
		>();
		for (const row of existingSleepRows.results) {
			const list = existingSleepByDate.get(row.date) ?? [];
			list.push(row);
			existingSleepByDate.set(row.date, list);
		}
		const existingSleepDurMap = new Map(
			existingSleepDurRows.results.map((r) => [r.date, r]),
		);

		for (const [date, daySessions] of sleepByDate) {
			const prevDay = (existingSleepByDate.get(date) ?? [])
				.slice()
				.sort((a, b) => a.id.localeCompare(b.id));
			const prevById = new Map(prevDay.map((p) => [p.id, p]));
			const isReconciledDate = payload.reconcileDates.includes(date);

			const normalizedIncoming = daySessions
				.map((s) => {
					const origin = resolveOriginFields(s.sourceProvider, s.sourceName);
					const id = s.id
						? `${user.id}:${s.id}`
						: `${user.id}:sleep:${s.date}:${s.startAt}`;
					const prevRow = !isReconciledDate ? prevById.get(id) : undefined;
					const prevSupp = prevRow
						? parseSupplementOrigins(prevRow.supplement_sources_json)
						: {};
					let wristTempDelta = s.wristTempDelta ?? null;
					let breathingDisturbances = s.breathingDisturbances ?? null;
					const mergedSupp: Record<
						string,
						{ provider: string; sourceName?: string | null }
					> = { ...(s.supplementSources ?? {}) };

					// 保留已有的 Path B 第三方睡眠补充字段，防止非强制/锁屏/节流同步因未携带补充数据而覆盖为 NULL
					if (
						wristTempDelta === null &&
						prevRow?.wrist_temp_delta != null &&
						prevSupp.wristTempDelta
					) {
						wristTempDelta = prevRow.wrist_temp_delta;
						mergedSupp.wristTempDelta = {
							provider: prevSupp.wristTempDelta.provider,
							sourceName: prevSupp.wristTempDelta.sourceName,
						};
					}
					if (
						breathingDisturbances === null &&
						prevRow?.breathing_disturbances != null &&
						prevSupp.breathingDisturbances
					) {
						breathingDisturbances = prevRow.breathing_disturbances;
						mergedSupp.breathingDisturbances = {
							provider: prevSupp.breathingDisturbances.provider,
							sourceName: prevSupp.breathingDisturbances.sourceName,
						};
					}

					return {
						raw: {
							...s,
							wristTempDelta,
							breathingDisturbances,
						},
						id,
						isPrimary: s.isPrimary !== false ? 1 : 0,
						stagesJson: JSON.stringify(s.stages),
						sourceProvider: origin.sourceProvider,
						sourceName: origin.sourceName,
						supplementSourcesJson: normalizeSupplementSourcesJson(mergedSupp),
					};
				})
				.sort((a, b) => a.id.localeCompare(b.id));

			let dayUnchanged = prevDay.length === normalizedIncoming.length;
			if (dayUnchanged) {
				for (let i = 0; i < normalizedIncoming.length; i++) {
					const inc = normalizedIncoming[i];
					const prev = prevDay[i];
					if (
						!inc ||
						!prev ||
						prev.id !== inc.id ||
						prev.is_primary !== inc.isPrimary ||
						prev.start_at !== inc.raw.startAt ||
						prev.end_at !== inc.raw.endAt ||
						prev.in_bed_sec !== inc.raw.inBedSec ||
						prev.asleep_sec !== inc.raw.asleepSec ||
						prev.deep_sec !== inc.raw.deepSec ||
						prev.rem_sec !== inc.raw.remSec ||
						prev.core_sec !== inc.raw.coreSec ||
						prev.awake_sec !== inc.raw.awakeSec ||
						!sameNum(prev.efficiency, inc.raw.efficiency) ||
						!sameNum(prev.avg_hr, inc.raw.avgHr) ||
						!sameNum(prev.min_hr, inc.raw.minHr) ||
						!sameNum(prev.avg_hrv, inc.raw.avgHrv) ||
						!sameNum(prev.wrist_temp_delta, inc.raw.wristTempDelta) ||
						!sameNum(prev.respiratory_rate, inc.raw.respiratoryRate) ||
						!sameNum(
							prev.breathing_disturbances,
							inc.raw.breathingDisturbances,
						) ||
						prev.stages_json !== inc.stagesJson ||
						!sameText(prev.source_provider, inc.sourceProvider) ||
						!sameText(prev.source_name, inc.sourceName) ||
						prev.supplement_sources_json !== inc.supplementSourcesJson
					) {
						dayUnchanged = false;
						break;
					}
					if (inc.isPrimary === 1) {
						const expectedHours =
							Math.round((inc.raw.asleepSec / 3600) * 100) / 100;
						const prevDur = existingSleepDurMap.get(date);
						if (
							!prevDur ||
							!sameNum(prevDur.sum_value, expectedHours) ||
							!sameText(prevDur.source_provider, inc.sourceProvider) ||
							!sameText(prevDur.source_name, inc.sourceName)
						) {
							dayUnchanged = false;
							break;
						}
					}
				}
			}

			if (dayUnchanged) {
				unchangedCount += daySessions.length;
				continue;
			}

			changedSleeps.push(...daySessions);
			stmts.push(
				env.DB.prepare(
					"DELETE FROM sleep_sessions WHERE user_id = ? AND date = ?",
				).bind(user.id, date),
			);
			for (const inc of normalizedIncoming) {
				const s = inc.raw;
				stmts.push(
					env.DB.prepare(
						`INSERT INTO sleep_sessions (
							id, user_id, date, is_primary, start_at, end_at, in_bed_sec, asleep_sec, deep_sec, rem_sec, core_sec, awake_sec,
							efficiency, avg_hr, min_hr, avg_hrv, wrist_temp_delta, respiratory_rate, breathing_disturbances,
							stages_json, source_device_id, source_provider, source_name, supplement_sources_json, deleted_at, updated_at
						) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, NULL, ?)
						ON CONFLICT(user_id, id) DO UPDATE SET
							date = excluded.date,
							is_primary = excluded.is_primary,
							start_at = excluded.start_at,
							end_at = excluded.end_at,
							in_bed_sec = excluded.in_bed_sec,
							asleep_sec = excluded.asleep_sec,
							deep_sec = excluded.deep_sec,
							rem_sec = excluded.rem_sec,
							core_sec = excluded.core_sec,
							awake_sec = excluded.awake_sec,
							efficiency = excluded.efficiency,
							avg_hr = excluded.avg_hr,
							min_hr = excluded.min_hr,
							avg_hrv = excluded.avg_hrv,
							wrist_temp_delta = excluded.wrist_temp_delta,
							respiratory_rate = excluded.respiratory_rate,
							breathing_disturbances = excluded.breathing_disturbances,
							stages_json = excluded.stages_json,
							source_device_id = excluded.source_device_id,
							source_provider = excluded.source_provider,
							source_name = excluded.source_name,
							supplement_sources_json = excluded.supplement_sources_json,
							deleted_at = NULL,
							updated_at = excluded.updated_at`,
					).bind(
						inc.id,
						user.id,
						s.date,
						inc.isPrimary,
						s.startAt,
						s.endAt,
						s.inBedSec,
						s.asleepSec,
						s.deepSec,
						s.remSec,
						s.coreSec,
						s.awakeSec,
						s.efficiency,
						s.avgHr ?? null,
						s.minHr ?? null,
						s.avgHrv ?? null,
						s.wristTempDelta ?? null,
						s.respiratoryRate ?? null,
						s.breathingDisturbances ?? null,
						inc.stagesJson,
						device.id,
						inc.sourceProvider,
						inc.sourceName,
						inc.supplementSourcesJson,
						now,
					),
				);

				if (inc.isPrimary === 1) {
					const sleepHours = Math.round((s.asleepSec / 3600) * 100) / 100;
					stmts.push(
						env.DB.prepare(
							`INSERT INTO metric_daily (
								user_id, date, metric, category, unit, sum_value, avg_value, min_value, max_value, latest_value, sample_count, source_provider, source_name, updated_at
							) VALUES (?, ?, 'sleep_duration', 'sleep', '小时', ?, ?, ?, ?, ?, 1, ?, ?, ?)
							ON CONFLICT(user_id, date, metric) DO UPDATE SET
								sum_value = excluded.sum_value,
								avg_value = excluded.avg_value,
								min_value = excluded.min_value,
								max_value = excluded.max_value,
								latest_value = excluded.latest_value,
								source_provider = excluded.source_provider,
								source_name = excluded.source_name,
								updated_at = excluded.updated_at`,
						).bind(
							user.id,
							s.date,
							sleepHours,
							sleepHours,
							sleepHours,
							sleepHours,
							sleepHours,
							inc.sourceProvider,
							inc.sourceName,
							now,
						),
					);
				}
			}
		}
	}

	// 4. Diff & Upsert workouts
	const dedupWorkouts = new Map<string, z.infer<typeof WorkoutInput>>();
	for (const w of payload.workouts) {
		dedupWorkouts.set(w.id, w);
	}
	const changedWorkouts: Array<z.infer<typeof WorkoutInput>> = [];
	if (dedupWorkouts.size > 0) {
		const existingWorkoutMap = new Map<
			string,
			{
				id: string;
				activity_type: string;
				activity_label: string;
				start_at: number;
				end_at: number;
				local_date: string;
				duration_sec: number;
				active_energy_kcal: number | null;
				total_distance_m: number | null;
				elevation_ascended_m: number | null;
				avg_hr: number | null;
				max_hr: number | null;
				avg_pace_sec_per_km: number | null;
				avg_power_w: number | null;
				hr_zones_json: string;
				metadata_json: string;
				source_provider: string | null;
				source_name: string | null;
				deleted_at: number | null;
			}
		>();
		for (const ids of chunkArray([...dedupWorkouts.keys()])) {
			const placeholders = ids.map(() => "?").join(",");
			const rows = await env.DB.prepare(
				`SELECT id, activity_type, activity_label, start_at, end_at, local_date, duration_sec,
				        active_energy_kcal, total_distance_m, elevation_ascended_m, avg_hr, max_hr,
				        avg_pace_sec_per_km, avg_power_w, hr_zones_json, metadata_json,
				        source_provider, source_name, deleted_at
				 FROM workouts
				 WHERE user_id = ? AND id IN (${placeholders})`,
			)
				.bind(user.id, ...ids)
				.all<{
					id: string;
					activity_type: string;
					activity_label: string;
					start_at: number;
					end_at: number;
					local_date: string;
					duration_sec: number;
					active_energy_kcal: number | null;
					total_distance_m: number | null;
					elevation_ascended_m: number | null;
					avg_hr: number | null;
					max_hr: number | null;
					avg_pace_sec_per_km: number | null;
					avg_power_w: number | null;
					hr_zones_json: string;
					metadata_json: string;
					source_provider: string | null;
					source_name: string | null;
					deleted_at: number | null;
				}>();
			for (const r of rows.results) {
				existingWorkoutMap.set(r.id, r);
			}
		}

		for (const w of dedupWorkouts.values()) {
			const label =
				w.activityLabel?.trim() ||
				ACTIVITY_LABELS[w.activityType] ||
				w.activityType;
			const detailKey = detailKeys.get(w.id) ?? null;
			const hrZonesJson = JSON.stringify(w.hrZones);
			const metadataJson = JSON.stringify(w.metadata);
			const origin = resolveOriginFields(w.sourceProvider, w.sourceName);
			const prev = existingWorkoutMap.get(w.id);
			if (
				prev &&
				prev.deleted_at === null &&
				detailKey === null &&
				prev.activity_type === w.activityType &&
				prev.activity_label === label &&
				prev.start_at === w.startAt &&
				prev.end_at === w.endAt &&
				prev.local_date === w.localDate &&
				sameNum(prev.duration_sec, w.durationSec) &&
				sameNum(prev.active_energy_kcal, w.activeEnergyKcal) &&
				sameNum(prev.total_distance_m, w.totalDistanceM) &&
				sameNum(prev.elevation_ascended_m, w.elevationAscendedM) &&
				sameNum(prev.avg_hr, w.avgHr) &&
				sameNum(prev.max_hr, w.maxHr) &&
				sameNum(prev.avg_pace_sec_per_km, w.avgPaceSecPerKm) &&
				sameNum(prev.avg_power_w, w.avgPowerW) &&
				prev.hr_zones_json === hrZonesJson &&
				prev.metadata_json === metadataJson &&
				sameText(prev.source_provider, origin.sourceProvider) &&
				sameText(prev.source_name, origin.sourceName)
			) {
				unchangedCount++;
				continue;
			}
			changedWorkouts.push(w);
			stmts.push(
				env.DB.prepare(
					`INSERT INTO workouts (
						id, user_id, activity_type, activity_label, start_at, end_at, local_date, duration_sec,
						active_energy_kcal, total_distance_m, elevation_ascended_m, avg_hr, max_hr,
						avg_pace_sec_per_km, avg_power_w, hr_zones_json, metadata_json, detail_r2_key,
						source_device_id, source_provider, source_name, deleted_at, updated_at
					) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, NULL, ?)
					ON CONFLICT(user_id, id) DO UPDATE SET
						activity_type = excluded.activity_type,
						activity_label = excluded.activity_label,
						start_at = excluded.start_at,
						end_at = excluded.end_at,
						local_date = excluded.local_date,
						duration_sec = excluded.duration_sec,
						active_energy_kcal = excluded.active_energy_kcal,
						total_distance_m = excluded.total_distance_m,
						elevation_ascended_m = excluded.elevation_ascended_m,
						avg_hr = excluded.avg_hr,
						max_hr = excluded.max_hr,
						avg_pace_sec_per_km = excluded.avg_pace_sec_per_km,
						avg_power_w = excluded.avg_power_w,
						hr_zones_json = excluded.hr_zones_json,
						metadata_json = excluded.metadata_json,
						detail_r2_key = COALESCE(excluded.detail_r2_key, workouts.detail_r2_key),
						source_provider = excluded.source_provider,
						source_name = excluded.source_name,
						deleted_at = NULL,
						updated_at = excluded.updated_at`,
				).bind(
					w.id,
					user.id,
					w.activityType,
					label,
					w.startAt,
					w.endAt,
					w.localDate,
					w.durationSec,
					w.activeEnergyKcal ?? null,
					w.totalDistanceM ?? null,
					w.elevationAscendedM ?? null,
					w.avgHr ?? null,
					w.maxHr ?? null,
					w.avgPaceSecPerKm ?? null,
					w.avgPowerW ?? null,
					hrZonesJson,
					metadataJson,
					detailKey,
					device.id,
					origin.sourceProvider,
					origin.sourceName,
					now,
				),
			);
		}
	}

	// 5. Diff & Upsert health_samples
	const dedupSamples = new Map<string, z.infer<typeof HealthSampleInput>>();
	for (const sample of payload.samples) {
		if (!isCategoryId(sample.category)) continue;
		if (
			sample.startAt > maxAllowedEpochMs ||
			sample.localDate > maxAllowedLocalDate
		) {
			continue;
		}
		dedupSamples.set(sample.id, sample);
	}
	const changedSamples: Array<z.infer<typeof HealthSampleInput>> = [];
	if (dedupSamples.size > 0) {
		const existingSampleMap = new Map<
			string,
			{
				id: string;
				category: string;
				type: string;
				start_at: number;
				end_at: number;
				local_date: string;
				value_num: number | null;
				value_num2: number | null;
				value_text: string | null;
				unit: string;
				source_name: string;
				source_provider: string | null;
				payload_json: string;
				deleted_at: number | null;
			}
		>();
		for (const ids of chunkArray([...dedupSamples.keys()])) {
			const placeholders = ids.map(() => "?").join(",");
			const rows = await env.DB.prepare(
				`SELECT id, category, type, start_at, end_at, local_date, value_num, value_num2,
				        value_text, unit, source_name, source_provider, payload_json, deleted_at
				 FROM health_samples
				 WHERE user_id = ? AND id IN (${placeholders})`,
			)
				.bind(user.id, ...ids)
				.all<{
					id: string;
					category: string;
					type: string;
					start_at: number;
					end_at: number;
					local_date: string;
					value_num: number | null;
					value_num2: number | null;
					value_text: string | null;
					unit: string;
					source_name: string;
					source_provider: string | null;
					payload_json: string;
					deleted_at: number | null;
				}>();
			for (const r of rows.results) {
				existingSampleMap.set(r.id, r);
			}
		}

		for (const sample of dedupSamples.values()) {
			const payloadJson = JSON.stringify(sample.payload);
			const sourceProvider = normalizeProviderSlug(sample.sourceProvider);
			const prev = existingSampleMap.get(sample.id);
			if (
				prev &&
				prev.deleted_at === null &&
				prev.category === sample.category &&
				prev.type === sample.type &&
				prev.start_at === sample.startAt &&
				prev.end_at === sample.endAt &&
				prev.local_date === sample.localDate &&
				sameNum(prev.value_num, sample.valueNum) &&
				sameNum(prev.value_num2, sample.valueNum2) &&
				sameText(prev.value_text, sample.valueText) &&
				prev.unit === sample.unit &&
				prev.source_name === sample.sourceName &&
				sameText(prev.source_provider, sourceProvider) &&
				prev.payload_json === payloadJson
			) {
				unchangedCount++;
				continue;
			}
			changedSamples.push(sample);
			stmts.push(
				env.DB.prepare(
					`INSERT INTO health_samples (
						id, user_id, category, type, start_at, end_at, local_date,
						value_num, value_num2, value_text, unit, source_name, source_provider, payload_json, deleted_at, updated_at
					) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, NULL, ?)
					ON CONFLICT(user_id, id) DO UPDATE SET
						start_at = excluded.start_at,
						end_at = excluded.end_at,
						local_date = excluded.local_date,
						value_num = excluded.value_num,
						value_num2 = excluded.value_num2,
						value_text = excluded.value_text,
						unit = excluded.unit,
						source_name = excluded.source_name,
						source_provider = excluded.source_provider,
						payload_json = excluded.payload_json,
						deleted_at = NULL,
						updated_at = excluded.updated_at`,
				).bind(
					sample.id,
					user.id,
					sample.category,
					sample.type,
					sample.startAt,
					sample.endAt,
					sample.localDate,
					sample.valueNum ?? null,
					sample.valueNum2 ?? null,
					sample.valueText ?? null,
					sample.unit,
					sample.sourceName,
					sourceProvider,
					payloadJson,
					now,
				),
			);
		}
	}

	// 5b. Diff & Upsert medications & medication_logs
	const dedupMeds = new Map<string, z.infer<typeof MedicationInput>>();
	for (const med of payload.medications) {
		dedupMeds.set(med.id, med);
	}
	const changedMeds: Array<z.infer<typeof MedicationInput>> = [];
	if (dedupMeds.size > 0) {
		const existingMedMap = new Map<
			string,
			{
				id: string;
				display_name: string;
				nickname: string | null;
				general_form: string;
				is_archived: number;
				has_schedule: number;
				deleted_at: number | null;
			}
		>();
		for (const ids of chunkArray([...dedupMeds.keys()])) {
			const placeholders = ids.map(() => "?").join(",");
			const rows = await env.DB.prepare(
				`SELECT id, display_name, nickname, general_form, is_archived, has_schedule, deleted_at
				 FROM medications
				 WHERE user_id = ? AND id IN (${placeholders})`,
			)
				.bind(user.id, ...ids)
				.all<{
					id: string;
					display_name: string;
					nickname: string | null;
					general_form: string;
					is_archived: number;
					has_schedule: number;
					deleted_at: number | null;
				}>();
			for (const r of rows.results) existingMedMap.set(r.id, r);
		}
		for (const med of dedupMeds.values()) {
			const isArchived = med.isArchived ? 1 : 0;
			const hasSchedule = med.hasSchedule ? 1 : 0;
			const prev = existingMedMap.get(med.id);
			if (
				prev &&
				prev.deleted_at === null &&
				prev.display_name === med.displayName &&
				sameText(prev.nickname, med.nickname) &&
				prev.general_form === med.generalForm &&
				prev.is_archived === isArchived &&
				prev.has_schedule === hasSchedule
			) {
				unchangedCount++;
				continue;
			}
			changedMeds.push(med);
			stmts.push(
				env.DB.prepare(
					`INSERT INTO medications (
						id, user_id, display_name, nickname, general_form, is_archived, has_schedule, deleted_at, updated_at
					) VALUES (?, ?, ?, ?, ?, ?, ?, NULL, ?)
					ON CONFLICT(user_id, id) DO UPDATE SET
						display_name = excluded.display_name,
						nickname = excluded.nickname,
						general_form = excluded.general_form,
						is_archived = excluded.is_archived,
						has_schedule = excluded.has_schedule,
						deleted_at = NULL,
						updated_at = excluded.updated_at`,
				).bind(
					med.id,
					user.id,
					med.displayName.trim(),
					med.nickname?.trim() || null,
					med.generalForm,
					isArchived,
					hasSchedule,
					now,
				),
			);
		}
	}

	const dedupMedLogs = new Map<string, z.infer<typeof MedicationLogInput>>();
	for (const log of payload.medicationLogs) {
		dedupMedLogs.set(log.id, log);
	}
	const changedMedLogs: Array<z.infer<typeof MedicationLogInput>> = [];
	if (dedupMedLogs.size > 0) {
		const existingLogMap = new Map<
			string,
			{
				id: string;
				medication_id: string;
				medication_name: string;
				status: string;
				schedule_type: string;
				scheduled_at: number | null;
				logged_at: number;
				local_date: string;
				dose_quantity: number | null;
				scheduled_quantity: number | null;
				unit: string;
				deleted_at: number | null;
			}
		>();
		for (const ids of chunkArray([...dedupMedLogs.keys()])) {
			const placeholders = ids.map(() => "?").join(",");
			const rows = await env.DB.prepare(
				`SELECT id, medication_id, medication_name, status, schedule_type, scheduled_at,
				        logged_at, local_date, dose_quantity, scheduled_quantity, unit, deleted_at
				 FROM medication_logs
				 WHERE user_id = ? AND id IN (${placeholders})`,
			)
				.bind(user.id, ...ids)
				.all<{
					id: string;
					medication_id: string;
					medication_name: string;
					status: string;
					schedule_type: string;
					scheduled_at: number | null;
					logged_at: number;
					local_date: string;
					dose_quantity: number | null;
					scheduled_quantity: number | null;
					unit: string;
					deleted_at: number | null;
				}>();
			for (const r of rows.results) existingLogMap.set(r.id, r);
		}
		for (const log of dedupMedLogs.values()) {
			const prev = existingLogMap.get(log.id);
			if (
				prev &&
				prev.deleted_at === null &&
				prev.medication_id === log.medicationId &&
				prev.medication_name === log.medicationName &&
				prev.status === log.status &&
				prev.schedule_type === log.scheduleType &&
				sameNum(prev.scheduled_at, log.scheduledAt) &&
				prev.logged_at === log.loggedAt &&
				prev.local_date === log.localDate &&
				sameNum(prev.dose_quantity, log.doseQuantity) &&
				sameNum(prev.scheduled_quantity, log.scheduledQuantity) &&
				prev.unit === log.unit
			) {
				unchangedCount++;
				continue;
			}
			changedMedLogs.push(log);
			stmts.push(
				env.DB.prepare(
					`INSERT INTO medication_logs (
						id, user_id, medication_id, medication_name, status, schedule_type, scheduled_at,
						logged_at, local_date, dose_quantity, scheduled_quantity, unit, deleted_at, updated_at
					) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, NULL, ?)
					ON CONFLICT(user_id, id) DO UPDATE SET
						medication_id = excluded.medication_id,
						medication_name = excluded.medication_name,
						status = excluded.status,
						schedule_type = excluded.schedule_type,
						scheduled_at = excluded.scheduled_at,
						logged_at = excluded.logged_at,
						local_date = excluded.local_date,
						dose_quantity = excluded.dose_quantity,
						scheduled_quantity = excluded.scheduled_quantity,
						unit = excluded.unit,
						deleted_at = NULL,
						updated_at = excluded.updated_at`,
				).bind(
					log.id,
					user.id,
					log.medicationId,
					log.medicationName.trim(),
					log.status,
					log.scheduleType,
					log.scheduledAt ?? null,
					log.loggedAt,
					log.localDate,
					log.doseQuantity ?? null,
					log.scheduledQuantity ?? null,
					log.unit,
					now,
				),
			);
		}
	}

	// 6. 删除同步（tombstone）：仅对库中仍存活且不在本批次新写入集合中的记录执行软删除
	const uniqueDelIds = [...new Set(payload.deletedIds)].filter(
		(id) =>
			!dedupSamples.has(id) && !dedupWorkouts.has(id) && !dedupMedLogs.has(id),
	);
	const effectiveDeletedIds: string[] = [];
	if (uniqueDelIds.length > 0) {
		const activeWorkoutIds = new Set<string>();
		const activeSampleIds = new Set<string>();
		const activeMedLogIds = new Set<string>();
		for (const ids of chunkArray(uniqueDelIds)) {
			const placeholders = ids.map(() => "?").join(",");
			const [wRows, sRows, mRows] = await Promise.all([
				env.DB.prepare(
					`SELECT id FROM workouts WHERE user_id = ? AND deleted_at IS NULL AND id IN (${placeholders})`,
				)
					.bind(user.id, ...ids)
					.all<{ id: string }>(),
				env.DB.prepare(
					`SELECT id FROM health_samples WHERE user_id = ? AND deleted_at IS NULL AND id IN (${placeholders})`,
				)
					.bind(user.id, ...ids)
					.all<{ id: string }>(),
				env.DB.prepare(
					`SELECT id FROM medication_logs WHERE user_id = ? AND deleted_at IS NULL AND id IN (${placeholders})`,
				)
					.bind(user.id, ...ids)
					.all<{ id: string }>(),
			]);
			for (const r of wRows.results) activeWorkoutIds.add(r.id);
			for (const r of sRows.results) activeSampleIds.add(r.id);
			for (const r of mRows.results) activeMedLogIds.add(r.id);
		}
		for (const delId of uniqueDelIds) {
			let touched = false;
			if (activeWorkoutIds.has(delId)) {
				touched = true;
				stmts.push(
					env.DB.prepare(
						"UPDATE workouts SET deleted_at = ?, updated_at = ? WHERE user_id = ? AND id = ? AND deleted_at IS NULL",
					).bind(now, now, user.id, delId),
				);
			}
			if (activeSampleIds.has(delId)) {
				touched = true;
				stmts.push(
					env.DB.prepare(
						"UPDATE health_samples SET deleted_at = ?, updated_at = ? WHERE user_id = ? AND id = ? AND deleted_at IS NULL",
					).bind(now, now, user.id, delId),
				);
			}
			if (activeMedLogIds.has(delId)) {
				touched = true;
				stmts.push(
					env.DB.prepare(
						"UPDATE medication_logs SET deleted_at = ?, updated_at = ? WHERE user_id = ? AND id = ? AND deleted_at IS NULL",
					).bind(now, now, user.id, delId),
				);
			}
			if (touched) {
				effectiveDeletedIds.push(delId);
			}
		}
	}

	const changedRecords =
		changedDaily.length +
		changedHourly.length +
		changedSleeps.length +
		changedWorkouts.length +
		changedSamples.length +
		changedMeds.length +
		changedMedLogs.length;
	const effectiveDeletedCount =
		effectiveDeletedIds.length + reconcileDeletedCount;
	const hasEffectiveChanges =
		changedRecords > 0 || effectiveDeletedCount > 0 || detailKeys.size > 0;

	// 仅在确有实质变更或删除时才将净变更归档到 R2 并记录 sync_batches，杜绝重复空包膨胀
	if (hasEffectiveChanges) {
		const monthDir = localDateInTimezone(now, user.timezone).slice(0, 7);
		const rawKey = `raw/${user.id}/${monthDir}/${payload.batchId}.json.gz`;
		const deltaArchive = {
			batchId: payload.batchId,
			syncRequestId: payload.syncRequestId ?? null,
			categories,
			dailyMetrics: changedDaily,
			hourlyMetrics: changedHourly,
			sleepSessions: changedSleeps,
			workouts: changedWorkouts,
			samples: changedSamples,
			...(changedMeds.length > 0 ? { medications: changedMeds } : {}),
			...(changedMedLogs.length > 0 ? { medicationLogs: changedMedLogs } : {}),
			deletedIds: effectiveDeletedIds,
			reconcileDates: payload.reconcileDates,
			...(payload.workoutDetails
				? { workoutDetails: payload.workoutDetails }
				: {}),
		};
		const rawBytes = new TextEncoder().encode(JSON.stringify(deltaArchive));
		const compressed = await gzipBytes(rawBytes);
		await env.STORAGE.put(rawKey, compressed, {
			httpMetadata: {
				contentType: "application/json",
				contentEncoding: "gzip",
			},
		});
		stmts.push(
			env.DB.prepare(
				`INSERT INTO sync_batches (
					id, user_id, device_id, sync_request_id, categories_json, record_count, deleted_count, r2_key, byte_size, created_at
				) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?)`,
			).bind(
				payload.batchId,
				user.id,
				device.id,
				payload.syncRequestId ?? null,
				JSON.stringify(categories),
				changedRecords,
				effectiveDeletedCount,
				rawKey,
				compressed.byteLength,
				now,
			),
		);
	}

	// 记录设备同步时间与今日真实新增/变更条数
	const today = localDateInTimezone(now, user.timezone);
	const nextTodayCount =
		device.today_date === today
			? device.today_uploaded_count + changedRecords
			: changedRecords;
	const backfillProgress = payload.backfillProgress ?? device.backfill_progress;
	const backfillDone =
		payload.backfillDone !== undefined
			? payload.backfillDone
				? 1
				: 0
			: device.backfill_done;

	stmts.push(
		env.DB.prepare(
			`UPDATE devices
			 SET last_sync_at = ?, last_seen_at = ?, today_date = ?, today_uploaded_count = ?,
			     backfill_progress = ?, backfill_done = ?
			 WHERE id = ?`,
		).bind(
			now,
			now,
			today,
			nextTodayCount,
			backfillProgress,
			backfillDone,
			device.id,
		),
	);

	// 完成指定的或当前待处理的同步请求
	const syncDoneNote =
		changedRecords === 0 && effectiveDeletedCount === 0
			? "已完成同步（数据无新增变化）"
			: "已完成同步";
	if (payload.syncRequestId) {
		stmts.push(
			env.DB.prepare(
				`UPDATE sync_requests
				 SET status = 'completed', uploaded_count = ?, completed_at = ?, updated_at = ?,
				     note = CASE WHEN delivery_mode = 'alert' THEN '解锁后自动完成' ELSE ? END
				 WHERE id = ? AND user_id = ?`,
			).bind(
				changedRecords,
				now,
				now,
				syncDoneNote,
				payload.syncRequestId,
				user.id,
			),
		);
	} else {
		stmts.push(
			env.DB.prepare(
				`UPDATE sync_requests
				 SET status = 'completed', uploaded_count = ?, completed_at = ?, updated_at = ?,
				     note = CASE WHEN delivery_mode = 'alert' THEN '解锁后自动完成' ELSE ? END
				 WHERE user_id = ? AND status IN ('silent_sent', 'notified_user', 'no_push_channel')
				   AND requested_categories_json != '["location"]'
				   AND created_at >= ?`,
			).bind(
				changedRecords,
				now,
				now,
				syncDoneNote,
				user.id,
				now - 6 * 60 * 60 * 1000,
			),
		);
	}

	await runChunked(env.DB, stmts);

	return Response.json({
		ok: true,
		deduplicated: false,
		uploadedCount: changedRecords,
		unchangedCount,
		deletedCount: effectiveDeletedCount,
		todayUploadedCount: nextTodayCount,
		lastSyncAt: now,
		dataEpoch: user.data_epoch,
	});
}

export async function handlePendingSyncRequests(
	request: Request,
	env: AppEnv,
): Promise<Response> {
	if (request.method !== "GET") {
		return jsonError("不支持的请求方式", 405);
	}
	const auth = await authenticateDevice(request, env.DB);
	if (auth instanceof Response) return auth;

	const { results } = await env.DB.prepare(
		`SELECT id, initiator_label, requested_categories_json, reason, notify_if_locked, status, delivery_mode, created_at
		 FROM sync_requests
		 WHERE user_id = ?
		   AND (device_id IS NULL OR device_id = ?)
		   AND status IN ('silent_sent', 'no_push_channel', 'notified_user')
		   AND created_at >= ?
		 ORDER BY created_at DESC
		 LIMIT 10`,
	)
		.bind(auth.user.id, auth.device.id, Date.now() - 6 * 60 * 60 * 1000)
		.all<{
			id: string;
			initiator_label: string;
			requested_categories_json: string;
			reason: string;
			notify_if_locked: number;
			status: SyncRequestStatus;
			delivery_mode: string;
			created_at: number;
		}>();

	return Response.json({
		dataEpoch: auth.user.data_epoch,
		requests: results.map((r) => ({
			id: r.id,
			initiator: r.initiator_label,
			categories: sanitizeCategories(JSON.parse(r.requested_categories_json)),
			reason: r.reason,
			notifyIfLocked: r.notify_if_locked !== 0,
			status: r.status,
			deliveryMode: r.delivery_mode,
			createdAt: r.created_at,
		})),
	});
}

export interface RequestActiveSyncOptions {
	user: UserRow;
	grant: AgentGrantRow | null;
	initiatorLabel: string;
	maxAgeMinutes: number;
	deviceId?: string;
	categories?: CategoryId[];
	notifyIfLocked: boolean;
	simulateLocked?: boolean;
	reason?: string;
	pushProvider?: PushProvider;
	nowMs?: number;
}

export interface RequestActiveSyncResult {
	alreadyFresh: boolean;
	lastSyncAt: number | null;
	ageMinutes: number | null;
	syncRequest?: {
		id: string;
		status: SyncRequestStatus;
		deliveryMode: "silent" | "alert" | "pull";
		deviceName: string;
		note: string;
		alertPayload: Record<string, unknown> | null;
		createdAt: number;
	};
}

/**
 * 发起主动同步请求：
 * 1. 数据足够新直接返回 alreadyFresh；
 * 2. 否则尝试通过 APNs 静默推送唤醒设备；
 * 3. 若客户端报告锁屏（或明确指定模拟锁屏），按用户免打扰、通知冷却与 Agent 通知权限决定是否发送可见提醒。
 */
export async function requestActiveSync(
	env: AppEnv,
	opts: RequestActiveSyncOptions,
): Promise<RequestActiveSyncResult> {
	const now = opts.nowMs ?? Date.now();
	const { results: activeDevices } = await env.DB.prepare(
		`SELECT * FROM devices
		 WHERE user_id = ? AND revoked_at IS NULL
		 ORDER BY push_capable DESC, COALESCE(last_sync_at, 0) DESC, created_at DESC`,
	)
		.bind(opts.user.id)
		.all<DeviceRow>();

	if (activeDevices.length === 0) {
		throw new Error("尚未配对任何 iPhone 设备，请先在「设备与同步」中添加设备");
	}

	const requestedCats = opts.categories?.length
		? opts.categories
		: [...CATEGORY_IDS];
	const isLocationOnly =
		requestedCats.length === 1 && requestedCats[0] === "location";
	const isAlarmsOnly =
		requestedCats.length === 1 && requestedCats[0] === "alarms";
	const includesLocation = requestedCats.includes("location");
	// 位置与系统闹钟刷新可在锁屏状态直接完成，无需升级锁屏可见提醒
	const effectiveNotifyIfLocked =
		isLocationOnly || isAlarmsOnly ? false : opts.notifyIfLocked;

	const device = opts.deviceId
		? activeDevices.find((d) => d.id === opts.deviceId)
		: isLocationOnly
			? (activeDevices.find((d) =>
					parseJsonCategories(d.enabled_categories_json).includes("location"),
				) ?? activeDevices[0])
			: activeDevices[0];
	if (!device) {
		throw new Error("指定的设备不存在或已断开配对");
	}

	// 新鲜度以目标分类最新同步时间为准：纯位置看 location_latest；健康数据看 devices.last_sync_at
	const latestHealthSyncAt = opts.deviceId
		? device.last_sync_at
		: activeDevices.reduce<number | null>(
				(maxTs, d) =>
					d.last_sync_at !== null && (maxTs === null || d.last_sync_at > maxTs)
						? d.last_sync_at
						: maxTs,
				null,
			);
	let latestSyncAt = latestHealthSyncAt;
	if (includesLocation) {
		const locRow = await env.DB.prepare(
			"SELECT recorded_at FROM location_latest WHERE user_id = ?",
		)
			.bind(opts.user.id)
			.first<{ recorded_at: number }>();
		if (isLocationOnly) {
			latestSyncAt = locRow?.recorded_at ?? null;
		} else {
			const locationActiveOnDevice = opts.deviceId
				? parseJsonCategories(device.enabled_categories_json).includes(
						"location",
					)
				: activeDevices.some((d) =>
						parseJsonCategories(d.enabled_categories_json).includes("location"),
					);
			if (locationActiveOnDevice) {
				latestSyncAt =
					latestHealthSyncAt !== null && locRow
						? Math.min(latestHealthSyncAt, locRow.recorded_at)
						: null;
			}
		}
	}

	const ageMinutes =
		latestSyncAt !== null
			? Math.max(0, Math.floor((now - latestSyncAt) / 60_000))
			: null;
	if (
		!opts.simulateLocked &&
		ageMinutes !== null &&
		opts.maxAgeMinutes > 0 &&
		ageMinutes <= opts.maxAgeMinutes
	) {
		return {
			alreadyFresh: true,
			lastSyncAt: latestSyncAt,
			ageMinutes,
		};
	}

	const provider = opts.pushProvider ?? pushProviderFor(env);
	const requestId = crypto.randomUUID();

	if (opts.simulateLocked && !isLocationOnly) {
		const escalated = await evaluateLockEscalation(env, {
			requestId,
			user: opts.user,
			device,
			grant: opts.grant,
			initiatorLabel: opts.initiatorLabel,
			notifyIfLocked: effectiveNotifyIfLocked,
			provider,
			nowMs: now,
			simulateLocked: true,
		});
		await env.DB.prepare(
			`INSERT INTO sync_requests (
				id, user_id, agent_grant_id, initiator_label, device_id, requested_categories_json,
				reason, notify_if_locked, status, delivery_mode, uploaded_count, note, alert_payload_json, created_at, updated_at
			) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, 0, ?, ?, ?, ?)`,
		)
			.bind(
				requestId,
				opts.user.id,
				opts.grant?.id ?? null,
				opts.initiatorLabel,
				device.id,
				JSON.stringify(requestedCats),
				opts.reason ?? "",
				effectiveNotifyIfLocked ? 1 : 0,
				escalated.status,
				escalated.deliveryMode,
				escalated.note,
				escalated.alertPayload ? JSON.stringify(escalated.alertPayload) : null,
				now,
				now,
			)
			.run();
		return {
			alreadyFresh: false,
			lastSyncAt: latestSyncAt,
			ageMinutes,
			syncRequest: {
				id: requestId,
				status: escalated.status,
				deliveryMode: escalated.deliveryMode,
				deviceName: device.name,
				note: escalated.note,
				alertPayload: escalated.alertPayload,
				createdAt: now,
			},
		};
	}

	let status: SyncRequestStatus = "no_push_channel";
	let deliveryMode: "silent" | "alert" | "pull" = "pull";
	let note = "设备未启用远程推送，已记录待同步请求，打开 App 后将自动同步";

	if (device.apns_token) {
		const pushRes = await provider.send(
			{ token: device.apns_token, apnsEnv: device.apns_env },
			{
				kind: "background",
				syncRequestId: requestId,
				initiator: opts.initiatorLabel,
				categories: requestedCats,
				notifyIfLocked: effectiveNotifyIfLocked,
				ttlSeconds: 300,
			},
		);
		if (pushRes.outcome === "ok") {
			status = "silent_sent";
			deliveryMode = "silent";
			note = isLocationOnly
				? "已发送静默位置刷新唤醒，等待手机上报当前位置"
				: "已发送静默同步唤醒，等待手机上传最新数据";
		} else if (pushRes.outcome === "gone") {
			await env.DB.prepare(
				"UPDATE devices SET apns_token = NULL, push_capable = 0 WHERE id = ?",
			)
				.bind(device.id)
				.run();
			status = "no_push_channel";
			deliveryMode = "pull";
			note = "推送令牌已失效，请打开手机客户端重新注册推送";
		} else if (pushRes.outcome === "unconfigured") {
			status = "no_push_channel";
			deliveryMode = "pull";
			note = "服务端未开启远程唤醒，已保存同步请求，打开手机应用后将自动同步";
		} else {
			status = "silent_sent";
			deliveryMode = "pull";
			note = "静默推送暂未送达，请求已保留待客户端同步";
		}
	}

	await env.DB.prepare(
		`INSERT INTO sync_requests (
			id, user_id, agent_grant_id, initiator_label, device_id, requested_categories_json,
			reason, notify_if_locked, status, delivery_mode, uploaded_count, note, alert_payload_json, created_at, updated_at
		) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, 0, ?, NULL, ?, ?)`,
	)
		.bind(
			requestId,
			opts.user.id,
			opts.grant?.id ?? null,
			opts.initiatorLabel,
			device.id,
			JSON.stringify(requestedCats),
			opts.reason ?? "",
			effectiveNotifyIfLocked ? 1 : 0,
			status,
			deliveryMode,
			note,
			now,
			now,
		)
		.run();

	return {
		alreadyFresh: false,
		lastSyncAt: latestSyncAt,
		ageMinutes,
		syncRequest: {
			id: requestId,
			status,
			deliveryMode,
			deviceName: device.name,
			note,
			alertPayload: null,
			createdAt: now,
		},
	};
}

async function evaluateLockEscalation(
	env: AppEnv,
	ctx: {
		requestId: string;
		user: UserRow;
		device: DeviceRow;
		grant: AgentGrantRow | null;
		initiatorLabel: string;
		notifyIfLocked: boolean;
		provider: PushProvider;
		nowMs: number;
		simulateLocked?: boolean;
	},
): Promise<{
	status: SyncRequestStatus;
	deliveryMode: "silent" | "alert" | "pull";
	note: string;
	alertPayload: Record<string, unknown> | null;
}> {
	const allowNotify =
		ctx.notifyIfLocked &&
		(ctx.grant === null || ctx.grant.can_notify_user === 1);
	if (!allowNotify) {
		return {
			status: "silent_sent",
			deliveryMode: "silent",
			note: "手机处于锁屏状态，当前请求未开启可见通知权限",
			alertPayload: null,
		};
	}

	if (
		ctx.user.dnd_enabled === 1 &&
		isInDndWindow(
			ctx.nowMs,
			ctx.user.timezone,
			ctx.user.dnd_start,
			ctx.user.dnd_end,
		)
	) {
		return {
			status: "skipped_dnd",
			deliveryMode: "silent",
			note: "处于免打扰时段，未发送解锁提醒",
			alertPayload: null,
		};
	}

	if (ctx.grant?.last_notified_at) {
		const cooldownMs = ctx.user.notify_cooldown_min * 60_000;
		if (ctx.nowMs - ctx.grant.last_notified_at < cooldownMs) {
			return {
				status: "skipped_cooldown",
				deliveryMode: "silent",
				note: `通知冷却中（${ctx.user.notify_cooldown_min} 分钟内最多 1 次），未重复发送提醒`,
				alertPayload: null,
			};
		}
	}

	if (!ctx.simulateLocked && ctx.device.notification_auth === "denied") {
		return {
			status: "no_push_channel",
			deliveryMode: "pull",
			note: "手机系统通知权限已关闭，无法发送解锁提醒",
			alertPayload: null,
		};
	}

	const ageText = formatRelativeAge(ctx.device.last_sync_at, ctx.nowMs);
	const title = `${ctx.initiatorLabel} 请求刷新你的健康数据`;
	const body =
		ctx.device.last_sync_at !== null
			? `上次同步于 ${ageText}，点击解锁并同步最新数据。`
			: "尚未同步健康数据，点击解锁并同步最新数据。";

	const alertMsg = {
		kind: "alert" as const,
		syncRequestId: ctx.requestId,
		initiator: ctx.initiatorLabel,
		title,
		body,
		ttlSeconds: 1800,
	};
	const alertPayload = buildPushPayload(alertMsg);

	if (ctx.device.apns_token) {
		const pushRes = await ctx.provider.send(
			{ token: ctx.device.apns_token, apnsEnv: ctx.device.apns_env },
			alertMsg,
		);
		if (pushRes.outcome === "gone") {
			await env.DB.prepare(
				"UPDATE devices SET apns_token = NULL, push_capable = 0 WHERE id = ?",
			)
				.bind(ctx.device.id)
				.run();
			if (!ctx.simulateLocked) {
				return {
					status: "no_push_channel",
					deliveryMode: "pull",
					note: "推送令牌已失效，请打开手机客户端重新注册通知",
					alertPayload: null,
				};
			}
		} else if (pushRes.outcome !== "ok" && !ctx.simulateLocked) {
			return {
				status:
					pushRes.outcome === "unconfigured" ? "no_push_channel" : "failed",
				deliveryMode: "pull",
				note:
					pushRes.outcome === "unconfigured"
						? "服务端未开启远程提醒，请打开手机应用完成同步"
						: "解锁提醒发送失败，请稍后重试或手动打开手机应用同步",
				alertPayload: null,
			};
		}
	} else if (!ctx.simulateLocked) {
		return {
			status: "no_push_channel",
			deliveryMode: "pull",
			note: "设备未注册推送令牌，请解锁后打开手机应用完成同步",
			alertPayload: null,
		};
	}

	if (ctx.grant) {
		await env.DB.prepare(
			"UPDATE agent_grants SET last_notified_at = ? WHERE id = ?",
		)
			.bind(ctx.nowMs, ctx.grant.id)
			.run();
	}

	return {
		status: "notified_user",
		deliveryMode: "alert",
		note: "手机处于锁屏状态，已发送解锁同步提醒",
		alertPayload,
	};
}

/** 客户端在静默唤醒后遇到 HealthKit 锁屏不可访问（errorDatabaseInaccessible）时回调升级为可见通知。 */
export async function handleReportLockedSync(
	request: Request,
	env: AppEnv,
	requestId: string,
	pushProvider?: PushProvider,
	nowMs = Date.now(),
): Promise<Response> {
	if (request.method !== "POST") {
		return jsonError("不支持的请求方式", 405);
	}
	const auth = await authenticateDevice(request, env.DB);
	if (auth instanceof Response) return auth;

	const syncReq = await env.DB.prepare(
		"SELECT * FROM sync_requests WHERE id = ? AND user_id = ?",
	)
		.bind(requestId, auth.user.id)
		.first<SyncRequestRow>();
	if (!syncReq) {
		return jsonError("同步请求不存在", 404);
	}
	// 仅在静默推送等待响应（或无推送通道拉取）阶段执行一次锁屏升级，避免重复回调覆盖状态或重复推提醒
	if (
		syncReq.status !== "silent_sent" &&
		syncReq.status !== "no_push_channel"
	) {
		let parsedAlert: Record<string, unknown> | null = null;
		if (syncReq.alert_payload_json) {
			try {
				parsedAlert = JSON.parse(syncReq.alert_payload_json);
			} catch {
				parsedAlert = null;
			}
		}
		return Response.json({
			ok: true,
			id: syncReq.id,
			status: syncReq.status,
			deliveryMode: syncReq.delivery_mode,
			note: syncReq.note,
			alertPayload: parsedAlert,
		});
	}

	let grant: AgentGrantRow | null = null;
	if (syncReq.agent_grant_id) {
		grant = await env.DB.prepare(
			"SELECT * FROM agent_grants WHERE id = ? AND user_id = ? AND revoked_at IS NULL",
		)
			.bind(syncReq.agent_grant_id, auth.user.id)
			.first<AgentGrantRow>();
		if (!grant) {
			const revokedNote = "发起同步的 AI 应用授权已被撤销，未发送解锁提醒";
			await env.DB.prepare(
				"UPDATE sync_requests SET status = 'failed', note = ?, updated_at = ? WHERE id = ?",
			)
				.bind(revokedNote, nowMs, syncReq.id)
				.run();
			return Response.json({
				ok: true,
				id: syncReq.id,
				status: "failed",
				deliveryMode: syncReq.delivery_mode,
				note: revokedNote,
				alertPayload: null,
			});
		}
	}

	const escalated = await evaluateLockEscalation(env, {
		requestId: syncReq.id,
		user: auth.user,
		device: auth.device,
		grant,
		initiatorLabel: syncReq.initiator_label,
		notifyIfLocked: syncReq.notify_if_locked !== 0,
		provider: pushProvider ?? pushProviderFor(env),
		nowMs,
	});
	const finalNote =
		syncReq.uploaded_count > 0
			? `位置已后台刷新；${escalated.note}`
			: escalated.note;

	await env.DB.prepare(
		`UPDATE sync_requests
		 SET status = ?, delivery_mode = ?, note = ?, alert_payload_json = ?, updated_at = ?
		 WHERE id = ?`,
	)
		.bind(
			escalated.status,
			escalated.deliveryMode,
			finalNote,
			escalated.alertPayload ? JSON.stringify(escalated.alertPayload) : null,
			nowMs,
			syncReq.id,
		)
		.run();

	return Response.json({
		ok: true,
		id: syncReq.id,
		status: escalated.status,
		deliveryMode: escalated.deliveryMode,
		note: finalNote,
		alertPayload: escalated.alertPayload,
	});
}

export async function handleWebSyncRequest(
	request: Request,
	env: AppEnv,
): Promise<Response> {
	if (request.method !== "POST") {
		return jsonError("不支持的请求方式", 405);
	}
	if (!isSameOrigin(request)) {
		return jsonError("非法跨站请求", 403);
	}
	const session = await requireSession(request, env.DB);
	if (session instanceof Response) return session;

	const body = await readJson(request);
	const simulateLocked = body.simulateLocked === true;
	const deviceId =
		typeof body.deviceId === "string" && body.deviceId.trim()
			? body.deviceId.trim()
			: undefined;
	const initiator =
		typeof body.initiator === "string" && body.initiator.trim()
			? body.initiator.trim().slice(0, 40)
			: "健康透镜控制台";
	const categories = Array.isArray(body.categories)
		? sanitizeCategories(body.categories)
		: undefined;
	const isLocationOnly =
		categories?.length === 1 && categories[0] === "location";
	try {
		const res = await requestActiveSync(env, {
			user: session.user,
			grant: null,
			initiatorLabel: initiator,
			maxAgeMinutes: 0,
			deviceId,
			categories: categories?.length ? categories : undefined,
			notifyIfLocked: !isLocationOnly,
			simulateLocked,
			reason: isLocationOnly
				? "用户在网页控制台手动请求刷新位置"
				: "用户在网页控制台手动请求同步",
		});
		return Response.json(res);
	} catch (err) {
		return jsonError(
			err instanceof Error ? err.message : "无法发起同步请求",
			400,
		);
	}
}
