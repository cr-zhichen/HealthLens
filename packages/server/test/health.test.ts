import assert from "node:assert/strict";
import { describe, it } from "node:test";
import worker, { SERVICE_NAME, SERVICE_VERSION } from "../src/index.ts";

function createTestEnv(assetResponse = new Response("<html>ok</html>")) {
	const assetRequests: string[] = [];
	const env = {
		ASSETS: {
			async fetch(input: RequestInfo | URL): Promise<Response> {
				const url =
					typeof input === "string"
						? input
						: input instanceof URL
							? input.href
							: input.url;
				assetRequests.push(url);
				return assetResponse.clone();
			},
		},
	} as unknown as Env;

	return { env, assetRequests };
}

describe("HealthLens Worker", () => {
	it("returns health metadata on GET /api/health", async () => {
		const { env, assetRequests } = createTestEnv();
		const response = await worker.fetch(
			new Request("https://healthlens.example.com/api/health"),
			env,
		);

		assert.equal(response.status, 200);
		assert.match(
			response.headers.get("content-type") ?? "",
			/application\/json/,
		);
		assert.deepEqual(await response.json(), {
			ok: true,
			service: SERVICE_NAME,
			version: SERVICE_VERSION,
		});
		assert.deepEqual(assetRequests, []);
	});

	it("returns 404 JSON for unknown API routes without falling back to static assets", async () => {
		const { env, assetRequests } = createTestEnv();
		const response = await worker.fetch(
			new Request("https://healthlens.example.com/api/unknown"),
			env,
		);

		assert.equal(response.status, 404);
		assert.deepEqual(await response.json(), {
			error: "not_found",
			message: "接口不存在",
		});
		assert.deepEqual(assetRequests, []);
	});

	it("returns 404 JSON when /api/health is called with a non-GET method", async () => {
		const { env, assetRequests } = createTestEnv();
		const response = await worker.fetch(
			new Request("https://healthlens.example.com/api/health", {
				method: "POST",
			}),
			env,
		);

		assert.equal(response.status, 404);
		assert.deepEqual(assetRequests, []);
	});

	it("forwards non-API routes to static assets", async () => {
		const { env, assetRequests } = createTestEnv(
			new Response("<h1>HealthLens</h1>", {
				headers: { "content-type": "text/html; charset=utf-8" },
			}),
		);
		const response = await worker.fetch(
			new Request("https://healthlens.example.com/"),
			env,
		);

		assert.equal(response.status, 200);
		assert.equal(await response.text(), "<h1>HealthLens</h1>");
		assert.deepEqual(assetRequests, ["https://healthlens.example.com/"]);
	});
});
