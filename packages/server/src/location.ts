import * as z from "zod";
import { readPossiblyGzippedJson } from "./crypto.ts";
import { authenticateDevice } from "./devices.ts";
import { formatLocalIso, formatRelativeAge, jsonError } from "./http.ts";
import { parseJsonCategories } from "./taxonomy.ts";
import type {
	AppEnv,
	LocationLatestRow,
	LocationPrecision,
	LocationVisitRow,
	NearbyPlaceItem,
	UserRow,
} from "./types.ts";
import {
	type DailyEnvironmentView,
	fetchWeatherForLocation,
	queryRecentDailyEnvironment,
	upsertDailyEnvironment,
	type WeatherContext,
} from "./weather.ts";

export const LOCATION_STALE_MINUTES = 60;
const MAX_RECENT_VISITS = 10;
const MAX_NEARBY_PLACES = 5;
const VISIT_RETENTION_MS = 7 * 86_400_000;

export function sanitizeLocationPrecision(
	raw: unknown,
	hasLocation: boolean,
): LocationPrecision {
	if (!hasLocation) return "area";
	if (raw === "landmark" || raw === "exact" || raw === "area") {
		return raw;
	}
	return "area";
}

const NearbyPlaceSchema = z.object({
	name: z.string().min(1).max(64),
	category: z.string().max(32).nullable().optional(),
	distanceM: z.number().min(0).max(2000),
});

const LocationSourceSchema = z.enum([
	"significant_change",
	"visit",
	"geofence_enter",
	"geofence_exit",
	"on_demand",
	"manual",
]);

const LocationSemanticFields = {
	latitude: z.number().min(-90).max(90),
	longitude: z.number().min(-180).max(180),
	horizontalAccuracyM: z.number().min(0).nullable().optional(),
	country: z.string().max(64).nullable().optional(),
	region: z.string().max(64).nullable().optional(),
	city: z.string().max(64).nullable().optional(),
	district: z.string().max(64).nullable().optional(),
	street: z.string().max(128).nullable().optional(),
	landmark: z.string().max(128).nullable().optional(),
	nearbyPlaces: z.array(NearbyPlaceSchema).max(MAX_NEARBY_PLACES).optional(),
	placeLabel: z.string().max(64).nullable().optional(),
	locationTimezone: z.string().max(64).nullable().optional(),
};

const LocationSnapshotInput = z.object({
	recordedAt: z.number().int(),
	source: LocationSourceSchema,
	...LocationSemanticFields,
});

const LocationVisitInput = z.object({
	id: z.string().min(1).max(128),
	arrivalAt: z.number().int(),
	departureAt: z.number().int().nullable().optional(),
	...LocationSemanticFields,
});

const LocationReportSchema = z.object({
	syncRequestId: z.string().min(1).max(128).nullable().optional(),
	current: LocationSnapshotInput.optional(),
	visits: z.array(LocationVisitInput).max(MAX_RECENT_VISITS).default([]),
	clearVisits: z.boolean().optional(),
});

function roundCoord(value: number): number {
	return Math.round(value * 1_000_000) / 1_000_000;
}

function roundAccuracy(value: number | null | undefined): number | null {
	if (value === null || value === undefined || !Number.isFinite(value)) {
		return null;
	}
	return Math.round(value * 10) / 10;
}

function cleanText(value: string | null | undefined): string | null {
	const trimmed = value?.trim();
	return trimmed ? trimmed : null;
}

function normalizeNearbyPlaces(
	items: ReadonlyArray<NearbyPlaceItem> | undefined,
): NearbyPlaceItem[] {
	if (!items || items.length === 0) return [];
	const dedup = new Map<string, NearbyPlaceItem>();
	for (const item of items) {
		const name = cleanText(item.name);
		if (!name) continue;
		// 距离按 10 米取整，既保留周边距离语义，又避免通过多个地标距离三角定位反推精确坐标
		const distanceM = Math.max(
			0,
			Math.min(2000, Math.round(item.distanceM / 10) * 10),
		);
		const category = cleanText(item.category);
		const key = name.toLowerCase();
		const prev = dedup.get(key);
		if (!prev || distanceM < prev.distanceM) {
			dedup.set(key, {
				name: name.slice(0, 64),
				...(category ? { category: category.slice(0, 32) } : {}),
				distanceM,
			});
		}
	}
	return [...dedup.values()]
		.sort((a, b) => a.distanceM - b.distanceM)
		.slice(0, MAX_NEARBY_PLACES);
}

