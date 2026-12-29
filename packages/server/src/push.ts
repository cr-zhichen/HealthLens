import { base64Url } from "./crypto.ts";
import type { AppEnv } from "./types.ts";

export interface PushTarget {
	token: string;
	apnsEnv: "sandbox" | "production";
}

export interface SilentPushMessage {
	kind: "background";
	syncRequestId: string;
	initiator: string;
	categories?: string[];
	notifyIfLocked: boolean;
	ttlSeconds: number;
}

export interface AlertPushMessage {
	kind: "alert";
	syncRequestId: string;
	initiator: string;
	title: string;
	body: string;
	ttlSeconds: number;
}

export interface CommandPushMessage {
	kind: "command";
	commandId: string;
	category: string;
	initiator: string;
	ttlSeconds: number;
}

export type PushMessage =
	SilentPushMessage | AlertPushMessage | CommandPushMessage;

export type PushSendOutcome = "ok" | "gone" | "unconfigured" | "failed";

export interface PushResult {
	outcome: PushSendOutcome;
	payload: Record<string, unknown>;
	reason?: string;
}

export interface PushProvider {
	send(target: PushTarget, message: PushMessage): Promise<PushResult>;
}

export interface ApnsConfig {
	key: string;
	keyId: string;
	teamId: string;
	topic: string;
}

const TOKEN_TTL_MS = 40 * 60_000;
const GONE_REASONS = new Set([
	"BadDeviceToken",
	"Unregistered",
	"DeviceTokenNotForTopic",
]);

function utf8(text: string): Uint8Array<ArrayBuffer> {
	return new TextEncoder().encode(text);
}

/** 将 PKCS#8 PEM 格式的 .p8 私钥转为 DER 字节。 */
export function pemToDer(pem: string): Uint8Array<ArrayBuffer> {
	const body = pem
		.replace(/\\n/g, "\n")
		.replace(/-----(BEGIN|END) [A-Z ]+-----/g, "")
		.replace(/\s+/g, "");
	const decoded = atob(body);
	const buf = new ArrayBuffer(decoded.length);
	const out = new Uint8Array(buf);
	for (let i = 0; i < decoded.length; i++) {
		out[i] = decoded.charCodeAt(i);
	}
	return out;
}

/** 使用 WebCrypto ES256 签发 APNs 提供方 JWT。 */
export async function signApnsJwt(
	pem: string,
	keyId: string,
	teamId: string,
	nowMs = Date.now(),
): Promise<string> {
	const key = await crypto.subtle.importKey(
		"pkcs8",
		pemToDer(pem),
		{ name: "ECDSA", namedCurve: "P-256" },
		false,
		["sign"],
	);
	const header = base64Url(utf8(JSON.stringify({ alg: "ES256", kid: keyId })));
	const claims = base64Url(
		utf8(JSON.stringify({ iss: teamId, iat: Math.floor(nowMs / 1000) })),
	);
	const input = `${header}.${claims}`;
	const sig = new Uint8Array(
		await crypto.subtle.sign(
			{ name: "ECDSA", hash: "SHA-256" },
			key,
			utf8(input),
		),
	);
	return `${input}.${base64Url(sig)}`;
}

export function buildPushPayload(
	message: PushMessage,
): Record<string, unknown> {
	if (message.kind === "background") {
		return {
			aps: {
				"content-available": 1,
			},
			hl: {
				type: "sync_request",
				syncRequestId: message.syncRequestId,
				initiator: message.initiator,
				...(message.categories?.length
					? { categories: message.categories }
					: {}),
				notifyIfLocked: message.notifyIfLocked,
			},
		};
	}
	if (message.kind === "command") {
		return {
			aps: {
				"content-available": 1,
			},
			hl: {
				type: "device_command",
				commandId: message.commandId,
				category: message.category,
				initiator: message.initiator,
			},
		};
	}
	return {
		aps: {
			alert: {
				title: message.title,
				body: message.body,
			},
			sound: "default",
		},
		hl: {
			type: "unlock_sync",
			syncRequestId: message.syncRequestId,
			initiator: message.initiator,
		},
	};
}

