import {
	formatLocalIso,
	formatRelativeAge,
	localDateInTimezone,
	shiftDate,
} from "./http.ts";
import { getLocationContext, type LocationContext } from "./location.ts";
import {
	CATEGORY_IDS,
	METRIC_MAP,
	metricCategoryOf,
	parseJsonCategories,
} from "./taxonomy.ts";
import type {
	CategoryId,
	DeviceRow,
	LocationPrecision,
	UserRow,
} from "./types.ts";

interface DailyRow {
	date: string;
	metric: string;
	category: string;
	unit: string;
	sum_value: number | null;
	avg_value: number | null;
	min_value: number | null;
	max_value: number | null;
	latest_value: number | null;
	sample_count: number;
}

interface SleepRow {
	id: string;
	date: string;
	is_primary?: number;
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
}

interface RawStage {
	stage: string;
	startAt: number;
	endAt: number;
}

interface SleepNapSummary {
	startAt: number;
	startLocal: string | null;
	endAt: number;
	endLocal: string | null;
	inBedMin: number;
	asleepMin: number;
	avgHr: number | null;
	minHr: number | null;
	avgHrv: number | null;
}

interface ResolvedSleepNight {
	date: string;
	startAt: number;
	endAt: number;
	inBedSec: number;
	asleepSec: number;
	deepSec: number;
	remSec: number;
	coreSec: number;
	awakeSec: number;
	efficiency: number;
	avgHr: number | null;
	minHr: number | null;
	avgHrv: number | null;
	wristTempDelta: number | null;
	respiratoryRate: number | null;
	naps: SleepNapSummary[];
}

const SLEEP_CLUSTER_GAP_MS = 2 * 3_600_000;

function unionStageSec(stages: RawStage[]): number {
	if (stages.length === 0) return 0;
	const sorted = [...stages].sort((a, b) => a.startAt - b.startAt);
	let totalMs = 0;
	let curStart = sorted[0]?.startAt ?? 0;
	let curEnd = sorted[0]?.endAt ?? curStart;
	for (let i = 1; i < sorted.length; i++) {
		const seg = sorted[i];
		if (!seg) continue;
		if (seg.startAt <= curEnd) {
			if (seg.endAt > curEnd) curEnd = seg.endAt;
		} else {
			totalMs += Math.max(0, curEnd - curStart);
			curStart = seg.startAt;
			curEnd = seg.endAt;
		}
	}
	totalMs += Math.max(0, curEnd - curStart);
	return Math.round(totalMs / 1000);
}

/**
 * 按天整理夜间主睡眠与白天小睡；对旧版合并上传的睡眠行，若 stages_json 内部存在 >=2 小时间隔，
 * 也在服务端自动回溯拆分为主睡眠与午休小睡，避免 endAt 与时长被午休拉长。
 */
