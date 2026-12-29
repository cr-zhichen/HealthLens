const PBKDF2_ITERATIONS = 100_000;
const PBKDF2_SCHEME = "pbkdf2-sha256";
export const MIN_PASSWORD_LENGTH = 10;
export const MAX_PASSWORD_LENGTH = 128;

// 去掉容易混淆的 0 o 1 l i
const PASSWORD_ALPHABET = "abcdefghjkmnpqrstuvwxyz23456789";
const PAIRING_ALPHABET = "ABCDEFGHJKLMNPQRSTUVWXYZ23456789";

export function toHex(bytes: ArrayBuffer | Uint8Array): string {
	const arr = bytes instanceof Uint8Array ? bytes : new Uint8Array(bytes);
	let out = "";
	for (const b of arr) {
		out += b.toString(16).padStart(2, "0");
	}
	return out;
}

export function fromHex(hex: string): Uint8Array<ArrayBuffer> {
	const buf = new ArrayBuffer(Math.floor(hex.length / 2));
	const out = new Uint8Array(buf);
	for (let i = 0; i < out.length; i++) {
		out[i] = Number.parseInt(hex.slice(i * 2, i * 2 + 2), 16);
	}
	return out;
}

export function base64Url(bytes: Uint8Array): string {
	let binary = "";
	for (const b of bytes) {
		binary += String.fromCharCode(b);
	}
	return btoa(binary)
		.replace(/\+/g, "-")
		.replace(/\//g, "_")
		.replace(/=+$/g, "");
}

export async function sha256Hex(text: string): Promise<string> {
	const digest = await crypto.subtle.digest(
		"SHA-256",
		new TextEncoder().encode(text),
	);
	return toHex(digest);
}

export function randomString(alphabet: string, length: number): string {
	const out: string[] = [];
	const limit = Math.floor(256 / alphabet.length) * alphabet.length;
	while (out.length < length) {
		const buf = crypto.getRandomValues(new Uint8Array(length * 2));
		for (const byte of buf) {
			if (byte < limit && out.length < length) {
				out.push(alphabet[byte % alphabet.length] ?? "");
			}
		}
	}
	return out.join("");
}

export function randomToken(prefix: string, byteLength = 24): string {
	const bytes = crypto.getRandomValues(new Uint8Array(byteLength));
	return `${prefix}${base64Url(bytes)}`;
}

/** 管理员创建用户或重置密码时生成的初始密码，形如 xxxx-xxxx-xxxx-xxxx。 */
export function newPassword(): string {
	return randomString(PASSWORD_ALPHABET, 16).match(/.{4}/g)?.join("-") ?? "";
}

/** 8 位一次性设备配对码，形如 XXXX-XXXX。 */
export function newPairingCode(): string {
	const raw = randomString(PAIRING_ALPHABET, 8);
	return `${raw.slice(0, 4)}-${raw.slice(4)}`;
}

export function normalizePairingCode(input: unknown): string {
	if (typeof input !== "string") return "";
	return input.replace(/[\s-]+/g, "").toUpperCase();
}

export async function timingSafeEqualStrings(
	a: string,
	b: string,
): Promise<boolean> {
	const enc = new TextEncoder();
	const [ha, hb] = await Promise.all([
		crypto.subtle.digest("SHA-256", enc.encode(a)),
		crypto.subtle.digest("SHA-256", enc.encode(b)),
	]);
	const ba = new Uint8Array(ha);
	const bb = new Uint8Array(hb);
	if (typeof crypto.subtle.timingSafeEqual === "function") {
		return crypto.subtle.timingSafeEqual(ba, bb);
	}
	let diff = 0;
	for (let i = 0; i < ba.length; i++) {
		diff |= (ba[i] ?? 0) ^ (bb[i] ?? 0);
	}
	return diff === 0;
}

async function derivePbkdf2(
	password: string,
	salt: Uint8Array<ArrayBuffer>,
	iterations: number,
): Promise<Uint8Array<ArrayBuffer>> {
	const key = await crypto.subtle.importKey(
		"raw",
		new TextEncoder().encode(password),
		"PBKDF2",
		false,
		["deriveBits"],
	);
	const bits = await crypto.subtle.deriveBits(
		{ name: "PBKDF2", hash: "SHA-256", salt, iterations },
		key,
		256,
	);
	return new Uint8Array(bits);
}

export async function hashPassword(password: string): Promise<string> {
	const salt = crypto.getRandomValues(new Uint8Array(new ArrayBuffer(16)));
	const hash = await derivePbkdf2(password, salt, PBKDF2_ITERATIONS);
	return `${PBKDF2_SCHEME}$${PBKDF2_ITERATIONS}$${toHex(salt)}$${toHex(hash)}`;
}

export async function verifyPassword(
	password: string,
	stored: string,
): Promise<boolean> {
	const [scheme, iterText, salt, hash] = stored.split("$");
	const iterations = Number(iterText);
	if (
		scheme !== PBKDF2_SCHEME ||
		!Number.isInteger(iterations) ||
		iterations < 1 ||
		!salt ||
		!hash
	) {
		return false;
	}
	const expected = fromHex(hash);
	const actual = await derivePbkdf2(password, fromHex(salt), iterations);
	if (actual.length !== expected.length) return false;
	if (typeof crypto.subtle.timingSafeEqual === "function") {
		return crypto.subtle.timingSafeEqual(actual, expected);
	}
	let diff = 0;
	for (let i = 0; i < actual.length; i++) {
		diff |= (actual[i] ?? 0) ^ (expected[i] ?? 0);
	}
	return diff === 0;
}

let dummyHash: Promise<string> | undefined;

export async function verifyDummy(password: string): Promise<false> {
	dummyHash ??= hashPassword(newPassword());
	await verifyPassword(password, await dummyHash);
	return false;
}

export function passwordProblem(password: unknown): string | undefined {
	if (typeof password !== "string" || password.length < MIN_PASSWORD_LENGTH) {
		return `新密码至少需要 ${MIN_PASSWORD_LENGTH} 位`;
	}
	if (password.length > MAX_PASSWORD_LENGTH) {
		return `新密码不能超过 ${MAX_PASSWORD_LENGTH} 位`;
	}
	return undefined;
}

export async function gzipBytes(input: Uint8Array): Promise<Uint8Array> {
	const body = new Response(input).body;
	if (!body) return new Uint8Array();
	const stream = body.pipeThrough(new CompressionStream("gzip"));
	return new Uint8Array(await new Response(stream).arrayBuffer());
}

export async function readPossiblyGzippedJson(
	request: Request,
): Promise<unknown> {
	const encoding = (
		request.headers.get("Content-Encoding") ?? ""
	).toLowerCase();
	if (encoding === "gzip" && request.body) {
		const stream = request.body.pipeThrough(new DecompressionStream("gzip"));
		const text = await new Response(stream).text();
		return JSON.parse(text);
	}
	const text = await request.text();
	if (!text.trim()) return {};
	return JSON.parse(text);
}

export async function gunzipJson(bytes: ArrayBuffer): Promise<unknown> {
	const arr = new Uint8Array(bytes);
	if (arr.length >= 2 && arr[0] === 0x1f && arr[1] === 0x8b) {
		const stream = new Response(arr).body?.pipeThrough(
			new DecompressionStream("gzip"),
		);
		if (!stream) return null;
		return JSON.parse(await new Response(stream).text());
	}
	return JSON.parse(new TextDecoder().decode(arr));
}
