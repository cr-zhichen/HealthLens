import {
	hashPassword,
	MAX_PASSWORD_LENGTH,
	passwordProblem,
	randomToken,
	sha256Hex,
	verifyDummy,
	verifyPassword,
} from "./crypto.ts";
import {
	clearUserEmailFlows,
	consumeEmailChallenge,
	deleteUserEmailRecords,
	type EmailPurpose,
	emailProof,
	findEmailChallenge,
	isEmailFlow,
	newEmailCode,
	normalizeOptionalEmail,
	normalizeRequiredEmail,
	removeEmailFlow,
	resendEmailChallenge,
	rollbackEmailSend,
	startEmailChallenge,
	verifyEmailChallenge,
} from "./email-challenges.ts";
import {
	clearSessionCookie,
	clientIp,
	cookieOf,
	isSameOrigin,
	jsonError,
	notFound,
	readJson,
	sessionCookie,
	sessionCookieName,
} from "./http.ts";
import { revokeAllUserOAuthGrants } from "./oauth.ts";
import type { AppEnv, UserRow } from "./types.ts";
import { verificationEmail } from "./verification-email.ts";

const SESSION_TTL_SEC = 30 * 24 * 60 * 60;
const LOGIN_WINDOW_MS = 15 * 60_000;
const MAX_FAILURES_PER_ACCOUNT = 10;
const MAX_FAILURES_PER_IP = 20;

const EMAIL_IN_USE = "该邮箱已被使用，请使用其他邮箱";
const INVALID_CODE_MSG = "验证码无效，请检查验证码。已过期请返回上一步重新获取";
const EMAIL_RATE_LIMIT_MSG = "验证码请求过于频繁，请稍后重试";

export { normalizeOptionalEmail as normalizeEmail };

export function normalizeUsername(input: unknown): string {
	return typeof input === "string" ? input.trim().toLowerCase() : "";
}

export function usernameProblem(username: string): string | undefined {
	if (!/^[a-z0-9][a-z0-9_.-]{1,31}$/.test(username)) {
		return "用户名需为 2–32 位字母、数字或 _ . -，且以字母或数字开头";
	}
	return undefined;
}

function isValidTimeZone(tz: string): boolean {
	if (!tz || tz.length > 64) return false;
	try {
		new Intl.DateTimeFormat("en-US", { timeZone: tz });
		return true;
	} catch {
		return false;
	}
}

function mailSender(env: AppEnv): { binding: SendEmail; from: string } | null {
	const from = env.EMAIL_FROM?.trim();
	return env.EMAIL && from ? { binding: env.EMAIL, from } : null;
}

export function emailFeatures(env: AppEnv): {
	emailAvailable: boolean;
	registrationOpen: boolean;
} {
	const emailAvailable = Boolean(mailSender(env));
	return {
		emailAvailable,
		registrationOpen: emailAvailable && env.ALLOW_REGISTRATION === "true",
	};
}

// ---------- 15 分钟窗口限流（对齐 pi-bridge：按 IP 与按账号双维计数） ----------

async function failuresOf(
	db: D1Database,
	key: string,
	nowMs = Date.now(),
): Promise<number> {
	const row = await db
		.prepare("SELECT failures, window_start FROM rate_limits WHERE key = ?")
		.bind(key)
		.first<{ failures: number; window_start: number }>();
	return row && nowMs - row.window_start < LOGIN_WINDOW_MS ? row.failures : 0;
}

async function recordRateFailures(
	db: D1Database,
	keys: string[],
	nowMs = Date.now(),
): Promise<void> {
	const cutoff = nowMs - LOGIN_WINDOW_MS;
	await db.batch([
		db.prepare("DELETE FROM rate_limits WHERE window_start <= ?").bind(cutoff),
		...keys.map((key) =>
			db
				.prepare(
					`INSERT INTO rate_limits (key, failures, window_start, blocked_until)
					 VALUES (?, 1, ?, 0)
					 ON CONFLICT(key) DO UPDATE SET
					   failures = CASE WHEN (? - rate_limits.window_start) >= ? THEN 1 ELSE rate_limits.failures + 1 END,
					   window_start = CASE WHEN (? - rate_limits.window_start) >= ? THEN excluded.window_start ELSE rate_limits.window_start END,
					   blocked_until = 0`,
				)
				.bind(key, nowMs, nowMs, LOGIN_WINDOW_MS, nowMs, LOGIN_WINDOW_MS),
		),
	]);
}

