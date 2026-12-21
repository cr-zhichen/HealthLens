import {
	type GrantSummary,
	OAuthError,
	type OAuthHelpers,
	OAuthProvider,
	type OAuthResourceContext,
} from "@cloudflare/workers-oauth-provider";
import { ensureSchema } from "./db/schema.ts";
import { handleMcp } from "./mcp.ts";
import type { AgentGrantRow, AppEnv, UserRow } from "./types.ts";

export interface AuthProps {
	userId: string;
	connectorId: string;
}

export interface GrantMetadata {
	connectorId: string;
	clientName: string;
	clientDomain?: string;
	redirectHost: string;
}

export function oauthOf(env: AppEnv): OAuthHelpers | undefined {
	return (env as AppEnv & { OAUTH_PROVIDER?: OAuthHelpers }).OAUTH_PROVIDER;
}

export async function listUserOAuthGrants(
	env: AppEnv,
	userId: string,
): Promise<GrantSummary[]> {
	const oauth = oauthOf(env);
	if (!oauth) return [];
	const grants: GrantSummary[] = [];
	let cursor: string | undefined;
	do {
		const page = await oauth.listUserGrants(userId, { cursor });
		grants.push(...page.items);
		cursor = page.cursor;
	} while (cursor);
	return grants;
}

export async function revokeOAuthGrantForConnector(
	env: AppEnv,
	userId: string,
	connectorId: string,
): Promise<void> {
	const oauth = oauthOf(env);
	if (!oauth) return;
	const grants = await listUserOAuthGrants(env, userId);
	for (const grant of grants) {
		const meta = grant.metadata as Partial<GrantMetadata> | undefined;
		if (meta?.connectorId === connectorId) {
			await oauth.revokeGrant(grant.id, userId);
		}
	}
}

export async function revokeAllUserOAuthGrants(
	env: AppEnv,
	userId: string,
): Promise<void> {
	const oauth = oauthOf(env);
	if (!oauth) return;
	for (const grant of await listUserOAuthGrants(env, userId)) {
		await oauth.revokeGrant(grant.id, userId);
	}
}

const apiHandler: ExportedHandler<AppEnv> &
	Pick<Required<ExportedHandler<AppEnv>>, "fetch"> = {
	async fetch(request, env, ctx) {
		await ensureSchema(env.DB);
		const { props } = ctx as OAuthResourceContext<AuthProps>;
		const [user, grant] = await Promise.all([
			env.DB.prepare("SELECT * FROM users WHERE id = ? AND disabled = 0")
				.bind(props.userId)
				.first<UserRow>(),
			env.DB.prepare(
				"SELECT * FROM agent_grants WHERE id = ? AND user_id = ? AND revoked_at IS NULL",
			)
				.bind(props.connectorId, props.userId)
				.first<AgentGrantRow>(),
		]);

		if (!user) {
			return new Response("账号已禁用或已删除", { status: 403 });
		}
		if (!grant) {
			return new Response("该应用授权已被撤销，请重新连接授权。", {
				status: 401,
				headers: { "WWW-Authenticate": 'Bearer error="invalid_token"' },
			});
		}

		return handleMcp(request, env, user, grant);
	},
};

const providers = new Map<string, OAuthProvider<AppEnv>>();

export function providerFor(
	origin: string,
	defaultHandler: ExportedHandler<AppEnv> &
		Pick<Required<ExportedHandler<AppEnv>>, "fetch">,
): OAuthProvider<AppEnv> {
	let provider = providers.get(origin);
	if (!provider) {
		provider = new OAuthProvider<AppEnv>({
			apiRoute: "/mcp",
			apiHandler,
			defaultHandler,
			authorizeEndpoint: "/authorize",
			tokenEndpoint: "/oauth/token",
			clientRegistrationEndpoint: "/oauth/register",
			clientIdMetadataDocumentEnabled: true,
			async tokenExchangeCallback({ env, userId }) {
				await ensureSchema((env as AppEnv).DB);
				const user = await (env as AppEnv).DB.prepare(
					"SELECT id FROM users WHERE id = ? AND disabled = 0",
				)
					.bind(userId)
					.first<{ id: string }>();
				if (!user) {
					throw new OAuthError("invalid_grant", {
						description: "账号已禁用或已删除",
					});
				}
			},
			resourceMetadata: {
				resource: `${origin}/mcp`,
				authorization_servers: [origin],
				resource_name: "HealthLens",
			},
			// 持续使用保持有效，连续 30 天未访问需重新授权
			refreshTokenTTL: 30 * 24 * 60 * 60,
			refreshTokenIdleTTL: 30 * 24 * 60 * 60,
		});
		providers.set(origin, provider);
	}
	return provider;
}