export function buildApnsRequest(
	target: PushTarget,
	message: PushMessage,
	jwt: string,
	topic: string,
	nowMs = Date.now(),
): { url: string; init: RequestInit; payload: Record<string, unknown> } {
	const host =
		target.apnsEnv === "sandbox"
			? "api.sandbox.push.apple.com"
			: "api.push.apple.com";
	const payload = buildPushPayload(message);
	const isBackground =
		message.kind === "background" || message.kind === "command";
	const collapseId =
		message.kind === "command"
			? "hl-device-cmd"
			: message.kind === "background"
				? "hl-silent-sync"
				: "hl-unlock-sync";
	return {
		url: `https://${host}/3/device/${target.token}`,
		payload,
		init: {
			method: "POST",
			headers: {
				authorization: `bearer ${jwt}`,
				"apns-push-type": isBackground ? "background" : "alert",
				"apns-priority": isBackground ? "5" : "10",
				"apns-expiration": String(
					Math.floor(nowMs / 1000) + message.ttlSeconds,
				),
				"apns-collapse-id": collapseId,
				"apns-topic": topic,
				"content-type": "application/json",
			},
			body: JSON.stringify(payload),
		},
	};
}

export class ApnsPushProvider implements PushProvider {
	private cachedToken: { jwt: string; at: number } | null = null;
	private readonly cfg: ApnsConfig;
	private readonly fetcher: typeof fetch;
	private readonly now: () => number;

	constructor(
		cfg: ApnsConfig,
		fetcher: typeof fetch = (input, init) => fetch(input, init),
		now: () => number = Date.now,
	) {
		this.cfg = cfg;
		this.fetcher = fetcher;
		this.now = now;
	}

	private async getJwt(): Promise<string> {
		const now = this.now();
		if (this.cachedToken && now - this.cachedToken.at < TOKEN_TTL_MS) {
			return this.cachedToken.jwt;
		}
		const jwt = await signApnsJwt(
			this.cfg.key,
			this.cfg.keyId,
			this.cfg.teamId,
			now,
		);
		this.cachedToken = { jwt, at: now };
		return jwt;
	}

	async send(target: PushTarget, message: PushMessage): Promise<PushResult> {
		const payload = buildPushPayload(message);
		for (let attempt = 0; attempt < 2; attempt++) {
			const jwt = await this.getJwt();
			const req = buildApnsRequest(
				target,
				message,
				jwt,
				this.cfg.topic,
				this.now(),
			);
			let res: Response;
			try {
				res = await this.fetcher(req.url, req.init);
			} catch (err) {
				return {
					outcome: "failed",
					payload,
					reason: err instanceof Error ? err.message : "network_error",
				};
			}
			if (res.status === 200) {
				return { outcome: "ok", payload };
			}
			const body = (await res.json().catch(() => ({}))) as { reason?: string };
			const reason = body.reason;
			if (res.status === 410 || (reason && GONE_REASONS.has(reason))) {
				return { outcome: "gone", payload, reason };
			}
			if (
				(reason === "ExpiredProviderToken" ||
					reason === "InvalidProviderToken") &&
				attempt === 0
			) {
				this.cachedToken = null;
				continue;
			}
			return {
				outcome: "failed",
				payload,
				reason: reason ?? `HTTP ${res.status}`,
			};
		}
		return { outcome: "failed", payload };
	}
}

export class UnconfiguredPushProvider implements PushProvider {
	async send(_target: PushTarget, message: PushMessage): Promise<PushResult> {
		return {
			outcome: "unconfigured",
			payload: buildPushPayload(message),
			reason: "apns_not_configured",
		};
	}
}

let cachedApns: { fingerprint: string; provider: ApnsPushProvider } | null =
	null;

export function pushProviderFor(
	env: AppEnv,
	customFetcher?: typeof fetch,
): PushProvider {
	const key = env.APNS_KEY?.trim();
	const keyId = env.APNS_KEY_ID?.trim();
	const teamId = env.APNS_TEAM_ID?.trim();
	const topic = env.APNS_TOPIC?.trim() || "cn.ccrui.healthlens";
	if (!key || !keyId || !teamId) {
		return new UnconfiguredPushProvider();
	}
	if (customFetcher) {
		return new ApnsPushProvider({ key, keyId, teamId, topic }, customFetcher);
	}
	const fingerprint = `${keyId}:${teamId}:${topic}:${key.length}`;
	if (!cachedApns || cachedApns.fingerprint !== fingerprint) {
		cachedApns = {
			fingerprint,
			provider: new ApnsPushProvider({ key, keyId, teamId, topic }),
		};
	}
	return cachedApns.provider;
}