function parseStoredNearbyPlaces(
	raw: string | null | undefined,
): NearbyPlaceItem[] {
	if (!raw || raw === "[]") return [];
	try {
		const parsed = JSON.parse(raw);
		if (!Array.isArray(parsed)) return [];
		return normalizeNearbyPlaces(
			parsed.filter(
				(x): x is NearbyPlaceItem =>
					Boolean(x) &&
					typeof x === "object" &&
					typeof x.name === "string" &&
					typeof x.distanceM === "number",
			),
		);
	} catch {
		return [];
	}
}

/**
 * 接收 iOS 客户端低功耗上报的最新位置与可选简要停留点。
 * 隐私约束：仅单行覆盖 location_latest、限量裁剪 location_visits，不写 R2 原始归档或 sync_batches，
 * 也不修改 devices.last_sync_at，避免与 HealthKit 同步新鲜度混淆。
 */
export async function handleLocationReport(
	request: Request,
	env: AppEnv,
	nowMs = Date.now(),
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
		return jsonError("位置数据格式无效，请重试", 400);
	}
	const parsed = LocationReportSchema.safeParse(rawBody);
	if (!parsed.success) {
		return jsonError("位置数据字段校验失败，请更新客户端后重试", 400);
	}
	const payload = parsed.data;
	if (
		!payload.current &&
		payload.visits.length === 0 &&
		payload.clearVisits !== true
	) {
		return jsonError("位置上报内容为空", 400);
	}

	const stmts: D1PreparedStatement[] = [
		env.DB.prepare("UPDATE devices SET last_seen_at = ? WHERE id = ?").bind(
			nowMs,
			device.id,
		),
	];

	if (payload.current) {
		const existing = await env.DB.prepare(
			"SELECT recorded_at FROM location_latest WHERE user_id = ?",
		)
			.bind(user.id)
			.first<{ recorded_at: number }>();

		const shouldOverwrite =
			!existing ||
			payload.current.recordedAt >= existing.recorded_at - 60_000 ||
			Boolean(payload.syncRequestId);

		if (shouldOverwrite) {
			const c = payload.current;
			const nearbyJson = JSON.stringify(normalizeNearbyPlaces(c.nearbyPlaces));
			stmts.push(
				env.DB.prepare(
					`INSERT INTO location_latest (
						user_id, device_id, source, recorded_at, latitude, longitude, horizontal_accuracy_m,
						country, region, city, district, street, landmark, nearby_places_json, place_label, location_timezone, updated_at
					) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
					ON CONFLICT(user_id) DO UPDATE SET
						device_id = excluded.device_id,
						source = excluded.source,
						recorded_at = excluded.recorded_at,
						latitude = excluded.latitude,
						longitude = excluded.longitude,
						horizontal_accuracy_m = excluded.horizontal_accuracy_m,
						country = excluded.country,
						region = excluded.region,
						city = excluded.city,
						district = excluded.district,
						street = excluded.street,
						landmark = excluded.landmark,
						nearby_places_json = excluded.nearby_places_json,
						place_label = excluded.place_label,
						location_timezone = excluded.location_timezone,
						updated_at = excluded.updated_at`,
				).bind(
					user.id,
					device.id,
					c.source,
					c.recordedAt,
					roundCoord(c.latitude),
					roundCoord(c.longitude),
					roundAccuracy(c.horizontalAccuracyM),
					cleanText(c.country),
					cleanText(c.region),
					cleanText(c.city),
					cleanText(c.district),
					cleanText(c.street),
					cleanText(c.landmark),
					nearbyJson,
					cleanText(c.placeLabel),
					cleanText(c.locationTimezone),
					nowMs,
				),
			);
		}
	}

	if (payload.clearVisits === true) {
		stmts.push(
			env.DB.prepare("DELETE FROM location_visits WHERE user_id = ?").bind(
				user.id,
			),
		);
	} else if (payload.visits.length > 0) {
		for (const v of payload.visits) {
			const nearbyJson = JSON.stringify(normalizeNearbyPlaces(v.nearbyPlaces));
			stmts.push(
				env.DB.prepare(
					`INSERT INTO location_visits (
						id, user_id, device_id, arrival_at, departure_at, latitude, longitude, horizontal_accuracy_m,
						country, region, city, district, street, landmark, nearby_places_json, place_label, location_timezone, updated_at
					) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
					ON CONFLICT(user_id, id) DO UPDATE SET
						device_id = excluded.device_id,
						arrival_at = excluded.arrival_at,
						departure_at = COALESCE(excluded.departure_at, location_visits.departure_at),
						latitude = excluded.latitude,
						longitude = excluded.longitude,
						horizontal_accuracy_m = excluded.horizontal_accuracy_m,
						country = COALESCE(excluded.country, location_visits.country),
						region = COALESCE(excluded.region, location_visits.region),
						city = COALESCE(excluded.city, location_visits.city),
						district = COALESCE(excluded.district, location_visits.district),
						street = COALESCE(excluded.street, location_visits.street),
						landmark = COALESCE(excluded.landmark, location_visits.landmark),
						nearby_places_json = CASE WHEN excluded.nearby_places_json != '[]' THEN excluded.nearby_places_json ELSE location_visits.nearby_places_json END,
						place_label = COALESCE(excluded.place_label, location_visits.place_label),
						location_timezone = COALESCE(excluded.location_timezone, location_visits.location_timezone),
						updated_at = excluded.updated_at`,
				).bind(
					v.id,
					user.id,
					device.id,
					v.arrivalAt,
					v.departureAt ?? null,
					roundCoord(v.latitude),
					roundCoord(v.longitude),
					roundAccuracy(v.horizontalAccuracyM),
					cleanText(v.country),
					cleanText(v.region),
					cleanText(v.city),
					cleanText(v.district),
					cleanText(v.street),
					cleanText(v.landmark),
					nearbyJson,
					cleanText(v.placeLabel),
					cleanText(v.locationTimezone),
					nowMs,
				),
			);
		}
		// 仅保留最近 7 天内最多 10 条简要停留点，避免演变为历史轨迹
		stmts.push(
			env.DB.prepare(
				"DELETE FROM location_visits WHERE user_id = ? AND arrival_at < ?",
			).bind(user.id, nowMs - VISIT_RETENTION_MS),
			env.DB.prepare(
				`DELETE FROM location_visits
				 WHERE user_id = ?
				   AND id NOT IN (
				     SELECT id FROM location_visits
				     WHERE user_id = ?
				     ORDER BY arrival_at DESC
				     LIMIT ?
				   )`,
			).bind(user.id, user.id, MAX_RECENT_VISITS),
		);
	}

	if (payload.syncRequestId) {
		const reqRow = await env.DB.prepare(
			"SELECT id, requested_categories_json, status, uploaded_count FROM sync_requests WHERE id = ? AND user_id = ?",
		)
			.bind(payload.syncRequestId, user.id)
			.first<{
				id: string;
				requested_categories_json: string;
				status: string;
				uploaded_count: number;
			}>();
		if (reqRow) {
			const reqCats = parseJsonCategories(reqRow.requested_categories_json);
			const locCount = Math.max(
				1,
				(payload.current ? 1 : 0) + payload.visits.length,
			);
			if (reqCats.length === 1 && reqCats[0] === "location") {
				stmts.push(
					env.DB.prepare(
						`UPDATE sync_requests
						 SET status = 'completed', uploaded_count = ?, completed_at = ?, updated_at = ?, note = '已刷新最新位置'
						 WHERE id = ? AND user_id = ?`,
					).bind(locCount, nowMs, nowMs, reqRow.id, user.id),
				);
			} else if (reqRow.status !== "completed") {
				stmts.push(
					env.DB.prepare(
						`UPDATE sync_requests
						 SET uploaded_count = uploaded_count + ?, updated_at = ?
						 WHERE id = ? AND user_id = ?`,
					).bind(locCount, nowMs, reqRow.id, user.id),
				);
			}
		}
	}

	await env.DB.batch(stmts);
	return Response.json({ ok: true, updatedAt: nowMs });
}

