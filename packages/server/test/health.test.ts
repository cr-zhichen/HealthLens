import assert from "node:assert/strict";
import { describe, it } from "node:test";
import { SERVICE_NAME, SERVICE_VERSION } from "../src/constants.ts";
import { createTestHarness } from "./helpers.ts";

describe("HealthLens Worker routing", () => {
	it("returns health metadata on GET /api/health", async () => {
		const { fetchWorker, assetRequests } = createTestHarness();
		const response = await fetchWorker("/api/health");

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

	it("returns 15 canonical categories (11 health + 4 optional context) on GET /api/meta", async () => {
		const { fetchWorker } = createTestHarness();
		const response = await fetchWorker("/api/meta");
		assert.equal(response.status, 200);
		const body = (await response.json()) as {
			categories: Array<{
				id: string;
				sensitive: boolean;
				defaultEnabled: boolean;
			}>;
		};
		assert.equal(body.categories.length, 15);
		for (const sensitiveId of [
			"cycle",
			"location",
			"medications",
			"schedule",
			"alarms",
			"signals",
		]) {
			const meta = body.categories.find((c) => c.id === sensitiveId);
			assert.equal(meta?.sensitive, true, `${sensitiveId} should be sensitive`);
			assert.equal(
				meta?.defaultEnabled,
				false,
				`${sensitiveId} should default to disabled`,
			);
		}
	});

	it("returns 404 JSON for unknown API routes without falling back to static assets", async () => {
		const { fetchWorker, assetRequests } = createTestHarness();
		const response = await fetchWorker("/api/unknown");
		assert.equal(response.status, 404);
		assert.deepEqual(assetRequests, []);
	});

	it("forwards SPA routes (/ and /admin) to static assets", async () => {
		const { fetchWorker, assetRequests } = createTestHarness();
		const home = await fetchWorker("/");
		const admin = await fetchWorker("/admin");

		assert.equal(home.status, 200);
		assert.equal(admin.status, 200);
		assert.deepEqual(assetRequests, [
			"https://healthlens.example.com/",
			"https://healthlens.example.com/admin",
		]);
	});
});