export async function clearRateLimit(
	db: D1Database,
	key: string,
): Promise<void> {
	await db.prepare("DELETE FROM rate_limits WHERE key = ?").bind(key).run();
}

export async function isRateLimited(
	db: D1Database,
	key: string,
	maxFailures = MAX_FAILURES_PER_IP,
	nowMs = Date.now(),
): Promise<boolean> {
	return (await failuresOf(db, key, nowMs)) >= maxFailures;
}

export async function recordRateLimitFailure(
	db: D1Database,
	key: string,
	nowMs = Date.now(),
): Promise<void> {
	await recordRateFailures(db, [key], nowMs);
}

export async function isAdminRateLimited(
	db: D1Database,
	ip: string,
	nowMs = Date.now(),
): Promise<boolean> {
	return (await failuresOf(db, `admin-ip:${ip}`, nowMs)) >= MAX_FAILURES_PER_IP;
}

export async function recordAdminFailure(
	db: D1Database,
	ip: string,
	nowMs = Date.now(),
): Promise<void> {
	await recordRateFailures(db, [`admin-ip:${ip}`], nowMs);
}

export async function clearAdminFailures(
	db: D1Database,
	ip: string,
): Promise<void> {
	await clearRateLimit(db, `admin-ip:${ip}`);
}

type LoginCheck =
	| { limited: "ip" }
	| { limited: "account"; attemptKey: string }
	| { limited: false; attemptKey: string; user: UserRow | null };

/** 用户名和邮箱解析到同一个账号后，共用账号失败次数；IP 与账号分别限流。 */
async function beginLogin(
	db: D1Database,
	identifier: string,
	ip: string,
	nowMs = Date.now(),
): Promise<LoginCheck> {
	const query = identifier.includes("@")
		? "SELECT * FROM users WHERE email = ? LIMIT 1"
		: "SELECT * FROM users WHERE username = ? LIMIT 1";
	const row = await db.prepare(query).bind(identifier).first<UserRow>();
	const attemptKey = row ? `user:${row.id}` : `identifier:${identifier}`;
	const [ipFailures, accountFailures] = await Promise.all([
		failuresOf(db, `ip:${ip}`, nowMs),
		failuresOf(db, attemptKey, nowMs),
	]);
	if (ipFailures >= MAX_FAILURES_PER_IP) {
		return { limited: "ip" };
	}
	if (accountFailures >= MAX_FAILURES_PER_ACCOUNT) {
		return { limited: "account", attemptKey };
	}
	return {
		limited: false,
		attemptKey,
		user: row && row.disabled === 0 ? row : null,
	};
}

async function recordLoginFailure(
	db: D1Database,
	attemptKey: string,
	ip: string,
	nowMs = Date.now(),
): Promise<void> {
	await recordRateFailures(db, [attemptKey, `ip:${ip}`], nowMs);
}

// ---------- 会话管理 ----------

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

// ---------- 邮箱验证码路由：/api/auth/email/<register|bind|reset>/<start|resend|finish> ----------

async function sendChallengeEmail(
	request: Request,
	sender: { binding: SendEmail; from: string },
	ctx: ExecutionContext,
	db: D1Database,
	purpose: EmailPurpose,
	options: {
		flow: string;
		challengeId: string;
		sendId: string;
		email: string;
		send: boolean;
		code: string;
		removeFlowOnError: boolean;
	},
): Promise<Response> {
	if (options.send) {
		const origin = new URL(request.url).origin;
		const task = sender.binding
			.send({
				from: sender.from,
				to: options.email,
				...verificationEmail(purpose, origin, options.code),
			})
			.then(
				() => true,
				(err) => {
					console.error("健康透镜无法发送邮件验证码", purpose, err);
					return false;
				},
			);
		if (purpose === "reset") {
			ctx.waitUntil(task);
		} else if (!(await task)) {
			await rollbackEmailSend(db, options.sendId);
			if (options.removeFlowOnError) {
				await removeEmailFlow(db, options.challengeId);
			}
			return jsonError("验证码发送失败，请稍后重试", 503);
		}
	}
	return Response.json({ flow: options.flow });
}

