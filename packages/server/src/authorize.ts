import {
	AuthorizationError,
	CimdFetchError,
	type ConsentDescription,
} from "@cloudflare/workers-oauth-provider";
import { currentSession } from "./auth.ts";
import { escapeHtml, htmlResponse, PAGE_CSP, redirect } from "./http.ts";
import { sanitizeLocationPrecision } from "./location.ts";
import { type AuthProps, type GrantMetadata, oauthOf } from "./oauth.ts";
import { CATEGORIES, sanitizeCategories } from "./taxonomy.ts";
import type { AppEnv, UserRow } from "./types.ts";

/**
 * OAuth 2.1 授权确认页：
 * - GET  /authorize  校验授权请求，未登录跳转 /login，首次登录未改密跳转 /login?mode=password
 * - POST /authorize  写入按指标分类隔离的 agent_grants 授权记录并签发授权码
 */
export async function handleAuthorize(
	request: Request,
	env: AppEnv,
): Promise<Response> {
	const oauth = oauthOf(env);
	if (!oauth) {
		return errorPage("OAuth 服务未初始化", 500);
	}
	const url = new URL(request.url);

	try {
		if (request.method === "GET") {
			const authRequest = await oauth.parseAuthRequest(request);
			const here = url.pathname + url.search;
			const session = await currentSession(request, env.DB);
			if (!session) {
				return redirect(`/login?next=${encodeURIComponent(here)}`);
			}
			if (session.user.must_change_password === 1) {
				return redirect(
					`/login?mode=password&next=${encodeURIComponent(here)}`,
				);
			}
			const details = await oauth.describeConsent(authRequest);
			const consent = await oauth.beginConsent(authRequest);
			return htmlResponse(
				renderConsentHtml(details, consent.handle, session.user, here),
				{ headers: withConsentCsp(consent.headers) },
			);
		}

		if (request.method === "POST") {
			const form = await request.formData();
			const handle = String(form.get("handle") ?? "");
			if (form.get("decision") !== "approve") {
				const denied = await oauth.denyConsent(request, handle);
				return new Response(null, { status: 302, headers: denied.headers });
			}
			const session = await currentSession(request, env.DB);
			if (!session || session.user.must_change_password === 1) {
				return errorPage("登录状态已失效，请返回原应用重试。");
			}

			const selectedCats = sanitizeCategories(form.getAll("category"));
			if (selectedCats.length === 0) {
				return errorPage("请至少选择一项允许读取的数据分类后重试。");
			}
			const canRequestSync = form.get("canRequestSync") === "on" ? 1 : 0;
			const canNotifyUser =
				canRequestSync === 1 && form.get("canNotifyUser") === "on" ? 1 : 0;
			const hasWritableCat =
				selectedCats.includes("schedule") || selectedCats.includes("alarms");
			const canWriteDevice =
				hasWritableCat && form.get("canWriteDevice") === "on" ? 1 : 0;
			const locationPrecision = sanitizeLocationPrecision(
				form.get("locationPrecision"),
				selectedCats.includes("location"),
			);

			const approved = await oauth.approveConsent(request, handle, {
				scope: selectedCats,
			});
			const details = await oauth.describeConsent(approved.request);
			const connectorId = crypto.randomUUID();
			const now = Date.now();
			const displayName = details.clientName.trim().slice(0, 48) || "AI 应用";
			const sourceDomain = details.clientDomain || details.redirectHost || "";

			await env.DB.prepare(
				`INSERT INTO agent_grants (
					id, user_id, kind, oauth_client_id, display_name, source_domain, redirect_host,
					allowed_categories_json, can_request_sync, can_notify_user, can_write_device, location_precision, created_at
				) VALUES (?, ?, 'oauth', ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)`,
			)
				.bind(
					connectorId,
					session.user.id,
					approved.request.clientId,
					displayName,
					sourceDomain,
					details.redirectHost,
					JSON.stringify(selectedCats),
					canRequestSync,
					canNotifyUser,
					canWriteDevice,
					locationPrecision,
					now,
				)
				.run();

			const metadata: GrantMetadata = {
				connectorId,
				clientName: displayName,
				clientDomain: details.clientDomain,
				redirectHost: details.redirectHost,
			};
			const props: AuthProps = {
				userId: session.user.id,
				connectorId,
			};
			try {
				const { redirectTo } = await oauth.completeAuthorization({
					request: approved.request,
					userId: session.user.id,
					metadata,
					scope: selectedCats,
					props,
				});
				approved.headers.set("Location", redirectTo);
				return new Response(null, { status: 302, headers: approved.headers });
			} catch (err) {
				await env.DB.prepare("DELETE FROM agent_grants WHERE id = ?")
					.bind(connectorId)
					.run();
				throw err;
			}
		}

		return new Response("不支持的请求方式", { status: 405 });
	} catch (error) {
		if (error instanceof AuthorizationError && error.redirectTo) {
			return redirect(error.redirectTo);
		}
		if (error instanceof AuthorizationError) {
			return errorPage(
				error.code === "invalid_request" || error.code === "access_denied"
					? "授权链接已过期，请返回原应用重新发起连接。"
					: `授权请求无效：${error.description}`,
			);
		}
		if (error instanceof CimdFetchError) {
			return errorPage("无法验证应用身份信息，请稍后重试。");
		}
		throw error;
	}
}

