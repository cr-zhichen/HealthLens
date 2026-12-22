import assert from "node:assert/strict";
import { describe, it } from "node:test";
import { base64Url, gzipBytes } from "../src/crypto.ts";
import { ensureSchema, MIGRATIONS } from "../src/db/schema.ts";
import { ApnsPushProvider } from "../src/push.ts";
import { requestActiveSync } from "../src/sync.ts";
import type { AgentGrantRow, UserRow } from "../src/types.ts";
import {
	createSignedInUser,
	createSqliteD1,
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

async function pairTestDevice(
	h: ReturnType<typeof createTestHarness>,
	cookie: string,
) {
	const pair = (await (
		await h.fetchWorker("/api/devices/pairings", {
			method: "POST",
			headers: {
				Origin: "https://healthlens.example.com",
				Cookie: cookie,
			},
		})
	).json()) as { code: string };
	return (await (
		await h.fetchWorker("/api/pair/exchange", {
			method: "POST",
			headers: { "Content-Type": "application/json" },
			body: JSON.stringify({ code: pair.code, deviceName: "iPhone Location" }),
		})
	).json()) as { deviceId: string; deviceToken: string };
}

describe("Background location reporting, privacy isolation, storage limits, and on-demand refresh", () => {
	it("enforces location default-off, per-agent exact-coordinate redaction, and pure-location OAuth scope", async () => {
		const h = createTestHarness();
		const user = await createSignedInUser(h, "locuser");

		// 1. /api/meta marks location as defaultEnabled=false & sensitive=true
		const metaRes = await h.fetchWorker("/api/meta");
		const meta = (await metaRes.json()) as {
			categories: Array<{
				id: string;
				defaultEnabled: boolean;
				sensitive: boolean;
			}>;
		};
		const locMeta = meta.categories.find((c) => c.id === "location");
		assert.ok(locMeta);
		assert.equal(locMeta.defaultEnabled, false);
		assert.equal(locMeta.sensitive, true);

		// 2. Pair device; verify location is NOT enabled by default
		const dev = await pairTestDevice(h, user.cookie);
		const devListRes = await h.fetchWorker("/api/devices", {
			headers: { Cookie: user.cookie },
		});
		const devList = (await devListRes.json()) as {
			devices: Array<{ enabledCategories: string[] }>;
		};
		assert.equal(
			devList.devices[0]?.enabledCategories.includes("location"),
			false,
		);

		// 3. Upload a gzipped location snapshot + ongoing visit
		const now = Date.now();
		const reportBody = {
			current: {
				recordedAt: now - 5 * 60_000,
				source: "visit",
				latitude: 31.1712345,
				longitude: 121.4012345,
				horizontalAccuracyM: 28.44,
				country: "中国",
				region: "上海市",
				city: "上海市",
				district: "徐汇区",
				street: "宜山路",
				landmark: "漕河泾开发区",
				nearbyPlaces: [
					{ name: "漕河泾公园", category: "公园", distanceM: 184 },
					{ name: "宜山路地铁站", category: "公共交通", distanceM: 76 },
					{ name: "星巴克", category: "咖啡茶饮", distanceM: 112 },
					{ name: "宜山路地铁站", category: "公共交通", distanceM: 140 },
					{ name: "华鑫天地", category: "商店", distanceM: 223 },
				],
				placeLabel: "公司",
				locationTimezone: "Asia/Shanghai",
			},
			visits: [
				{
					id: "visit:1",
					arrivalAt: now - 90 * 60_000,
					departureAt: null,
					latitude: 31.1712345,
					longitude: 121.4012345,
					horizontalAccuracyM: 35,
					country: "中国",
					region: "上海市",
					city: "上海市",
					district: "徐汇区",
					street: "宜山路",
					landmark: "漕河泾开发区",
					nearbyPlaces: [
						{ name: "宜山路地铁站", category: "公共交通", distanceM: 76 },
					],
					placeLabel: "公司",
					locationTimezone: "Asia/Shanghai",
				},
			],
		};
		const gz = await gzipBytes(
			new TextEncoder().encode(JSON.stringify(reportBody)),
		);
		const repRes = await h.fetchWorker("/api/location/report", {
			method: "POST",
			headers: {
				Authorization: `Bearer ${dev.deviceToken}`,
				"Content-Type": "application/json",
				"Content-Encoding": "gzip",
			},
			body: gz as unknown as BodyInit,
		});
		assert.equal(repRes.status, 200);

		// 4. Key-URL agent without location forces locationPrecision="area"
		const healthOnlyRes = await h.fetchWorker("/api/agents/key-url", {
			method: "POST",
			headers: {
				Origin: "https://healthlens.example.com",
				Cookie: user.cookie,
				"Content-Type": "application/json",
			},
			body: JSON.stringify({
				displayName: "HealthOnly",
				allowedCategories: ["heart"],
				canRequestSync: true,
				locationPrecision: "exact",
			}),
		});
		const healthOnly = (await healthOnlyRes.json()) as {
			id: string;
			connectorUrl: string;
		};
		const healthMcpPath = new URL(healthOnly.connectorUrl).pathname;

		// HealthOnly is blocked from get_location_context and request_data_sync(["location"])
		const deniedLoc = await parseMcpSseOrJson(
			await h.fetchWorker(healthMcpPath, {
				method: "POST",
				headers: {
					"Content-Type": "application/json",
					Accept: "application/json, text/event-stream",
				},
				body: JSON.stringify({
					jsonrpc: "2.0",
					id: 1,
					method: "tools/call",
					params: { name: "get_location_context", arguments: {} },
				}),
			}),
		);
		assert.equal(deniedLoc.result.isError, true);
		assert.match(deniedLoc.result.content[0]?.text ?? "", /位置与停留/);

		const deniedSyncLoc = await parseMcpSseOrJson(
			await h.fetchWorker(healthMcpPath, {
				method: "POST",
				headers: {
					"Content-Type": "application/json",
					Accept: "application/json, text/event-stream",
				},
				body: JSON.stringify({
					jsonrpc: "2.0",
					id: 2,
					method: "tools/call",
					params: {
						name: "request_data_sync",
						arguments: { categories: ["location"] },
					},
				}),
			}),
		);
		assert.equal(deniedSyncLoc.result.isError, true);

		// HealthOnly overview omits location completely
		const healthOv = await parseMcpSseOrJson(
			await h.fetchWorker(healthMcpPath, {
				method: "POST",
				headers: {
					"Content-Type": "application/json",
					Accept: "application/json, text/event-stream",
				},
				body: JSON.stringify({
					jsonrpc: "2.0",
					id: 3,
					method: "tools/call",
					params: { name: "get_health_overview", arguments: {} },
				}),
			}),
		);
		const healthOvObj = JSON.parse(healthOv.result.content[0]?.text ?? "{}");
		assert.equal("location" in healthOvObj, false);

		// 5. Area-only location agent (locationPrecision="area") gets city/district/placeLabel, NEVER street/landmark/nearby/coords
		const semRes = await h.fetchWorker("/api/agents/key-url", {
			method: "POST",
			headers: {
				Origin: "https://healthlens.example.com",
				Cookie: user.cookie,
				"Content-Type": "application/json",
			},
			body: JSON.stringify({
				displayName: "WeatherBot",
				allowedCategories: ["location"],
				canRequestSync: true,
				locationPrecision: "area",
			}),
		});
		const semAgent = (await semRes.json()) as {
			id: string;
			connectorUrl: string;
		};
		const semPath = new URL(semAgent.connectorUrl).pathname;

		const semLocRpc = await parseMcpSseOrJson(
			await h.fetchWorker(semPath, {
				method: "POST",
				headers: {
					"Content-Type": "application/json",
					Accept: "application/json, text/event-stream",
				},
				body: JSON.stringify({
					jsonrpc: "2.0",
					id: 4,
					method: "tools/call",
					params: { name: "get_location_context", arguments: {} },
				}),
			}),
		);
		const semLoc = JSON.parse(semLocRpc.result.content[0]?.text ?? "{}");
		assert.equal(semLoc.hasLocation, true);
		assert.equal(semLoc.precision, "area");
		assert.equal(semLoc.current.city, "上海市");
		assert.equal(semLoc.current.district, "徐汇区");
		assert.equal(semLoc.current.placeLabel, "公司");
		assert.match(semLoc.freshness.recordedLocal, /\+08:00$/);
		assert.equal(semLoc.freshness.isStale, false);
		assert.equal(typeof semLoc.freshness.ageMinutes, "number");
		assert.equal("latitude" in semLoc.current, false);
		assert.equal("longitude" in semLoc.current, false);
		assert.equal("horizontalAccuracyM" in semLoc.current, false);
		assert.equal("street" in semLoc.current, false);
		assert.equal("landmark" in semLoc.current, false);
		assert.equal("nearbyPlaces" in semLoc.current, false);
		assert.equal(semLoc.recentVisits.length, 1);
		assert.equal(semLoc.recentVisits[0].isOngoing, true);
		assert.match(semLoc.recentVisits[0].arrivalLocal, /\+08:00$/);
		assert.equal("latitude" in semLoc.recentVisits[0], false);
		assert.equal("street" in semLoc.recentVisits[0], false);
		assert.equal("landmark" in semLoc.recentVisits[0], false);
		assert.equal("nearbyPlaces" in semLoc.recentVisits[0], false);

		// 6a. PATCH agent to "landmark" -> exposes street, landmark & 10m-rounded sorted nearbyPlaces, NEVER raw coords
		const patchLandmarkRes = await h.fetchWorker(`/api/agents/${semAgent.id}`, {
			method: "PATCH",
			headers: {
				Origin: "https://healthlens.example.com",
				Cookie: user.cookie,
				"Content-Type": "application/json",
			},
			body: JSON.stringify({
				allowedCategories: ["location"],
				locationPrecision: "landmark",
			}),
		});
		assert.equal(patchLandmarkRes.status, 200);
		const patchedLandmark = (await patchLandmarkRes.json()) as {
			agent: { locationPrecision: string };
		};
		assert.equal(patchedLandmark.agent.locationPrecision, "landmark");

		const landmarkLocRpc = await parseMcpSseOrJson(
			await h.fetchWorker(semPath, {
				method: "POST",
				headers: {
					"Content-Type": "application/json",
					Accept: "application/json, text/event-stream",
				},
				body: JSON.stringify({
					jsonrpc: "2.0",
					id: 41,
					method: "tools/call",
					params: { name: "get_location_context", arguments: {} },
				}),
			}),
		);
		const landmarkLoc = JSON.parse(
			landmarkLocRpc.result.content[0]?.text ?? "{}",
		);
		assert.equal(landmarkLoc.precision, "landmark");
		assert.equal(landmarkLoc.current.street, "宜山路");
		assert.equal(landmarkLoc.current.landmark, "漕河泾开发区");
		assert.deepEqual(landmarkLoc.current.nearbyPlaces, [
			{ name: "宜山路地铁站", category: "公共交通", distanceM: 80 },
			{ name: "星巴克", category: "咖啡茶饮", distanceM: 110 },
			{ name: "漕河泾公园", category: "公园", distanceM: 180 },
			{ name: "华鑫天地", category: "商店", distanceM: 220 },
		]);
		assert.equal("latitude" in landmarkLoc.current, false);
		assert.equal("longitude" in landmarkLoc.current, false);
		assert.equal("horizontalAccuracyM" in landmarkLoc.current, false);
		assert.equal(landmarkLoc.recentVisits[0].street, "宜山路");
		assert.equal(landmarkLoc.recentVisits[0].landmark, "漕河泾开发区");
		assert.equal("latitude" in landmarkLoc.recentVisits[0], false);

		// 6b. PATCH agent to "exact" -> exposes rounded coords alongside street/landmark/nearbyPlaces
		const patchExactRes = await h.fetchWorker(`/api/agents/${semAgent.id}`, {
			method: "PATCH",
			headers: {
				Origin: "https://healthlens.example.com",
				Cookie: user.cookie,
				"Content-Type": "application/json",
			},
			body: JSON.stringify({
				allowedCategories: ["location"],
				locationPrecision: "exact",
			}),
		});
		assert.equal(patchExactRes.status, 200);
		const patched = (await patchExactRes.json()) as {
			agent: { locationPrecision: string };
		};
		assert.equal(patched.agent.locationPrecision, "exact");

		const exactLocRpc = await parseMcpSseOrJson(
			await h.fetchWorker(semPath, {
				method: "POST",
				headers: {
					"Content-Type": "application/json",
					Accept: "application/json, text/event-stream",
				},
				body: JSON.stringify({
					jsonrpc: "2.0",
					id: 5,
					method: "tools/call",
					params: { name: "get_location_context", arguments: {} },
				}),
			}),
		);
		const exactLoc = JSON.parse(exactLocRpc.result.content[0]?.text ?? "{}");
		assert.equal(exactLoc.precision, "exact");
		assert.equal(exactLoc.current.latitude, 31.171235);
		assert.equal(exactLoc.current.longitude, 121.401235);
		assert.equal(exactLoc.current.horizontalAccuracyM, 28.4);
		assert.equal(exactLoc.current.street, "宜山路");
		assert.equal(exactLoc.current.landmark, "漕河泾开发区");
		assert.equal(exactLoc.current.nearbyPlaces.length, 4);
		assert.equal(exactLoc.recentVisits[0].latitude, 31.171235);

		// Removing location via PATCH automatically resets locationPrecision to "area"
		const dropLocRes = await h.fetchWorker(`/api/agents/${semAgent.id}`, {
			method: "PATCH",
			headers: {
				Origin: "https://healthlens.example.com",
				Cookie: user.cookie,
				"Content-Type": "application/json",
			},
			body: JSON.stringify({
				allowedCategories: ["activity"],
				locationPrecision: "exact",
			}),
		});
		const dropped = (await dropLocRes.json()) as {
			agent: { locationPrecision: string };
		};
		assert.equal(dropped.agent.locationPrecision, "area");

		// 7. OAuth 2.1 consent approving ONLY location with "landmark" precision (street + nearby, no coords)
		const regRes = await h.fetchWorker("/oauth/register", {
			method: "POST",
			headers: { "Content-Type": "application/json" },
			body: JSON.stringify({
				client_name: "TravelHelper",
				redirect_uris: ["https://travel.example.com/cb"],
				grant_types: ["authorization_code", "refresh_token"],
				response_types: ["code"],
				token_endpoint_auth_method: "none",
			}),
		});
		const client = (await regRes.json()) as { client_id: string };
		const verifier =
			"verifier-location-only-0123456789abcdefghijklmnopqrstuvwxyz";
		const challenge = await pkceChallenge(verifier);
		const consentRes = await h.fetchWorker(
			`/authorize?response_type=code&client_id=${encodeURIComponent(client.client_id)}&redirect_uri=${encodeURIComponent("https://travel.example.com/cb")}&code_challenge=${encodeURIComponent(challenge)}&code_challenge_method=S256&state=loc1`,
			{ headers: { Cookie: user.cookie } },
		);
		const consentHtml = await consentRes.text();
		assert.match(consentHtml, /允许读取位置与停留/);
		assert.match(consentHtml, /街道与附近地标/);
		const handle = /name="handle"\s+value="([^"]+)"/.exec(consentHtml)?.[1];
		assert.ok(handle);
		const consentCookie = (consentRes.headers.get("set-cookie") ?? "").split(
			";",
		)[0];

		const form = new URLSearchParams();
		form.set("handle", handle);
		form.set("decision", "approve");
		form.append("category", "location");
		form.set("locationPrecision", "landmark");
		const approveRes = await h.fetchWorker("/authorize", {
			method: "POST",
			headers: {
				Cookie: [user.cookie, consentCookie].filter(Boolean).join("; "),
				"Content-Type": "application/x-www-form-urlencoded",
			},
			body: form.toString(),
		});
		assert.equal(approveRes.status, 302);
		const code = new URL(
			approveRes.headers.get("location") ?? "",
		).searchParams.get("code");
		assert.ok(code);

		const tokenRes = await h.fetchWorker("/oauth/token", {
			method: "POST",
			headers: { "Content-Type": "application/x-www-form-urlencoded" },
			body: new URLSearchParams({
				grant_type: "authorization_code",
				code,
				client_id: client.client_id,
				redirect_uri: "https://travel.example.com/cb",
				code_verifier: verifier,
			}).toString(),
		});
		const tokens = (await tokenRes.json()) as { access_token: string };
		const oauthHeaders = {
			Authorization: `Bearer ${tokens.access_token}`,
			"Content-Type": "application/json",
			Accept: "application/json, text/event-stream",
		};
		const oauthLoc = await parseMcpSseOrJson(
			await h.fetchWorker("/mcp", {
				method: "POST",
				headers: oauthHeaders,
				body: JSON.stringify({
					jsonrpc: "2.0",
					id: 6,
					method: "tools/call",
					params: { name: "get_location_context", arguments: {} },
				}),
			}),
		);
		const oauthLocData = JSON.parse(oauthLoc.result.content[0]?.text ?? "{}");
		assert.equal(oauthLocData.precision, "landmark");
		assert.equal(oauthLocData.current.city, "上海市");
		assert.equal(oauthLocData.current.street, "宜山路");
		assert.equal(oauthLocData.current.landmark, "漕河泾开发区");
		assert.equal(oauthLocData.current.nearbyPlaces.length, 4);
		assert.equal("latitude" in oauthLocData.current, false);

		// Pure-location OAuth client cannot read sleep
		const deniedSleep = await parseMcpSseOrJson(
			await h.fetchWorker("/mcp", {
				method: "POST",
				headers: oauthHeaders,
				body: JSON.stringify({
					jsonrpc: "2.0",
					id: 7,
					method: "tools/call",
					params: { name: "analyze_sleep", arguments: {} },
				}),
			}),
		);
		assert.equal(deniedSleep.result.isError, true);
	});

	it("stores only latest single row with no R2 trajectory, prunes visits, protects against out-of-order reports, and wipes cleanly", async () => {
		const h = createTestHarness();
		const user = await createSignedInUser(h, "storageuser");
		const dev = await pairTestDevice(h, user.cookie);
		const now = Date.now();

		// Seed a health metric first to verify category delete does not affect health
		await h.fetchWorker("/api/sync/upload", {
			method: "POST",
			headers: {
				Authorization: `Bearer ${dev.deviceToken}`,
				"Content-Type": "application/json",
			},
			body: JSON.stringify({
				batchId: "health-seed-1",
				categories: ["activity"],
				dailyMetrics: [
					{
						date: "2026-12-22",
						metric: "steps",
						unit: "步",
						sum: 5200,
						sampleCount: 10,
					},
				],
			}),
		});
		const r2CountBefore = h.r2.objects.size;
		const devBefore = await h.env.DB.prepare(
			"SELECT last_sync_at FROM devices WHERE id = ?",
		)
			.bind(dev.deviceId)
			.first<{ last_sync_at: number | null }>();

		// Report location #1 (newer)
		await h.fetchWorker("/api/location/report", {
			method: "POST",
			headers: {
				Authorization: `Bearer ${dev.deviceToken}`,
				"Content-Type": "application/json",
			},
			body: JSON.stringify({
				current: {
					recordedAt: now - 60_000,
					source: "significant_change",
					latitude: 30.2741,
					longitude: 120.1551,
					city: "杭州市",
					district: "西湖区",
				},
			}),
		});

		// Report location #2 (out-of-order 10 minutes older without syncRequestId -> ignored)
		await h.fetchWorker("/api/location/report", {
			method: "POST",
			headers: {
				Authorization: `Bearer ${dev.deviceToken}`,
				"Content-Type": "application/json",
			},
			body: JSON.stringify({
				current: {
					recordedAt: now - 11 * 60_000,
					source: "significant_change",
					latitude: 31.2304,
					longitude: 121.4737,
					city: "上海市",
					district: "黄浦区",
				},
			}),
		});

		const latestRow = await h.env.DB.prepare(
			"SELECT city FROM location_latest WHERE user_id = ?",
		)
			.bind(user.userId)
			.first<{ city: string }>();
		assert.equal(latestRow?.city, "杭州市");

		// Confirm single row, zero new R2 objects, zero new sync_batches, unchanged devices.last_sync_at
		const rowCount = await h.env.DB.prepare(
			"SELECT COUNT(*) AS cnt FROM location_latest WHERE user_id = ?",
		)
			.bind(user.userId)
			.first<{ cnt: number }>();
		assert.equal(rowCount?.cnt, 1);
		assert.equal(h.r2.objects.size, r2CountBefore);
		const devAfter = await h.env.DB.prepare(
			"SELECT last_sync_at FROM devices WHERE id = ?",
		)
			.bind(dev.deviceId)
			.first<{ last_sync_at: number | null }>();
		assert.equal(devAfter?.last_sync_at, devBefore?.last_sync_at);

		// Upload 12 visits (in two calls) + 1 expired visit (> 7 days) -> pruned to latest 10 within 7 days
		const visitsBatch1 = Array.from({ length: 8 }, (_, idx) => ({
			id: `v-${idx}`,
			arrivalAt: now - (idx + 1) * 3_600_000,
			departureAt: now - idx * 3_600_000,
			latitude: 30.27 + idx * 0.001,
			longitude: 120.15,
			city: "杭州市",
		}));
		visitsBatch1.push({
			id: "v-expired",
			arrivalAt: now - 9 * 86_400_000,
			departureAt: now - 9 * 86_400_000 + 3_600_000,
			latitude: 30.2,
			longitude: 120.1,
			city: "杭州市",
		});
		await h.fetchWorker("/api/location/report", {
			method: "POST",
			headers: {
				Authorization: `Bearer ${dev.deviceToken}`,
				"Content-Type": "application/json",
			},
			body: JSON.stringify({ visits: visitsBatch1 }),
		});
		const visitsBatch2 = Array.from({ length: 4 }, (_, idx) => ({
			id: `v-new-${idx}`,
			arrivalAt: now - (idx + 1) * 600_000,
			departureAt: null,
			latitude: 30.28,
			longitude: 120.16,
			city: "杭州市",
		}));
		await h.fetchWorker("/api/location/report", {
			method: "POST",
			headers: {
				Authorization: `Bearer ${dev.deviceToken}`,
				"Content-Type": "application/json",
			},
			body: JSON.stringify({ visits: visitsBatch2 }),
		});

		const visitCount = await h.env.DB.prepare(
			"SELECT COUNT(*) AS cnt FROM location_visits WHERE user_id = ?",
		)
			.bind(user.userId)
			.first<{ cnt: number }>();
		assert.equal(visitCount?.cnt, 10);
		const expiredRow = await h.env.DB.prepare(
			"SELECT id FROM location_visits WHERE user_id = ? AND id = 'v-expired'",
		)
			.bind(user.userId)
			.first();
		assert.equal(expiredRow, null);

		// clearVisits wipes visits while preserving location_latest
		await h.fetchWorker("/api/location/report", {
			method: "POST",
			headers: {
				Authorization: `Bearer ${dev.deviceToken}`,
				"Content-Type": "application/json",
			},
			body: JSON.stringify({ clearVisits: true }),
		});
		const afterClear = await h.env.DB.prepare(
			"SELECT COUNT(*) AS cnt FROM location_visits WHERE user_id = ?",
		)
			.bind(user.userId)
			.first<{ cnt: number }>();
		assert.equal(afterClear?.cnt, 0);
		const stillLatest = await h.env.DB.prepare(
			"SELECT city FROM location_latest WHERE user_id = ?",
		)
			.bind(user.userId)
			.first<{ city: string }>();
		assert.equal(stillLatest?.city, "杭州市");

		// DELETE /api/data/categories/location wipes location_latest without touching activity steps
		const wipeRes = await h.fetchWorker("/api/data/categories/location", {
			method: "DELETE",
			headers: {
				Origin: "https://healthlens.example.com",
				Cookie: user.cookie,
			},
		});
		assert.equal(wipeRes.status, 200);
		const afterWipe = await h.env.DB.prepare(
			"SELECT * FROM location_latest WHERE user_id = ?",
		)
			.bind(user.userId)
			.first();
		assert.equal(afterWipe, null);
		const stepsRow = await h.env.DB.prepare(
			"SELECT sum_value FROM metric_daily WHERE user_id = ? AND metric = 'steps'",
		)
			.bind(user.userId)
			.first<{ sum_value: number }>();
		assert.equal(stepsRow?.sum_value, 5200);
	});

	it("sends silent APNs location refresh independently of HealthKit freshness and marks request completed on report", async () => {
		const h = createTestHarness();
		const user = await createSignedInUser(h, "pushloc");
		const dev = await pairTestDevice(h, user.cookie);

		await h.fetchWorker("/api/devices/current", {
			method: "PATCH",
			headers: {
				Authorization: `Bearer ${dev.deviceToken}`,
				"Content-Type": "application/json",
			},
			body: JSON.stringify({
				apnsToken:
					"abcdef0123456789abcdef0123456789abcdef0123456789abcdef0123456789",
				apnsEnv: "sandbox",
				notificationAuth: "granted",
				enabledCategories: ["heart", "location"],
			}),
		});

		// Sync HealthKit right now so devices.last_sync_at is fresh (age 0 min),
		// while location_latest is 90 minutes stale.
		const now = Date.parse("2026-12-22T06:00:00Z");
		await h.env.DB.prepare("UPDATE devices SET last_sync_at = ? WHERE id = ?")
			.bind(now - 2 * 60_000, dev.deviceId)
			.run();
		await h.env.DB.prepare(
			`INSERT INTO location_latest (
				user_id, device_id, source, recorded_at, latitude, longitude, city, updated_at
			) VALUES (?, ?, 'significant_change', ?, 31.23, 121.47, '上海市', ?)`,
		)
			.bind(user.userId, dev.deviceId, now - 90 * 60_000, now - 90 * 60_000)
			.run();

		const keyRes = await h.fetchWorker("/api/agents/key-url", {
			method: "POST",
			headers: {
				Origin: "https://healthlens.example.com",
				Cookie: user.cookie,
				"Content-Type": "application/json",
			},
			body: JSON.stringify({
				displayName: "Assistant",
				allowedCategories: ["heart", "location"],
				canRequestSync: true,
				canNotifyUser: true,
			}),
		});
		const keyData = (await keyRes.json()) as {
			id: string;
			connectorUrl: string;
		};
		const userRow = await h.env.DB.prepare("SELECT * FROM users WHERE id = ?")
			.bind(user.userId)
			.first<UserRow>();
		const grantRow = await h.env.DB.prepare(
			"SELECT * FROM agent_grants WHERE id = ?",
		)
			.bind(keyData.id)
			.first<AgentGrantRow>();
		assert.ok(userRow && grantRow);

		const sent: Array<{ body: Record<string, unknown> }> = [];
		const apns = new ApnsPushProvider(
			{
				key: await generateTestP8Pem(),
				keyId: "KEYLOC0001",
				teamId: "TEAMLOC001",
				topic: "cn.ccrui.healthlens",
			},
			async (_url, init) => {
				sent.push({ body: JSON.parse(String(init?.body ?? "{}")) });
				return new Response("", { status: 200 });
			},
		);

		// Location-only refresh ignores fresh HealthKit timestamp and sends silent push with categories=["location"] & notifyIfLocked=false
		const reqRes = await requestActiveSync(h.env, {
			user: userRow,
			grant: grantRow,
			initiatorLabel: "Assistant",
			maxAgeMinutes: 30,
			categories: ["location"],
			notifyIfLocked: true,
			pushProvider: apns,
			nowMs: now,
		});
		assert.equal(reqRes.alreadyFresh, false);
		assert.equal(reqRes.ageMinutes, 90);
		assert.equal(reqRes.syncRequest?.status, "silent_sent");
		assert.equal(sent.length, 1);
		const hl = sent[0]?.body.hl as {
			categories: string[];
			notifyIfLocked: boolean;
			syncRequestId: string;
		};
		assert.deepEqual(hl.categories, ["location"]);
		assert.equal(hl.notifyIfLocked, false);

		// Device wakes in background (even while locked) and reports fresh location with syncRequestId
		const reportRes = await h.fetchWorker("/api/location/report", {
			method: "POST",
			headers: {
				Authorization: `Bearer ${dev.deviceToken}`,
				"Content-Type": "application/json",
			},
			body: JSON.stringify({
				syncRequestId: hl.syncRequestId,
				current: {
					recordedAt: now + 3_000,
					source: "on_demand",
					latitude: 31.2304,
					longitude: 121.4737,
					city: "上海市",
					district: "黄浦区",
					placeLabel: "家",
				},
			}),
		});
		assert.equal(reportRes.status, 200);

		const syncRow = await h.env.DB.prepare(
			"SELECT status, note FROM sync_requests WHERE id = ?",
		)
			.bind(hl.syncRequestId)
			.first<{ status: string; note: string }>();
		assert.equal(syncRow?.status, "completed");
		assert.match(syncRow?.note ?? "", /已刷新最新位置/);

		// Immediate second location-only refresh sees fresh location and returns alreadyFresh=true
		const req2 = await requestActiveSync(h.env, {
			user: userRow,
			grant: grantRow,
			initiatorLabel: "Assistant",
			maxAgeMinutes: 30,
			categories: ["location"],
			notifyIfLocked: false,
			pushProvider: apns,
			nowMs: now + 60_000,
		});
		assert.equal(req2.alreadyFresh, true);
		assert.equal(sent.length, 1);
	});

	it("migrates populated v4 location and agent grant rows cleanly to Migration v5", async () => {
		const db = createSqliteD1();
		await db
			.prepare(
				`CREATE TABLE IF NOT EXISTS schema_migrations (
					version INTEGER PRIMARY KEY,
					applied_at INTEGER NOT NULL
				)`,
			)
			.run();
		for (const m of MIGRATIONS.filter((x) => x.version <= 4)) {
			await db.batch([
				...m.statements.map((sql) => db.prepare(sql)),
				db
					.prepare(
						"INSERT INTO schema_migrations (version, applied_at) VALUES (?, ?)",
					)
					.bind(m.version, 1000),
			]);
		}

		await db
			.prepare(
				`INSERT INTO users (id, username, password_hash, created_at, updated_at)
				 VALUES ('u-v4', 'v4user', 'hash', 1000, 1000)`,
			)
			.run();
		await db
			.prepare(
				`INSERT INTO agent_grants (id, user_id, kind, display_name, allowed_categories_json, can_read_exact_location, created_at)
				 VALUES ('g-exact', 'u-v4', 'key_url', 'ExactBot', '["location"]', 1, 1000),
				        ('g-area', 'u-v4', 'key_url', 'AreaBot', '["location"]', 0, 1000)`,
			)
			.run();
		await db
			.prepare(
				`INSERT INTO location_latest (user_id, source, recorded_at, latitude, longitude, locality_detail, updated_at)
				 VALUES ('u-v4', 'manual', 2000, 31.23, 121.47, '漕河泾开发区', 2000)`,
			)
			.run();

		await ensureSchema(db);

		const userRow = await db
			.prepare("SELECT data_epoch FROM users WHERE id = 'u-v4'")
			.first<{ data_epoch: number }>();
		assert.equal(userRow?.data_epoch, 1);

		const grants = await db
			.prepare(
				"SELECT id, location_precision FROM agent_grants WHERE user_id = 'u-v4' ORDER BY id",
			)
			.all<{ id: string; location_precision: string }>();
		assert.deepEqual(grants.results, [
			{ id: "g-area", location_precision: "area" },
			{ id: "g-exact", location_precision: "exact" },
		]);

		const latest = await db
			.prepare(
				"SELECT street, landmark, nearby_places_json FROM location_latest WHERE user_id = 'u-v4'",
			)
			.first<{
				street: string | null;
				landmark: string | null;
				nearby_places_json: string;
			}>();
		assert.equal(latest?.street, null);
		assert.equal(latest?.landmark, "漕河泾开发区");
		assert.equal(latest?.nearby_places_json, "[]");
	});
});