function resolveDailySleep(
	rows: SleepRow[],
	timezone: string,
): ResolvedSleepNight[] {
	interface CandidateCluster {
		date: string;
		isPrimaryHint: boolean;
		fromRetroactiveSplit: boolean;
		startAt: number;
		endAt: number;
		inBedSec: number;
		asleepSec: number;
		deepSec: number;
		remSec: number;
		coreSec: number;
		awakeSec: number;
		efficiency: number;
		avgHr: number | null;
		minHr: number | null;
		avgHrv: number | null;
		wristTempDelta: number | null;
		respiratoryRate: number | null;
	}

	const byDate = new Map<string, CandidateCluster[]>();

	for (const row of rows) {
		let parsedStages: RawStage[] = [];
		try {
			const raw = JSON.parse(row.stages_json);
			if (Array.isArray(raw)) {
				parsedStages = raw.filter(
					(s): s is RawStage =>
						typeof s === "object" &&
						s !== null &&
						typeof s.stage === "string" &&
						typeof s.startAt === "number" &&
						typeof s.endAt === "number" &&
						s.endAt > s.startAt,
				);
			}
		} catch {
			parsedStages = [];
		}

		// 检查是否存在 >=2 小时无睡眠间隔（旧版将夜间睡眠与午休合并的情况）
		const clusters: RawStage[][] = [];
		if (parsedStages.length > 1) {
			const sorted = [...parsedStages].sort((a, b) => a.startAt - b.startAt);
			let cur: RawStage[] = [sorted[0] as RawStage];
			let maxEnd = (sorted[0] as RawStage).endAt;
			for (let i = 1; i < sorted.length; i++) {
				const seg = sorted[i] as RawStage;
				if (seg.startAt - maxEnd >= SLEEP_CLUSTER_GAP_MS) {
					clusters.push(cur);
					cur = [seg];
					maxEnd = seg.endAt;
				} else {
					cur.push(seg);
					if (seg.endAt > maxEnd) maxEnd = seg.endAt;
				}
			}
			clusters.push(cur);
		}

		const list = byDate.get(row.date) ?? [];
		if (clusters.length > 1) {
			for (const cluster of clusters) {
				const startAt = Math.min(...cluster.map((s) => s.startAt));
				const endAt = Math.max(...cluster.map((s) => s.endAt));
				const deepSec = unionStageSec(
					cluster.filter((s) => s.stage === "deep"),
				);
				const remSec = unionStageSec(cluster.filter((s) => s.stage === "rem"));
				const coreSec = unionStageSec(
					cluster.filter((s) => s.stage === "core" || s.stage === "asleep"),
				);
				const awakeSec = unionStageSec(
					cluster.filter((s) => s.stage === "awake"),
				);
				const asleepSec = unionStageSec(
					cluster.filter(
						(s) =>
							s.stage === "deep" ||
							s.stage === "rem" ||
							s.stage === "core" ||
							s.stage === "asleep",
					),
				);
				const inBedSec = Math.max(unionStageSec(cluster), asleepSec + awakeSec);
				if (inBedSec <= 0) continue;
				const efficiency = Math.min(100, (asleepSec / inBedSec) * 100);
				list.push({
					date: row.date,
					isPrimaryHint: false,
					fromRetroactiveSplit: true,
					startAt,
					endAt,
					inBedSec,
					asleepSec,
					deepSec,
					remSec,
					coreSec,
					awakeSec,
					efficiency: round(efficiency, 1),
					avgHr: row.avg_hr,
					minHr: row.min_hr,
					avgHrv: row.avg_hrv,
					wristTempDelta: row.wrist_temp_delta,
					respiratoryRate: row.respiratory_rate,
				});
			}
		} else {
			list.push({
				date: row.date,
				isPrimaryHint: row.is_primary !== 0,
				fromRetroactiveSplit: false,
				startAt: row.start_at,
				endAt: row.end_at,
				inBedSec: row.in_bed_sec,
				asleepSec: row.asleep_sec,
				deepSec: row.deep_sec,
				remSec: row.rem_sec,
				coreSec: row.core_sec,
				awakeSec: row.awake_sec,
				efficiency: round(row.efficiency, 1),
				avgHr: row.avg_hr,
				minHr: row.min_hr,
				avgHrv: row.avg_hrv,
				wristTempDelta: row.wrist_temp_delta,
				respiratoryRate: row.respiratory_rate,
			});
		}
		byDate.set(row.date, list);
	}

	const dates = [...byDate.keys()].sort((a, b) => (a < b ? 1 : a > b ? -1 : 0));
	const resolved: ResolvedSleepNight[] = [];
	for (const date of dates) {
		const candidates = byDate.get(date) ?? [];
		if (candidates.length === 0) continue;
		let primaryIdx = candidates.findIndex((c) => c.isPrimaryHint);
		if (primaryIdx < 0) {
			primaryIdx = 0;
			for (let i = 1; i < candidates.length; i++) {
				const cur = candidates[i] as CandidateCluster;
				const best = candidates[primaryIdx] as CandidateCluster;
				if (
					cur.asleepSec > best.asleepSec ||
					(cur.asleepSec === best.asleepSec && cur.inBedSec > best.inBedSec)
				) {
					primaryIdx = i;
				}
			}
		}
		const primary = candidates[primaryIdx] as CandidateCluster;
		const naps: SleepNapSummary[] = candidates
			.filter(
				(c, idx) =>
					idx !== primaryIdx && (c.asleepSec >= 600 || c.inBedSec >= 900),
			)
			.sort((a, b) => a.startAt - b.startAt)
			.map((n) => ({
				startAt: n.startAt,
				startLocal: formatLocalIso(n.startAt, timezone),
				endAt: n.endAt,
				endLocal: formatLocalIso(n.endAt, timezone),
				inBedMin: Math.round(n.inBedSec / 60),
				asleepMin: Math.round(n.asleepSec / 60),
				avgHr: n.fromRetroactiveSplit ? null : n.avgHr,
				minHr: n.fromRetroactiveSplit ? null : n.minHr,
				avgHrv: n.fromRetroactiveSplit ? null : n.avgHrv,
			}));

		resolved.push({
			date: primary.date,
			startAt: primary.startAt,
			endAt: primary.endAt,
			inBedSec: primary.inBedSec,
			asleepSec: primary.asleepSec,
			deepSec: primary.deepSec,
			remSec: primary.remSec,
			coreSec: primary.coreSec,
			awakeSec: primary.awakeSec,
			efficiency: primary.efficiency,
			avgHr: primary.avgHr,
			minHr: primary.minHr,
			avgHrv: primary.avgHrv,
			wristTempDelta: primary.wristTempDelta,
			respiratoryRate: primary.respiratoryRate,
			naps,
		});
	}
	return resolved;
}

interface WorkoutRow {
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
}

interface SampleRow {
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
	payload_json: string;
}

export function primaryValue(row: DailyRow): number | null {
	const meta = METRIC_MAP.get(row.metric);
	if (meta?.mode === "sum") {
		return row.sum_value ?? row.latest_value ?? row.avg_value;
	}
	return row.avg_value ?? row.latest_value ?? row.sum_value;
}

function round(n: number, digits = 1): number {
	const p = 10 ** digits;
	return Math.round(n * p) / p;
}

export function computeStats(values: number[]): {
	count: number;
	mean: number | null;
	min: number | null;
	max: number | null;
	p25: number | null;
	p50: number | null;
	p75: number | null;
	stdDev: number | null;
} {
	if (values.length === 0) {
		return {
			count: 0,
			mean: null,
			min: null,
			max: null,
			p25: null,
			p50: null,
			p75: null,
			stdDev: null,
		};
	}
	const sorted = [...values].sort((a, b) => a - b);
	const mean = sorted.reduce((acc, v) => acc + v, 0) / sorted.length;
	const variance =
		sorted.reduce((acc, v) => acc + (v - mean) ** 2, 0) / sorted.length;
	const quantile = (q: number): number => {
		const idx = (sorted.length - 1) * q;
		const lo = Math.floor(idx);
		const hi = Math.ceil(idx);
		const loVal = sorted[lo] ?? 0;
		const hiVal = sorted[hi] ?? loVal;
		return loVal + (hiVal - loVal) * (idx - lo);
	};
	return {
		count: sorted.length,
		mean: round(mean, 2),
		min: round(sorted[0] ?? 0, 2),
		max: round(sorted[sorted.length - 1] ?? 0, 2),
		p25: round(quantile(0.25), 2),
		p50: round(quantile(0.5), 2),
		p75: round(quantile(0.75), 2),
		stdDev: round(Math.sqrt(variance), 2),
	};
}