async function handleEmailAuthRoute(
	request: Request,
	env: AppEnv,
	ctx: ExecutionContext,
	purpose: EmailPurpose,
	step: string,
): Promise<Response> {
	const sender = mailSender(env);
	const registrationOpen = env.ALLOW_REGISTRATION === "true";
	if (purpose === "register" && !registrationOpen) {
		return jsonError("此实例未开放注册", 403);
	}
	if (!sender) {
		return jsonError("暂时无法发送邮件，请联系管理员", 503);
	}

	const session =
		purpose === "bind" ? await currentSession(request, env.DB) : null;
	if (
		purpose === "bind" &&
		(!session || session.user.must_change_password === 1)
	) {
		return jsonError("请登录并设置新密码后再绑定邮箱", 403);
	}
	const sessionHash = session?.tokenHash ?? "";
	const body = await readJson(request);
	const ip = clientIp(request);

	if (step === "finish") {
		const proof = await emailProof(body.flow, body.code);
		if (!proof) {
			return jsonError("请输入邮件中的 8 位验证码", 400);
		}

		if (purpose === "reset") {
			const problem = passwordProblem(body.password);
			if (problem || typeof body.password !== "string") {
				return jsonError(problem ?? "请填写新密码", 400);
			}
			const pending = await verifyEmailChallenge(
				env.DB,
				proof,
				"reset",
				sessionHash,
			);
			if (!pending?.user_id) {
				return jsonError(INVALID_CODE_MSG, 400);
			}
			const user = await env.DB.prepare(
				"SELECT * FROM users WHERE id = ? AND email = ? AND disabled = 0 LIMIT 1",
			)
				.bind(pending.user_id, pending.email)
				.first<UserRow>();
			if (!user) {
				return jsonError(INVALID_CODE_MSG, 400);
			}
			const nextHash = await hashPassword(body.password);
			const consumed = await consumeEmailChallenge(
				env.DB,
				proof,
				"reset",
				sessionHash,
			);
			if (!consumed) {
				return jsonError(INVALID_CODE_MSG, 400);
			}
			const now = Date.now();
			await env.DB.batch([
				env.DB.prepare(
					"UPDATE users SET password_hash = ?, must_change_password = 0, updated_at = ? WHERE id = ?",
				).bind(nextHash, now, user.id),
				env.DB.prepare("DELETE FROM user_sessions WHERE user_id = ?").bind(
					user.id,
				),
				env.DB.prepare("DELETE FROM email_flows WHERE user_id = ?").bind(
					user.id,
				),
				env.DB.prepare("DELETE FROM rate_limits WHERE key = ?").bind(
					`user:${user.id}`,
				),
			]);
			return Response.json({ ok: true });
		}

		const pending = await verifyEmailChallenge(
			env.DB,
			proof,
			purpose,
			sessionHash,
		);
		if (!pending) {
			return jsonError(INVALID_CODE_MSG, 400);
		}

		if (purpose === "register") {
			if (!pending.username || !pending.password_hash) {
				return jsonError(INVALID_CODE_MSG, 400);
			}
			const conflict = await env.DB.prepare(
				"SELECT username, email FROM users WHERE username = ? OR email = ? LIMIT 1",
			)
				.bind(pending.username, pending.email)
				.first<{ username: string; email: string | null }>();
			if (conflict) {
				return jsonError(
					conflict.username === pending.username
						? `用户名「${pending.username}」已被使用`
						: EMAIL_IN_USE,
					409,
				);
			}
			const consumed = await consumeEmailChallenge(
				env.DB,
				proof,
				"register",
				sessionHash,
			);
			if (!consumed) {
				return jsonError(INVALID_CODE_MSG, 400);
			}
			const rawTz =
				typeof body.timezone === "string" ? body.timezone.trim() : "";
			const timezone = isValidTimeZone(rawTz) ? rawTz : "Asia/Shanghai";
			const now = Date.now();
			try {
				await env.DB.prepare(
					`INSERT INTO users (
						id, username, email, password_hash, must_change_password, disabled, timezone, created_at, updated_at
					) VALUES (?, ?, ?, ?, 0, 0, ?, ?, ?)`,
				)
					.bind(
						crypto.randomUUID(),
						pending.username,
						pending.email,
						pending.password_hash,
						timezone,
						now,
						now,
					)
					.run();
			} catch {
				return jsonError("用户名或邮箱已被使用，请更换后重试", 409);
			}
			return Response.json({ ok: true });
		}

		if (purpose === "bind" && session && pending.user_id === session.user.id) {
			if (session.user.email) {
				return jsonError("该账号已绑定邮箱", 409);
			}
			const existing = await env.DB.prepare(
				"SELECT id FROM users WHERE email = ? LIMIT 1",
			)
				.bind(pending.email)
				.first<{ id: string }>();
			if (existing) {
				return jsonError(EMAIL_IN_USE, 409);
			}
			const consumed = await consumeEmailChallenge(
				env.DB,
				proof,
				"bind",
				sessionHash,
			);
			if (!consumed) {
				return jsonError(INVALID_CODE_MSG, 400);
			}
			const now = Date.now();
			try {
				await env.DB.batch([
					env.DB.prepare(
						"UPDATE users SET email = ?, updated_at = ? WHERE id = ? AND email IS NULL",
					).bind(pending.email, now, session.user.id),
					env.DB.prepare("DELETE FROM email_flows WHERE user_id = ?").bind(
						session.user.id,
					),
				]);
			} catch {
				return jsonError(EMAIL_IN_USE, 409);
			}
			const updated = await env.DB.prepare("SELECT * FROM users WHERE id = ?")
				.bind(session.user.id)
				.first<UserRow>();
			return Response.json({
				ok: true,
				user: updated ? serializeUser(updated) : serializeUser(session.user),
			});
		}

		return jsonError(INVALID_CODE_MSG, 400);
	}

	if (step === "resend") {
		if (!isEmailFlow(body.flow)) {
			return jsonError("请重新获取验证码", 400);
		}
		const { flow, code, challenge } = await newEmailCode(body.flow);
		const pending = await findEmailChallenge(
			env.DB,
			challenge.id,
			purpose,
			sessionHash,
		);
		if (!pending) {
			return jsonError("验证码已失效，请返回上一步重新获取", 400);
		}
		const existing = await env.DB.prepare(
			"SELECT id, disabled FROM users WHERE email = ? LIMIT 1",
		)
			.bind(pending.email)
			.first<{ id: string; disabled: number }>();
		if (purpose === "bind" && existing) {
			return jsonError(EMAIL_IN_USE, 409);
		}
		const reserved = await resendEmailChallenge(
			env.DB,
			pending.id,
			pending.email,
			challenge,
			ip,
		);
		if (!reserved.ok) {
			return jsonError(EMAIL_RATE_LIMIT_MSG, 429);
		}
		const shouldSend =
			purpose === "reset"
				? Boolean(
						existing &&
							existing.disabled === 0 &&
							existing.id === pending.user_id,
					)
				: !existing;
		return sendChallengeEmail(request, sender, ctx, env.DB, purpose, {
			flow,
			challengeId: challenge.id,
			sendId: reserved.sendId,
			email: pending.email,
			send: shouldSend,
			code,
			removeFlowOnError: false,
		});
	}

	if (step !== "start") {
		return notFound();
	}

	const email = normalizeRequiredEmail(body.email);
	if (!email) {
		return jsonError("请输入有效的邮箱地址", 400);
	}

	let regUsername: string | null = null;
	let regPasswordHash: string | null = null;
	if (purpose === "register") {
		const username = normalizeUsername(body.username);
		const problem = usernameProblem(username) ?? passwordProblem(body.password);
		if (problem || typeof body.password !== "string") {
			return jsonError(problem ?? "请填写密码", 400);
		}
		const taken = await env.DB.prepare(
			"SELECT id FROM users WHERE username = ? LIMIT 1",
		)
			.bind(username)
			.first<{ id: string }>();
		if (taken) {
			return jsonError(`用户名「${username}」已被使用`, 409);
		}
		regUsername = username;
		regPasswordHash = await hashPassword(body.password);
	}

	if (purpose === "bind" && session) {
		if (session.user.email) {
			return jsonError("该账号已绑定邮箱", 409);
		}
		const password = typeof body.password === "string" ? body.password : "";
		if (!password || password.length > MAX_PASSWORD_LENGTH) {
			return jsonError("请输入当前密码", 400);
		}
		const check = await beginLogin(env.DB, session.user.username, ip);
		if (check.limited) {
			return jsonError("密码尝试次数过多，请稍后重试", 429);
		}
		if (
			!check.user ||
			!(await verifyPassword(password, check.user.password_hash))
		) {
			await recordLoginFailure(env.DB, check.attemptKey, ip);
			return jsonError("当前密码不正确", 400);
		}
	}

	const existingByEmail = await env.DB.prepare(
		"SELECT id, disabled FROM users WHERE email = ? LIMIT 1",
	)
		.bind(email)
		.first<{ id: string; disabled: number }>();

	if (purpose === "bind" && existingByEmail) {
		return jsonError(EMAIL_IN_USE, 409);
	}

	const userId =
		purpose === "bind"
			? (session?.user.id ?? null)
			: purpose === "reset" && existingByEmail && existingByEmail.disabled === 0
				? existingByEmail.id
				: null;

	const { flow, code, challenge } = await newEmailCode();
	const started = await startEmailChallenge(
		env.DB,
		{
			purpose,
			email,
			userId,
			username: regUsername,
			passwordHash: regPasswordHash,
			sessionHash,
		},
		challenge,
		ip,
	);
	if (!started.ok) {
		return jsonError(EMAIL_RATE_LIMIT_MSG, 429);
	}

	// 防邮箱枚举：注册时邮箱已被占用不重复发信；找回密码时邮箱不存在或被禁用不发信，均返回 { flow }
	const shouldSend = purpose === "reset" ? userId !== null : !existingByEmail;
	return sendChallengeEmail(request, sender, ctx, env.DB, purpose, {
		flow,
		challengeId: challenge.id,
		sendId: started.sendId,
		email,
		send: shouldSend,
		code,
		removeFlowOnError: true,
	});
}

