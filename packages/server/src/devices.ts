import { renderSVG } from "uqr";
import {
	clearRateLimit,
	isRateLimited,
	recordRateLimitFailure,
	requireSession,
} from "./auth.ts";
import {
	newPairingCode,
	normalizePairingCode,
	randomToken,
	sha256Hex,
} from "./crypto.ts";
import {
	clientIp,
	formatLocalIso,
	formatRelativeAge,
	isSameOrigin,
	jsonError,
	localDateInTimezone,
	notFound,
	readJson,
	timezoneOffsetMinutes,
} from "./http.ts";
import {
	CATEGORIES,
	parseJsonCategories,
	parseWearableSources,
	sanitizeCategories,
	sanitizeWearableSources,
} from "./taxonomy.ts";
import type { AppEnv, DeviceRow, SyncRequestRow, UserRow } from "./types.ts";

const PAIRING_TTL_MS = 10 * 60_000;

export async function authenticateDevice(
	request: Request,
	db: D1Database,
): Promise<{ device: DeviceRow; user: UserRow } | Response> {
	const header = request.headers.get("Authorization") ?? "";
	const rawToken = header.startsWith("Bearer ") ? header.slice(7).trim() : "";
	if (!rawToken) {
		return jsonError("缺少设备凭证，请重新配对设备", 401);
	}
	const tokenHash = await sha256Hex(rawToken);
	const device = await db
		.prepare(
			"SELECT * FROM devices WHERE token_hash = ? AND revoked_at IS NULL",
		)
		.bind(tokenHash)
		.first<DeviceRow>();
	if (!device) {
		return jsonError("设备凭证已失效，请在手机端重新配对", 401);
	}
	const user = await db
		.prepare("SELECT * FROM users WHERE id = ? AND disabled = 0")
		.bind(device.user_id)
		.first<UserRow>();
	if (!user) {
		return jsonError("所属账号已被禁用或删除", 403);
	}
	return { device, user };
}

const BATTERY_STATES = new Set(["unplugged", "charging", "full", "unknown"]);
const AUDIO_ROUTES = new Set([
	"speaker",
	"headphones",
	"bluetooth_audio",
	"car_audio",
	"other",
]);

export function buildDeviceRuntimeSummary(
	d: DeviceRow,
	userTimezone: string,
	opts: { includeTimezoneName: boolean; nowMs?: number },
) {
	const now = opts.nowMs ?? Date.now();
	const hasAny =
		d.device_timezone != null ||
		d.battery_level != null ||
		d.battery_state != null ||
		d.low_power_mode != null ||
		d.audio_route != null;
	if (!hasAny) return null;

	const userOffset = timezoneOffsetMinutes(userTimezone, now);
	const devOffset = timezoneOffsetMinutes(d.device_timezone, now);
	const utcOffsetDeltaHours =
		userOffset !== null && devOffset !== null
			? Math.round(((devOffset - userOffset) / 60) * 2) / 2
			: null;

	return {
		...(opts.includeTimezoneName && d.device_timezone
			? { deviceTimezone: d.device_timezone }
			: {}),
		utcOffsetDeltaHours,
		isTravelingAcrossTimezones:
			utcOffsetDeltaHours !== null ? Math.abs(utcOffsetDeltaHours) >= 1 : null,
		batteryLevel: d.battery_level ?? null,
		batteryState: d.battery_state ?? null,
		lowPowerMode:
			d.low_power_mode !== null && d.low_power_mode !== undefined
				? d.low_power_mode === 1
				: null,
		audioRoute: d.audio_route ?? null,
		updatedAt: d.runtime_updated_at ?? null,
		updatedLocal: formatLocalIso(d.runtime_updated_at, userTimezone),
	};
}