export async function getFreshnessInfo(
	db: D1Database,
	userId: string,
	nowMs = Date.now(),
	opts?: { timezone?: string; allowedCategories?: readonly CategoryId[] },
) {
	const { results: devices } = await db
		.prepare(
			`SELECT * FROM devices
			 WHERE user_id = ? AND revoked_at IS NULL
			 ORDER BY COALESCE(last_sync_at, 0) DESC, created_at DESC`,
		)
		.bind(userId)
		.all<DeviceRow>();
	const primary = devices[0] ?? null;
	const lastSyncAt = primary?.last_sync_at ?? null;
	const ageMinutes =
		lastSyncAt !== null ? Math.floor((nowMs - lastSyncAt) / 60_000) : null;
	const tz = opts?.timezone ?? "Asia/Shanghai";
	const today = localDateInTimezone(nowMs, tz);
	const allowedSet = opts?.allowedCategories
		? new Set<string>(opts.allowedCategories)
		: null;
	return {
		hasDevice: devices.length > 0,
		primaryDeviceName: primary?.name ?? null,
		lastSyncAt,
		lastSyncLocal: formatLocalIso(lastSyncAt, tz),
		ageMinutes,
		lastSyncText: formatRelativeAge(lastSyncAt, nowMs),
		isStale: ageMinutes === null || ageMinutes > 60,
		devices: devices.map((d) => {
			const cats = parseJsonCategories(d.enabled_categories_json);
			return {
				id: d.id,
				name: d.name,
				systemVersion: d.system_version,
				pushCapable: d.push_capable === 1,
				notificationAuth: d.notification_auth,
				enabledCategories: allowedSet
					? cats.filter((c) => allowedSet.has(c))
					: cats,
				backfillProgress: d.backfill_progress,
				backfillDone: d.backfill_done === 1,
				todayUploadedCount: d.today_date === today ? d.today_uploaded_count : 0,
				lastSyncAt: d.last_sync_at,
				lastSyncLocal: formatLocalIso(d.last_sync_at, tz),
				lastSyncText: formatRelativeAge(d.last_sync_at, nowMs),
			};
		}),
	};
}

