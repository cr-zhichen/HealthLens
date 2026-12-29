import { DatabaseSync, type SQLInputValue } from "node:sqlite";
import worker from "../src/index.ts";
import type { AppEnv } from "../src/types.ts";

class SqlitePreparedStatement {
	private readonly db: DatabaseSync;
	private readonly sql: string;
	private readonly params: SQLInputValue[];

	constructor(db: DatabaseSync, sql: string, params: SQLInputValue[] = []) {
		this.db = db;
		this.sql = sql;
		this.params = params;
	}

	bind(...values: unknown[]): SqlitePreparedStatement {
		return new SqlitePreparedStatement(
			this.db,
			this.sql,
			values.map((v) => (v === undefined ? null : (v as SQLInputValue))),
		);
	}

	async first<T = Record<string, unknown>>(col?: string): Promise<T | null> {
		const row = this.db.prepare(this.sql).get(...this.params) as
			| Record<string, unknown>
			| undefined;
		if (!row) return null;
		if (col) return (row[col] as T) ?? null;
		return { ...row } as T;
	}

	async all<T = Record<string, unknown>>(): Promise<{
		results: T[];
		success: true;
		meta: Record<string, unknown>;
	}> {
		const rows = this.db.prepare(this.sql).all(...this.params) as Array<
			Record<string, unknown>
		>;
		return {
			results: rows.map((r) => ({ ...r }) as T),
			success: true,
			meta: { changes: 0 },
		};
	}

	async run(): Promise<{
		results: unknown[];
		success: true;
		meta: { changes: number; last_row_id: number };
	}> {
		const res = this.db.prepare(this.sql).run(...this.params);
		return {
			results: [],
			success: true,
			meta: {
				changes: Number(res.changes ?? 0),
				last_row_id: Number(res.lastInsertRowid ?? 0),
			},
		};
	}

	execSync(): { results: unknown[]; success: true; meta: { changes: number } } {
		const trimmed = this.sql.trim().toUpperCase();
		if (trimmed.startsWith("SELECT")) {
			const rows = this.db.prepare(this.sql).all(...this.params);
			return { results: rows, success: true, meta: { changes: 0 } };
		}
		const res = this.db.prepare(this.sql).run(...this.params);
		return {
			results: [],
			success: true,
			meta: { changes: Number(res.changes ?? 0) },
		};
	}
}

export function createSqliteD1(): D1Database {
	const db = new DatabaseSync(":memory:");
	db.exec("PRAGMA foreign_keys = ON;");
	return {
		prepare(sql: string) {
			return new SqlitePreparedStatement(db, sql);
		},
		async batch(statements: SqlitePreparedStatement[]) {
			db.exec("BEGIN");
			try {
				const out = statements.map((s) => s.execSync());
				db.exec("COMMIT");
				return out;
			} catch (err) {
				db.exec("ROLLBACK");
				throw err;
			}
		},
		async exec(sql: string) {
			db.exec(sql);
			return { count: 1, duration: 0 };
		},
	} as unknown as D1Database;
}

interface KvEntry {
	value: string;
	metadata?: unknown;
	expiration?: number;
}

