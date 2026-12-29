import { requireSession } from "./auth.ts";
import { randomToken, sha256Hex } from "./crypto.ts";
import {
	formatRelativeAge,
	isSameOrigin,
	jsonError,
	notFound,
	readJson,
} from "./http.ts";
import { sanitizeLocationPrecision } from "./location.ts";
import { revokeOAuthGrantForConnector } from "./oauth.ts";
import { parseJsonCategories, sanitizeCategories } from "./taxonomy.ts";
import type { AgentGrantRow, AppEnv } from "./types.ts";

function serializeGrant(g: AgentGrantRow) {
	const allowedCategories = parseJsonCategories(g.allowed_categories_json);
	return {
		id: g.id,
		kind: g.kind,
		displayName: g.display_name,
		sourceDomain: g.source_domain,
		redirectHost: g.redirect_host,
		allowedCategories,
		canRequestSync: g.can_request_sync === 1,
		canNotifyUser: g.can_notify_user === 1,
		canWriteDevice:
			g.can_write_device === 1 &&
			(allowedCategories.includes("schedule") ||
				allowedCategories.includes("alarms")),
		locationPrecision: sanitizeLocationPrecision(
			g.location_precision,
			allowedCategories.includes("location"),
		),
		lastUsedAt: g.last_used_at,
		lastUsedText: g.last_used_at
			? formatRelativeAge(g.last_used_at)
			: "尚未访问",
		createdAt: g.created_at,
	};
}

export async function handleAgentsRoute(
	request: Request,
	env: AppEnv,
	parts: string[],
): Promise<Response> {
	const session = await requireSession(request, env.DB);
	if (session instanceof Response) return session;
	const userId = session.user.id;
	const [idOrAction] = parts;

	if (!idOrAction && request.method === "GET") {
		const { results } = await env.DB.prepare(
			`SELECT * FROM agent_grants
			 WHERE user_id = ? AND revoked_at IS NULL
			 ORDER BY created_at DESC`,
		)
			.bind(userId)
			.all<AgentGrantRow>();
		return Response.json({
			mcpUrl: `${new URL(request.url).origin}/mcp`,
			agents: results.map(serializeGrant),
		});
	}

	if (!isSameOrigin(request)) {
		return jsonError("非法跨站请求", 403);
	}

	if (idOrAction === "key-url" && request.method === "POST") {
		const body = await readJson(request);
		const displayName =
			typeof body.displayName === "string" && body.displayName.trim()
				? body.displayName.trim().slice(0, 48)
				: "自定义客户端";
		const allowedCategories = sanitizeCategories(body.allowedCategories);
		if (allowedCategories.length === 0) {
			return jsonError("请至少选择一项允许读取的数据分类", 400);
		}
		const canRequestSync = body.canRequestSync === true ? 1 : 0;
		const canNotifyUser =
			canRequestSync === 1 && body.canNotifyUser === true ? 1 : 0;
		const hasWritableCat =
			allowedCategories.includes("schedule") ||
			allowedCategories.includes("alarms");
		const canWriteDevice =
			hasWritableCat && body.canWriteDevice === true ? 1 : 0;
		const locationPrecision = sanitizeLocationPrecision(
			body.locationPrecision,
			allowedCategories.includes("location"),
		);

		const rawToken = randomToken("hl_conn_", 24);
		const tokenHash = await sha256Hex(rawToken);
		const id = crypto.randomUUID();
		const now = Date.now();

		await env.DB.prepare(
			`INSERT INTO agent_grants (
				id, user_id, kind, token_hash, display_name, source_domain, redirect_host,
				allowed_categories_json, can_request_sync, can_notify_user, can_write_device, location_precision, created_at
			) VALUES (?, ?, 'key_url', ?, ?, '专属密钥地址', '', ?, ?, ?, ?, ?, ?)`,
		)
			.bind(
				id,
				userId,
				tokenHash,
				displayName,
				JSON.stringify(allowedCategories),
				canRequestSync,
				canNotifyUser,
				canWriteDevice,
				locationPrecision,
				now,
			)
			.run();

		const origin = new URL(request.url).origin;
		return Response.json({
			id,
			displayName,
			connectorUrl: `${origin}/${rawToken}/mcp`,
		});
	}

	if (idOrAction && request.method === "PATCH") {
		const existing = await env.DB.prepare(
			"SELECT * FROM agent_grants WHERE id = ? AND user_id = ? AND revoked_at IS NULL",
		)
			.bind(idOrAction, userId)
			.first<AgentGrantRow>();
		if (!existing) return jsonError("授权记录不存在", 404);

		const body = await readJson(request);
		const displayName =
			typeof body.displayName === "string" && body.displayName.trim()
				? body.displayName.trim().slice(0, 48)
				: existing.display_name;
		const allowedCategories =
			body.allowedCategories !== undefined
				? sanitizeCategories(body.allowedCategories)
				: parseJsonCategories(existing.allowed_categories_json);
		if (allowedCategories.length === 0) {
			return jsonError("请至少保留一项允许读取的数据分类", 400);
		}
		const canRequestSync =
			typeof body.canRequestSync === "boolean"
				? body.canRequestSync
					? 1
					: 0
				: existing.can_request_sync;
		const canNotifyUser =
			canRequestSync === 0
				? 0
				: typeof body.canNotifyUser === "boolean"
					? body.canNotifyUser
						? 1
						: 0
					: existing.can_notify_user;
		const hasLocation = allowedCategories.includes("location");
		const locationPrecision = !hasLocation
			? "area"
			: body.locationPrecision !== undefined
				? sanitizeLocationPrecision(body.locationPrecision, true)
				: sanitizeLocationPrecision(existing.location_precision, true);
		const hasWritableCat =
			allowedCategories.includes("schedule") ||
			allowedCategories.includes("alarms");
		const canWriteDevice = !hasWritableCat
			? 0
			: typeof body.canWriteDevice === "boolean"
				? body.canWriteDevice
					? 1
					: 0
				: existing.can_write_device === 1
					? 1
					: 0;

		await env.DB.prepare(
			`UPDATE agent_grants
			 SET display_name = ?, allowed_categories_json = ?, can_request_sync = ?, can_notify_user = ?, can_write_device = ?, location_precision = ?
			 WHERE id = ?`,
		)
			.bind(
				displayName,
				JSON.stringify(allowedCategories),
				canRequestSync,
				canNotifyUser,
				canWriteDevice,
				locationPrecision,
				existing.id,
			)
			.run();

		const updated = await env.DB.prepare(
			"SELECT * FROM agent_grants WHERE id = ?",
		)
			.bind(existing.id)
			.first<AgentGrantRow>();
		return Response.json({
			ok: true,
			agent: updated ? serializeGrant(updated) : serializeGrant(existing),
		});
	}

	if (idOrAction && request.method === "DELETE") {
		const existing = await env.DB.prepare(
			"SELECT * FROM agent_grants WHERE id = ? AND user_id = ? AND revoked_at IS NULL",
		)
			.bind(idOrAction, userId)
			.first<AgentGrantRow>();
		if (!existing) return jsonError("授权记录不存在", 404);

		await env.DB.prepare("UPDATE agent_grants SET revoked_at = ? WHERE id = ?")
			.bind(Date.now(), existing.id)
			.run();
		if (existing.kind === "oauth") {
			await revokeOAuthGrantForConnector(env, userId, existing.id);
		}
		return Response.json({ ok: true });
	}

	return notFound();
}