export async function getHealthOverview(
	db: D1Database,
	user: UserRow,
	allowedCategories: readonly CategoryId[] = CATEGORY_IDS,
	targetDate?: string,
	nowMs = Date.now(),
	opts: { locationPrecision?: LocationPrecision } = {},
) {
	const allowed = new Set<CategoryId>(allowedCategories);
	const today = targetDate ?? localDateInTimezone(nowMs, user.timezone);
	const start30d = shiftDate(today, -29);
	const start7d = shiftDate(today, -6);

	const freshness = await getFreshnessInfo(db, user.id, nowMs, {
		timezone: user.timezone,
		allowedCategories,
	});

	// 1. Sleep & Recovery (统一以分钟返回，并区分夜间主睡眠与白天小睡)
	let sleep: Record<string, unknown> | null = null;
	if (allowed.has("sleep")) {
		const { results: sleeps } = await db
			.prepare(
				`SELECT * FROM sleep_sessions
				 WHERE user_id = ? AND deleted_at IS NULL AND date BETWEEN ? AND ?
				 ORDER BY date DESC, is_primary DESC
				 LIMIT 150`,
			)
			.bind(user.id, start30d, today)
			.all<SleepRow>();
		const resolvedSleeps = resolveDailySleep(sleeps, user.timezone);
		const latest = resolvedSleeps[0] ?? null;
		if (latest) {
			const baselineAsleep = computeStats(
				resolvedSleeps.map((s) => s.asleepSec / 60),
			).mean;
			const deltaMin =
				baselineAsleep !== null
					? Math.round(latest.asleepSec / 60 - baselineAsleep)
					: null;
			sleep = {
				date: latest.date,
				startAt: latest.startAt,
				startLocal: formatLocalIso(latest.startAt, user.timezone),
				endAt: latest.endAt,
				endLocal: formatLocalIso(latest.endAt, user.timezone),
				inBedMin: Math.round(latest.inBedSec / 60),
				asleepMin: Math.round(latest.asleepSec / 60),
				deepMin: Math.round(latest.deepSec / 60),
				remMin: Math.round(latest.remSec / 60),
				coreMin: Math.round(latest.coreSec / 60),
				awakeMin: Math.round(latest.awakeSec / 60),
				efficiency: round(latest.efficiency, 1),
				avgHr: latest.avgHr,
				minHr: latest.minHr,
				avgHrv: latest.avgHrv,
				wristTempDelta: latest.wristTempDelta,
				respiratoryRate: latest.respiratoryRate,
				deltaVs30dMin: deltaMin,
				...(latest.naps.length > 0 ? { naps: latest.naps } : {}),
			};
		}
	}

	// 2. Fetch 30d daily metrics only for allowed categories
	const metricRows: DailyRow[] = [];
	if (allowed.size > 0) {
		const placeholders = [...allowed].map(() => "?").join(", ");
		const { results } = await db
			.prepare(
				`SELECT date, metric, category, unit, sum_value, avg_value, min_value, max_value, latest_value, sample_count
				 FROM metric_daily
				 WHERE user_id = ? AND date BETWEEN ? AND ? AND category IN (${placeholders})
				 ORDER BY date ASC`,
			)
			.bind(user.id, start30d, today, ...allowed)
			.all<DailyRow>();
		metricRows.push(...results);
	}

	const byMetric = new Map<string, DailyRow[]>();
	for (const row of metricRows) {
		const list = byMetric.get(row.metric) ?? [];
		list.push(row);
		byMetric.set(row.metric, list);
	}

	const latestMetric = (key: string) => {
		const list = byMetric.get(key) ?? [];
		const last = list[list.length - 1];
		return last
			? { date: last.date, value: primaryValue(last), unit: last.unit }
			: null;
	};

	// Heart & Autonomic
	let heart: Record<string, unknown> | null = null;
	if (allowed.has("heart") || allowed.has("vitals")) {
		const hrvList = allowed.has("heart")
			? (byMetric.get("hrv_sdnn") ?? [])
			: [];
		const hrvVals30 = hrvList
			.map(primaryValue)
			.filter((v): v is number => v !== null);
		const hrvBaseline = computeStats(hrvVals30);
		const hrvSeries7d = hrvList
			.filter((r) => r.date >= start7d)
			.map((r) => ({ date: r.date, value: primaryValue(r) }));

		const rhrList = allowed.has("heart")
			? (byMetric.get("resting_heart_rate") ?? [])
			: [];
		const rhrVals30 = rhrList
			.map(primaryValue)
			.filter((v): v is number => v !== null);
		const rhrBaseline = computeStats(rhrVals30);
		const restingHrSeries7d = rhrList
			.filter((r) => r.date >= start7d)
			.map((r) => ({ date: r.date, value: primaryValue(r) }));

		const hrList = allowed.has("heart")
			? (byMetric.get("heart_rate") ?? [])
			: [];
		const heartRateSeries7d = hrList
			.filter((r) => r.date >= start7d)
			.map((r) => ({ date: r.date, value: primaryValue(r) }));

		heart = {
			latestHrv: allowed.has("heart") ? latestMetric("hrv_sdnn") : null,
			latestRestingHr: allowed.has("heart")
				? latestMetric("resting_heart_rate")
				: null,
			latestHeartRate: allowed.has("heart") ? latestMetric("heart_rate") : null,
			latestSpo2: allowed.has("vitals")
				? latestMetric("oxygen_saturation")
				: null,
			hrvBaseline30d:
				hrvBaseline.p25 !== null && hrvBaseline.p75 !== null
					? {
							low: hrvBaseline.p25,
							high: hrvBaseline.p75,
							mean: hrvBaseline.mean,
						}
					: null,
			hrvSeries7d,
			restingHrBaseline30d:
				rhrBaseline.p25 !== null && rhrBaseline.p75 !== null
					? {
							low: rhrBaseline.p25,
							high: rhrBaseline.p75,
							mean: rhrBaseline.mean,
						}
					: null,
			restingHrSeries7d,
			heartRateSeries7d,
		};
	}

	// Activity
	let activity: Record<string, unknown> | null = null;
	if (allowed.has("activity")) {
		const stepsList = byMetric.get("steps") ?? [];
		const todaySteps =
			stepsList.find((r) => r.date === today) ??
			stepsList[stepsList.length - 1];
		const targetActDate = todaySteps?.date ?? today;
		const actVal = (key: string) => {
			const list = byMetric.get(key) ?? [];
			const row =
				list.find((r) => r.date === targetActDate) ?? list[list.length - 1];
			return row ? primaryValue(row) : null;
		};
		const days7: Array<{ date: string; steps: number }> = [];
		for (let i = 6; i >= 0; i--) {
			const d = shiftDate(today, -i);
			const row = stepsList.find((r) => r.date === d);
			days7.push({
				date: d,
				steps: Math.round(row ? (primaryValue(row) ?? 0) : 0),
			});
		}
		activity = {
			date: targetActDate,
			steps: todaySteps ? Math.round(primaryValue(todaySteps) ?? 0) : 0,
			activeEnergyKcal: actVal("active_energy"),
			exerciseMinutes: actVal("exercise_time"),
			standMinutes: actVal("stand_time"),
			distanceMeters: actVal("distance_walking_running"),
			series7d: days7,
		};
	}

	// Body & Vitals
	let bodyAndVitals: Record<string, unknown> | null = null;
	if (allowed.has("body") || allowed.has("vitals")) {
		const massList = allowed.has("body")
			? (byMetric.get("body_mass") ?? [])
			: [];
		const firstMass = massList[0] ? primaryValue(massList[0]) : null;
		const lastMassRow = massList[massList.length - 1];
		const lastMass = lastMassRow ? primaryValue(lastMassRow) : null;
		const bpSample = allowed.has("vitals")
			? await db
					.prepare(
						`SELECT local_date, value_num, value_num2 FROM health_samples
						 WHERE user_id = ? AND type = 'blood_pressure' AND deleted_at IS NULL AND local_date <= ?
						 ORDER BY start_at DESC LIMIT 1`,
					)
					.bind(user.id, today)
					.first<{
						local_date: string;
						value_num: number | null;
						value_num2: number | null;
					}>()
			: null;
		bodyAndVitals = {
			weightKg: allowed.has("body") ? latestMetric("body_mass") : null,
			weightDelta30dKg:
				firstMass !== null && lastMass !== null && massList.length > 1
					? round(lastMass - firstMass, 1)
					: null,
			bodyFatPct: allowed.has("body")
				? latestMetric("body_fat_percentage")
				: null,
			bmi: allowed.has("body") ? latestMetric("bmi") : null,
			vo2Max: allowed.has("body") ? latestMetric("vo2_max") : null,
			bloodPressure: bpSample
				? {
						date: bpSample.local_date,
						systolic: bpSample.value_num,
						diastolic: bpSample.value_num2,
					}
				: null,
			bloodGlucose: allowed.has("vitals")
				? latestMetric("blood_glucose")
				: null,
		};
	}

	// Recent Workouts
	let workouts: {
		weekCount: number;
		weekMinutes: number;
		recentWindowDays: number;
		recentItems: Array<Record<string, unknown>>;
	} | null = null;
	if (allowed.has("workouts")) {
		const { results: wRows } = await db
			.prepare(
				`SELECT * FROM workouts
				 WHERE user_id = ? AND deleted_at IS NULL AND local_date BETWEEN ? AND ?
				 ORDER BY start_at DESC
				 LIMIT 20`,
			)
			.bind(user.id, start30d, today)
			.all<WorkoutRow>();
		const weekRows = wRows.filter((w) => w.local_date >= start7d);
		workouts = {
			weekCount: weekRows.length,
			weekMinutes: Math.round(
				weekRows.reduce((acc, w) => acc + w.duration_sec / 60, 0),
			),
			recentWindowDays: 30,
			recentItems: wRows
				.slice(0, 10)
				.map((w) => formatWorkout(w, user.timezone)),
		};
	}

	// Location & Stay Context (仅当授权 location 且已有位置上报时返回)
	let location: LocationContext | null = null;
	if (allowed.has("location")) {
		const loc = await getLocationContext(db, user, {
			precision: opts.locationPrecision ?? "area",
			includeVisits: true,
			nowMs,
		});
		if (loc.hasLocation) {
			location = loc;
		}
	}

	return {
		date: today,
		timezone: user.timezone,
		freshness,
		sleep,
		heart,
		activity,
		bodyAndVitals,
		workouts,
		location,
	};
}