function serializeDevice(
	d: DeviceRow,
	nowMs = Date.now(),
	timezone = "Asia/Shanghai",
) {
	const today = localDateInTimezone(nowMs, timezone);
	return {
		id: d.id,
		name: d.name,
		deviceModel: d.device_model,
		systemVersion: d.system_version,
		appVersion: d.app_version,
		apnsEnv: d.apns_env,
		pushCapable: d.push_capable === 1,
		notificationAuth: d.notification_auth,
		enabledCategories: parseJsonCategories(d.enabled_categories_json),
		backfillProgress: d.backfill_progress,
		backfillDone: d.backfill_done === 1,
		todayUploadedCount: d.today_date === today ? d.today_uploaded_count : 0,
		lastSyncAt: d.last_sync_at,
		lastSyncText: formatRelativeAge(d.last_sync_at, nowMs),
		lastSeenAt: d.last_seen_at,
		runtime: buildDeviceRuntimeSummary(d, timezone, {
			includeTimezoneName: true,
			nowMs,
		}),
		wearableSources: parseWearableSources(d.wearable_sources_json),
		createdAt: d.created_at,
	};
}

export async function handleDevicesRoute(
	request: Request,
	env: AppEnv,
	parts: string[],
): Promise<Response> {
	const [sub, subId] = parts;

	// 设备端 Bearer 接口：更新设备元数据/APNs 令牌或断开配对
	if (sub === "current") {
		if (subId === "disconnect" && request.method === "POST") {
			const auth = await authenticateDevice(request, env.DB);
			if (auth instanceof Response) return auth;
			await env.DB.prepare(
				"UPDATE devices SET revoked_at = ?, apns_token = NULL, push_capable = 0 WHERE id = ?",
			)
				.bind(Date.now(), auth.device.id)
				.run();
			return Response.json({ ok: true });
		}
		if (!subId && request.method === "PATCH") {
			const auth = await authenticateDevice(request, env.DB);
			if (auth instanceof Response) return auth;
			const body = await readJson(request);
			const now = Date.now();

			const name =
				typeof body.name === "string" && body.name.trim()
					? body.name.trim().slice(0, 64)
					: auth.device.name;
			const deviceModel =
				typeof body.deviceModel === "string"
					? body.deviceModel.trim().slice(0, 64)
					: auth.device.device_model;
			const systemVersion =
				typeof body.systemVersion === "string"
					? body.systemVersion.trim().slice(0, 32)
					: auth.device.system_version;
			const appVersion =
				typeof body.appVersion === "string"
					? body.appVersion.trim().slice(0, 32)
					: auth.device.app_version;
			const apnsToken =
				body.apnsToken === null
					? null
					: typeof body.apnsToken === "string" &&
							/^[a-fA-F0-9]{32,256}$/.test(body.apnsToken.trim())
						? body.apnsToken.trim().toLowerCase()
						: auth.device.apns_token;
			const apnsEnv =
				body.apnsEnv === "sandbox" || body.apnsEnv === "production"
					? body.apnsEnv
					: auth.device.apns_env;
			const notificationAuth =
				body.notificationAuth === "granted" ||
				body.notificationAuth === "denied" ||
				body.notificationAuth === "notDetermined"
					? body.notificationAuth
					: auth.device.notification_auth;
			const enabledCategoriesJson =
				body.enabledCategories !== undefined
					? JSON.stringify(sanitizeCategories(body.enabledCategories))
					: auth.device.enabled_categories_json;
			const backfillProgress =
				typeof body.backfillProgress === "number" &&
				body.backfillProgress >= 0 &&
				body.backfillProgress <= 100
					? Math.round(body.backfillProgress)
					: auth.device.backfill_progress;
			const backfillDone =
				typeof body.backfillDone === "boolean"
					? body.backfillDone
						? 1
						: 0
					: auth.device.backfill_done;
			const pushCapable = apnsToken ? 1 : 0;

			const clearRuntime = body.clearRuntime === true;
			const hasRuntimeUpdate =
				clearRuntime ||
				body.deviceTimezone !== undefined ||
				body.batteryLevel !== undefined ||
				body.batteryState !== undefined ||
				body.lowPowerMode !== undefined ||
				body.audioRoute !== undefined;

			const deviceTimezone = clearRuntime
				? null
				: body.deviceTimezone === null
					? null
					: typeof body.deviceTimezone === "string" &&
							body.deviceTimezone.trim()
						? body.deviceTimezone.trim().slice(0, 64)
						: (auth.device.device_timezone ?? null);
			const batteryLevel = clearRuntime
				? null
				: body.batteryLevel === null
					? null
					: typeof body.batteryLevel === "number" &&
							Number.isFinite(body.batteryLevel) &&
							body.batteryLevel >= 0 &&
							body.batteryLevel <= 100
						? Math.round(body.batteryLevel)
						: (auth.device.battery_level ?? null);
			const batteryState = clearRuntime
				? null
				: body.batteryState === null
					? null
					: typeof body.batteryState === "string" &&
							BATTERY_STATES.has(body.batteryState)
						? body.batteryState
						: (auth.device.battery_state ?? null);
			const lowPowerMode = clearRuntime
				? null
				: body.lowPowerMode === null
					? null
					: typeof body.lowPowerMode === "boolean"
						? body.lowPowerMode
							? 1
							: 0
						: (auth.device.low_power_mode ?? null);
			const audioRoute = clearRuntime
				? null
				: body.audioRoute === null
					? null
					: typeof body.audioRoute === "string" &&
							AUDIO_ROUTES.has(body.audioRoute)
						? body.audioRoute
						: (auth.device.audio_route ?? null);
			const runtimeUpdatedAt = clearRuntime
				? null
				: hasRuntimeUpdate
					? now
					: (auth.device.runtime_updated_at ?? null);
			const wearableSourcesJson =
				body.wearableSources !== undefined
					? JSON.stringify(sanitizeWearableSources(body.wearableSources))
					: (auth.device.wearable_sources_json ?? "[]");

			await env.DB.prepare(
				`UPDATE devices
				 SET name = ?, device_model = ?, system_version = ?, app_version = ?,
				     apns_token = ?, apns_env = ?, push_capable = ?, notification_auth = ?,
				     enabled_categories_json = ?, backfill_progress = ?, backfill_done = ?,
				     device_timezone = ?, battery_level = ?, battery_state = ?,
				     low_power_mode = ?, audio_route = ?, runtime_updated_at = ?,
				     wearable_sources_json = ?, last_seen_at = ?
				 WHERE id = ?`,
			)
				.bind(
					name,
					deviceModel,
					systemVersion,
					appVersion,
					apnsToken,
					apnsEnv,
					pushCapable,
					notificationAuth,
					enabledCategoriesJson,
					backfillProgress,
					backfillDone,
					deviceTimezone,
					batteryLevel,
					batteryState,
					lowPowerMode,
					audioRoute,
					runtimeUpdatedAt,
					wearableSourcesJson,
					now,
					auth.device.id,
				)
				.run();

			const updated = await env.DB.prepare("SELECT * FROM devices WHERE id = ?")
				.bind(auth.device.id)
				.first<DeviceRow>();
			return Response.json({
				ok: true,
				device: updated
					? serializeDevice(updated, now, auth.user.timezone)
					: serializeDevice(auth.device, now, auth.user.timezone),
			});
		}
		return notFound();
	}

	// 以下为浏览器会话接口
	const session = await requireSession(request, env.DB);
	if (session instanceof Response) return session;
	const userId = session.user.id;

	if (!sub && request.method === "GET") {
		const now = Date.now();
		const [devicesRes, reqRes] = await Promise.all([
			env.DB.prepare(
				`SELECT * FROM devices
				 WHERE user_id = ? AND revoked_at IS NULL
				 ORDER BY COALESCE(last_sync_at, 0) DESC, created_at DESC`,
			)
				.bind(userId)
				.all<DeviceRow>(),
			env.DB.prepare(
				`SELECT * FROM sync_requests
				 WHERE user_id = ?
				 ORDER BY created_at DESC
				 LIMIT 15`,
			)
				.bind(userId)
				.all<SyncRequestRow>(),
		]);

		return Response.json({
			devices: devicesRes.results.map((d) =>
				serializeDevice(d, now, session.user.timezone),
			),
			recentSyncRequests: reqRes.results.map((r) => ({
				id: r.id,
				initiator: r.initiator_label,
				status: r.status,
				deliveryMode: r.delivery_mode,
				uploadedCount: r.uploaded_count,
				note: r.note,
				alertPayload: r.alert_payload_json
					? JSON.parse(r.alert_payload_json)
					: null,
				createdAt: r.created_at,
				completedAt: r.completed_at,
			})),
			notificationSettings: {
				timezone: session.user.timezone,
				dndEnabled: session.user.dnd_enabled === 1,
				dndStart: session.user.dnd_start,
				dndEnd: session.user.dnd_end,
				notifyCooldownMin: session.user.notify_cooldown_min,
			},
		});
	}

	if (sub === "pairings" && subId && request.method === "GET") {
		const row = await env.DB.prepare(
			`SELECT p.id, p.paired_device_id, p.expires_at, d.name AS device_name
			 FROM pairing_codes p
			 LEFT JOIN devices d ON d.id = p.paired_device_id
			 WHERE p.id = ? AND p.user_id = ?`,
		)
			.bind(subId, userId)
			.first<{
				id: string;
				paired_device_id: string | null;
				expires_at: number;
				device_name: string | null;
			}>();
		if (!row) return jsonError("配对记录不存在", 404);
		return Response.json({
			pairingId: row.id,
			paired: row.paired_device_id !== null,
			deviceId: row.paired_device_id,
			deviceName: row.device_name,
			expired: row.expires_at <= Date.now(),
			expiresAt: row.expires_at,
		});
	}

	if (!isSameOrigin(request)) {
		return jsonError("非法跨站请求", 403);
	}

	if (sub === "pairings" && !subId && request.method === "POST") {
		const code = newPairingCode();
		const normalized = normalizePairingCode(code);
		const codeHash = await sha256Hex(`pair:${normalized}`);
		const pairingId = crypto.randomUUID();
		const now = Date.now();
		const expiresAt = now + PAIRING_TTL_MS;

		await env.DB.batch([
			env.DB.prepare(
				"DELETE FROM pairing_codes WHERE user_id = ? AND expires_at <= ? AND paired_device_id IS NULL",
			).bind(userId, now),
			env.DB.prepare(
				"INSERT INTO pairing_codes (id, code_hash, user_id, paired_device_id, expires_at, created_at) VALUES (?, ?, ?, NULL, ?, ?)",
			).bind(pairingId, codeHash, userId, expiresAt, now),
		]);

		const origin = new URL(request.url).origin;
		const pairUri = `healthlens://pair?server=${encodeURIComponent(origin)}&code=${encodeURIComponent(code)}`;
		const qrSvg = renderSVG(pairUri, {
			ecc: "M",
			border: 2,
			pixelSize: 6,
			blackColor: "#18181b",
			whiteColor: "#ffffff",
		});

		return Response.json({
			pairingId,
			code,
			pairUri,
			qrSvg,
			expiresAt,
		});
	}

	if (sub && !subId && request.method === "DELETE") {
		const existing = await env.DB.prepare(
			"SELECT id FROM devices WHERE id = ? AND user_id = ? AND revoked_at IS NULL",
		)
			.bind(sub, userId)
			.first<{ id: string }>();
		if (!existing) return jsonError("设备不存在", 404);
		await env.DB.prepare(
			"UPDATE devices SET revoked_at = ?, apns_token = NULL, push_capable = 0 WHERE id = ?",
		)
			.bind(Date.now(), existing.id)
			.run();
		return Response.json({ ok: true });
	}

	return notFound();
}

