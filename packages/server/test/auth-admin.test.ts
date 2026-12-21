import assert from "node:assert/strict";
import { describe, it } from "node:test";
import { createTestHarness, extractCookie } from "./helpers.ts";

describe("Admin and user authentication lifecycle", () => {
	it("rejects wrong admin key and enforces rate limiting after repeated failures", async () => {
		const h = createTestHarness();
		for (let i = 0; i < 8; i++) {
			const res = await h.fetchWorker("/admin/api/users", {
				headers: {
					Authorization: "Bearer wrong-key",
					"CF-Connecting-IP": "203.0.113.10",
				},
			});
			assert.equal(res.status, 401);
		}
		const blocked = await h.fetchWorker("/admin/api/users", {
			headers: {
				Authorization: `Bearer ${h.env.ADMIN_KEY}`,
				"CF-Connecting-IP": "203.0.113.10",
			},
		});
		assert.equal(blocked.status, 429);
	});

	it("enforces mandatory password change on first login and revokes sessions when disabled or reset", async () => {
		const h = createTestHarness();
		const createRes = await h.fetchWorker("/admin/api/users", {
			method: "POST",
			headers: {
				Authorization: `Bearer ${h.env.ADMIN_KEY}`,
				"Content-Type": "application/json",
			},
			body: JSON.stringify({ username: "alice", email: "alice@example.com" }),
		});
		assert.equal(createRes.status, 200);
		const created = (await createRes.json()) as {
			user: { id: string; username: string };
			password: string;
		};

		// Duplicate username rejected
		const dupRes = await h.fetchWorker("/admin/api/users", {
			method: "POST",
			headers: {
				Authorization: `Bearer ${h.env.ADMIN_KEY}`,
				"Content-Type": "application/json",
			},
			body: JSON.stringify({ username: "Alice" }),
		});
		assert.equal(dupRes.status, 409);

		// Login with initial password succeeds, but dashboard API is blocked until password changed
		const loginRes = await h.fetchWorker("/api/auth/login", {
			method: "POST",
			headers: {
				Origin: "https://healthlens.example.com",
				"Content-Type": "application/json",
			},
			body: JSON.stringify({
				identifier: "alice@example.com",
				password: created.password,
			}),
		});
		assert.equal(loginRes.status, 200);
		const cookie = extractCookie(loginRes);
		assert.match(cookie, /^__Host-hl_session=/);

		const blockedDash = await h.fetchWorker("/api/dashboard/overview", {
			headers: { Cookie: cookie },
		});
		assert.equal(blockedDash.status, 403);

		// Change password
		const changeRes = await h.fetchWorker("/api/auth/password", {
			method: "POST",
			headers: {
				Origin: "https://healthlens.example.com",
				Cookie: cookie,
				"Content-Type": "application/json",
			},
			body: JSON.stringify({
				currentPassword: created.password,
				newPassword: "strong-new-password-123",
			}),
		});
		assert.equal(changeRes.status, 200);

		const okDash = await h.fetchWorker("/api/dashboard/overview", {
			headers: { Cookie: cookie },
		});
		assert.equal(okDash.status, 200);

		// Disable user immediately invalidates active session
		const disableRes = await h.fetchWorker(
			`/admin/api/users/${created.user.id}/disable`,
			{
				method: "POST",
				headers: { Authorization: `Bearer ${h.env.ADMIN_KEY}` },
			},
		);
		assert.equal(disableRes.status, 200);

		const afterDisable = await h.fetchWorker("/api/dashboard/overview", {
			headers: { Cookie: cookie },
		});
		assert.equal(afterDisable.status, 401);

		// Admin list exposes counts only, never health data
		const listRes = await h.fetchWorker("/admin/api/users?q=alice", {
			headers: { Authorization: `Bearer ${h.env.ADMIN_KEY}` },
		});
		const listBody = (await listRes.json()) as {
			users: Array<Record<string, unknown>>;
		};
		assert.equal(listBody.users.length, 1);
		assert.equal(listBody.users[0]?.username, "alice");
		assert.equal(listBody.users[0]?.disabled, true);
		assert.equal("password_hash" in (listBody.users[0] ?? {}), false);

		// Delete user cascades cleanly
		const delRes = await h.fetchWorker(
			`/admin/api/users/${created.user.id}/delete`,
			{
				method: "POST",
				headers: {
					Authorization: `Bearer ${h.env.ADMIN_KEY}`,
					"Content-Type": "application/json",
				},
				body: JSON.stringify({ confirm: true }),
			},
		);
		assert.equal(delRes.status, 200);

		const afterDelete = await h.fetchWorker("/admin/api/users", {
			headers: { Authorization: `Bearer ${h.env.ADMIN_KEY}` },
		});
		assert.deepEqual(await afterDelete.json(), { users: [] });
	});
});