function formatWorkout(w: WorkoutRow, timezone = "Asia/Shanghai") {
	let hrZones: number[] = [0, 0, 0, 0, 0];
	try {
		const parsed = JSON.parse(w.hr_zones_json);
		if (Array.isArray(parsed) && parsed.length === 5) {
			hrZones = parsed.map((n) => Number(n) || 0);
		}
	} catch {
		// keep default
	}
	return {
		id: w.id,
		activityType: w.activity_type,
		activityLabel: w.activity_label,
		startAt: w.start_at,
		startLocal: formatLocalIso(w.start_at, timezone),
		endAt: w.end_at,
		endLocal: formatLocalIso(w.end_at, timezone),
		localDate: w.local_date,
		durationSec: Math.round(w.duration_sec),
		durationMin: Math.round(w.duration_sec / 60),
		activeEnergyKcal:
			w.active_energy_kcal !== null ? round(w.active_energy_kcal, 0) : null,
		totalDistanceM:
			w.total_distance_m !== null ? round(w.total_distance_m, 1) : null,
		elevationAscendedM:
			w.elevation_ascended_m !== null ? round(w.elevation_ascended_m, 1) : null,
		avgHr: w.avg_hr !== null ? round(w.avg_hr, 0) : null,
		maxHr: w.max_hr !== null ? round(w.max_hr, 0) : null,
		avgPaceSecPerKm:
			w.avg_pace_sec_per_km !== null ? round(w.avg_pace_sec_per_km, 0) : null,
		avgPowerW: w.avg_power_w !== null ? round(w.avg_power_w, 0) : null,
		hrZones,
	};
}

