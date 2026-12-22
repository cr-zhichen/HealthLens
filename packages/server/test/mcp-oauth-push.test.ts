import assert from "node:assert/strict";
import { describe, it } from "node:test";
import { base64Url } from "../src/crypto.ts";
import { ApnsPushProvider } from "../src/push.ts";
import { handleReportLockedSync, requestActiveSync } from "../src/sync.ts";
import type { AgentGrantRow, UserRow } from "../src/types.ts";
import {
	createSignedInUser,
	createTestHarness,
	parseMcpSseOrJson,
} from "./helpers.ts";

async function pkceChallenge(verifier: string): Promise<string> {
	const digest = await crypto.subtle.digest(
		"SHA-256",
		new TextEncoder().encode(verifier),
	);
	return base64Url(new Uint8Array(digest));
}

async function generateTestP8Pem(): Promise<string> {
	const kp = (await crypto.subtle.generateKey(
		{ name: "ECDSA", namedCurve: "P-256" },
		true,
		["sign", "verify"],
	)) as CryptoKeyPair;
	const pkcs8 = new Uint8Array(
		(await crypto.subtle.exportKey("pkcs8", kp.privateKey)) as ArrayBuffer,
	);
	let bin = "";
	for (const b of pkcs8) bin += String.fromCharCode(b);
	const b64 =
		btoa(bin)
			.match(/.{1,64}/g)
			?.join("\n") ?? "";
	return `-----BEGIN PRIVATE KEY-----\n${b64}\n-----END PRIVATE KEY-----`;
}

