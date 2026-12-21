import {
	hashPassword,
	passwordProblem,
	randomToken,
	sha256Hex,
	verifyDummy,
	verifyPassword,
} from "./crypto.ts";
import {
	clearSessionCookie,
	clientIp,
	cookieOf,
	isSameOrigin,
	jsonError,
	readJson,
	sessionCookie,
	sessionCookieName,
} from "./http.ts";
import { revokeAllUserOAuthGrants } from "./oauth.ts";
import type { AppEnv, UserRow } from "./types.ts";

const SESSION_TTL_SEC = 30 * 24 * 60 * 60;
const RATE_WINDOW_MS = 10 * 60_000;
const RATE_MAX_FAILURES = 8;
const RATE_BLOCK_MS = 5 * 60_000;

export function normalizeUsername(input: unknown): string {
	return typeof input === "string" ? input.trim().toLowerCase() : "";
}

export function usernameProblem(username: string): string | undefined {
	if (!/^[a-z0-9][a-z0-9_-]{1,31}$/.test(username)) {
		return "用户名需为 2–32 位字母、数字、下划线或短横线，且以字母或数字开头";
	}
	return undefined;
}

export function normalizeEmail(input: unknown): string | null {
	if (input === null || input === undefined) return null;
	if (typeof input !== "string") return "";
	const trimmed = input.trim().toLowerCase();
	if (!trimmed) return null;
	if (trimmed.length > 254 || !/^[^\s@]+@[^\s@]+\.[^\s@]+$/.test(trimmed)) {
		return "";
	}
	return trimmed;
}

export async function isRateLimited(
	db: D1Database,
	key: string,
	nowMs = Date.now(),
): Promise<boolean> {
	const row = await db
		.prepare(
			"SELECT failures, window_start, blocked_until FROM rate_limits WHERE key = ?",
		)
		.bind(key)
		.first<{ failures: number; window_start: number; blocked_until: number }>();
	if (!row) return false;
	return row.blocked_until > nowMs;
}

export async function recordRateLimitFailure(
	db: D1Database,
	key: string,
	nowMs = Date.now(),
): Promise<void> {
	const row = await db
		.prepare("SELECT failures, window_start FROM rate_limits WHERE key = ?")
		.bind(key)
		.first<{ failures: number; window_start: number }>();
	const withinWindow = row && nowMs - row.window_start < RATE_WINDOW_MS;
	const nextFailures = withinWindow ? row.failures + 1 : 1;
	const windowStart = withinWindow ? row.window_start : nowMs;
	const blockedUntil =
		nextFailures >= RATE_MAX_FAILURES ? nowMs + RATE_BLOCK_MS : 0;
	await db
		.prepare(
			`INSERT INTO rate_limits (key, failures, window_start, blocked_until)
			 VALUES (?, ?, ?, ?)
			 ON CONFLICT(key) DO UPDATE SET
			   failures = excluded.failures,
			   window_start = excluded.window_start,
			   blocked_until = excluded.blocked_until`,
		)
		.bind(key, nextFailures, windowStart, blockedUntil)
		.run();
}

export async function clearRateLimit(
	db: D1Database,
	key: string,
): Promise<void> {
	await db.prepare("DELETE FROM rate_limits WHERE key = ?").bind(key).run();
}

export interface SessionInfo {
	user: UserRow;
	tokenHash: string;
}

export async function currentSession(
	request: Request,
	db: D1Database,
): Promise<SessionInfo | null> {
	const url = new URL(request.url);
	const token = cookieOf(request, sessionCookieName(url));
	if (!token) return null;
	const tokenHash = await sha256Hex(token);
	const now = Date.now();
	const row = await db
		.prepare(
			`SELECT u.*
			 FROM user_sessions s
			 JOIN users u ON u.id = s.user_id
			 WHERE s.token_hash = ? AND s.expires_at > ? AND u.disabled = 0`,
		)
		.bind(tokenHash, now)
		.first<UserRow>();
	if (!row) return null;
	return { user: row, tokenHash };
}

export function serializeUser(user: UserRow) {
	return {
		id: user.id,
		username: user.username,
		email: user.email,
		mustChangePassword: user.must_change_password === 1,
		disabled: user.disabled === 1,
		timezone: user.timezone,
		dndEnabled: user.dnd_enabled === 1,
		dndStart: user.dnd_start,
		dndEnd: user.dnd_end,
		notifyCooldownMin: user.notify_cooldown_min,
		createdAt: user.created_at,
	};
}