export async function queryMetricSeries(
	db: D1Database,
	user: UserRow,
	allowedCategories: readonly CategoryId[],
	opts: {
		metrics: string[];
		startDate?: string;
		endDate?: string;
		days?: number;
		granularity?: "daily" | "hourly";
		nowMs?: number;
	},
) {
	const allowed = new Set<CategoryId>(allowedCategories);
	const deniedMetrics: Array<{ metric: string; category: string }> = [];
	const validMetrics: string[] = [];

	for (const metric of opts.metrics) {
		const cat = metricCategoryOf(metric);
		if (!cat) continue;
		if (!allowed.has(cat)) {
			deniedMetrics.push({ metric, category: cat });
			continue;
		}
		validMetrics.push(metric);
	}
	if (deniedMetrics.length > 0) {
		return { ok: false as const, deniedMetrics };
	}

	const now = opts.nowMs ?? Date.now();
	const endDate = opts.endDate ?? localDateInTimezone(now, user.timezone);
	const days = Math.min(3650, Math.max(1, opts.days ?? 30));
	const startDate = opts.startDate ?? shiftDate(endDate, -(days - 1));
	const spanDays = Math.max(
		1,
		Math.round(
			(Date.parse(`${endDate}T00:00:00Z`) -
				Date.parse(`${startDate}T00:00:00Z`)) /
				86_400_000,
		) + 1,
	);
	const prevStart = shiftDate(startDate, -spanDays);
	const prevEnd = shiftDate(startDate, -1);
	const baselineStart = shiftDate(endDate, -89);
	const queryStart =
		[baselineStart, startDate, prevStart].sort()[0] ?? startDate;

	const series: Record<string, unknown> = {};

	for (const metric of validMetrics) {
		const meta = METRIC_MAP.get(metric);
		if (opts.granularity === "hourly") {
			const { results } = await db
				.prepare(
					`SELECT hour_start, local_date, unit, sum_value, avg_value, min_value, max_value, sample_count
					 FROM metric_hourly
					 WHERE user_id = ? AND metric = ? AND local_date BETWEEN ? AND ?
					 ORDER BY hour_start ASC`,
				)
				.bind(user.id, metric, startDate, endDate)
				.all<{
					hour_start: number;
					local_date: string;
					unit: string;
					sum_value: number | null;
					avg_value: number | null;
					min_value: number | null;
					max_value: number | null;
					sample_count: number;
				}>();
			const points = results.map((r) => ({
				hourStart: r.hour_start,
				hourLocal: formatLocalIso(r.hour_start, user.timezone),
				localDate: r.local_date,
				value:
					meta?.mode === "sum"
						? (r.sum_value ?? r.avg_value)
						: (r.avg_value ?? r.sum_value),
				min: r.min_value,
				max: r.max_value,
			}));
			const vals = points
				.map((p) => p.value)
				.filter((v): v is number => v !== null);
			series[metric] = {
				metric,
				name: meta?.name ?? metric,
				unit: results[0]?.unit || meta?.unit || "",
				granularity: "hourly",
				points,
				stats: computeStats(vals),
			};
			continue;
		}

		const { results } = await db
			.prepare(
				`SELECT date, metric, category, unit, sum_value, avg_value, min_value, max_value, latest_value, sample_count
				 FROM metric_daily
				 WHERE user_id = ? AND metric = ? AND date BETWEEN ? AND ?
				 ORDER BY date ASC`,
			)
			.bind(user.id, metric, queryStart, endDate)
			.all<DailyRow>();

		const windowRows = results.filter(
			(r) => r.date >= startDate && r.date <= endDate,
		);
		const prevRows = results.filter(
			(r) => r.date >= prevStart && r.date <= prevEnd,
		);
		const baseRows = results.filter((r) => r.date >= shiftDate(endDate, -29));

		const vals = windowRows
			.map(primaryValue)
			.filter((v): v is number => v !== null);
		const prevVals = prevRows
			.map(primaryValue)
			.filter((v): v is number => v !== null);
		const baseVals = baseRows
			.map(primaryValue)
			.filter((v): v is number => v !== null);

		const stats = computeStats(vals);
		const prevStats = computeStats(prevVals);
		const baseStats = computeStats(baseVals);
		const deltaAbs =
			stats.mean !== null && prevStats.mean !== null
				? round(stats.mean - prevStats.mean, 2)
				: null;
		const deltaPct =
			deltaAbs !== null && prevStats.mean && prevStats.mean !== 0
				? round((deltaAbs / prevStats.mean) * 100, 1)
				: null;

		series[metric] = {
			metric,
			name: meta?.name ?? metric,
			unit: windowRows[0]?.unit || meta?.unit || "",
			granularity: "daily",
			startDate,
			endDate,
			points: windowRows.map((r) => ({
				date: r.date,
				value: primaryValue(r),
				min: r.min_value,
				max: r.max_value,
			})),
			stats,
			previousMean: prevStats.mean,
			deltaAbs,
			deltaPct,
			baseline30d:
				baseStats.p25 !== null && baseStats.p75 !== null
					? { low: baseStats.p25, high: baseStats.p75, mean: baseStats.mean }
					: null,
		};
	}

	return { ok: true as const, startDate, endDate, series };
}

export async function analyzeSleep(
	db: D1Database,
	user: UserRow,
	days = 14,
	endDate?: string,
	nowMs = Date.now(),
) {
	const end = endDate ?? localDateInTimezone(nowMs, user.timezone);
	const clampedDays = Math.min(365, Math.max(1, days));
	const start = shiftDate(end, -(clampedDays - 1));
	const { results } = await db
		.prepare(
			`SELECT * FROM sleep_sessions
			 WHERE user_id = ? AND deleted_at IS NULL AND date BETWEEN ? AND ?
			 ORDER BY date DESC, is_primary DESC`,
		)
		.bind(user.id, start, end)
		.all<SleepRow>();

	const resolved = resolveDailySleep(results, user.timezone);
	const asleepHours = resolved.map((s) => round(s.asleepSec / 3600, 2));
	const efficiencies = resolved.map((s) => s.efficiency);
	const totalAsleep = resolved.reduce((acc, s) => acc + s.asleepSec, 0);
	const deepRatio =
		totalAsleep > 0
			? round(
					(resolved.reduce((acc, s) => acc + s.deepSec, 0) / totalAsleep) * 100,
					1,
				)
			: null;
	const remRatio =
		totalAsleep > 0
			? round(
					(resolved.reduce((acc, s) => acc + s.remSec, 0) / totalAsleep) * 100,
					1,
				)
			: null;

	return {
		startDate: start,
		endDate: end,
		nightsCount: resolved.length,
		summary: {
			avgAsleepHours: computeStats(asleepHours).mean,
			avgEfficiencyPct: computeStats(efficiencies).mean,
			deepRatioPct: deepRatio,
			remRatioPct: remRatio,
			avgOvernightHr: computeStats(
				resolved.map((s) => s.avgHr).filter((v): v is number => v !== null),
			).mean,
			avgOvernightHrv: computeStats(
				resolved.map((s) => s.avgHrv).filter((v): v is number => v !== null),
			).mean,
		},
		nights: resolved.map((s) => ({
			date: s.date,
			startAt: s.startAt,
			startLocal: formatLocalIso(s.startAt, user.timezone),
			endAt: s.endAt,
			endLocal: formatLocalIso(s.endAt, user.timezone),
			inBedMin: Math.round(s.inBedSec / 60),
			asleepMin: Math.round(s.asleepSec / 60),
			deepMin: Math.round(s.deepSec / 60),
			remMin: Math.round(s.remSec / 60),
			coreMin: Math.round(s.coreSec / 60),
			awakeMin: Math.round(s.awakeSec / 60),
			efficiency: round(s.efficiency, 1),
			avgHr: s.avgHr,
			minHr: s.minHr,
			avgHrv: s.avgHrv,
			wristTempDelta: s.wristTempDelta,
			...(s.naps.length > 0 ? { naps: s.naps } : {}),
		})),
	};
}

