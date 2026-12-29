export const PAGE_CSP =
	"default-src 'self'; script-src 'self' 'unsafe-inline'; style-src 'self' 'unsafe-inline'; img-src 'self' data:; form-action 'self'; frame-ancestors 'none'; base-uri 'self'";

export function jsonError(message: string, status = 400): Response {
	return Response.json({ error: message, message }, { status });
}

export function notFound(message = "接口或资源不存在"): Response {
	return jsonError(message, 404);
}

export async function readJson(
	request: Request,
): Promise<Record<string, unknown>> {
	try {
		const data = await request.json();
		return data && typeof data === "object" && !Array.isArray(data)
			? (data as Record<string, unknown>)
			: {};
	} catch {
		return {};
	}
}

export function redirect(location: string, status = 302): Response {
	return new Response(null, { status, headers: { Location: location } });
}

export function htmlResponse(
	html: string,
	init: { status?: number; headers?: HeadersInit } = {},
): Response {
	const headers = new Headers(init.headers);
	headers.set("Content-Type", "text/html; charset=utf-8");
	if (!headers.has("Content-Security-Policy")) {
		headers.set("Content-Security-Policy", PAGE_CSP);
	}
	headers.set("X-Content-Type-Options", "nosniff");
	headers.set("X-Frame-Options", "DENY");
	headers.set("Referrer-Policy", "no-referrer");
	return new Response(html, { status: init.status ?? 200, headers });
}