export async function requireSession(
	request: Request,
	db: D1Database,
	options: { allowPendingPassword?: boolean } = {},
): Promise<SessionInfo | Response> {
	const session = await currentSession(request, db);
	if (!session) {
		return jsonError("登录已过期，请重新登录", 401);
	}
	if (
		!options.allowPendingPassword &&
		session.user.must_change_password === 1
	) {
		return jsonError("首次登录请先修改初始密码", 403);
	}
	return session;
}

export async function handleAuthRoute(
	request: Request,
	env: AppEnv,
	action: string | undefined,
): Promise<Response> {
	const url = new URL(request.url);

	if (action === "me" && request.method === "GET") {
		const session = await currentSession(request, env.DB);
		if (!session) {
			return Response.json({ authenticated: false, user: null });
		}
		return Response.json({
			authenticated: true,
			user: serializeUser(session.user),
		});
	}

	if (request.method !== "POST") {
		return jsonError("不支持的请求方式", 405);
	}
	if (!isSameOrigin(request)) {
		return jsonError("非法跨站请求", 403);
	}

	if (action === "login") {
		const key = `login:${clientIp(request)}`;
		if (await isRateLimited(env.DB, key)) {
			return jsonError("登录尝试次数过多，请 5 分钟后再试", 429);
		}
		const body = await readJson(request);
		const identifier =
			typeof body.identifier === "string"
				? body.identifier.trim().toLowerCase()
				: "";
		const password = typeof body.password === "string" ? body.password : "";
		if (!identifier || !password) {
			return jsonError("请输入用户名和密码", 400);
		}
		const user = await env.DB.prepare(
			"SELECT * FROM users WHERE username = ? OR email = ? LIMIT 1",
		)
			.bind(identifier, identifier)
			.first<UserRow>();
		if (!user) {
			await verifyDummy(password);
			await recordRateLimitFailure(env.DB, key);
			return jsonError("用户名或密码不正确", 401);
		}
		const ok = await verifyPassword(password, user.password_hash);
		if (!ok) {
			await recordRateLimitFailure(env.DB, key);
			return jsonError("用户名或密码不正确", 401);
		}
		if (user.disabled === 1) {
			return jsonError("该账号已被管理员禁用", 403);
		}
		await clearRateLimit(env.DB, key);
		const rawToken = randomToken("hls_", 32);
		const tokenHash = await sha256Hex(rawToken);
		const now = Date.now();
		await env.DB.prepare(
			"INSERT INTO user_sessions (token_hash, user_id, expires_at, created_at) VALUES (?, ?, ?, ?)",
		)
			.bind(tokenHash, user.id, now + SESSION_TTL_SEC * 1000, now)
			.run();
		return Response.json(
			{ user: serializeUser(user) },
			{
				headers: {
					"Set-Cookie": sessionCookie(url, rawToken, SESSION_TTL_SEC),
				},
			},
		);
	}

	if (action === "logout") {
		const session = await currentSession(request, env.DB);
		if (session) {
			await env.DB.prepare("DELETE FROM user_sessions WHERE token_hash = ?")
				.bind(session.tokenHash)
				.run();
		}
		return Response.json(
			{ ok: true },
			{ headers: { "Set-Cookie": clearSessionCookie(url) } },
		);
	}

	if (action === "password") {
		const session = await requireSession(request, env.DB, {
			allowPendingPassword: true,
		});
		if (session instanceof Response) return session;
		const body = await readJson(request);
		const currentPassword =
			typeof body.currentPassword === "string" ? body.currentPassword : "";
		const newPass = body.newPassword;
		if (!(await verifyPassword(currentPassword, session.user.password_hash))) {
			return jsonError("当前密码不正确", 400);
		}
		const problem = passwordProblem(newPass);
		if (problem) return jsonError(problem, 400);
		if (newPass === currentPassword) {
			return jsonError("新密码不能与当前密码相同", 400);
		}
		const nextHash = await hashPassword(String(newPass));
		const now = Date.now();
		await env.DB.prepare(
			"UPDATE users SET password_hash = ?, must_change_password = 0, updated_at = ? WHERE id = ?",
		)
			.bind(nextHash, now, session.user.id)
			.run();
		// 改密后清理该用户的其他浏览器会话，保留当前会话
		await env.DB.prepare(
			"DELETE FROM user_sessions WHERE user_id = ? AND token_hash != ?",
		)
			.bind(session.user.id, session.tokenHash)
			.run();
		const updated = await env.DB.prepare("SELECT * FROM users WHERE id = ?")
			.bind(session.user.id)
			.first<UserRow>();
		return Response.json({
			ok: true,
			user: updated ? serializeUser(updated) : serializeUser(session.user),
		});
	}

	return jsonError("接口不存在", 404);
}