export async function analyzeWorkouts(
	db: D1Database,
	user: UserRow,
	opts: {
		days?: number;
		activityType?: string;
		limit?: number;
		nowMs?: number;
	} = {},
) {
	const now = opts.nowMs ?? Date.now();
	const end = localDateInTimezone(now, user.timezone);
	const days = Math.min(3650, Math.max(1, opts.days ?? 30));
	const start = shiftDate(end, -(days - 1));
	const limit = Math.min(100, Math.max(1, opts.limit ?? 30));

	const { results } = opts.activityType
		? await db
				.prepare(
					`SELECT * FROM workouts
					 WHERE user_id = ? AND deleted_at IS NULL AND local_date BETWEEN ? AND ? AND activity_type = ?
					 ORDER BY start_at DESC LIMIT ?`,
				)
				.bind(user.id, start, end, opts.activityType, limit)
				.all<WorkoutRow>()
		: await db
				.prepare(
					`SELECT * FROM workouts
					 WHERE user_id = ? AND deleted_at IS NULL AND local_date BETWEEN ? AND ?
					 ORDER BY start_at DESC LIMIT ?`,
				)
				.bind(user.id, start, end, limit)
				.all<WorkoutRow>();

	const summaryRow = opts.activityType
		? await db
				.prepare(
					`SELECT
						COUNT(*) AS session_count,
						COALESCE(SUM(duration_sec), 0) AS total_duration_sec,
						COALESCE(SUM(total_distance_m), 0) AS total_distance_m,
						COALESCE(SUM(active_energy_kcal), 0) AS total_energy_kcal,
						AVG(avg_hr) AS mean_hr
					 FROM workouts
					 WHERE user_id = ? AND deleted_at IS NULL AND local_date BETWEEN ? AND ? AND activity_type = ?`,
				)
				.bind(user.id, start, end, opts.activityType)
				.first<{
					session_count: number;
					total_duration_sec: number;
					total_distance_m: number;
					total_energy_kcal: number;
					mean_hr: number | null;
				}>()
		: await db
				.prepare(
					`SELECT
						COUNT(*) AS session_count,
						COALESCE(SUM(duration_sec), 0) AS total_duration_sec,
						COALESCE(SUM(total_distance_m), 0) AS total_distance_m,
						COALESCE(SUM(active_energy_kcal), 0) AS total_energy_kcal,
						AVG(avg_hr) AS mean_hr
					 FROM workouts
					 WHERE user_id = ? AND deleted_at IS NULL AND local_date BETWEEN ? AND ?`,
				)
				.bind(user.id, start, end)
				.first<{
					session_count: number;
					total_duration_sec: number;
					total_distance_m: number;
					total_energy_kcal: number;
					mean_hr: number | null;
				}>();

	const formatted = results.map((w) => formatWorkout(w, user.timezone));

	return {
		startDate: start,
		endDate: end,
		summary: {
			sessionCount: Number(summaryRow?.session_count ?? 0),
			totalDurationMin: Math.round(
				Number(summaryRow?.total_duration_sec ?? 0) / 60,
			),
			totalDistanceKm: round(
				Number(summaryRow?.total_distance_m ?? 0) / 1000,
				2,
			),
			totalEnergyKcal: Math.round(Number(summaryRow?.total_energy_kcal ?? 0)),
			avgHeartRate:
				summaryRow?.mean_hr !== null && summaryRow?.mean_hr !== undefined
					? round(summaryRow.mean_hr, 2)
					: null,
		},
		workouts: formatted,
	};
}

