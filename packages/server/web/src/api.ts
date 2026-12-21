export interface CategoryMeta {
	id: string;
	name: string;
	defaultEnabled: boolean;
	sensitive: boolean;
	items: string[];
}

export interface UserInfo {
	id: string;
	username: string;
	email: string | null;
	mustChangePassword: boolean;
	disabled: boolean;
	timezone: string;
	dndEnabled: boolean;
	dndStart: string;
	dndEnd: string;
	notifyCooldownMin: number;
	createdAt: number;
}

export class ApiError extends Error {
	status: number;
	constructor(message: string, status: number) {
		super(message);
		this.status = status;
	}
}

export async function apiFetch<T = Record<string, unknown>>(
	path: string,
	init: RequestInit = {},
): Promise<T> {
	const headers = new Headers(init.headers);
	if (init.body && !headers.has("Content-Type")) {
		headers.set("Content-Type", "application/json");
	}
	const res = await fetch(path, {
		...init,
		headers,
		credentials: "same-origin",
	});
	const data = (await res.json().catch(() => ({}))) as Record<string, unknown>;
	if (!res.ok) {
		const msg =
			typeof data.message === "string"
				? data.message
				: typeof data.error === "string"
					? data.error
					: "请求失败，请稍后重试";
		throw new ApiError(msg, res.status);
	}
	return data as T;
}