export async function handleNotificationSettings(
	request: Request,
	env: AppEnv,
): Promise<Response> {
	if (request.method !== "PATCH") {
		return jsonError("不支持的请求方式", 405);
	}
	if (!isSameOrigin(request)) {
		return jsonError("非法跨站请求", 403);
	}
	const session = await requireSession(request, env.DB);
	if (session instanceof Response) return session;

	const body = await readJson(request);
	const dndEnabled =
		typeof body.dndEnabled === "boolean"
			? body.dndEnabled
				? 1
				: 0
			: session.user.dnd_enabled;
	const hmRegex = /^([01]\d|2[0-3]):([0-5]\d)$/;
	const dndStart =
		typeof body.dndStart === "string" && hmRegex.test(body.dndStart)
			? body.dndStart
			: session.user.dnd_start;
	const dndEnd =
		typeof body.dndEnd === "string" && hmRegex.test(body.dndEnd)
			? body.dndEnd
			: session.user.dnd_end;
	const timezone =
		typeof body.timezone === "string" &&
		body.timezone.trim().length > 0 &&
		body.timezone.length <= 64
			? body.timezone.trim()
			: session.user.timezone;
	const cooldownRaw = Number(body.notifyCooldownMin);
	const notifyCooldownMin =
		Number.isInteger(cooldownRaw) && cooldownRaw >= 5 && cooldownRaw <= 1440
			? cooldownRaw
			: session.user.notify_cooldown_min;

	await env.DB.prepare(
		`UPDATE users
		 SET timezone = ?, dnd_enabled = ?, dnd_start = ?, dnd_end = ?, notify_cooldown_min = ?, updated_at = ?
		 WHERE id = ?`,
	)
		.bind(
			timezone,
			dndEnabled,
			dndStart,
			dndEnd,
			notifyCooldownMin,
			Date.now(),
			session.user.id,
		)
		.run();
	const updated = await env.DB.prepare("SELECT * FROM users WHERE id = ?")
		.bind(session.user.id)
		.first<UserRow>();
	return Response.json({
		ok: true,
		user: updated ? serializeUser(updated) : serializeUser(session.user),
	});
}

export async function deleteR2Prefix(
	storage: R2Bucket,
	prefix: string,
): Promise<void> {
	let cursor: string | undefined;
	do {
		const page = await storage.list({ prefix, cursor, limit: 500 });
		if (page.objects.length > 0) {
			await storage.delete(page.objects.map((o) => o.key));
		}
		cursor = page.truncated ? page.cursor : undefined;
	} while (cursor);
}

/** 彻底删除用户及其全部健康数据、会话、设备凭证、AI 授权与 R2 归档。 */
export async function deleteUserCompletely(
	env: AppEnv,
	userId: string,
): Promise<boolean> {
	const existing = await env.DB.prepare("SELECT id FROM users WHERE id = ?")
		.bind(userId)
		.first<{ id: string }>();
	if (!existing) return false;

	await revokeAllUserOAuthGrants(env, userId);
	await Promise.all([
		deleteR2Prefix(env.STORAGE, `raw/${userId}/`),
		deleteR2Prefix(env.STORAGE, `workouts/${userId}/`),
		deleteR2Prefix(env.STORAGE, `exports/${userId}/`),
	]);

	await env.DB.batch([
		env.DB.prepare("DELETE FROM export_jobs WHERE user_id = ?").bind(userId),
		env.DB.prepare("DELETE FROM sync_batches WHERE user_id = ?").bind(userId),
		env.DB.prepare("DELETE FROM health_samples WHERE user_id = ?").bind(userId),
		env.DB.prepare("DELETE FROM workouts WHERE user_id = ?").bind(userId),
		env.DB.prepare("DELETE FROM sleep_sessions WHERE user_id = ?").bind(userId),
		env.DB.prepare("DELETE FROM metric_hourly WHERE user_id = ?").bind(userId),
		env.DB.prepare("DELETE FROM metric_daily WHERE user_id = ?").bind(userId),
		env.DB.prepare("DELETE FROM sync_requests WHERE user_id = ?").bind(userId),
		env.DB.prepare("DELETE FROM agent_grants WHERE user_id = ?").bind(userId),
		env.DB.prepare("DELETE FROM devices WHERE user_id = ?").bind(userId),
		env.DB.prepare("DELETE FROM pairing_codes WHERE user_id = ?").bind(userId),
		env.DB.prepare("DELETE FROM user_sessions WHERE user_id = ?").bind(userId),
		env.DB.prepare("DELETE FROM users WHERE id = ?").bind(userId),
	]);
	return true;
}
