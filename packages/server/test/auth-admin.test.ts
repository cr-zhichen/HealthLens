import assert from "node:assert/strict";
import { describe, it } from "node:test";
import { createTestHarness, extractCookie } from "./helpers.ts";

const ORIGIN = "https://healthlens.example.com";

function extractEmailCode(text: string): string {
	const match = text.match(/验证码：([0-9A-Z]{4}-[0-9A-Z]{4})/);
	assert.ok(match?.[1], `邮件正文中未找到验证码: ${text}`);
	return match[1];
}

describe("Admin and user authentication lifecycle", () => {
	it("enforces admin IP rate limit (20 failures/15m) and resets count on valid login", async () => {
		const h = createTestHarness();

		// IP A: 19 次失败未达上限，随后正确密钥通过并清空计数
		for (let i = 0; i < 19; i++) {
			const res = await h.fetchWorker("/admin/api/users", {
				headers: {
					Authorization: "Bearer wrong-key",
					"CF-Connecting-IP": "198.51.100.10",
				},
			});
			assert.equal(res.status, 401);
		}
		const okA = await h.fetchWorker("/admin/api/users", {
			headers: {
				Authorization: `Bearer ${h.env.ADMIN_KEY}`,
				"CF-Connecting-IP": "198.51.100.10",
			},
		});
		assert.equal(okA.status, 200);
		const failAfterClear = await h.fetchWorker("/admin/api/users", {
			headers: {
				Authorization: "Bearer wrong-key",
				"CF-Connecting-IP": "198.51.100.10",
			},
		});
		assert.equal(failAfterClear.status, 401);

		// IP B: 连续失败 20 次达到上限，之后即便正确密钥也返回 429
		for (let i = 0; i < 20; i++) {
			const res = await h.fetchWorker("/admin/api/users", {
				headers: {
					Authorization: "Bearer wrong-key",
					"CF-Connecting-IP": "198.51.100.20",
				},
			});
			assert.equal(res.status, 401);
		}
		const blocked = await h.fetchWorker("/admin/api/users", {
			headers: {
				Authorization: `Bearer ${h.env.ADMIN_KEY}`,
				"CF-Connecting-IP": "198.51.100.20",
			},
		});
		assert.equal(blocked.status, 429);

		// 其他独立 IP 不受影响
		const okOther = await h.fetchWorker("/admin/api/users", {
			headers: {
				Authorization: `Bearer ${h.env.ADMIN_KEY}`,
				"CF-Connecting-IP": "198.51.100.30",
			},
		});
		assert.equal(okOther.status, 200);
	});

	it("enforces per-account (10) and per-IP (20) login rate limits without clearing IP counter on success", async () => {
		const h = createTestHarness();
		const createRes = await h.fetchWorker("/admin/api/users", {
			method: "POST",
			headers: {
				Authorization: `Bearer ${h.env.ADMIN_KEY}`,
				"Content-Type": "application/json",
			},
			body: JSON.stringify({
				username: "rate-user",
				email: "rate-user@example.com",
			}),
		});
		const created = (await createRes.json()) as { password: string };

		// 同一账号跨 IP 连续失败 10 次（用户名与邮箱共用计数），即便换新 IP 用正确密码也返回 401
		for (let i = 0; i < 10; i++) {
			const res = await h.fetchWorker("/api/auth/login", {
				method: "POST",
				headers: {
					Origin: ORIGIN,
					"CF-Connecting-IP": `203.0.113.${10 + i}`,
					"Content-Type": "application/json",
				},
				body: JSON.stringify({
					identifier: i % 2 === 0 ? "rate-user" : "rate-user@example.com",
					password: "wrong-password-123",
				}),
			});
			assert.equal(res.status, 401);
		}
		const lockedByAccount = await h.fetchWorker("/api/auth/login", {
			method: "POST",
			headers: {
				Origin: ORIGIN,
				"CF-Connecting-IP": "203.0.113.99",
				"Content-Type": "application/json",
			},
			body: JSON.stringify({
				identifier: "rate-user",
				password: created.password,
			}),
		});
		assert.equal(lockedByAccount.status, 401);

		// 同一 IP 失败 19 次后成功登录其他账号，不应清空 IP 失败计数；再错 1 次达 20 次即 429
		const helperCreate = await h.fetchWorker("/admin/api/users", {
			method: "POST",
			headers: {
				Authorization: `Bearer ${h.env.ADMIN_KEY}`,
				"Content-Type": "application/json",
			},
			body: JSON.stringify({ username: "helper-user" }),
		});
		const helper = (await helperCreate.json()) as { password: string };
		const floodIp = "203.0.113.200";
		for (let i = 0; i < 19; i++) {
			const res = await h.fetchWorker("/api/auth/login", {
				method: "POST",
				headers: {
					Origin: ORIGIN,
					"CF-Connecting-IP": floodIp,
					"Content-Type": "application/json",
				},
				body: JSON.stringify({
					identifier: `missing-${i}`,
					password: "wrong-password",
				}),
			});
			assert.equal(res.status, 401);
		}
		const goodLoginSameIp = await h.fetchWorker("/api/auth/login", {
			method: "POST",
			headers: {
				Origin: ORIGIN,
				"CF-Connecting-IP": floodIp,
				"Content-Type": "application/json",
			},
			body: JSON.stringify({
				identifier: "helper-user",
				password: helper.password,
			}),
		});
		assert.equal(goodLoginSameIp.status, 200);

		const twentiethFail = await h.fetchWorker("/api/auth/login", {
			method: "POST",
			headers: {
				Origin: ORIGIN,
				"CF-Connecting-IP": floodIp,
				"Content-Type": "application/json",
			},
			body: JSON.stringify({
				identifier: "missing-20",
				password: "wrong-password",
			}),
		});
		assert.equal(twentiethFail.status, 401);

		const blockedByIp = await h.fetchWorker("/api/auth/login", {
			method: "POST",
			headers: {
				Origin: ORIGIN,
				"CF-Connecting-IP": floodIp,
				"Content-Type": "application/json",
			},
			body: JSON.stringify({
				identifier: "helper-user",
				password: helper.password,
			}),
		});
		assert.equal(blockedByIp.status, 429);
	});

	it("enforces mandatory password change on first login and revokes sessions when disabled, email changed, or deleted", async () => {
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
				Origin: ORIGIN,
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
				Origin: ORIGIN,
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

		// Admin updates user email -> invalidates active sessions
		const adminEmailRes = await h.fetchWorker(
			`/admin/api/users/${created.user.id}/email`,
			{
				method: "POST",
				headers: {
					Authorization: `Bearer ${h.env.ADMIN_KEY}`,
					"Content-Type": "application/json",
				},
				body: JSON.stringify({ email: "alice-new@example.com" }),
			},
		);
		assert.equal(adminEmailRes.status, 200);
		const afterEmailChange = await h.fetchWorker("/api/dashboard/overview", {
			headers: { Cookie: cookie },
		});
		assert.equal(afterEmailChange.status, 401);

		// Re-login with new email
		const relogin = await h.fetchWorker("/api/auth/login", {
			method: "POST",
			headers: { Origin: ORIGIN, "Content-Type": "application/json" },
			body: JSON.stringify({
				identifier: "alice-new@example.com",
				password: "strong-new-password-123",
			}),
		});
		assert.equal(relogin.status, 200);
		const newCookie = extractCookie(relogin);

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
			headers: { Cookie: newCookie },
		});
		assert.equal(afterDisable.status, 401);

		// Admin list exposes counts only, never health data
		const listRes = await h.fetchWorker("/admin/api/users?q=alice", {
			headers: { Authorization: `Bearer ${h.env.ADMIN_KEY}` },
		});
		const listBody = (await listRes.json()) as {
			users: Array<Record<string, unknown>>;
			emailAvailable: boolean;
			registrationOpen: boolean;
		};
		assert.equal(listBody.emailAvailable, false);
		assert.equal(listBody.registrationOpen, false);
		assert.equal(listBody.users.length, 1);
		assert.equal(listBody.users[0]?.username, "alice");
		assert.equal(listBody.users[0]?.email, "alice-new@example.com");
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
		const afterDeleteBody = (await afterDelete.json()) as {
			users: unknown[];
		};
		assert.deepEqual(afterDeleteBody.users, []);
	});

	it("supports email registration with cooldown, 5-attempt lockout, send-failure rollback, and anti-enumeration", async () => {
		// 未开启 ALLOW_REGISTRATION 时拒绝注册
		const closed = createTestHarness({
			emailFrom: "healthlens@mail.zzz.sd",
			allowRegistration: false,
			mockEmail: true,
		});
		const closedOpts = (await (
			await closed.fetchWorker("/api/auth/options")
		).json()) as { emailAvailable: boolean; registrationOpen: boolean };
		assert.deepEqual(closedOpts, {
			emailAvailable: true,
			registrationOpen: false,
		});
		const closedReg = await closed.fetchWorker(
			"/api/auth/email/register/start",
			{
				method: "POST",
				headers: { Origin: ORIGIN, "Content-Type": "application/json" },
				body: JSON.stringify({
					username: "blocked",
					email: "blocked@example.com",
					password: "password1234",
				}),
			},
		);
		assert.equal(closedReg.status, 403);

		// 开启外部注册
		const h = createTestHarness({
			emailFrom: "healthlens@mail.zzz.sd",
			allowRegistration: true,
			mockEmail: true,
		});
		const openOpts = (await (
			await h.fetchWorker("/api/auth/options")
		).json()) as { emailAvailable: boolean; registrationOpen: boolean };
		assert.deepEqual(openOpts, {
			emailAvailable: true,
			registrationOpen: true,
		});

		// 先创建一个已有用户
		await h.fetchWorker("/admin/api/users", {
			method: "POST",
			headers: {
				Authorization: `Bearer ${h.env.ADMIN_KEY}`,
				"Content-Type": "application/json",
			},
			body: JSON.stringify({
				username: "taken-user",
				email: "taken@example.com",
			}),
		});

		// 1. 用户名冲突直接返回 409，不触发发信
		const conflictRes = await h.fetchWorker("/api/auth/email/register/start", {
			method: "POST",
			headers: {
				Origin: ORIGIN,
				"CF-Connecting-IP": "203.0.113.10",
				"Content-Type": "application/json",
			},
			body: JSON.stringify({
				username: "taken-user",
				email: "fresh@example.com",
				password: "password1234",
			}),
		});
		assert.equal(conflictRes.status, 409);
		assert.equal(h.sentEmails.length, 0);

		// 2. 已占用邮箱发起注册返回 200 { flow }，但不发信（防枚举）
		const dupEmailRes = await h.fetchWorker("/api/auth/email/register/start", {
			method: "POST",
			headers: {
				Origin: ORIGIN,
				"CF-Connecting-IP": "203.0.113.11",
				"Content-Type": "application/json",
			},
			body: JSON.stringify({
				username: "other-name",
				email: "taken@example.com",
				password: "password1234",
			}),
		});
		assert.equal(dupEmailRes.status, 200);
		assert.equal(h.sentEmails.length, 0);

		// 3. 发信失败返回 503 并回滚冷却，恢复后立即可重新 start
		h.failRecipients.add("bob@example.com");
		const failSend = await h.fetchWorker("/api/auth/email/register/start", {
			method: "POST",
			headers: {
				Origin: ORIGIN,
				"CF-Connecting-IP": "203.0.113.12",
				"Content-Type": "application/json",
			},
			body: JSON.stringify({
				username: "bob.health",
				email: "bob@example.com",
				password: "bob-password-2026",
			}),
		});
		assert.equal(failSend.status, 503);

		h.failRecipients.delete("bob@example.com");
		const startRes = await h.fetchWorker("/api/auth/email/register/start", {
			method: "POST",
			headers: {
				Origin: ORIGIN,
				"CF-Connecting-IP": "203.0.113.12",
				"Content-Type": "application/json",
			},
			body: JSON.stringify({
				username: "bob.health",
				email: "bob@example.com",
				password: "bob-password-2026",
			}),
		});
		assert.equal(startRes.status, 200);
		const { flow } = (await startRes.json()) as { flow: string };
		assert.equal(h.sentEmails.length, 1);
		assert.equal(h.sentEmails[0]?.from, "healthlens@mail.zzz.sd");
		assert.equal(h.sentEmails[0]?.to, "bob@example.com");
		const firstCode = extractEmailCode(h.sentEmails[0]?.text ?? "");

		// 4. 60 秒冷却期内重发返回 429
		const fastResend = await h.fetchWorker("/api/auth/email/register/resend", {
			method: "POST",
			headers: {
				Origin: ORIGIN,
				"CF-Connecting-IP": "203.0.113.12",
				"Content-Type": "application/json",
			},
			body: JSON.stringify({ flow }),
		});
		assert.equal(fastResend.status, 429);

		// 5. 连续 5 次输错验证码后，第 6 次即便输对也锁定拒绝
		const wrongCode = firstCode === "0000-0000" ? "1111-1111" : "0000-0000";
		for (let i = 0; i < 5; i++) {
			const bad = await h.fetchWorker("/api/auth/email/register/finish", {
				method: "POST",
				headers: { Origin: ORIGIN, "Content-Type": "application/json" },
				body: JSON.stringify({ flow, code: wrongCode }),
			});
			assert.equal(bad.status, 400);
		}
		const lockedFinish = await h.fetchWorker(
			"/api/auth/email/register/finish",
			{
				method: "POST",
				headers: { Origin: ORIGIN, "Content-Type": "application/json" },
				body: JSON.stringify({ flow, code: firstCode }),
			},
		);
		assert.equal(lockedFinish.status, 400);

		// 6. 冷却结束后重发：重置尝试次数并轮换验证码
		await h.env.DB.prepare(
			"UPDATE email_sends SET sent_at = sent_at - 61000",
		).run();
		const resendRes = await h.fetchWorker("/api/auth/email/register/resend", {
			method: "POST",
			headers: {
				Origin: ORIGIN,
				"CF-Connecting-IP": "203.0.113.12",
				"Content-Type": "application/json",
			},
			body: JSON.stringify({ flow }),
		});
		assert.equal(resendRes.status, 200);
		assert.equal(h.sentEmails.length, 2);
		const secondCode = extractEmailCode(h.sentEmails[1]?.text ?? "");

		// 旧验证码失效，新验证码（小写、无横线）通过
		const oldCodeFail = await h.fetchWorker("/api/auth/email/register/finish", {
			method: "POST",
			headers: { Origin: ORIGIN, "Content-Type": "application/json" },
			body: JSON.stringify({ flow, code: firstCode }),
		});
		assert.equal(oldCodeFail.status, 400);

		const finishRes = await h.fetchWorker("/api/auth/email/register/finish", {
			method: "POST",
			headers: { Origin: ORIGIN, "Content-Type": "application/json" },
			body: JSON.stringify({
				flow,
				code: secondCode.replace("-", "").toLowerCase(),
				timezone: "Asia/Tokyo",
			}),
		});
		assert.equal(finishRes.status, 200);

		// 7. 注册完成后可直接登录并访问控制台（无需强制改密）
		const loginRes = await h.fetchWorker("/api/auth/login", {
			method: "POST",
			headers: { Origin: ORIGIN, "Content-Type": "application/json" },
			body: JSON.stringify({
				identifier: "bob.health",
				password: "bob-password-2026",
			}),
		});
		assert.equal(loginRes.status, 200);
		const loginBody = (await loginRes.json()) as {
			user: {
				username: string;
				email: string;
				mustChangePassword: boolean;
				timezone: string;
			};
		};
		assert.equal(loginBody.user.username, "bob.health");
		assert.equal(loginBody.user.email, "bob@example.com");
		assert.equal(loginBody.user.mustChangePassword, false);
		assert.equal(loginBody.user.timezone, "Asia/Tokyo");
		const bobCookie = extractCookie(loginRes);
		const dashRes = await h.fetchWorker("/api/dashboard/overview", {
			headers: { Cookie: bobCookie },
		});
		assert.equal(dashRes.status, 200);
	});

	it("supports email binding for logged-in users and password reset via email code", async () => {
		const h = createTestHarness({
			emailFrom: "healthlens@mail.zzz.sd",
			allowRegistration: false,
			mockEmail: true,
		});

		// 管理员创建无邮箱用户
		const createRes = await h.fetchWorker("/admin/api/users", {
			method: "POST",
			headers: {
				Authorization: `Bearer ${h.env.ADMIN_KEY}`,
				"Content-Type": "application/json",
			},
			body: JSON.stringify({ username: "carol" }),
		});
		const created = (await createRes.json()) as { password: string };

		// 登录并修改初始密码
		const loginRes = await h.fetchWorker("/api/auth/login", {
			method: "POST",
			headers: { Origin: ORIGIN, "Content-Type": "application/json" },
			body: JSON.stringify({
				identifier: "carol",
				password: created.password,
			}),
		});
		const cookie = extractCookie(loginRes);
		await h.fetchWorker("/api/auth/password", {
			method: "POST",
			headers: {
				Origin: ORIGIN,
				Cookie: cookie,
				"Content-Type": "application/json",
			},
			body: JSON.stringify({
				currentPassword: created.password,
				newPassword: "carol-pass-1234",
			}),
		});

		// 1. 绑定邮箱：当前密码错误被拒绝
		const badPwBind = await h.fetchWorker("/api/auth/email/bind/start", {
			method: "POST",
			headers: {
				Origin: ORIGIN,
				Cookie: cookie,
				"Content-Type": "application/json",
			},
			body: JSON.stringify({
				email: "carol@example.com",
				password: "wrong-password",
			}),
		});
		assert.equal(badPwBind.status, 400);

		const bindStart = await h.fetchWorker("/api/auth/email/bind/start", {
			method: "POST",
			headers: {
				Origin: ORIGIN,
				Cookie: cookie,
				"Content-Type": "application/json",
			},
			body: JSON.stringify({
				email: "carol@example.com",
				password: "carol-pass-1234",
			}),
		});
		assert.equal(bindStart.status, 200);
		const { flow: bindFlow } = (await bindStart.json()) as { flow: string };
		const bindCode = extractEmailCode(h.sentEmails[0]?.text ?? "");

		const bindFinish = await h.fetchWorker("/api/auth/email/bind/finish", {
			method: "POST",
			headers: {
				Origin: ORIGIN,
				Cookie: cookie,
				"Content-Type": "application/json",
			},
			body: JSON.stringify({ flow: bindFlow, code: bindCode }),
		});
		assert.equal(bindFinish.status, 200);
		const bindBody = (await bindFinish.json()) as {
			user: { email: string };
		};
		assert.equal(bindBody.user.email, "carol@example.com");

		// 2. 找回密码：未知邮箱返回 200 但不发信
		const unknownReset = await h.fetchWorker("/api/auth/email/reset/start", {
			method: "POST",
			headers: { Origin: ORIGIN, "Content-Type": "application/json" },
			body: JSON.stringify({ email: "nobody@example.com" }),
		});
		assert.equal(unknownReset.status, 200);
		await h.flushWaitUntil();
		assert.equal(h.sentEmails.length, 1);

		// 跳过 60s 冷却后为 carol@example.com 发起重置密码
		await h.env.DB.prepare(
			"UPDATE email_sends SET sent_at = sent_at - 61000",
		).run();
		const resetStart = await h.fetchWorker("/api/auth/email/reset/start", {
			method: "POST",
			headers: { Origin: ORIGIN, "Content-Type": "application/json" },
			body: JSON.stringify({ email: "carol@example.com" }),
		});
		assert.equal(resetStart.status, 200);
		await h.flushWaitUntil();
		const { flow: resetFlow } = (await resetStart.json()) as { flow: string };
		assert.equal(h.sentEmails.length, 2);
		const resetCode = extractEmailCode(h.sentEmails[1]?.text ?? "");

		const resetFinish = await h.fetchWorker("/api/auth/email/reset/finish", {
			method: "POST",
			headers: { Origin: ORIGIN, "Content-Type": "application/json" },
			body: JSON.stringify({
				flow: resetFlow,
				code: resetCode,
				password: "carol-reset-pass-9999",
			}),
		});
		assert.equal(resetFinish.status, 200);

		// 重置后旧会话立即失效，新密码可用邮箱登录
		const oldSessionCheck = await h.fetchWorker("/api/dashboard/overview", {
			headers: { Cookie: cookie },
		});
		assert.equal(oldSessionCheck.status, 401);

		const newLogin = await h.fetchWorker("/api/auth/login", {
			method: "POST",
			headers: { Origin: ORIGIN, "Content-Type": "application/json" },
			body: JSON.stringify({
				identifier: "carol@example.com",
				password: "carol-reset-pass-9999",
			}),
		});
		assert.equal(newLogin.status, 200);
	});
});
