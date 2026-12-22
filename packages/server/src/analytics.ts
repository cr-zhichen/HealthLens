import { formatRelativeAge, localDateInTimezone, shiftDate } from "./http.ts";
import {
	CATEGORY_IDS,
	METRIC_MAP,
	metricCategoryOf,
	parseJsonCategories,
} from "./taxonomy.ts";
import type { CategoryId, DeviceRow, UserRow } from "./types.ts";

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
	const today = localDateInTimezone(nowMs, opts?.timezone ?? "Asia/Shanghai");
	const allowedSet = opts?.allowedCategories
		? new Set<string>(opts.allowedCategories)
		: null;
	return {
		hasDevice: devices.length > 0,
		primaryDeviceName: primary?.name ?? null,
		lastSyncAt,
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
) {
	const allowed = new Set<CategoryId>(allowedCategories);
	const today = targetDate ?? localDateInTimezone(nowMs, user.timezone);
	const start30d = shiftDate(today, -29);
	const start7d = shiftDate(today, -6);

	const freshness = await getFreshnessInfo(db, user.id, nowMs, {
		timezone: user.timezone,
		allowedCategories,
	});

	// 1. Sleep & Recovery
	let sleep: Record<string, unknown> | null = null;
	if (allowed.has("sleep")) {
		const { results: sleeps } = await db
			.prepare(
				`SELECT * FROM sleep_sessions
				 WHERE user_id = ? AND deleted_at IS NULL AND date BETWEEN ? AND ?
				 ORDER BY date DESC
				 LIMIT 30`,
			)
			.bind(user.id, start30d, today)
			.all<SleepRow>();
		const latest = sleeps[0] ?? null;
		if (latest) {
			const baselineAsleep = computeStats(
				sleeps.map((s) => s.asleep_sec / 60),
			).mean;
			const deltaMin =
				baselineAsleep !== null
					? Math.round(latest.asleep_sec / 60 - baselineAsleep)
					: null;
			sleep = {
				date: latest.date,
				startAt: latest.start_at,
				endAt: latest.end_at,
				inBedSec: latest.in_bed_sec,
				asleepSec: latest.asleep_sec,
				deepSec: latest.deep_sec,
				remSec: latest.rem_sec,
				coreSec: latest.core_sec,
				awakeSec: latest.awake_sec,
				efficiency: round(latest.efficiency, 1),
				avgHr: latest.avg_hr,
				minHr: latest.min_hr,
				avgHrv: latest.avg_hrv,
				wristTempDelta: latest.wrist_temp_delta,
				respiratoryRate: latest.respiratory_rate,
				deltaVs30dMin: deltaMin,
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
		items: Array<Record<string, unknown>>;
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
			items: wRows.slice(0, 10).map(formatWorkout),
		};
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
	};
}

function formatWorkout(w: WorkoutRow) {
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
		endAt: w.end_at,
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
			 ORDER BY date DESC`,
		)
		.bind(user.id, start, end)
		.all<SleepRow>();

	const asleepHours = results.map((s) => round(s.asleep_sec / 3600, 2));
	const efficiencies = results.map((s) => s.efficiency);
	const totalAsleep = results.reduce((acc, s) => acc + s.asleep_sec, 0);
	const deepRatio =
		totalAsleep > 0
			? round(
					(results.reduce((acc, s) => acc + s.deep_sec, 0) / totalAsleep) * 100,
					1,
				)
			: null;
	const remRatio =
		totalAsleep > 0
			? round(
					(results.reduce((acc, s) => acc + s.rem_sec, 0) / totalAsleep) * 100,
					1,
				)
			: null;

	return {
		startDate: start,
		endDate: end,
		nightsCount: results.length,
		summary: {
			avgAsleepHours: computeStats(asleepHours).mean,
			avgEfficiencyPct: computeStats(efficiencies).mean,
			deepRatioPct: deepRatio,
			remRatioPct: remRatio,
			avgOvernightHr: computeStats(
				results.map((s) => s.avg_hr).filter((v): v is number => v !== null),
			).mean,
			avgOvernightHrv: computeStats(
				results.map((s) => s.avg_hrv).filter((v): v is number => v !== null),
			).mean,
		},
		nights: results.map((s) => ({
			date: s.date,
			startAt: s.start_at,
			endAt: s.end_at,
			inBedMin: Math.round(s.in_bed_sec / 60),
			asleepMin: Math.round(s.asleep_sec / 60),
			deepMin: Math.round(s.deep_sec / 60),
			remMin: Math.round(s.rem_sec / 60),
			coreMin: Math.round(s.core_sec / 60),
			awakeMin: Math.round(s.awake_sec / 60),
			efficiency: round(s.efficiency, 1),
			avgHr: s.avg_hr,
			minHr: s.min_hr,
			avgHrv: s.avg_hrv,
			wristTempDelta: s.wrist_temp_delta,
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

	const formatted = results.map(formatWorkout);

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
			endAt: r.end_at,
			localDate: r.local_date,
			value: r.value_num,
			secondaryValue: r.value_num2,
			label: r.value_text,
			unit: r.unit,
			sourceName: r.source_name,
		})),
	};
}
