import { localDateInTimezone, shiftDate } from "./http.ts";
import type { AppEnv, EnvironmentDailyRow, UserRow } from "./types.ts";

export interface WeatherCurrentSnapshot {
	tempC: number | null;
	feelsLikeC: number | null;
	humidityPct: number | null;
	precipitationMm: number | null;
	pressureHpa: number | null;
	weatherCode: number | null;
	weatherText: string | null;
	isDay: boolean | null;
	elevationM: number | null;
}

export interface WeatherForecast12h {
	minTempC: number | null;
	maxTempC: number | null;
	maxPrecipitationProbPct: number | null;
	totalPrecipitationMm: number | null;
	dominantWeatherText: string | null;
}

export interface AirQualitySnapshot {
	usAqi: number | null;
	pm25: number | null;
	pm10: number | null;
	levelText: string | null;
}

export interface WeatherContext {
	fetchedAt: number;
	current: WeatherCurrentSnapshot;
	next12h: WeatherForecast12h | null;
	airQuality: AirQualitySnapshot | null;
	today: {
		tempMinC: number | null;
		tempMaxC: number | null;
		uvIndexMax: number | null;
		sunriseLocal: string | null;
		sunsetLocal: string | null;
	};
}

export interface DailyEnvironmentView {
	date: string;
	city: string | null;
	district: string | null;
	elevationM: number | null;
	weatherCode: number | null;
	weatherText: string | null;
	tempMinC: number | null;
	tempMaxC: number | null;
	feelsLikeC: number | null;
	humidityPct: number | null;
	precipitationMm: number | null;
	pressureHpa: number | null;
	uvIndexMax: number | null;
	aqi: number | null;
	pm25: number | null;
	sunriseLocal: string | null;
	sunsetLocal: string | null;
}

const WEATHER_CACHE_TTL_MS = 30 * 60_000;
const WEATHER_CACHE_MAX_ENTRIES = 128;
const WEATHER_TIMEOUT_MS = 3500;
const weatherCache = new Map<
	string,
	{ data: WeatherContext; expiresAt: number }
>();

export function clearWeatherCacheForTests(): void {
	weatherCache.clear();
}

export function wmoWeatherText(code: number | null | undefined): string | null {
	if (code === null || code === undefined || !Number.isFinite(code)) {
		return null;
	}
	const c = Math.round(code);
	if (c === 0) return "晴朗";
	if (c === 1) return "大部晴朗";
	if (c === 2) return "多云";
	if (c === 3) return "阴天";
	if (c === 45 || c === 48) return "有雾";
	if (c === 51 || c === 53 || c === 55) return "毛毛雨";
	if (c === 56 || c === 57) return "冻毛毛雨";
	if (c === 61) return "小雨";
	if (c === 63) return "中雨";
	if (c === 65) return "大雨";
	if (c === 66 || c === 67) return "冻雨";
	if (c === 71 || c === 73 || c === 75 || c === 77) return "降雪";
	if (c === 80 || c === 81 || c === 82) return "阵雨";
	if (c === 85 || c === 86) return "阵雪";
	if (c === 95) return "雷阵雨";
	if (c === 96 || c === 99) return "强雷雨伴冰雹";
	return "多变天气";
}

export function aqiLevelText(aqi: number | null | undefined): string | null {
	if (aqi === null || aqi === undefined || !Number.isFinite(aqi)) return null;
	if (aqi <= 50) return "优";
	if (aqi <= 100) return "良";
	if (aqi <= 150) return "轻度污染";
	if (aqi <= 200) return "中度污染";
	if (aqi <= 300) return "重度污染";
	return "严重污染";
}

function numOrNull(v: unknown, digits = 1): number | null {
	if (typeof v !== "number" || !Number.isFinite(v)) return null;
	const p = 10 ** digits;
	return Math.round(v * p) / p;
}

function cacheKeyOf(lat: number, lon: number, timezone: string): string {
	return `${lat.toFixed(2)}::${lon.toFixed(2)}::${timezone}`;
}