export async function compareTrendsAndBaseline(
	db: D1Database,
	user: UserRow,
	allowedCategories: readonly CategoryId[],
	opts: { metrics?: string[]; periodDays?: number; nowMs?: number } = {},
) {
	const allowed = new Set<CategoryId>(allowedCategories);
	const defaultMetrics = [
		"hrv_sdnn",
		"resting_heart_rate",
		"sleep_duration",
		"steps",
		"active_energy",
		"body_mass",
	].filter((m) => {
		const cat = metricCategoryOf(m);
		return cat !== null && allowed.has(cat);
	});
	const metrics = opts.metrics?.length ? opts.metrics : defaultMetrics;

	const denied = metrics.filter((m) => {
		const cat = metricCategoryOf(m);
		return cat !== null && !allowed.has(cat);
	});
	if (denied.length > 0) {
		return { ok: false as const, deniedMetrics: denied };
	}

	const now = opts.nowMs ?? Date.now();
	const periodDays = Math.min(90, Math.max(3, opts.periodDays ?? 7));
	const endDate = localDateInTimezone(now, user.timezone);
	const curStart = shiftDate(endDate, -(periodDays - 1));
	const prevEnd = shiftDate(curStart, -1);
	const prevStart = shiftDate(prevEnd, -(periodDays - 1));
	const baseStart = shiftDate(endDate, -89);
	const earliest =
		baseStart.localeCompare(prevStart) < 0 ? baseStart : prevStart;

	const comparisons: Array<Record<string, unknown>> = [];

	for (const metric of metrics) {
		const meta = METRIC_MAP.get(metric);
		if (!meta) continue;
		const { results } = await db
			.prepare(
				`SELECT date, metric, category, unit, sum_value, avg_value, min_value, max_value, latest_value, sample_count
				 FROM metric_daily
				 WHERE user_id = ? AND metric = ? AND date BETWEEN ? AND ?
				 ORDER BY date ASC`,
			)
			.bind(user.id, metric, earliest, endDate)
			.all<DailyRow>();

		const curVals = results
			.filter((r) => r.date >= curStart && r.date <= endDate)
			.map(primaryValue)
			.filter((v): v is number => v !== null);
		const prevVals = results
			.filter((r) => r.date >= prevStart && r.date <= prevEnd)
			.map(primaryValue)
			.filter((v): v is number => v !== null);
		const baseVals = results
			.filter((r) => r.date >= baseStart && r.date <= endDate)
			.map(primaryValue)
			.filter((v): v is number => v !== null);

		const cur = computeStats(curVals);
		const prev = computeStats(prevVals);
		const base = computeStats(baseVals);

		const deltaAbs =
			cur.mean !== null && prev.mean !== null
				? round(cur.mean - prev.mean, 2)
				: null;
		const deltaPct =
			deltaAbs !== null && prev.mean && prev.mean !== 0
				? round((deltaAbs / prev.mean) * 100, 1)
				: null;
		const zScore =
			cur.mean !== null &&
			base.mean !== null &&
			base.stdDev !== null &&
			base.stdDev > 0
				? round((cur.mean - base.mean) / base.stdDev, 2)
				: null;
		let status:
			| "above_baseline"
			| "within_baseline"
			| "below_baseline"
			| "insufficient_data" = "insufficient_data";
		if (cur.mean !== null && base.p25 !== null && base.p75 !== null) {
			if (cur.mean > base.p75) status = "above_baseline";
			else if (cur.mean < base.p25) status = "below_baseline";
			else status = "within_baseline";
		}

		comparisons.push({
			metric,
			name: meta.name,
			unit: results[0]?.unit || meta.unit,
			currentMean: cur.mean,
			currentDays: cur.count,
			previousMean: prev.mean,
			previousDays: prev.count,
			deltaAbs,
			deltaPct,
			baseline90d: {
				mean: base.mean,
				p25: base.p25,
				p75: base.p75,
				stdDev: base.stdDev,
				days: base.count,
			},
			zScore,
			status,
		});
	}

	return {
		ok: true as const,
		periodDays,
		currentRange: `${curStart} ~ ${endDate}`,
		previousRange: `${prevStart} ~ ${prevEnd}`,
		comparisons,
	};
}

export async function queryHealthRecords(
	db: D1Database,
	user: UserRow,
	allowedCategories: readonly CategoryId[],
	opts: {
		category?: CategoryId;
		type?: string;
		days?: number;
		limit?: number;
		nowMs?: number;
	} = {},
) {
	const allowed = new Set<CategoryId>(allowedCategories);
	if (opts.category && !allowed.has(opts.category)) {
		return { ok: false as const, deniedCategory: opts.category };
	}
	const targetCats = opts.category ? [opts.category] : [...allowed];
	if (targetCats.length === 0) {
		return { ok: true as const, records: [] };
	}
	const now = opts.nowMs ?? Date.now();
	const end = localDateInTimezone(now, user.timezone);
	const days = Math.min(3650, Math.max(1, opts.days ?? 30));
	const start = shiftDate(end, -(days - 1));
	const limit = Math.min(200, Math.max(1, opts.limit ?? 50));
	const placeholders = targetCats.map(() => "?").join(", ");

	const sql = opts.type
		? `SELECT * FROM health_samples
		   WHERE user_id = ? AND deleted_at IS NULL AND local_date BETWEEN ? AND ?
		     AND category IN (${placeholders}) AND type = ?
		   ORDER BY start_at DESC LIMIT ?`
		: `SELECT * FROM health_samples
		   WHERE user_id = ? AND deleted_at IS NULL AND local_date BETWEEN ? AND ?
		     AND category IN (${placeholders})
		   ORDER BY start_at DESC LIMIT ?`;

	const bindings = opts.type
		? [user.id, start, end, ...targetCats, opts.type, limit]
		: [user.id, start, end, ...targetCats, limit];

	const { results } = await db
		.prepare(sql)
		.bind(...bindings)
		.all<SampleRow>();
	return {
		ok: true as const,
		startDate: start,
		endDate: end,
		records: results.map((r) => ({
			id: r.id,
			category: r.category,
			type: r.type,
			startAt: r.start_at,
			startLocal: formatLocalIso(r.start_at, user.timezone),
			endAt: r.end_at,
			endLocal: formatLocalIso(r.end_at, user.timezone),
			localDate: r.local_date,
			value: r.value_num,
			secondaryValue: r.value_num2,
			label: r.value_text,
			unit: r.unit,
			sourceName: r.source_name,
		})),
	};
}