export interface LocationFreshness {
	recordedAt: number | null;
	recordedLocal: string | null;
	updatedAt: number | null;
	updatedLocal: string | null;
	ageMinutes: number | null;
	ageText: string;
	isStale: boolean;
	deviceName: string | null;
}

export interface LocationSnapshotView {
	country: string | null;
	region: string | null;
	city: string | null;
	district: string | null;
	placeLabel: string | null;
	locationTimezone: string | null;
	source: string;
	street?: string | null;
	landmark?: string | null;
	nearbyPlaces?: NearbyPlaceItem[];
	latitude?: number;
	longitude?: number;
	horizontalAccuracyM?: number | null;
}

export interface LocationVisitView {
	arrivalAt: number;
	arrivalLocal: string | null;
	departureAt: number | null;
	departureLocal: string | null;
	durationMin: number;
	isOngoing: boolean;
	country: string | null;
	region: string | null;
	city: string | null;
	district: string | null;
	placeLabel: string | null;
	locationTimezone: string | null;
	street?: string | null;
	landmark?: string | null;
	nearbyPlaces?: NearbyPlaceItem[];
	latitude?: number;
	longitude?: number;
	horizontalAccuracyM?: number | null;
}

export interface LocationContext {
	hasLocation: boolean;
	precision: LocationPrecision;
	freshness: LocationFreshness;
	current: LocationSnapshotView | null;
	recentVisits?: LocationVisitView[];
	weather?: WeatherContext | null;
	recentDailyEnvironment?: DailyEnvironmentView[];
}