export function escapeHtml(input: string): string {
	return input
		.replace(/&/g, "&amp;")
		.replace(/</g, "&lt;")
		.replace(/>/g, "&gt;")
		.replace(/"/g, "&quot;")
		.replace(/'/g, "&#39;");
}

const HTTPS_COOKIE_NAME = "__Host-hl_session";
const HTTP_COOKIE_NAME = "hl_session";

export function sessionCookieName(url: URL): string {
	return url.protocol === "https:" ? HTTPS_COOKIE_NAME : HTTP_COOKIE_NAME;
}

export function cookieOf(request: Request, name: string): string | undefined {
	for (const part of (request.headers.get("Cookie") ?? "").split(";")) {
		const [key, ...rest] = part.trim().split("=");
		if (key === name) {
			return rest.join("=");
		}
	}
	return undefined;
}

export function sessionCookie(
	url: URL,
	token: string,
	maxAgeSeconds: number,
): string {
	const name = sessionCookieName(url);
	const secure = url.protocol === "https:" ? "; Secure" : "";
	return `${name}=${token}; Path=/; HttpOnly${secure}; SameSite=Lax; Max-Age=${maxAgeSeconds}`;
}

export function clearSessionCookie(url: URL): string {
	return sessionCookie(url, "", 0);
}

export function isSameOrigin(request: Request): boolean {
	const origin = request.headers.get("Origin");
	if (!origin) return true;
	return origin === new URL(request.url).origin;
}

export function clientIp(request: Request): string {
	return (
		request.headers.get("CF-Connecting-IP") ??
		request.headers.get("X-Forwarded-For")?.split(",")[0]?.trim() ??
		"local"
	);
}

export function formatRelativeAge(
	timestampMs: number | null,
	nowMs = Date.now(),
): string {
	if (!timestampMs) return "尚未同步";
	const diffMin = Math.max(0, Math.floor((nowMs - timestampMs) / 60_000));
	if (diffMin < 1) return "刚刚";
	if (diffMin < 60) return `${diffMin} 分钟前`;
	const diffHours = Math.floor(diffMin / 60);
	if (diffHours < 24) return `${diffHours} 小时前`;
	const diffDays = Math.floor(diffHours / 24);
	return `${diffDays} 天前`;
}

export function localDateInTimezone(
	epochMs: number,
	timezone = "Asia/Shanghai",
): string {
	try {
		const fmt = new Intl.DateTimeFormat("en-CA", {
			timeZone: timezone,
			year: "numeric",
			month: "2-digit",
			day: "2-digit",
		});
		return fmt.format(new Date(epochMs));
	} catch {
		return new Date(epochMs).toISOString().slice(0, 10);
	}
}

/** 将毫秒时间戳格式化为用户所在时区的带偏移 ISO-8601 本地时间（如 2026-12-22T00:54:00+08:00）。 */
export function formatLocalIso(
	epochMs: number | null | undefined,
	timezone = "Asia/Shanghai",
): string | null {
	if (epochMs === null || epochMs === undefined || !Number.isFinite(epochMs)) {
		return null;
	}
	const dt = new Date(epochMs);
	try {
		const parts = new Intl.DateTimeFormat("en-CA", {
			timeZone: timezone,
			year: "numeric",
			month: "2-digit",
			day: "2-digit",
			hour: "2-digit",
			minute: "2-digit",
			second: "2-digit",
			hourCycle: "h23",
			timeZoneName: "longOffset",
		}).formatToParts(dt);
		const get = (type: string) =>
			parts.find((p) => p.type === type)?.value ?? "";
		const rawTz = get("timeZoneName");
		const offset =
			rawTz === "GMT" || rawTz === "UTC"
				? "+00:00"
				: rawTz.replace(/^GMT/, "") || "+00:00";
		return `${get("year")}-${get("month")}-${get("day")}T${get("hour")}:${get("minute")}:${get("second")}${offset}`;
	} catch {
		return dt.toISOString();
	}
}

export function shiftDate(ymd: string, deltaDays: number): string {
	const parts = ymd.split("-").map(Number);
	const dt = new Date(
		Date.UTC(
			parts[0] ?? 2026,
			(parts[1] ?? 1) - 1,
			(parts[2] ?? 1) + deltaDays,
		),
	);
	return dt.toISOString().slice(0, 10);
}

function parseHmToMinutes(hm: string): number | null {
	const match = /^([01]\d|2[0-3]):([0-5]\d)$/.exec(hm.trim());
	if (!match) return null;
	return Number(match[1]) * 60 + Number(match[2]);
}

/**
 * 判断给定时间戳在用户时区下是否处于免打扰时段，支持跨午夜区间（例如 23:00–08:00）。
 */
export function isInDndWindow(
	nowMs: number,
	timezone: string,
	startHm: string,
	endHm: string,
): boolean {
	const start = parseHmToMinutes(startHm);
	const end = parseHmToMinutes(endHm);
	if (start === null || end === null || start === end) return false;
	let currentMin: number;
	try {
		const parts = new Intl.DateTimeFormat("en-GB", {
			timeZone: timezone,
			hour: "2-digit",
			minute: "2-digit",
			hourCycle: "h23",
		}).formatToParts(new Date(nowMs));
		const h = Number(parts.find((p) => p.type === "hour")?.value ?? "0");
		const m = Number(parts.find((p) => p.type === "minute")?.value ?? "0");
		currentMin = h * 60 + m;
	} catch {
		const dt = new Date(nowMs);
		currentMin = dt.getUTCHours() * 60 + dt.getUTCMinutes();
	}
	if (start < end) {
		return currentMin >= start && currentMin < end;
	}
	return currentMin >= start || currentMin < end;
}

/** 计算指定 IANA 时区在给定时间戳下的 UTC 偏移（单位：分钟），无效时区返回 null。 */
export function timezoneOffsetMinutes(
	timezone: string | null | undefined,
	epochMs = Date.now(),
): number | null {
	const tz = timezone?.trim();
	if (!tz) return null;
	try {
		const parts = new Intl.DateTimeFormat("en-CA", {
			timeZone: tz,
			hour: "2-digit",
			timeZoneName: "longOffset",
		}).formatToParts(new Date(epochMs));
		const raw = parts.find((p) => p.type === "timeZoneName")?.value ?? "";
		if (raw === "GMT" || raw === "UTC") return 0;
		const m = /^GMT([+-])(\d{1,2}):(\d{2})$/.exec(raw);
		if (!m) return null;
		const sign = m[1] === "-" ? -1 : 1;
		return sign * (Number(m[2]) * 60 + Number(m[3]));
	} catch {
		return null;
	}
}
