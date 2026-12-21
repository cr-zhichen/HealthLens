export const SERVICE_NAME = "healthlens";
export const SERVICE_VERSION = "0.1.0";

export default {
	async fetch(request: Request, env: Env): Promise<Response> {
		const url = new URL(request.url);

		if (url.pathname === "/api/health" && request.method === "GET") {
			return Response.json({
				ok: true,
				service: SERVICE_NAME,
				version: SERVICE_VERSION,
			});
		}

		if (url.pathname.startsWith("/api/")) {
			return Response.json(
				{ error: "not_found", message: "接口不存在" },
				{ status: 404 },
			);
		}

		return env.ASSETS.fetch(request);
	},
} satisfies ExportedHandler<Env>;