export function createMemoryKV(): KVNamespace {
	const store = new Map<string, KvEntry>();
	const isAlive = (entry: KvEntry | undefined): entry is KvEntry => {
		if (!entry) return false;
		if (entry.expiration && entry.expiration <= Math.floor(Date.now() / 1000)) {
			return false;
		}
		return true;
	};

	return {
		async get(key: string, opts?: string | { type?: string }) {
			const entry = store.get(key);
			if (!isAlive(entry)) {
				store.delete(key);
				return null;
			}
			const type = typeof opts === "string" ? opts : opts?.type;
			if (type === "json") return JSON.parse(entry.value);
			if (type === "arrayBuffer") {
				return new TextEncoder().encode(entry.value).buffer;
			}
			return entry.value;
		},
		async getWithMetadata(key: string, opts?: string | { type?: string }) {
			const entry = store.get(key);
			if (!isAlive(entry)) {
				store.delete(key);
				return { value: null, metadata: null, cacheStatus: null };
			}
			const type = typeof opts === "string" ? opts : opts?.type;
			const value = type === "json" ? JSON.parse(entry.value) : entry.value;
			return {
				value,
				metadata: entry.metadata ?? null,
				cacheStatus: null,
			};
		},
		async put(
			key: string,
			value: string | ArrayBuffer | ArrayBufferView,
			options?: {
				expiration?: number;
				expirationTtl?: number;
				metadata?: unknown;
			},
		) {
			const text =
				typeof value === "string"
					? value
					: new TextDecoder().decode(
							value instanceof ArrayBuffer
								? new Uint8Array(value)
								: new Uint8Array(
										value.buffer,
										value.byteOffset,
										value.byteLength,
									),
						);
			const expiration = options?.expiration
				? options.expiration
				: options?.expirationTtl
					? Math.floor(Date.now() / 1000) + options.expirationTtl
					: undefined;
			store.set(key, { value: text, metadata: options?.metadata, expiration });
		},
		async delete(key: string) {
			store.delete(key);
		},
		async list(options?: { prefix?: string; limit?: number; cursor?: string }) {
			const prefix = options?.prefix ?? "";
			const keys: Array<{
				name: string;
				expiration?: number;
				metadata?: unknown;
			}> = [];
			for (const [k, entry] of store.entries()) {
				if (!isAlive(entry)) {
					store.delete(k);
					continue;
				}
				if (k.startsWith(prefix)) {
					keys.push({
						name: k,
						expiration: entry.expiration,
						metadata: entry.metadata,
					});
				}
			}
			keys.sort((a, b) => a.name.localeCompare(b.name));
			const limit = options?.limit ?? 1000;
			return {
				keys: keys.slice(0, limit),
				list_complete: keys.length <= limit,
				cacheStatus: null,
			};
		},
	} as unknown as KVNamespace;
}

export function createMemoryR2() {
	const objects = new Map<
		string,
		{ bytes: Uint8Array; httpMetadata?: R2HTTPMetadata }
	>();
	const bucket = {
		async put(
			key: string,
			value: Uint8Array | ArrayBuffer | string | ReadableStream,
			options?: { httpMetadata?: R2HTTPMetadata },
		) {
			let bytes: Uint8Array;
			if (value instanceof Uint8Array) bytes = value;
			else if (value instanceof ArrayBuffer) bytes = new Uint8Array(value);
			else if (typeof value === "string")
				bytes = new TextEncoder().encode(value);
			else bytes = new Uint8Array(await new Response(value).arrayBuffer());
			objects.set(key, { bytes, httpMetadata: options?.httpMetadata });
			return { key, size: bytes.byteLength };
		},
		async get(key: string) {
			const entry = objects.get(key);
			if (!entry) return null;
			return {
				key,
				size: entry.bytes.byteLength,
				httpMetadata: entry.httpMetadata,
				body: new Response(entry.bytes as unknown as BodyInit).body,
				async arrayBuffer() {
					return entry.bytes.slice().buffer;
				},
				async text() {
					return new TextDecoder().decode(entry.bytes);
				},
			};
		},
		async delete(keys: string | string[]) {
			const list = Array.isArray(keys) ? keys : [keys];
			for (const k of list) objects.delete(k);
		},
		async list(options?: { prefix?: string; limit?: number }) {
			const prefix = options?.prefix ?? "";
			const matched = [...objects.entries()]
				.filter(([k]) => k.startsWith(prefix))
				.map(([k, v]) => ({ key: k, size: v.bytes.byteLength }));
			return { objects: matched, truncated: false };
		},
	} as unknown as R2Bucket;

	return { bucket, objects };
}

export function createExecutionContext() {
	const pending: Promise<unknown>[] = [];
	const ctx = {
		waitUntil(p: Promise<unknown>) {
			pending.push(p);
		},
		passThroughOnException() {},
		props: {},
	} as unknown as ExecutionContext;
	async function flushWaitUntil(): Promise<void> {
		while (pending.length > 0) {
			const batch = pending.splice(0, pending.length);
			await Promise.allSettled(batch);
		}
	}
	return { ctx, flushWaitUntil };
}

export interface RecordedEmail {
	from: string;
	to: string;
	subject: string;
	text: string;
	html: string;
}

