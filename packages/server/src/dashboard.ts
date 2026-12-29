import {
	analyzeSleep,
	analyzeWorkouts,
	getHealthOverview,
	getWorkoutDetail,
	queryMetricSeries,
} from "./analytics.ts";
import { requireSession } from "./auth.ts";
import { jsonError, notFound } from "./http.ts";
import { CATEGORY_IDS } from "./taxonomy.ts";
import type { AppEnv } from "./types.ts";

const RANGE_DAYS: Record<string, number> = {
	"7d": 7,
	"30d": 30,
	"90d": 90,
	"1y": 365,
	all: 3650,
};

export async function handleDashboardRoute(
	request: Request,
	env: AppEnv,
	parts: string[],
): Promise<Response> {
	if (request.method !== "GET") {
		return jsonError("不支持的请求方式", 405);
	}
	const session = await requireSession(request, env.DB);
	if (session instanceof Response) return session;

	const [section, subId] = parts;
	const url = new URL(request.url);

	if (section === "overview") {
		const dateParam = url.searchParams.get("date");
		if (dateParam && !/^\d{4}-\d{2}-\d{2}$/.test(dateParam)) {
			return jsonError("日期格式无效，请使用 YYYY-MM-DD", 400);
		}
		const data = await getHealthOverview(
			env.DB,
			session.user,
			CATEGORY_IDS,
			dateParam ?? undefined,
			Date.now(),
			{ locationPrecision: "exact", env },
		);
		return Response.json(data);
	}

	if (section === "workouts" && subId) {
		const detail = await getWorkoutDetail(
			env.DB,
			env.STORAGE,
			session.user,
			subId,
		);
		if (!detail) {
			return jsonError("运动记录不存在", 404);
		}
		return Response.json(detail);
	}

	if (section === "trends") {
		const requestedMetric = url.searchParams.get("metric") ?? "hrv";
		const rangeKey = url.searchParams.get("range") ?? "30d";
		const days = RANGE_DAYS[rangeKey] ?? 30;
		const isHrvQuery =
			requestedMetric === "hrv" ||
			requestedMetric === "hrv_sdnn" ||
			requestedMetric === "hrv_rmssd";
		const queryMetrics = isHrvQuery
			? ["hrv_sdnn", "hrv_rmssd"]
			: [requestedMetric];
		const [seriesResult, sleepData, workoutsData] = await Promise.all([
			queryMetricSeries(env.DB, session.user, CATEGORY_IDS, {
				metrics: queryMetrics,
				days,
			}),
			analyzeSleep(env.DB, session.user, 7),
			analyzeWorkouts(env.DB, session.user, {
				days: Math.max(days, 30),
				limit: 20,
			}),
		]);
		if (!seriesResult.ok) {
			return jsonError("不支持的指标名称", 400);
		}
		if (isHrvQuery) {
			const sdnnSeries = seriesResult.series.hrv_sdnn as
				| { points?: Array<{ date: string; value: number | null }> }
				| undefined;
			const rmssdSeries = seriesResult.series.hrv_rmssd as
				| { points?: Array<{ date: string; value: number | null }> }
				| undefined;
			const sdnnPts = (sdnnSeries?.points ?? []).filter(
				(p) => p.value !== null,
			);
			const rmssdPts = (rmssdSeries?.points ?? []).filter(
				(p) => p.value !== null,
			);
			let resolvedMetric: "hrv_sdnn" | "hrv_rmssd" = "hrv_sdnn";
			if (requestedMetric === "hrv_rmssd" && rmssdPts.length > 0) {
				resolvedMetric = "hrv_rmssd";
			} else if (requestedMetric === "hrv_sdnn" && sdnnPts.length > 0) {
				resolvedMetric = "hrv_sdnn";
			} else if (sdnnPts.length > 0 && rmssdPts.length > 0) {
				const lastSdnn = sdnnPts[sdnnPts.length - 1]?.date ?? "";
				const lastRmssd = rmssdPts[rmssdPts.length - 1]?.date ?? "";
				resolvedMetric = lastRmssd > lastSdnn ? "hrv_rmssd" : "hrv_sdnn";
			} else if (rmssdPts.length > 0) {
				resolvedMetric = "hrv_rmssd";
			}
			return Response.json({
				metric: resolvedMetric,
				range: rangeKey,
				series: seriesResult.series[resolvedMetric] ?? null,
				hrvVariants: {
					sdnn: sdnnPts.length > 0 ? sdnnSeries : null,
					rmssd: rmssdPts.length > 0 ? rmssdSeries : null,
				},
				recentSleepNights: sleepData.nights,
				workouts: workoutsData.workouts,
			});
		}
		return Response.json({
			metric: requestedMetric,
			range: rangeKey,
			series: seriesResult.series[requestedMetric] ?? null,
			recentSleepNights: sleepData.nights,
			workouts: workoutsData.workouts,
		});
	}

	return notFound();
}