/** 公开接口：iOS 扫码或输入 8 位配对码后换取独立设备 Bearer 凭证。 */
export async function handlePairExchange(
	request: Request,
	env: AppEnv,
): Promise<Response> {
	if (request.method !== "POST") {
		return jsonError("不支持的请求方式", 405);
	}
	const rateKey = `pair:${clientIp(request)}`;
	if (await isRateLimited(env.DB, rateKey)) {
		return jsonError("配对尝试次数过多，请 5 分钟后再试", 429);
	}

	const body = await readJson(request);
	const normalized = normalizePairingCode(body.code);
	if (normalized.length !== 8) {
		await recordRateLimitFailure(env.DB, rateKey);
		return jsonError("请输入有效的 8 位配对码", 400);
	}

	const codeHash = await sha256Hex(`pair:${normalized}`);
	const now = Date.now();
	const pairing = await env.DB.prepare(
		"SELECT id, user_id, paired_device_id, expires_at FROM pairing_codes WHERE code_hash = ?",
	)
		.bind(codeHash)
		.first<{
			id: string;
			user_id: string;
			paired_device_id: string | null;
			expires_at: number;
		}>();

	if (
		!pairing ||
		pairing.paired_device_id !== null ||
		pairing.expires_at <= now
	) {
		await recordRateLimitFailure(env.DB, rateKey);
		return jsonError("配对码无效或已过期，请在网页控制台重新生成", 401);
	}

	const user = await env.DB.prepare(
		"SELECT id, username, disabled FROM users WHERE id = ?",
	)
		.bind(pairing.user_id)
		.first<{ id: string; username: string; disabled: number }>();
	if (!user || user.disabled === 1) {
		return jsonError("所属账号不可用，请联系管理员", 403);
	}

	await clearRateLimit(env.DB, rateKey);

	const deviceId = crypto.randomUUID();
	const deviceToken = randomToken("hl_dev_", 32);
	const tokenHash = await sha256Hex(deviceToken);
	const deviceName =
		typeof body.deviceName === "string" && body.deviceName.trim()
			? body.deviceName.trim().slice(0, 64)
			: "iPhone";
	const deviceModel =
		typeof body.deviceModel === "string"
			? body.deviceModel.trim().slice(0, 64)
			: "";
	const systemVersion =
		typeof body.systemVersion === "string"
			? body.systemVersion.trim().slice(0, 32)
			: "";
	const appVersion =
		typeof body.appVersion === "string"
			? body.appVersion.trim().slice(0, 32)
			: "0.1.0";
	const defaultEnabled = CATEGORIES.filter((c) => c.defaultEnabled).map(
		(c) => c.id,
	);

	// 原子更新：确保同一配对码只会被消费一次
	const claimResult = await env.DB.prepare(
		"UPDATE pairing_codes SET paired_device_id = ? WHERE id = ? AND paired_device_id IS NULL AND expires_at > ?",
	)
		.bind(deviceId, pairing.id, now)
		.run();
	if ((claimResult.meta?.changes ?? 0) !== 1) {
		return jsonError("配对码已被使用，请重新生成", 409);
	}

	await env.DB.prepare(
		`INSERT INTO devices (
			id, user_id, name, device_model, system_version, app_version, token_hash,
			enabled_categories_json, last_seen_at, created_at
		) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?)`,
	)
		.bind(
			deviceId,
			user.id,
			deviceName,
			deviceModel,
			systemVersion,
			appVersion,
			tokenHash,
			JSON.stringify(defaultEnabled),
			now,
			now,
		)
		.run();

	return Response.json({
		deviceId,
		deviceToken,
		username: user.username,
		serverOrigin: new URL(request.url).origin,
	});
}