export function createTestHarness(
	options: {
		adminKey?: string;
		emailFrom?: string;
		allowRegistration?: boolean;
		mockEmail?: boolean;
	} = {},
) {
	const db = createSqliteD1();
	const kv = createMemoryKV();
	const r2 = createMemoryR2();
	const assetRequests: string[] = [];
	const sentEmails: RecordedEmail[] = [];
	const failRecipients = new Set<string>();

	const mockEmailBinding = options.mockEmail
		? ({
				async send(message: {
					from: string;
					to: string | string[];
					subject?: string;
					text?: string;
					html?: string;
				}) {
					const recipients = Array.isArray(message.to)
						? message.to
						: [message.to];
					for (const recipient of recipients) {
						if (failRecipients.has(recipient)) {
							throw new Error(`simulated email failure for ${recipient}`);
						}
					}
					for (const recipient of recipients) {
						sentEmails.push({
							from: message.from,
							to: recipient,
							subject: message.subject ?? "",
							text: message.text ?? "",
							html: message.html ?? "",
						});
					}
					return { messageId: `mock-${sentEmails.length}` };
				},
			} as unknown as SendEmail)
		: undefined;

	const env: AppEnv = {
		DB: db,
		OAUTH_KV: kv,
		STORAGE: r2.bucket,
		ADMIN_KEY: options.adminKey ?? "test-admin-secret-key",
		EMAIL: mockEmailBinding,
		EMAIL_FROM: options.emailFrom,
		ALLOW_REGISTRATION: options.allowRegistration ? "true" : undefined,
		DISABLE_EXTERNAL_WEATHER: "true",
		ASSETS: {
			async fetch(input: RequestInfo | URL): Promise<Response> {
				const url =
					typeof input === "string"
						? input
						: input instanceof URL
							? input.href
							: input.url;
				assetRequests.push(url);
				return new Response("<h1>HealthLens SPA</h1>", {
					headers: { "content-type": "text/html; charset=utf-8" },
				});
			},
		} as unknown as Fetcher,
	};

	const { ctx, flushWaitUntil } = createExecutionContext();

	function fetchWorker(
		pathOrUrl: string,
		init?: RequestInit,
	): Promise<Response> {
		const url = pathOrUrl.startsWith("http")
			? pathOrUrl
			: `https://healthlens.example.com${pathOrUrl}`;
		return worker.fetch(new Request(url, init), env, ctx);
	}

	return {
		env,
		ctx,
		r2,
		assetRequests,
		sentEmails,
		failRecipients,
		flushWaitUntil,
		fetchWorker,
	};
}

export function extractCookie(response: Response): string {
	const raw = response.headers.get("set-cookie") ?? "";
	return raw.split(";")[0] ?? "";
}

export async function createSignedInUser(
	harness: ReturnType<typeof createTestHarness>,
	username = "zgccrui",
	newPassword = "healthlens-new-password-2026",
) {
	const createRes = await harness.fetchWorker("/admin/api/users", {
		method: "POST",
		headers: {
			Authorization: `Bearer ${harness.env.ADMIN_KEY}`,
			"Content-Type": "application/json",
		},
		body: JSON.stringify({ username, email: `${username}@example.com` }),
	});
	const created = (await createRes.json()) as {
		user: { id: string; username: string };
		password: string;
	};

	const loginRes = await harness.fetchWorker("/api/auth/login", {
		method: "POST",
		headers: {
			Origin: "https://healthlens.example.com",
			"Content-Type": "application/json",
		},
		body: JSON.stringify({ identifier: username, password: created.password }),
	});
	const cookie = extractCookie(loginRes);

	await harness.fetchWorker("/api/auth/password", {
		method: "POST",
		headers: {
			Origin: "https://healthlens.example.com",
			Cookie: cookie,
			"Content-Type": "application/json",
		},
		body: JSON.stringify({
			currentPassword: created.password,
			newPassword,
		}),
	});

	return { userId: created.user.id, username, cookie, password: newPassword };
}

export interface McpRpcResponse {
	jsonrpc?: string;
	id?: number | string;
	result: {
		isError?: boolean;
		content: Array<{ type: string; text: string }>;
	};
}

export async function parseMcpSseOrJson(
	response: Response,
): Promise<McpRpcResponse> {
	const ct = response.headers.get("content-type") ?? "";
	const text = await response.text();
	if (ct.includes("text/event-stream")) {
		const dataLines = text
			.split("\n")
			.filter((line) => line.startsWith("data:"))
			.map((line) => line.slice(5).trim())
			.filter(Boolean);
		const last = dataLines[dataLines.length - 1];
		return (last ? JSON.parse(last) : null) as McpRpcResponse;
	}
	return (text ? JSON.parse(text) : null) as McpRpcResponse;
}