/** 授权确认表单提交后会重定向回第三方客户端域名，不能被 form-action 'self' 拦截。 */
function withConsentCsp(headers: Headers): Headers {
	if (!headers.has("Content-Security-Policy")) {
		headers.set(
			"Content-Security-Policy",
			PAGE_CSP.replace("form-action 'self'; ", ""),
		);
	}
	return headers;
}

function initialChar(name: string): string {
	return (Array.from(name.trim())[0] ?? "A").toUpperCase();
}

function renderConsentHtml(
	details: ConsentDescription,
	handle: string,
	user: UserRow,
	here: string,
): string {
	const name = escapeHtml(details.clientName);
	const publisher = details.clientDomain
		? `由 <strong>${escapeHtml(details.clientDomain)}</strong> 发布`
		: "外部客户端应用";
	const categoryRows = CATEGORIES.filter((c) => c.id !== "location")
		.map((c) => {
			const checked = c.defaultEnabled ? "checked" : "";
			const badge = c.sensitive
				? '<span class="badge warn">需单独勾选</span>'
				: `<span class="count">${c.items.length} 项</span>`;
			return `<label class="choice-row">
			<span class="chk">
				<input type="checkbox" name="category" value="${c.id}" data-sensitive="${c.sensitive ? "1" : "0"}" ${checked}>
				<span>${escapeHtml(c.name)}</span>
			</span>
			${badge}
		</label>`;
		})
		.join("");

	return `<!doctype html>
<html lang="zh-CN">
<head>
<meta charset="utf-8">
<meta name="viewport" content="width=device-width, initial-scale=1">
<title>授权 ${name} · 健康透镜</title>
<style>
	:root {
		color-scheme: light dark;
		--bg: #fafafa; --surface: #ffffff; --surface-2: #f4f4f5;
		--border: #e4e4e7; --border-strong: #d4d4d8;
		--text: #18181b; --muted: #71717a;
		--accent: #18181b; --accent-text: #ffffff;
		--warn-soft: #fffbeb; --warn-text: #92400e; --warn-border: #fde68a;
	}
	@media (prefers-color-scheme: dark) {
		:root {
			--bg: #09090b; --surface: #111113; --surface-2: #19191c;
			--border: #27272a; --border-strong: #3f3f46;
			--text: #fafafa; --muted: #a1a1aa;
			--accent: #fafafa; --accent-text: #18181b;
			--warn-soft: rgb(245 158 11 / .1); --warn-text: #fbbf24; --warn-border: rgb(245 158 11 / .3);
		}
	}
	* { box-sizing: border-box; }
	body {
		margin: 0; min-height: 100vh; display: grid; place-items: center; padding: 20px;
		background: var(--bg); color: var(--text);
		font: 14px/1.55 -apple-system, BlinkMacSystemFont, "SF Pro Text", "PingFang SC", sans-serif;
	}
	.card {
		width: min(440px, 100%); background: var(--surface); border: 1px solid var(--border);
		border-radius: 12px; padding: 24px;
	}
	.pair { display: flex; align-items: center; justify-content: center; gap: 14px; margin-bottom: 16px; }
	.box {
		width: 44px; height: 44px; border-radius: 11px; display: grid; place-items: center;
		font-weight: 700; font-size: 18px; border: 1px solid var(--border); background: var(--surface-2);
	}
	.box.hl { background: var(--accent); color: var(--accent-text); border-color: var(--accent); }
	.line { width: 36px; border-top: 2px dotted var(--border-strong); }
	h1 { margin: 0; font-size: 20px; text-align: center; }
	.sub { text-align: center; font-size: 12.5px; color: var(--muted); margin: 6px 0 16px; }
	.who {
		display: flex; justify-content: space-between; align-items: center; padding: 9px 12px;
		border-radius: 7px; border: 1px solid var(--border); background: var(--surface-2);
		margin-bottom: 16px; font-size: 13px;
	}
	.head { display: flex; justify-content: space-between; align-items: center; margin-bottom: 6px; }
	.label { font-size: 12px; font-weight: 500; color: var(--muted); }
	.link { border: 0; background: none; color: var(--muted); font-size: 12px; cursor: pointer; text-decoration: none; }
	.link:hover { color: var(--text); }
	.choice-box {
		border: 1px solid var(--border); border-radius: 7px; max-height: 240px; overflow-y: auto; margin-bottom: 16px;
	}
	.choice-row {
		display: flex; align-items: center; justify-content: space-between; gap: 10px;
		padding: 9px 12px; font-size: 13px; cursor: pointer;
	}
	.choice-row + .choice-row { border-top: 1px solid var(--border); }
	.chk { display: flex; align-items: center; gap: 9px; }
	.count { font-size: 11.5px; color: var(--muted); }
	.badge.warn {
		font-size: 11px; padding: 2px 7px; border-radius: 999px;
		background: var(--warn-soft); color: var(--warn-text); border: 1px solid var(--warn-border);
	}
	.list-card { border: 1px solid var(--border); border-radius: 8px; overflow: hidden; margin: 6px 0 18px; }
	.list-row { display: flex; justify-content: space-between; align-items: center; gap: 12px; padding: 10px 12px; }
	.list-row + .list-row { border-top: 1px solid var(--border); }
	.row-title { font-size: 13px; font-weight: 500; }
	.row-desc { font-size: 12px; color: var(--muted); }
	.select {
		padding: 6px 9px; border-radius: 7px; border: 1px solid var(--border);
		background: var(--surface); color: var(--text); font: inherit; font-size: 12.5px;
	}
	.select:disabled { opacity: .45; cursor: not-allowed; }
	.buttons { display: grid; grid-template-columns: 1fr 1fr; gap: 10px; }
	.btn {
		width: 100%; padding: 10px 14px; border-radius: 7px; font-size: 14px; font-weight: 500;
		border: 1px solid var(--border); background: var(--surface); color: var(--text); cursor: pointer;
	}
	.btn.primary { background: var(--accent); border-color: var(--accent); color: var(--accent-text); }
	.btn:disabled { opacity: .45; cursor: not-allowed; }
	.note { text-align: center; font-size: 12px; color: var(--muted); margin: 12px 0 0; }
</style>
</head>
<body>
<main class="card">
	<div class="pair">
		<span class="box">${escapeHtml(initialChar(details.clientName))}</span>
		<span class="line"></span>
		<span class="box hl" aria-label="健康透镜"><svg width="24" height="24" viewBox="0 0 100 100" fill="none" stroke="currentColor" stroke-width="7" stroke-linecap="round" stroke-linejoin="round"><circle cx="50" cy="50" r="31"/><path d="M31 50H40.5L46 37L54 63L59.5 50H69"/></svg></span>
	</div>
	<h1>${name} 想要访问你的健康数据</h1>
	<div class="sub">${publisher} · 授权后返回 <strong>${escapeHtml(details.redirectHost)}</strong></div>
	<div class="who">
		<span>当前账号：<strong>${escapeHtml(user.username)}</strong></span>
		<a class="link" href="/login?next=${encodeURIComponent(here)}">切换账号</a>
	</div>
	<form method="post" action="/authorize" id="consent-form">
		<input type="hidden" name="handle" value="${escapeHtml(handle)}">
		<div class="head">
			<span class="label">允许读取的健康指标</span>
			<button type="button" class="link" id="toggle-regular">全选常规指标</button>
		</div>
		<div class="choice-box">${categoryRows}</div>
		<span class="label">位置权限（可选）</span>
		<div class="list-card">
			<label class="list-row">
				<div>
					<div class="row-title">允许读取位置与停留</div>
					<div class="row-desc">读取当前城市、行政区与地点标签，不含历史轨迹。</div>
				</div>
				<input type="checkbox" name="category" value="location" id="cb-loc" data-sensitive="1">
			</label>
			<div class="list-row">
				<div>
					<div class="row-title">位置精度</div>
					<div class="row-desc">前两档不返回经纬度。</div>
				</div>
				<select name="locationPrecision" id="sel-loc-precision" class="select" disabled>
					<option value="area" selected>仅城市与区县</option>
					<option value="landmark">街道与附近地标</option>
					<option value="exact">精确坐标与地标</option>
				</select>
			</div>
		</div>
		<span class="label">同步与通知权限</span>
		<div class="list-card">
			<label class="list-row">
				<div>
					<div class="row-title">允许请求同步</div>
					<div class="row-desc">数据较旧时，唤醒手机同步最新数据。</div>
				</div>
				<input type="checkbox" name="canRequestSync" id="cb-sync" checked>
			</label>
			<label class="list-row">
				<div>
					<div class="row-title">允许发送解锁通知</div>
					<div class="row-desc">锁屏无法自动同步时，发提醒请你解锁同步。</div>
				</div>
				<input type="checkbox" name="canNotifyUser" id="cb-notify" checked>
			</label>
			<label class="list-row">
				<div>
					<div class="row-title">允许写入日程、待办与系统闹钟</div>
					<div class="row-desc">勾选「日历与提醒事项」或「系统闹钟与倒计时」后可用。</div>
				</div>
				<input type="checkbox" name="canWriteDevice" id="cb-write" disabled>
			</label>
		</div>
		<div class="buttons">
			<button class="btn" type="submit" name="decision" value="deny">拒绝访问</button>
			<button class="btn primary" type="submit" name="decision" value="approve" id="btn-approve">允许访问</button>
		</div>
	</form>
	<p class="note">授权后可在「AI 应用」页随时修改范围或撤销。</p>
</main>
<script>
	const form = document.getElementById("consent-form");
	const cats = Array.from(form.querySelectorAll('input[name="category"]'));
	const healthCats = cats.filter(el => el.value !== "location");
	const regular = healthCats.filter(el => el.dataset.sensitive !== "1");
	const locCb = document.getElementById("cb-loc");
	const locPrecisionSel = document.getElementById("sel-loc-precision");
	const syncCb = document.getElementById("cb-sync");
	const notifyCb = document.getElementById("cb-notify");
	const writeCb = document.getElementById("cb-write");
	const approveBtn = document.getElementById("btn-approve");
	const toggleBtn = document.getElementById("toggle-regular");

	function update() {
		const checked = cats.filter(c => c.checked).length;
		approveBtn.disabled = checked === 0;
		const hasWritable = cats.some(c => c.checked && (c.value === "schedule" || c.value === "alarms"));
		if (!hasWritable) {
			writeCb.checked = false;
			writeCb.disabled = true;
		} else {
			writeCb.disabled = false;
		}
		if (!locCb.checked) {
			locPrecisionSel.value = "area";
			locPrecisionSel.disabled = true;
		} else {
			locPrecisionSel.disabled = false;
		}
		if (!syncCb.checked) {
			notifyCb.checked = false;
			notifyCb.disabled = true;
		} else {
			notifyCb.disabled = false;
		}
		toggleBtn.textContent = regular.every(c => c.checked) ? "清空选择" : "全选常规指标";
	}
	toggleBtn.addEventListener("click", () => {
		const allOn = regular.every(c => c.checked);
		for (const c of healthCats) c.checked = allOn ? false : c.dataset.sensitive !== "1";
		update();
	});
	form.addEventListener("change", update);
	update();
</script>
</body>
</html>`;
}

function errorPage(message: string, status = 400): Response {
	return htmlResponse(
		`<!doctype html>
<html lang="zh-CN">
<head><meta charset="utf-8"><meta name="viewport" content="width=device-width, initial-scale=1"><title>无法完成授权 · 健康透镜</title></head>
<body style="font-family:-apple-system,sans-serif;display:grid;place-items:center;min-height:100vh;margin:0;padding:24px;background:#fafafa;color:#18181b">
	<main style="max-width:420px;background:#fff;border:1px solid #e4e4e7;border-radius:12px;padding:24px">
		<h1 style="margin:0 0 8px;font-size:20px">无法完成授权</h1>
		<p style="margin:0;color:#71717a;font-size:14px">${escapeHtml(message)}</p>
	</main>
</body>
</html>`,
		{ status },
	);
}
