import { randomString, sha256Hex } from "./crypto.ts";

export type EmailPurpose = "register" | "bind" | "reset";

export interface EmailFlow {
	id: string;
	codeHash: string;
}

export interface PendingEmailInput {
	purpose: EmailPurpose;
	email: string;
	userId: string | null;
	username: string | null;
	passwordHash: string | null;
	sessionHash: string;
}

export interface EmailFlowRow {
	id: string;
	purpose: EmailPurpose;
	email: string;
	user_id: string | null;
	username: string | null;
	password_hash: string | null;
	session_hash: string;
	code_hash: string;
	expires_at: number;
	attempts: number;
}

export const EMAIL_WINDOW_MS = 15 * 60_000;
export const EMAIL_RESEND_MS = 60_000;
export const EMAIL_MAX_ATTEMPTS = 5;
export const EMAIL_MAX_SENDS_PER_EMAIL = 5;
export const EMAIL_MAX_SENDS_PER_IP = 20;

const CODE_ALPHABET = "0123456789ABCDEFGHJKMNPQRSTVWXYZ";
const FLOW_ALPHABET =
	"ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789";

function isValidNormalizedEmail(email: string): boolean {
	if (!email || email.length > 254) return false;
	const [local, domain, extra] = email.split("@");
	if (!local || local.length > 64 || !domain || extra !== undefined) {
		return false;
	}
	const labels = domain.split(".");
	return (
		labels.length >= 2 &&
		labels.every((label) =>
			/^[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?$/.test(label),
		) &&
		local
			.split(".")
			.every((part) => /^[a-z0-9!#$%&'*+/=?^_`{|}~-]+$/.test(part))
	);
}

/**
 * 校验必填邮箱；空或格式非法时返回空字符串。
 */
export function normalizeRequiredEmail(value: unknown): string {
	const email = typeof value === "string" ? value.trim().toLowerCase() : "";
	return isValidNormalizedEmail(email) ? email : "";
}

/**
 * 校验可选邮箱（管理台创建/编辑用户）：
 * - null / undefined / 空字符串 → null（未绑定或解除绑定）
 * - 格式非法或非字符串 → ""（供调用方报错）
 * - 格式合法 → 规范化小写邮箱
 */
export function normalizeOptionalEmail(value: unknown): string | null {
	if (value === null || value === undefined) return null;
	if (typeof value !== "string") return "";
	const trimmed = value.trim().toLowerCase();
	if (!trimmed) return null;
	return isValidNormalizedEmail(trimmed) ? trimmed : "";
}

export function newEmailFlowToken(): string {
	return randomString(FLOW_ALPHABET, 32);
}

export function isEmailFlow(value: unknown): value is string {
	return typeof value === "string" && /^[A-Za-z0-9]{32}$/.test(value);
}

async function hashEmailCode(flow: string, code: string): Promise<EmailFlow> {
	return {
		id: await sha256Hex(flow),
		codeHash: await sha256Hex(`${flow}:${code}`),
	};
}

export async function newEmailCode(flow = newEmailFlowToken()): Promise<{
	flow: string;
	code: string;
	challenge: EmailFlow;
}> {
	const code = randomString(CODE_ALPHABET, 8);
	return { flow, code, challenge: await hashEmailCode(flow, code) };
}

export async function emailProof(
	flow: unknown,
	input: unknown,
): Promise<EmailFlow | null> {
	if (!isEmailFlow(flow) || typeof input !== "string" || input.length > 20) {
		return null;
	}
	const code = input
		.toUpperCase()
		.replace(/[\s-]/g, "")
		.replaceAll("O", "0")
		.replace(/[IL]/g, "1");
	if (
		code.length !== 8 ||
		[...code].some((char) => !CODE_ALPHABET.includes(char))
	) {
		return null;
	}
	return hashEmailCode(flow, code);
}

/**
 * 原子预占一次邮件发送配额：
 * - 单邮箱 60 秒冷却
 * - 单邮箱 15 分钟上限 5 封
 * - 单 IP 15 分钟上限 20 封
 */
export async function reserveEmailSend(
	db: D1Database,
	email: string,
	ip: string,
	nowMs = Date.now(),
): Promise<string | null> {
	const windowCutoff = nowMs - EMAIL_WINDOW_MS;
	const resendCutoff = nowMs - EMAIL_RESEND_MS;
	await db
		.prepare("DELETE FROM email_sends WHERE sent_at <= ?")
		.bind(windowCutoff)
		.run();

	const sendId = crypto.randomUUID();
	const res = await db
		.prepare(
			`INSERT INTO email_sends (id, email, ip, sent_at)
			 SELECT ?, ?, ?, ?
			 WHERE (SELECT COUNT(*) FROM email_sends WHERE email = ? AND sent_at > ?) < ?
			   AND (SELECT COUNT(*) FROM email_sends WHERE ip = ? AND sent_at > ?) < ?
			   AND COALESCE((SELECT MAX(sent_at) FROM email_sends WHERE email = ? AND sent_at > ?), 0) <= ?`,
		)
		.bind(
			sendId,
			email,
			ip,
			nowMs,
			email,
			windowCutoff,
			EMAIL_MAX_SENDS_PER_EMAIL,
			ip,
			windowCutoff,
			EMAIL_MAX_SENDS_PER_IP,
			email,
			windowCutoff,
			resendCutoff,
		)
		.run();
	return (res.meta?.changes ?? 0) > 0 ? sendId : null;
}

export async function rollbackEmailSend(
	db: D1Database,
	sendId: string,
): Promise<void> {
	await db.prepare("DELETE FROM email_sends WHERE id = ?").bind(sendId).run();
}

export async function removeEmailFlow(
	db: D1Database,
	flowId: string,
): Promise<void> {
	await db.prepare("DELETE FROM email_flows WHERE id = ?").bind(flowId).run();
}

export async function startEmailChallenge(
	db: D1Database,
	pending: PendingEmailInput,
	challenge: EmailFlow,
	ip: string,
	nowMs = Date.now(),
): Promise<{ ok: true; sendId: string } | { ok: false }> {
	const sendId = await reserveEmailSend(db, pending.email, ip, nowMs);
	if (!sendId) return { ok: false };

	await db.batch([
		db.prepare("DELETE FROM email_flows WHERE expires_at <= ?").bind(nowMs),
		db
			.prepare(
				`INSERT OR REPLACE INTO email_flows (
					id, purpose, email, user_id, username, password_hash, session_hash, code_hash, expires_at, attempts
				) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, 0)`,
			)
			.bind(
				challenge.id,
				pending.purpose,
				pending.email,
				pending.userId,
				pending.username,
				pending.passwordHash,
				pending.sessionHash,
				challenge.codeHash,
				nowMs + EMAIL_WINDOW_MS,
			),
	]);
	return { ok: true, sendId };
}

export async function findEmailChallenge(
	db: D1Database,
	id: string,
	purpose: EmailPurpose,
	sessionHash: string,
	nowMs = Date.now(),
): Promise<EmailFlowRow | null> {
	return db
		.prepare(
			`SELECT id, purpose, email, user_id, username, password_hash, session_hash, code_hash, expires_at, attempts
			 FROM email_flows
			 WHERE id = ? AND purpose = ? AND session_hash = ? AND expires_at > ?`,
		)
		.bind(id, purpose, sessionHash, nowMs)
		.first<EmailFlowRow>();
}

export async function resendEmailChallenge(
	db: D1Database,
	pendingId: string,
	email: string,
	challenge: EmailFlow,
	ip: string,
	nowMs = Date.now(),
): Promise<{ ok: true; sendId: string } | { ok: false }> {
	const sendId = await reserveEmailSend(db, email, ip, nowMs);
	if (!sendId) return { ok: false };

	await db
		.prepare(
			"UPDATE email_flows SET code_hash = ?, expires_at = ?, attempts = 0 WHERE id = ?",
		)
		.bind(challenge.codeHash, nowMs + EMAIL_WINDOW_MS, pendingId)
		.run();
	return { ok: true, sendId };
}

export async function verifyEmailChallenge(
	db: D1Database,
	challenge: EmailFlow,
	purpose: EmailPurpose,
	sessionHash: string,
	nowMs = Date.now(),
): Promise<EmailFlowRow | null> {
	const pending = await findEmailChallenge(
		db,
		challenge.id,
		purpose,
		sessionHash,
		nowMs,
	);
	if (!pending || pending.attempts >= EMAIL_MAX_ATTEMPTS) return null;
	if (pending.code_hash !== challenge.codeHash) {
		await db
			.prepare("UPDATE email_flows SET attempts = attempts + 1 WHERE id = ?")
			.bind(challenge.id)
			.run();
		return null;
	}
	return pending;
}

/**
 * 原子消费已验证的 challenge，防止并发重放同一验证码。
 */
export async function consumeEmailChallenge(
	db: D1Database,
	challenge: EmailFlow,
	purpose: EmailPurpose,
	sessionHash: string,
	nowMs = Date.now(),
): Promise<boolean> {
	const res = await db
		.prepare(
			`DELETE FROM email_flows
			 WHERE id = ? AND purpose = ? AND session_hash = ? AND code_hash = ? AND attempts < ? AND expires_at > ?`,
		)
		.bind(
			challenge.id,
			purpose,
			sessionHash,
			challenge.codeHash,
			EMAIL_MAX_ATTEMPTS,
			nowMs,
		)
		.run();
	return (res.meta?.changes ?? 0) > 0;
}

export async function clearUserEmailFlows(
	db: D1Database,
	userId: string,
): Promise<void> {
	await db
		.prepare("DELETE FROM email_flows WHERE user_id = ?")
		.bind(userId)
		.run();
}

export async function deleteUserEmailRecords(
	db: D1Database,
	userId: string,
	email: string | null,
): Promise<void> {
	await db.batch([
		db
			.prepare(
				"DELETE FROM email_flows WHERE user_id = ? OR (? IS NOT NULL AND email = ?)",
			)
			.bind(userId, email, email),
		db
			.prepare("DELETE FROM email_sends WHERE ? IS NOT NULL AND email = ?")
			.bind(email, email),
	]);
}