// ---------- 主鉴权路由：/api/auth/* ----------

export async function handleAuthRoute(
	request: Request,
	env: AppEnv,
	parts: string[],
	ctx: ExecutionContext,
): Promise<Response> {
	const url = new URL(request.url);
	const [action, purpose, step] = parts;

	if (action === "options" && parts.length === 1 && request.method === "GET") {
		return Response.json(emailFeatures(env));
	}

	if (action === "me" && parts.length === 1 && request.method === "GET") {
		const session = await currentSession(request, env.DB);
		const features = emailFeatures(env);
		if (!session) {
			return Response.json({
				authenticated: false,
				user: null,
				...features,
			});
		}
		return Response.json({
			authenticated: true,
			user: serializeUser(session.user),
			...features,
		});
	}

	if (request.method !== "POST") {
		return jsonError("不支持的请求方式", 405);
	}
	if (!isSameOrigin(request)) {
		return jsonError("非法跨站请求", 403);
	}

	if (
		action === "email" &&
		parts.length === 3 &&
		step &&
		(purpose === "register" || purpose === "bind" || purpose === "reset")
	) {
		return handleEmailAuthRoute(request, env, ctx, purpose, step);
	}

	if (action === "login" && parts.length === 1) {
		const body = await readJson(request);
		const identifier =
			typeof body.identifier === "string" && body.identifier.includes("@")
				? normalizeRequiredEmail(body.identifier)
				: normalizeUsername(body.identifier);
		const password = typeof body.password === "string" ? body.password : "";
		if (
			!identifier ||
			identifier.length > 254 ||
			!password ||
			password.length > MAX_PASSWORD_LENGTH
		) {
			return jsonError("用户名或密码不正确", 401);
		}
		const ip = clientIp(request);
		const check = await beginLogin(env.DB, identifier, ip);
		if (check.limited === "ip") {
			return jsonError("登录失败次数过多，请稍后重试", 429);
		}
		const user = check.limited ? null : check.user;
		const ok = user
			? await verifyPassword(password, user.password_hash)
			: await verifyDummy(password);
		if (!ok || !user) {
			await recordLoginFailure(env.DB, check.attemptKey, ip);
			return jsonError("用户名或密码不正确", 401);
		}
		// 登录成功仅清理账号计数，不清理 IP 计数，避免开放注册后攻击者登录自建账号洗白 IP 限流
		const rawToken = randomToken("hls_", 32);
		const tokenHash = await sha256Hex(rawToken);
		const now = Date.now();
		await env.DB.batch([
			env.DB.prepare(
				"INSERT INTO user_sessions (token_hash, user_id, expires_at, created_at) VALUES (?, ?, ?, ?)",
			).bind(tokenHash, user.id, now + SESSION_TTL_SEC * 1000, now),
			env.DB.prepare("DELETE FROM user_sessions WHERE expires_at < ?").bind(
				now,
			),
			env.DB.prepare("DELETE FROM rate_limits WHERE key = ?").bind(
				`user:${user.id}`,
			),
		]);
		return Response.json(
			{ user: serializeUser(user) },
			{
				headers: {
					"Set-Cookie": sessionCookie(url, rawToken, SESSION_TTL_SEC),
				},
			},
		);
	}

	if (action === "logout" && parts.length === 1) {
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

	if (action === "password" && parts.length === 1) {
		const session = await requireSession(request, env.DB, {
			allowPendingPassword: true,
		});
		if (session instanceof Response) return session;
		const body = await readJson(request);
		const currentPassword =
			typeof body.currentPassword === "string" ? body.currentPassword : "";
		const newPass = body.newPassword;
		const ip = clientIp(request);
		const check = await beginLogin(env.DB, session.user.username, ip);
		if (check.limited) {
			return jsonError("密码尝试次数过多，请稍后重试", 429);
		}
		if (
			!currentPassword ||
			currentPassword.length > MAX_PASSWORD_LENGTH ||
			!(await verifyPassword(currentPassword, session.user.password_hash))
		) {
			await recordLoginFailure(env.DB, check.attemptKey, ip);
			return jsonError("当前密码不正确", 400);
		}
		const problem = passwordProblem(newPass);
		if (problem) return jsonError(problem, 400);
		if (newPass === currentPassword) {
			return jsonError("新密码不能与当前密码相同", 400);
		}
		const nextHash = await hashPassword(String(newPass));
		const now = Date.now();
		await env.DB.batch([
			env.DB.prepare(
				"UPDATE users SET password_hash = ?, must_change_password = 0, updated_at = ? WHERE id = ?",
			).bind(nextHash, now, session.user.id),
			// 改密后清理该用户的其他浏览器会话，保留当前会话
			env.DB.prepare(
				"DELETE FROM user_sessions WHERE user_id = ? AND token_hash != ?",
			).bind(session.user.id, session.tokenHash),
			env.DB.prepare("DELETE FROM rate_limits WHERE key = ?").bind(
				`user:${session.user.id}`,
			),
		]);
		await clearUserEmailFlows(env.DB, session.user.id);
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

/** 彻底删除用户及其全部健康数据、会话、设备凭证、AI 授权、邮件记录与 R2 归档。 */
export async function deleteUserCompletely(
	env: AppEnv,
	userId: string,
): Promise<boolean> {
	const existing = await env.DB.prepare(
		"SELECT id, email FROM users WHERE id = ?",
	)
		.bind(userId)
		.first<{ id: string; email: string | null }>();
	if (!existing) return false;

	await revokeAllUserOAuthGrants(env, userId);
	await Promise.all([
		deleteR2Prefix(env.STORAGE, `raw/${userId}/`),
		deleteR2Prefix(env.STORAGE, `workouts/${userId}/`),
		deleteR2Prefix(env.STORAGE, `exports/${userId}/`),
	]);

	await deleteUserEmailRecords(env.DB, userId, existing.email);
	await clearRateLimit(env.DB, `user:${userId}`);

	await env.DB.batch([
		env.DB.prepare("DELETE FROM export_jobs WHERE user_id = ?").bind(userId),
		env.DB.prepare("DELETE FROM sync_batches WHERE user_id = ?").bind(userId),
		env.DB.prepare("DELETE FROM location_visits WHERE user_id = ?").bind(
			userId,
		),
		env.DB.prepare("DELETE FROM location_latest WHERE user_id = ?").bind(
			userId,
		),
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