export async function fetchWeatherForLocation(opts: {
	latitude: number;
	longitude: number;
	timezone: string;
	env?: AppEnv;
	fetcher?: typeof fetch;
	nowMs?: number;
}): Promise<WeatherContext | null> {
	if (opts.env?.DISABLE_EXTERNAL_WEATHER === "true" && !opts.fetcher) {
		return null;
	}
	const now = opts.nowMs ?? Date.now();
	const key = cacheKeyOf(opts.latitude, opts.longitude, opts.timezone);
	const cached = weatherCache.get(key);
	if (cached && cached.expiresAt > now) {
		return cached.data;
	}

	const doFetch = opts.fetcher ?? ((input, init) => fetch(input, init));
	const lat = opts.latitude.toFixed(4);
	const lon = opts.longitude.toFixed(4);
	const tzParam = encodeURIComponent(opts.timezone || "auto");

	const forecastUrl =
		`https://api.open-meteo.com/v1/forecast?latitude=${lat}&longitude=${lon}` +
		`&current=temperature_2m,apparent_temperature,relative_humidity_2m,precipitation,surface_pressure,weather_code,is_day` +
		`&hourly=temperature_2m,precipitation_probability,precipitation,weather_code` +
		`&daily=temperature_2m_min,temperature_2m_max,uv_index_max,sunrise,sunset` +
		`&forecast_days=2&timezone=${tzParam}`;

	const aqiUrl =
		`https://air-quality-api.open-meteo.com/v1/air-quality?latitude=${lat}&longitude=${lon}` +
		`&current=us_aqi,pm2_5,pm10&timezone=${tzParam}`;

	const signal = AbortSignal.timeout(WEATHER_TIMEOUT_MS);

	const [forecastRes, aqiRes] = await Promise.allSettled([
		doFetch(forecastUrl, { signal }),
		doFetch(aqiUrl, { signal }),
	]);

	if (forecastRes.status !== "fulfilled" || !forecastRes.value.ok) {
		return null;
	}

	let forecastJson: Record<string, unknown>;
	try {
		forecastJson = (await forecastRes.value.json()) as Record<string, unknown>;
	} catch {
		return null;
	}

	let aqiJson: Record<string, unknown> | null = null;
	if (aqiRes.status === "fulfilled" && aqiRes.value.ok) {
		try {
			aqiJson = (await aqiRes.value.json()) as Record<string, unknown>;
		} catch {
			aqiJson = null;
		}
	}

	const cur = (forecastJson.current ?? {}) as Record<string, unknown>;
	const daily = (forecastJson.daily ?? {}) as Record<string, unknown[]>;
	const hourly = (forecastJson.hourly ?? {}) as Record<string, unknown[]>;
	const aqiCur = (aqiJson?.current ?? null) as Record<string, unknown> | null;

	const weatherCode = numOrNull(cur.weather_code, 0);
	const current: WeatherCurrentSnapshot = {
		tempC: numOrNull(cur.temperature_2m, 1),
		feelsLikeC: numOrNull(cur.apparent_temperature, 1),
		humidityPct: numOrNull(cur.relative_humidity_2m, 0),
		precipitationMm: numOrNull(cur.precipitation, 1),
		pressureHpa: numOrNull(cur.surface_pressure, 1),
		weatherCode,
		weatherText: wmoWeatherText(weatherCode),
		isDay: typeof cur.is_day === "number" ? cur.is_day === 1 : null,
		elevationM: numOrNull(forecastJson.elevation, 0),
	};

	const today = {
		tempMinC: numOrNull(daily.temperature_2m_min?.[0], 1),
		tempMaxC: numOrNull(daily.temperature_2m_max?.[0], 1),
		uvIndexMax: numOrNull(daily.uv_index_max?.[0], 1),
		sunriseLocal:
			typeof daily.sunrise?.[0] === "string" ? daily.sunrise[0] : null,
		sunsetLocal: typeof daily.sunset?.[0] === "string" ? daily.sunset[0] : null,
	};

	// 计算未来 12 小时预报摘要
	let next12h: WeatherForecast12h | null = null;
	const hourlyTimes = Array.isArray(hourly.time) ? hourly.time : [];
	if (hourlyTimes.length > 0) {
		const curTimeStr = typeof cur.time === "string" ? cur.time : "";
		let startIdx = 0;
		if (curTimeStr) {
			const idx = hourlyTimes.findIndex(
				(t) => typeof t === "string" && t >= curTimeStr,
			);
			if (idx >= 0) startIdx = idx;
		}
		const endIdx = Math.min(hourlyTimes.length, startIdx + 12);
		const temps: number[] = [];
		const probs: number[] = [];
		let rainSum = 0;
		let worstCode: number | null = null;
		for (let i = startIdx; i < endIdx; i++) {
			const t = hourly.temperature_2m?.[i];
			if (typeof t === "number" && Number.isFinite(t)) temps.push(t);
			const p = hourly.precipitation_probability?.[i];
			if (typeof p === "number" && Number.isFinite(p)) probs.push(p);
			const r = hourly.precipitation?.[i];
			if (typeof r === "number" && Number.isFinite(r)) rainSum += r;
			const wc = hourly.weather_code?.[i];
			if (typeof wc === "number" && Number.isFinite(wc)) {
				if (worstCode === null || wc > worstCode) worstCode = wc;
			}
		}
		next12h = {
			minTempC: temps.length ? numOrNull(Math.min(...temps), 1) : null,
			maxTempC: temps.length ? numOrNull(Math.max(...temps), 1) : null,
			maxPrecipitationProbPct: probs.length
				? numOrNull(Math.max(...probs), 0)
				: null,
			totalPrecipitationMm: numOrNull(rainSum, 1),
			dominantWeatherText: wmoWeatherText(worstCode),
		};
	}

	const usAqi = numOrNull(aqiCur?.us_aqi, 0);
	const airQuality: AirQualitySnapshot | null = aqiCur
		? {
				usAqi,
				pm25: numOrNull(aqiCur.pm2_5, 1),
				pm10: numOrNull(aqiCur.pm10, 1),
				levelText: aqiLevelText(usAqi),
			}
		: null;

	const result: WeatherContext = {
		fetchedAt: now,
		current,
		next12h,
		airQuality,
		today,
	};
	if (weatherCache.size >= WEATHER_CACHE_MAX_ENTRIES) {
		for (const [k, v] of weatherCache) {
			if (v.expiresAt <= now) weatherCache.delete(k);
		}
		if (weatherCache.size >= WEATHER_CACHE_MAX_ENTRIES) {
			const oldest = weatherCache.keys().next().value;
			if (oldest !== undefined) weatherCache.delete(oldest);
		}
	}
	weatherCache.set(key, {
		data: result,
		expiresAt: now + WEATHER_CACHE_TTL_MS,
	});
	return result;
}

