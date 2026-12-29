import { handleAdminApi } from "./admin.ts";
import { handleAgentsRoute } from "./agents.ts";
import { handleAuthRoute, handleNotificationSettings } from "./auth.ts";
import { handleAuthorize } from "./authorize.ts";
import { SERVICE_NAME, SERVICE_VERSION } from "./constants.ts";
import {
	handleAlarmsSync,
	handleCommandsRoute,
	handleContextWebRoute,
	handleMotionReport,
	handleScheduleSync,
	handleSignalsReport,
} from "./context.ts";
import { sha256Hex } from "./crypto.ts";
import { handleDashboardRoute } from "./dashboard.ts";
import { handleDataRoute, handleDownloadRoute } from "./data.ts";
import { ensureSchema } from "./db/schema.ts";
import { handleDevicesRoute, handlePairExchange } from "./devices.ts";
import { jsonError, notFound } from "./http.ts";
import { handleLocationReport } from "./location.ts";
import { handleMcp } from "./mcp.ts";
import { providerFor } from "./oauth.ts";
import {
	handlePendingSyncRequests,
	handleReportLockedSync,
	handleSyncUpload,
	handleWebSyncRequest,
} from "./sync.ts";
import { CATEGORIES } from "./taxonomy.ts";
import type { AgentGrantRow, AppEnv, UserRow } from "./types.ts";

const defaultHandler: ExportedHandler<AppEnv> &
	Pick<Required<ExportedHandler<AppEnv>>, "fetch"> = {
	async fetch(
		request: Request,
		env: AppEnv,
		ctx: ExecutionContext,
	): Promise<Response> {
		const url = new URL(request.url);
		const parts = url.pathname.split("/").filter(Boolean);

		if (url.pathname === "/api/health") {
			if (request.method !== "GET") {
				return notFound();
			}
			await ensureSchema(env.DB);
			return Response.json({
				ok: true,
				service: SERVICE_NAME,
				version: SERVICE_VERSION,
			});
		}

		if (url.pathname === "/api/meta" && request.method === "GET") {
			return Response.json({
				service: SERVICE_NAME,
				version: SERVICE_VERSION,
				categories: CATEGORIES,
			});
		}

		// OAuth 授权确认页
		if (parts[0] === "authorize" && parts.length === 1) {
			await ensureSchema(env.DB);
			return handleAuthorize(request, env);
		}

		// 管理后台接口（页面路由 /admin 交由静态 SPA 渲染）
		if (parts[0] === "admin" && parts[1] === "api") {
			await ensureSchema(env.DB);
			return handleAdminApi(request, env, parts.slice(2));
		}

		// 临时导出与备份下载链接
		if (parts[0] === "downloads" && parts.length === 2 && parts[1]) {
			await ensureSchema(env.DB);
			return handleDownloadRoute(request, env, parts[1]);
		}

		// 带密钥的专属 MCP 入口：/<hl_conn_...>/mcp
		if (
			parts.length === 2 &&
			parts[0]?.startsWith("hl_conn_") &&
			parts[1] === "mcp"
		) {
			await ensureSchema(env.DB);
			const tokenHash = await sha256Hex(parts[0]);
			const grant = await env.DB.prepare(
				"SELECT * FROM agent_grants WHERE token_hash = ? AND kind = 'key_url' AND revoked_at IS NULL",
			)
				.bind(tokenHash)
				.first<AgentGrantRow>();
			if (!grant) {
				return jsonError("专属连接器地址无效或已撤销", 401);
			}
			const user = await env.DB.prepare(
				"SELECT * FROM users WHERE id = ? AND disabled = 0",
			)
				.bind(grant.user_id)
				.first<UserRow>();
			if (!user) {
				return jsonError("所属账号已禁用或已删除", 403);
			}
			return handleMcp(request, env, user, grant);
		}

		// API 路由
		if (parts[0] === "api") {
			await ensureSchema(env.DB);
			const [, group, ...rest] = parts;
			switch (group) {
				case "auth":
					return handleAuthRoute(request, env, rest, ctx);
				case "settings":
					if (rest[0] === "notifications") {
						return handleNotificationSettings(request, env);
					}
					return notFound();
				case "pair":
					if (rest[0] === "exchange") {
						return handlePairExchange(request, env);
					}
					return notFound();
				case "devices":
					return handleDevicesRoute(request, env, rest);
				case "sync":
					if (rest[0] === "upload") {
						return handleSyncUpload(request, env);
					}
					if (rest[0] === "pending") {
						return handlePendingSyncRequests(request, env);
					}
					if (rest[0] === "request") {
						return handleWebSyncRequest(request, env);
					}
					if (rest[0] === "requests" && rest[1] && rest[2] === "locked") {
						return handleReportLockedSync(request, env, rest[1]);
					}
					return notFound();
				case "location":
					if (rest[0] === "report") {
						return handleLocationReport(request, env);
					}
					return notFound();
				case "motion":
					if (rest[0] === "report") {
						return handleMotionReport(request, env);
					}
					return notFound();
				case "schedule":
					if (rest[0] === "sync") {
						return handleScheduleSync(request, env);
					}
					return notFound();
				case "alarms":
					if (rest[0] === "sync") {
						return handleAlarmsSync(request, env);
					}
					return notFound();
				case "signals":
					if (rest[0] === "report") {
						return handleSignalsReport(request, env);
					}
					return notFound();
				case "commands":
					return handleCommandsRoute(request, env, rest);
				case "context":
					return handleContextWebRoute(request, env, rest);
				case "dashboard":
					return handleDashboardRoute(request, env, rest);
				case "agents":
					return handleAgentsRoute(request, env, rest);
				case "data":
					return handleDataRoute(request, env, rest);
				default:
					return notFound();
			}
		}

		// 前端 SPA 静态资源（含 /、/login、/admin）
		return env.ASSETS.fetch(request);
	},
};

export default {
	fetch(
		request: Request,
		env: AppEnv,
		ctx: ExecutionContext,
	): Promise<Response> {
		return providerFor(new URL(request.url).origin, defaultHandler).fetch(
			request,
			env,
			ctx,
		);
	},
} satisfies ExportedHandler<AppEnv>;