/**
 * 读取用户当前位置与近期简要停留点上下文。
 * precision 默认为 "area"（fail-closed）：
 * - area：仅返回国家/省市/区县与自定义地点标签；
 * - landmark：额外返回街道、当前地标与周边 250m 内最多 5 个附近地标，绝不返回裸经纬度；
 * - exact：在 landmark 基础上再返回精确经纬度与水平精度。
 * 无论精度级别，开启天气查询时均可附带当前位置的天气/AQI 与每日环境历史，不泄露裸经纬度。
 */
export async function getLocationContext(
	db: D1Database,
	user: UserRow,
	opts: {
		precision?: LocationPrecision;
		includeVisits?: boolean;
		includeWeather?: boolean;
		env?: AppEnv;
		weatherFetcher?: typeof fetch;
		nowMs?: number;
	} = {},
): Promise<LocationContext> {
	const precision: LocationPrecision = opts.precision ?? "area";
	const includeLandmark = precision === "landmark" || precision === "exact";
	const includeExact = precision === "exact";
	const includeVisits = opts.includeVisits !== false;
	const now = opts.nowMs ?? Date.now();

	const latestRow = await db
		.prepare(
			`SELECT l.*, d.name AS device_name
			 FROM location_latest l
			 LEFT JOIN devices d ON d.id = l.device_id
			 WHERE l.user_id = ?`,
		)
		.bind(user.id)
		.first<LocationLatestRow & { device_name: string | null }>();

	const visitRows = includeVisits
		? (
				await db
					.prepare(
						`SELECT * FROM location_visits
						 WHERE user_id = ? AND arrival_at >= ?
						 ORDER BY arrival_at DESC
						 LIMIT ?`,
					)
					.bind(user.id, now - VISIT_RETENTION_MS, MAX_RECENT_VISITS)
					.all<LocationVisitRow>()
			).results
		: [];

	if (!latestRow && visitRows.length === 0) {
		return {
			hasLocation: false,
			precision,
			freshness: {
				recordedAt: null,
				recordedLocal: null,
				updatedAt: null,
				updatedLocal: null,
				ageMinutes: null,
				ageText: "尚未上报位置",
				isStale: true,
				deviceName: null,
			},
			current: null,
		};
	}

	const recordedAt = latestRow?.recorded_at ?? null;
	const updatedAt = latestRow?.updated_at ?? null;
	const ageMinutes =
		recordedAt !== null
			? Math.max(0, Math.floor((now - recordedAt) / 60_000))
			: null;

	const currentNearby =
		includeLandmark && latestRow
			? parseStoredNearbyPlaces(latestRow.nearby_places_json)
			: [];
	const current: LocationSnapshotView | null = latestRow
		? {
				country: latestRow.country,
				region: latestRow.region,
				city: latestRow.city,
				district: latestRow.district,
				placeLabel: latestRow.place_label,
				locationTimezone: latestRow.location_timezone,
				source: latestRow.source,
				...(includeLandmark
					? {
							street: latestRow.street,
							landmark: latestRow.landmark,
							...(currentNearby.length > 0
								? { nearbyPlaces: currentNearby }
								: {}),
						}
					: {}),
				...(includeExact
					? {
							latitude: latestRow.latitude,
							longitude: latestRow.longitude,
							horizontalAccuracyM: latestRow.horizontal_accuracy_m,
						}
					: {}),
			}
		: null;

	const recentVisits: LocationVisitView[] = visitRows.map((v) => {
		const visitNearby = includeLandmark
			? parseStoredNearbyPlaces(v.nearby_places_json)
			: [];
		return {
			arrivalAt: v.arrival_at,
			arrivalLocal: formatLocalIso(v.arrival_at, user.timezone),
			departureAt: v.departure_at,
			departureLocal: formatLocalIso(v.departure_at, user.timezone),
			durationMin: Math.max(
				0,
				Math.round(((v.departure_at ?? now) - v.arrival_at) / 60_000),
			),
			isOngoing: v.departure_at === null,
			country: v.country,
			region: v.region,
			city: v.city,
			district: v.district,
			placeLabel: v.place_label,
			locationTimezone: v.location_timezone,
			...(includeLandmark
				? {
						street: v.street,
						landmark: v.landmark,
						...(visitNearby.length > 0 ? { nearbyPlaces: visitNearby } : {}),
					}
				: {}),
			...(includeExact
				? {
						latitude: v.latitude,
						longitude: v.longitude,
						horizontalAccuracyM: v.horizontal_accuracy_m,
					}
				: {}),
		};
	});

	let weather: WeatherContext | null = null;
	let recentDailyEnvironment: DailyEnvironmentView[] = [];
	if (opts.includeWeather !== false && latestRow) {
		weather = await fetchWeatherForLocation({
			latitude: latestRow.latitude,
			longitude: latestRow.longitude,
			timezone: latestRow.location_timezone || user.timezone,
			env: opts.env,
			fetcher: opts.weatherFetcher,
			nowMs: now,
		});
		if (weather) {
			await upsertDailyEnvironment(
				db,
				user,
				{
					city: latestRow.city,
					district: latestRow.district,
					latitude: latestRow.latitude,
					longitude: latestRow.longitude,
				},
				weather,
				now,
			).catch(() => {});
		}
		recentDailyEnvironment = await queryRecentDailyEnvironment(
			db,
			user,
			7,
			now,
		);
	}

	return {
		hasLocation: latestRow !== null || recentVisits.length > 0,
		precision,
		freshness: {
			recordedAt,
			recordedLocal: formatLocalIso(recordedAt, user.timezone),
			updatedAt,
			updatedLocal: formatLocalIso(updatedAt, user.timezone),
			ageMinutes,
			ageText:
				recordedAt !== null
					? formatRelativeAge(recordedAt, now)
					: "尚未上报位置",
			isStale: ageMinutes === null || ageMinutes > LOCATION_STALE_MINUTES,
			deviceName: latestRow?.device_name ?? null,
		},
		current,
		...(recentVisits.length > 0 ? { recentVisits } : {}),
		...(weather ? { weather } : {}),
		...(recentDailyEnvironment.length > 0 ? { recentDailyEnvironment } : {}),
	};
}
