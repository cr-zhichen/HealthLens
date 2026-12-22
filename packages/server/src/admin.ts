import {
	clearAdminFailures,
	clearRateLimit,
	deleteUserCompletely,
	emailFeatures,
	isAdminRateLimited,
	normalizeEmail,
	normalizeUsername,
	recordAdminFailure,
	usernameProblem,
} from "./auth.ts";
import { hashPassword, newPassword, timingSafeEqualStrings } from "./crypto.ts";
import { clearUserEmailFlows } from "./email-challenges.ts";
import { clientIp, jsonError, notFound, readJson } from "./http.ts";
import type { AppEnv, UserRow } from "./types.ts";

async function isAdminAuthorized(
	request: Request,
	env: AppEnv,
): Promise<boolean> {
	if (!env.ADMIN_KEY) return false;
	const header = request.headers.get("Authorization") ?? "";
	const token = header.startsWith("Bearer ") ? header.slice(7) : "";
	if (!token) return false;
	return timingSafeEqualStrings(token, env.ADMIN_KEY);
}

/**
 * 管理后台接口：仅操作账号元数据，绝不返回或访问任何健康数据、设备密钥或 AI 授权详情。
 */
export async function handleAdminApi(
	request: Request,
	env: AppEnv,
	parts: string[],
): Promise<Response> {
	if (parts[0] !== "users") {
		return notFound();
	}
	if (!env.ADMIN_KEY) {
		return jsonError(
			"尚未配置管理员密钥，请在 Cloudflare 控制台添加 ADMIN_KEY 后重试",
			503,
		);
	}
	const ip = clientIp(request);
	if (await isAdminRateLimited(env.DB, ip)) {
		return jsonError("管理员密钥尝试次数过多，请稍后重试", 429);
	}
	if (!(await isAdminAuthorized(request, env))) {
		await recordAdminFailure(env.DB, ip);
		return jsonError("管理员密钥不正确", 401);
	}
	await clearAdminFailures(env.DB, ip);

	const [, userId, action] = parts;

	if (!userId && request.method === "GET") {
		const url = new URL(request.url);
		const q = (url.searchParams.get("q") ?? "").trim().toLowerCase();
		const like = `%${q}%`;
		const { results } = await env.DB.prepare(
			`SELECT
				u.id,
				u.username,
				u.email,
				u.disabled,
				u.must_change_password,
				u.created_at,
				(SELECT COUNT(*) FROM devices d WHERE d.user_id = u.id AND d.revoked_at IS NULL) AS device_count,
				(SELECT COUNT(*) FROM agent_grants g WHERE g.user_id = u.id AND g.revoked_at IS NULL) AS agent_count
			 FROM users u
			 WHERE (? = '' OR u.username LIKE ? OR COALESCE(u.email, '') LIKE ?)
			 ORDER BY u.created_at DESC
			 LIMIT 200`,
		)
			.bind(q, like, like)
			.all<{
				id: string;
				username: string;
				email: string | null;
				disabled: number;
				must_change_password: number;
				created_at: number;
				device_count: number;
				agent_count: number;
			}>();

		return Response.json({
			...emailFeatures(env),
			users: results.map((r) => ({
				id: r.id,
				username: r.username,
				email: r.email,
				disabled: r.disabled === 1,
				mustChangePassword: r.must_change_password === 1,
				deviceCount: Number(r.device_count ?? 0),
				agentCount: Number(r.agent_count ?? 0),
				createdAt: r.created_at,
			})),
		});
	}

	if (!userId && request.method === "POST") {
		const body = await readJson(request);
		const username = normalizeUsername(body.username);
		const problem = usernameProblem(username);
		if (problem) return jsonError(problem, 400);

		const email = normalizeEmail(body.email);
		if (email === "") return jsonError("请输入有效的邮箱地址", 400);

		const duplicate = await env.DB.prepare(
			"SELECT id, username, email FROM users WHERE username = ? OR (? IS NOT NULL AND email = ?) LIMIT 1",
		)
			.bind(username, email, email)
			.first<Pick<UserRow, "id" | "username" | "email">>();
		if (duplicate) {
			return jsonError(
				duplicate.username === username
					? `用户名「${username}」已被使用`
					: "该邮箱已被使用，请使用其他邮箱",
				409,
			);
		}

		const id = crypto.randomUUID();
		const password = newPassword();
		const passwordHash = await hashPassword(password);
		const now = Date.now();
		await env.DB.prepare(
			`INSERT INTO users (
				id, username, email, password_hash, must_change_password, disabled, created_at, updated_at
			) VALUES (?, ?, ?, ?, 1, 0, ?, ?)`,
		)
			.bind(id, username, email, passwordHash, now, now)
			.run();

		return Response.json({
			user: {
				id,
				username,
				email,
				disabled: false,
				mustChangePassword: true,
				deviceCount: 0,
				agentCount: 0,
				createdAt: now,
			},
			password,
		});
	}

	if (userId && request.method === "POST") {
		const target = await env.DB.prepare(
			"SELECT id, username, email FROM users WHERE id = ?",
		)
			.bind(userId)
			.first<{ id: string; username: string; email: string | null }>();
		if (!target) return jsonError("用户不存在", 404);

		if (action === "email") {
			const body = await readJson(request);
			const email = normalizeEmail(body.email);
			if (email === "") return jsonError("请输入有效的邮箱地址", 400);
			if (target.email === email) {
				return Response.json({ ok: true, email });
			}
			if (email !== null) {
				const existing = await env.DB.prepare(
					"SELECT id FROM users WHERE email = ? AND id != ? LIMIT 1",
				)
					.bind(email, userId)
					.first<{ id: string }>();
				if (existing) {
					return jsonError("该邮箱已被使用，请使用其他邮箱", 409);
				}
			}
			await env.DB.batch([
				env.DB.prepare(
					"UPDATE users SET email = ?, updated_at = ? WHERE id = ?",
				).bind(email, Date.now(), userId),
				env.DB.prepare("DELETE FROM user_sessions WHERE user_id = ?").bind(
					userId,
				),
			]);
			await clearUserEmailFlows(env.DB, userId);
			return Response.json({ ok: true, email });
		}

		if (action === "reset-password") {
			const password = newPassword();
			const passwordHash = await hashPassword(password);
			await env.DB.batch([
				env.DB.prepare(
					"UPDATE users SET password_hash = ?, must_change_password = 1, updated_at = ? WHERE id = ?",
				).bind(passwordHash, Date.now(), userId),
				env.DB.prepare("DELETE FROM user_sessions WHERE user_id = ?").bind(
					userId,
				),
			]);
			await clearUserEmailFlows(env.DB, userId);
			await clearRateLimit(env.DB, `user:${userId}`);
			return Response.json({ username: target.username, password });
		}

		if (action === "disable" || action === "enable") {
			const disabled = action === "disable" ? 1 : 0;
			const stmts = [
				env.DB.prepare(
					"UPDATE users SET disabled = ?, updated_at = ? WHERE id = ?",
				).bind(disabled, Date.now(), userId),
			];
			if (disabled === 1) {
				stmts.push(
					env.DB.prepare("DELETE FROM user_sessions WHERE user_id = ?").bind(
						userId,
					),
				);
			}
			await env.DB.batch(stmts);
			return Response.json({ ok: true, disabled: disabled === 1 });
		}

		if (action === "delete") {
			const body = await readJson(request);
			if (body.confirm !== true) {
				return jsonError("请确认删除用户", 400);
			}
			await deleteUserCompletely(env, userId);
			return Response.json({ ok: true });
		}
	}

	return notFound();
}