export async function upsertDailyEnvironment(
	db: D1Database,
	user: UserRow,
	loc: {
		city: string | null;
		district: string | null;
		latitude: number;
		longitude: number;
	},
	weather: WeatherContext,
	nowMs = Date.now(),
): Promise<void> {
	const today = localDateInTimezone(nowMs, user.timezone);
	await db
		.prepare(
			`INSERT INTO environment_daily (
				user_id, date, city, district, latitude, longitude, elevation_m,
				weather_code, weather_text, temp_min_c, temp_max_c, feels_like_c,
				humidity_pct, precipitation_mm, pressure_hpa, uv_index_max,
				aqi, pm25, sunrise_local, sunset_local, updated_at
			) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
			ON CONFLICT(user_id, date) DO UPDATE SET
				city = COALESCE(excluded.city, environment_daily.city),
				district = COALESCE(excluded.district, environment_daily.district),
				latitude = excluded.latitude,
				longitude = excluded.longitude,
				elevation_m = COALESCE(excluded.elevation_m, environment_daily.elevation_m),
				weather_code = COALESCE(excluded.weather_code, environment_daily.weather_code),
				weather_text = COALESCE(excluded.weather_text, environment_daily.weather_text),
				temp_min_c = COALESCE(excluded.temp_min_c, environment_daily.temp_min_c),
				temp_max_c = COALESCE(excluded.temp_max_c, environment_daily.temp_max_c),
				feels_like_c = COALESCE(excluded.feels_like_c, environment_daily.feels_like_c),
				humidity_pct = COALESCE(excluded.humidity_pct, environment_daily.humidity_pct),
				precipitation_mm = COALESCE(excluded.precipitation_mm, environment_daily.precipitation_mm),
				pressure_hpa = COALESCE(excluded.pressure_hpa, environment_daily.pressure_hpa),
				uv_index_max = COALESCE(excluded.uv_index_max, environment_daily.uv_index_max),
				aqi = COALESCE(excluded.aqi, environment_daily.aqi),
				pm25 = COALESCE(excluded.pm25, environment_daily.pm25),
				sunrise_local = COALESCE(excluded.sunrise_local, environment_daily.sunrise_local),
				sunset_local = COALESCE(excluded.sunset_local, environment_daily.sunset_local),
				updated_at = excluded.updated_at`,
		)
		.bind(
			user.id,
			today,
			loc.city,
			loc.district,
			loc.latitude,
			loc.longitude,
			weather.current.elevationM,
			weather.current.weatherCode,
			weather.current.weatherText,
			weather.today.tempMinC,
			weather.today.tempMaxC,
			weather.current.feelsLikeC,
			weather.current.humidityPct,
			weather.current.precipitationMm,
			weather.current.pressureHpa,
			weather.today.uvIndexMax,
			weather.airQuality?.usAqi ?? null,
			weather.airQuality?.pm25 ?? null,
			weather.today.sunriseLocal,
			weather.today.sunsetLocal,
			nowMs,
		)
		.run();
}

export async function queryRecentDailyEnvironment(
	db: D1Database,
	user: UserRow,
	days = 7,
	nowMs = Date.now(),
): Promise<DailyEnvironmentView[]> {
	const end = localDateInTimezone(nowMs, user.timezone);
	const clamped = Math.min(90, Math.max(1, days));
	const start = shiftDate(end, -(clamped - 1));
	const { results } = await db
		.prepare(
			`SELECT * FROM environment_daily
			 WHERE user_id = ? AND date BETWEEN ? AND ?
			 ORDER BY date DESC`,
		)
		.bind(user.id, start, end)
		.all<EnvironmentDailyRow>();

	return results.map((r) => ({
		date: r.date,
		city: r.city,
		district: r.district,
		elevationM: r.elevation_m,
		weatherCode: r.weather_code,
		weatherText: r.weather_text,
		tempMinC: r.temp_min_c,
		tempMaxC: r.temp_max_c,
		feelsLikeC: r.feels_like_c,
		humidityPct: r.humidity_pct,
		precipitationMm: r.precipitation_mm,
		pressureHpa: r.pressure_hpa,
		uvIndexMax: r.uv_index_max,
		aqi: r.aqi,
		pm25: r.pm25,
		sunriseLocal: r.sunrise_local,
		sunsetLocal: r.sunset_local,
	}));
}