describe("OAuth 2.1, Remote MCP isolation, analytics math, and AI active sync", () => {
	it("completes OAuth 2.1 DCR + /authorize + /oauth/token + /mcp with strict category isolation", async () => {
		const h = createTestHarness();
		const user = await createSignedInUser(h, "zgccrui");

		// Pair a device and seed 14 days of HRV + a sensitive cycle sample
		const pair = (await (
			await h.fetchWorker("/api/devices/pairings", {
				method: "POST",
				headers: {
					Origin: "https://healthlens.example.com",
					Cookie: user.cookie,
				},
			})
		).json()) as { code: string };
		const dev = (await (
			await h.fetchWorker("/api/pair/exchange", {
				method: "POST",
				headers: { "Content-Type": "application/json" },
				body: JSON.stringify({ code: pair.code, deviceName: "iPhone 18 Pro" }),
			})
		).json()) as { deviceToken: string };

		const fmtShanghaiDate = new Intl.DateTimeFormat("en-CA", {
			timeZone: "Asia/Shanghai",
			year: "numeric",
			month: "2-digit",
			day: "2-digit",
		});
		const today = fmtShanghaiDate.format(new Date());
		const dailyMetrics = [];
		for (let i = 0; i < 14; i++) {
			const dt = fmtShanghaiDate.format(new Date(Date.now() - i * 86400_000));
			// Last 7 days avg ~65, previous 7 days avg ~55
			const val = i < 7 ? 65 : 55;
			dailyMetrics.push({
				date: dt,
				metric: "hrv_sdnn",
				unit: "ms",
				avg: val,
				sampleCount: 4,
			});
		}

		await h.fetchWorker("/api/sync/upload", {
			method: "POST",
			headers: {
				Authorization: `Bearer ${dev.deviceToken}`,
				"Content-Type": "application/json",
			},
			body: JSON.stringify({
				batchId: "seed-oauth-1",
				categories: ["heart", "cycle"],
				dailyMetrics,
				samples: [
					{
						id: "cycle-secret-1",
						category: "cycle",
						type: "menstrual_flow",
						startAt: Date.now() - 3600_000,
						endAt: Date.now() - 3600_000,
						localDate: today,
						valueText: "medium",
						unit: "",
					},
				],
			}),
		});

		// 1. OAuth discovery & Dynamic Client Registration
		const metaRes = await h.fetchWorker(
			"/.well-known/oauth-authorization-server",
		);
		assert.equal(metaRes.status, 200);
		const regRes = await h.fetchWorker("/oauth/register", {
			method: "POST",
			headers: { "Content-Type": "application/json" },
			body: JSON.stringify({
				client_name: "Nova",
				redirect_uris: ["https://nova.example.com/callback"],
				grant_types: ["authorization_code", "refresh_token"],
				response_types: ["code"],
				token_endpoint_auth_method: "none",
			}),
		});
		assert.equal(regRes.status, 201);
		const client = (await regRes.json()) as { client_id: string };

		// 2. GET /authorize renders consent form with handle
		const verifier =
			"verifier-healthlens-test-0123456789abcdefghijklmnopqrstuvwxyz";
		const challenge = await pkceChallenge(verifier);
		const authUrl = `/authorize?response_type=code&client_id=${encodeURIComponent(client.client_id)}&redirect_uri=${encodeURIComponent("https://nova.example.com/callback")}&code_challenge=${encodeURIComponent(challenge)}&code_challenge_method=S256&state=st1`;
		const consentRes = await h.fetchWorker(authUrl, {
			headers: { Cookie: user.cookie },
		});
		assert.equal(consentRes.status, 200);
		const consentHtml = await consentRes.text();
		const handleMatch = /name="handle"\s+value="([^"]+)"/.exec(consentHtml);
		assert.ok(handleMatch?.[1], "consent handle missing");
		const consentCookie = (consentRes.headers.get("set-cookie") ?? "").split(
			";",
		)[0];

		// 3. POST /authorize approving ONLY heart + sleep (NOT cycle), with sync+notify enabled
		const form = new URLSearchParams();
		form.set("handle", handleMatch[1]);
		form.set("decision", "approve");
		form.append("category", "heart");
		form.append("category", "sleep");
		form.set("canRequestSync", "on");
		form.set("canNotifyUser", "on");

		const approveRes = await h.fetchWorker("/authorize", {
			method: "POST",
			headers: {
				Cookie: [user.cookie, consentCookie].filter(Boolean).join("; "),
				"Content-Type": "application/x-www-form-urlencoded",
			},
			body: form.toString(),
		});
		assert.equal(approveRes.status, 302);
		const location = approveRes.headers.get("location") ?? "";
		const code = new URL(location).searchParams.get("code");
		assert.ok(code, "authorization code missing");

		// 4. Exchange code for OAuth access token
		const tokenForm = new URLSearchParams({
			grant_type: "authorization_code",
			code,
			client_id: client.client_id,
			redirect_uri: "https://nova.example.com/callback",
			code_verifier: verifier,
		});
		const tokenRes = await h.fetchWorker("/oauth/token", {
			method: "POST",
			headers: { "Content-Type": "application/x-www-form-urlencoded" },
			body: tokenForm.toString(),
		});
		assert.equal(tokenRes.status, 200);
		const tokens = (await tokenRes.json()) as { access_token: string };

		// 5. Call MCP compare_trends_and_baseline on authorized metric hrv_sdnn
		const mcpHeaders = {
			Authorization: `Bearer ${tokens.access_token}`,
			"Content-Type": "application/json",
			Accept: "application/json, text/event-stream",
		};
		const compareRes = await h.fetchWorker("/mcp", {
			method: "POST",
			headers: mcpHeaders,
			body: JSON.stringify({
				jsonrpc: "2.0",
				id: 1,
				method: "tools/call",
				params: {
					name: "compare_trends_and_baseline",
					arguments: { metrics: ["hrv_sdnn"], period_days: 7 },
				},
			}),
		});
		assert.equal(compareRes.status, 200);
		const compareRpc = await parseMcpSseOrJson(compareRes);
		const compareData = JSON.parse(compareRpc.result.content[0]?.text ?? "{}");
		assert.equal(compareData.comparisons[0].currentMean, 65);
		assert.equal(compareData.comparisons[0].previousMean, 55);
		assert.equal(compareData.comparisons[0].deltaAbs, 10);

		// 5b. MCP get_health_overview strips null fields and attaches readable local timestamps
		const mcpOvRes = await h.fetchWorker("/mcp", {
			method: "POST",
			headers: mcpHeaders,
			body: JSON.stringify({
				jsonrpc: "2.0",
				id: 11,
				method: "tools/call",
				params: { name: "get_health_overview", arguments: {} },
			}),
		});
		assert.equal(mcpOvRes.status, 200);
		const mcpOvRpc = await parseMcpSseOrJson(mcpOvRes);
		const mcpOvText = mcpOvRpc.result.content[0]?.text ?? "{}";
		const mcpOvData = JSON.parse(mcpOvText) as {
			freshness: { lastSyncLocal?: string };
			heart?: Record<string, unknown>;
			sleep?: unknown;
		};
		assert.match(mcpOvData.freshness.lastSyncLocal ?? "", /\+08:00$/);
		assert.equal("sleep" in mcpOvData, false);
		assert.equal("latestRestingHr" in (mcpOvData.heart ?? {}), false);

		// 6. Querying unauthorized sensitive category (cycle) is explicitly blocked
		const deniedRes = await h.fetchWorker("/mcp", {
			method: "POST",
			headers: mcpHeaders,
			body: JSON.stringify({
				jsonrpc: "2.0",
				id: 2,
				method: "tools/call",
				params: {
					name: "query_health_records",
					arguments: { category: "cycle" },
				},
			}),
		});
		const deniedRpc = await parseMcpSseOrJson(deniedRes);
		assert.equal(deniedRpc.result.isError, true);
		assert.match(deniedRpc.result.content[0]?.text ?? "", /无权读取/);

		// 7. Revoking grant immediately rejects subsequent MCP calls
		const agentsRes = await h.fetchWorker("/api/agents", {
			headers: { Cookie: user.cookie },
		});
		const { agents } = (await agentsRes.json()) as {
			agents: Array<{ id: string }>;
		};
		assert.equal(agents.length, 1);
		const firstAgentId = agents[0]?.id ?? "";
		await h.fetchWorker(`/api/agents/${firstAgentId}`, {
			method: "DELETE",
			headers: {
				Origin: "https://healthlens.example.com",
				Cookie: user.cookie,
			},
		});
		const afterRevoke = await h.fetchWorker("/mcp", {
			method: "POST",
			headers: mcpHeaders,
			body: JSON.stringify({
				jsonrpc: "2.0",
				id: 3,
				method: "tools/list",
			}),
		});
		assert.equal(afterRevoke.status, 401);
	});

	it("supports URL-keyed MCP connector and enforces APNs silent push, lock escalation, DND, and cooldown", async () => {
		const h = createTestHarness();
		const user = await createSignedInUser(h, "lin");

		// Pair device and register APNs sandbox token
		const pair = (await (
			await h.fetchWorker("/api/devices/pairings", {
				method: "POST",
				headers: {
					Origin: "https://healthlens.example.com",
					Cookie: user.cookie,
				},
			})
		).json()) as { code: string };
		const dev = (await (
			await h.fetchWorker("/api/pair/exchange", {
				method: "POST",
				headers: { "Content-Type": "application/json" },
				body: JSON.stringify({ code: pair.code, deviceName: "iPhone Test" }),
			})
		).json()) as { deviceId: string; deviceToken: string };

		await h.fetchWorker("/api/devices/current", {
			method: "PATCH",
			headers: {
				Authorization: `Bearer ${dev.deviceToken}`,
				"Content-Type": "application/json",
			},
			body: JSON.stringify({
				apnsToken:
					"0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef",
				apnsEnv: "sandbox",
				notificationAuth: "granted",
			}),
		});

		// Create URL-keyed connector
		const keyRes = await h.fetchWorker("/api/agents/key-url", {
			method: "POST",
			headers: {
				Origin: "https://healthlens.example.com",
				Cookie: user.cookie,
				"Content-Type": "application/json",
			},
			body: JSON.stringify({
				displayName: "Nova",
				allowedCategories: ["heart", "sleep"],
				canRequestSync: true,
				canNotifyUser: true,
			}),
		});
		assert.equal(keyRes.status, 200);
		const keyData = (await keyRes.json()) as {
			id: string;
			connectorUrl: string;
		};
		assert.match(keyData.connectorUrl, /\/hl_conn_[^/]+\/mcp$/);

		// Verify URL-keyed MCP works
		const mcpPath = new URL(keyData.connectorUrl).pathname;
		const statusRes = await h.fetchWorker(mcpPath, {
			method: "POST",
			headers: {
				"Content-Type": "application/json",
				Accept: "application/json, text/event-stream",
			},
			body: JSON.stringify({
				jsonrpc: "2.0",
				id: 1,
				method: "tools/call",
				params: { name: "get_sync_status", arguments: {} },
			}),
		});
		assert.equal(statusRes.status, 200);
		const statusRpc = await parseMcpSseOrJson(statusRes);
		const parsedStatus = JSON.parse(statusRpc.result.content[0]?.text ?? "{}");
		assert.equal(parsedStatus.freshness.primaryDeviceName, "iPhone Test");

		// Test APNs ES256 signing & silent -> locked alert escalation -> cooldown -> DND
		const sentRequests: Array<{
			url: string;
			headers: Record<string, string>;
			body: Record<string, unknown>;
		}> = [];
		const pem = await generateTestP8Pem();
		const apns = new ApnsPushProvider(
			{
				key: pem,
				keyId: "TESTKEYID1",
				teamId: "TESTTEAM01",
				topic: "cn.ccrui.healthlens",
			},
			async (input, init) => {
				sentRequests.push({
					url: String(input),
					headers: (init?.headers ?? {}) as Record<string, string>,
					body: JSON.parse(String(init?.body ?? "{}")),
				});
				return new Response("", { status: 200 });
			},
		);

		const userRow = await h.env.DB.prepare("SELECT * FROM users WHERE id = ?")
			.bind(user.userId)
			.first<UserRow>();
		const grantRow = await h.env.DB.prepare(
			"SELECT * FROM agent_grants WHERE id = ?",
		)
			.bind(keyData.id)
			.first<AgentGrantRow>();
		assert.ok(userRow);
		assert.ok(grantRow);

		// Daytime in Asia/Shanghai: 2026-12-21T14:00:00+08:00 (06:00Z)
		const daytimeMs = Date.parse("2026-12-21T06:00:00Z");
		const req1 = await requestActiveSync(h.env, {
			user: userRow,
			grant: grantRow,
			initiatorLabel: "Nova",
			maxAgeMinutes: 60,
			notifyIfLocked: true,
			pushProvider: apns,
			nowMs: daytimeMs,
		});
		assert.equal(req1.alreadyFresh, false);
		assert.equal(req1.syncRequest?.status, "silent_sent");
		assert.equal(sentRequests.length, 1);
		assert.equal(sentRequests[0]?.headers["apns-push-type"], "background");
		assert.equal(sentRequests[0]?.headers["apns-priority"], "5");
		assert.match(
			sentRequests[0]?.headers.authorization ?? "",
			/^bearer [^.]+\.[^.]+\.[^.]+$/,
		);

		// Device reports locked -> server escalates to visible alert push
		const req1Id = req1.syncRequest?.id ?? "";
		const lockRes = await handleReportLockedSync(
			new Request(
				`https://healthlens.example.com/api/sync/requests/${req1Id}/locked`,
				{
					method: "POST",
					headers: { Authorization: `Bearer ${dev.deviceToken}` },
				},
			),
			h.env,
			req1Id,
			apns,
			daytimeMs + 5_000,
		);
		const lockData = (await lockRes.json()) as {
			status: string;
			alertPayload: { aps: { alert: { title: string } } };
		};
		assert.equal(lockData.status, "notified_user");
		assert.equal(
			lockData.alertPayload.aps.alert.title,
			"Nova 请求刷新你的健康数据",
		);
		assert.equal(sentRequests.length, 2);
		assert.equal(sentRequests[1]?.headers["apns-push-type"], "alert");
		assert.equal(sentRequests[1]?.headers["apns-priority"], "10");

		// Second locked escalation 5 minutes later is suppressed by 60-min cooldown
		const freshGrant = await h.env.DB.prepare(
			"SELECT * FROM agent_grants WHERE id = ?",
		)
			.bind(keyData.id)
			.first<AgentGrantRow>();
		assert.ok(freshGrant);
		const req2 = await requestActiveSync(h.env, {
			user: userRow,
			grant: freshGrant,
			initiatorLabel: "Nova",
			maxAgeMinutes: 0,
			notifyIfLocked: true,
			simulateLocked: true,
			pushProvider: apns,
			nowMs: daytimeMs + 5 * 60_000,
		});
		assert.equal(req2.syncRequest?.status, "skipped_cooldown");
		assert.equal(sentRequests.length, 2);

		// Overnight DND window (01:20 Asia/Shanghai = 17:20Z) suppresses visible alert
		const nightMs = Date.parse("2026-12-21T17:20:00Z");
		const req3 = await requestActiveSync(h.env, {
			user: userRow,
			grant: freshGrant,
			initiatorLabel: "Nova",
			maxAgeMinutes: 0,
			notifyIfLocked: true,
			simulateLocked: true,
			pushProvider: apns,
			nowMs: nightMs,
		});
		assert.equal(req3.syncRequest?.status, "skipped_dnd");
		assert.equal(sentRequests.length, 2);
	});
});
