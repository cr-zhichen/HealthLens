import { deleteR2Prefix, requireSession } from "./auth.ts";
import { gzipBytes, randomToken, sha256Hex } from "./crypto.ts";
import {
	isSameOrigin,
	jsonError,
	localDateInTimezone,
	notFound,
	readJson,
	shiftDate,
} from "./http.ts";
import { isCategoryId } from "./taxonomy.ts";
import type { AppEnv } from "./types.ts";

const EXPORT_LINK_TTL_MS = 10 * 60_000;

function csvEscape(val: unknown): string {
	const s = val === null || val === undefined ? "" : String(val);
	if (/[",\n\r]/.test(s)) {
		return `"${s.replace(/"/g, '""')}"`;
	}
	return s;
}

export async function handleDataRoute(
	request: Request,
	env: AppEnv,
	parts: string[],
): Promise<Response> {
	const session = await requireSession(request, env.DB);
	if (session instanceof Response) return session;
	const userId = session.user.id;
	const [action, target] = parts;

	if (action === "stats" && request.method === "GET") {
		const [daysRow, archiveRow] = await Promise.all([
			env.DB.prepare(
				"SELECT COUNT(DISTINCT date) AS days FROM metric_daily WHERE user_id = ?",
			)
				.bind(userId)
				.first<{ days: number }>(),
			env.DB.prepare(
				"SELECT COUNT(*) AS batches, COALESCE(SUM(byte_size), 0) AS bytes FROM sync_batches WHERE user_id = ?",
			)
				.bind(userId)
				.first<{ batches: number; bytes: number }>(),
		]);
		return Response.json({
			archivedDays: Number(daysRow?.days ?? 0),
			batchCount: Number(archiveRow?.batches ?? 0),
			compressedBytes: Number(archiveRow?.bytes ?? 0),
		});
	}

	if (!isSameOrigin(request)) {
		return jsonError("非法跨站请求", 403);
	}

	if (action === "export" && request.method === "POST") {
		const body = await readJson(request);
		const range = typeof body.range === "string" ? body.range : "30d";
		const format = body.format === "csv" ? "csv" : "json";
		const today = localDateInTimezone(Date.now(), session.user.timezone);
		const startDate =
			range === "all"
				? "1970-01-01"
				: shiftDate(today, -(range === "1y" ? 364 : range === "90d" ? 89 : 29));

		const [
			metrics,
			sleeps,
			workouts,
			samples,
			latestLocation,
			locationVisits,
			environmentDaily,
			motionLatest,
			medications,
			medicationLogs,
			calendarEvents,
			reminderItems,
			deviceAlarms,
			contextSignals,
		] = await Promise.all([
			env.DB.prepare(
				"SELECT date, metric, category, unit, sum_value, avg_value, min_value, max_value, latest_value, sample_count, source_provider, source_name FROM metric_daily WHERE user_id = ? AND date >= ? ORDER BY date DESC, metric ASC",
			)
				.bind(userId, startDate)
				.all(),
			env.DB.prepare(
				"SELECT date, is_primary, start_at, end_at, in_bed_sec, asleep_sec, deep_sec, rem_sec, core_sec, awake_sec, efficiency, avg_hr, min_hr, avg_hrv, wrist_temp_delta, respiratory_rate, breathing_disturbances, source_provider, source_name, supplement_sources_json FROM sleep_sessions WHERE user_id = ? AND deleted_at IS NULL AND date >= ? ORDER BY date DESC, is_primary DESC",
			)
				.bind(userId, startDate)
				.all(),
			env.DB.prepare(
				"SELECT id, local_date, activity_type, activity_label, start_at, end_at, duration_sec, active_energy_kcal, total_distance_m, elevation_ascended_m, avg_hr, max_hr, avg_power_w, metadata_json, source_provider, source_name FROM workouts WHERE user_id = ? AND deleted_at IS NULL AND local_date >= ? ORDER BY start_at DESC",
			)
				.bind(userId, startDate)
				.all(),
			env.DB.prepare(
				"SELECT id, local_date, category, type, start_at, value_num, value_num2, value_text, unit, source_name, source_provider, payload_json FROM health_samples WHERE user_id = ? AND deleted_at IS NULL AND local_date >= ? ORDER BY start_at DESC",
			)
				.bind(userId, startDate)
				.all(),
			env.DB.prepare("SELECT * FROM location_latest WHERE user_id = ?")
				.bind(userId)
				.first(),
			env.DB.prepare(
				"SELECT * FROM location_visits WHERE user_id = ? ORDER BY arrival_at DESC",
			)
				.bind(userId)
				.all(),
			env.DB.prepare(
				"SELECT * FROM environment_daily WHERE user_id = ? AND date >= ? ORDER BY date DESC",
			)
				.bind(userId, startDate)
				.all(),
			env.DB.prepare("SELECT * FROM motion_latest WHERE user_id = ?")
				.bind(userId)
				.first(),
			env.DB.prepare(
				"SELECT * FROM medications WHERE user_id = ? AND deleted_at IS NULL",
			)
				.bind(userId)
				.all(),
			env.DB.prepare(
				"SELECT * FROM medication_logs WHERE user_id = ? AND deleted_at IS NULL AND local_date >= ? ORDER BY logged_at DESC",
			)
				.bind(userId, startDate)
				.all(),
			env.DB.prepare(
				"SELECT * FROM calendar_events WHERE user_id = ? AND local_date >= ? ORDER BY start_at ASC",
			)
				.bind(userId, startDate)
				.all(),
			env.DB.prepare(
				"SELECT * FROM reminder_items WHERE user_id = ? ORDER BY is_completed ASC, due_at ASC",
			)
				.bind(userId)
				.all(),
			env.DB.prepare(
				"SELECT * FROM device_alarms WHERE user_id = ? ORDER BY updated_at DESC",
			)
				.bind(userId)
				.all(),
			env.DB.prepare(
				"SELECT * FROM context_signals WHERE user_id = ? AND local_date >= ? ORDER BY recorded_at DESC",
			)
				.bind(userId, startDate)
				.all(),
		]);

		let contentBytes: Uint8Array;
		let contentType: string;
		let filename: string;
		if (format === "csv") {
			const header =
				"date,category,metric,unit,sum,avg,min,max,latest,sample_count,source_provider,source_name";
			const rows = (metrics.results as Array<Record<string, unknown>>).map(
				(r) =>
					[
						r.date,
						r.category,
						r.metric,
						r.unit,
						r.sum_value,
						r.avg_value,
						r.min_value,
						r.max_value,
						r.latest_value,
						r.sample_count,
						r.source_provider,
						r.source_name,
					]
						.map(csvEscape)
						.join(","),
			);
			contentBytes = new TextEncoder().encode([header, ...rows].join("\n"));
			contentType = "text/csv; charset=utf-8";
			filename = `healthlens-export-${today}.csv`;
		} else {
			const doc = {
				exportedAt: new Date().toISOString(),
				username: session.user.username,
				range,
				dailyMetrics: metrics.results,
				sleepSessions: sleeps.results,
				workouts: workouts.results,
				samples: samples.results,
				latestLocation: latestLocation ?? null,
				locationVisits: locationVisits.results,
				environmentDaily: environmentDaily.results,
				motionLatest: motionLatest ?? null,
				medications: medications.results,
				medicationLogs: medicationLogs.results,
				calendarEvents: calendarEvents.results,
				reminderItems: reminderItems.results,
				deviceAlarms: deviceAlarms.results,
				contextSignals: contextSignals.results,
			};
			contentBytes = new TextEncoder().encode(JSON.stringify(doc, null, 2));
			contentType = "application/json; charset=utf-8";
			filename = `healthlens-export-${today}.json`;
		}

		const job = await createDownloadJob(
			env,
			userId,
			filename,
			contentType,
			contentBytes,
		);
		return Response.json(job);
	}

	if (action === "backup" && request.method === "POST") {
		const today = localDateInTimezone(Date.now(), session.user.timezone);
		const [
			daily,
			hourly,
			sleeps,
			workouts,
			samples,
			batches,
			latestLocation,
			locationVisits,
			environmentDaily,
			motionLatest,
			medications,
			medicationLogs,
			calendarEvents,
			reminderItems,
			deviceAlarms,
			contextSignals,
		] = await Promise.all([
			env.DB.prepare("SELECT * FROM metric_daily WHERE user_id = ?")
				.bind(userId)
				.all(),
			env.DB.prepare("SELECT * FROM metric_hourly WHERE user_id = ?")
				.bind(userId)
				.all(),
			env.DB.prepare(
				"SELECT * FROM sleep_sessions WHERE user_id = ? AND deleted_at IS NULL",
			)
				.bind(userId)
				.all(),
			env.DB.prepare(
				"SELECT * FROM workouts WHERE user_id = ? AND deleted_at IS NULL",
			)
				.bind(userId)
				.all(),
			env.DB.prepare(
				"SELECT * FROM health_samples WHERE user_id = ? AND deleted_at IS NULL",
			)
				.bind(userId)
				.all(),
			env.DB.prepare(
				"SELECT id, categories_json, record_count, deleted_count, r2_key, byte_size, created_at FROM sync_batches WHERE user_id = ? ORDER BY created_at DESC",
			)
				.bind(userId)
				.all(),
			env.DB.prepare("SELECT * FROM location_latest WHERE user_id = ?")
				.bind(userId)
				.first(),
			env.DB.prepare(
				"SELECT * FROM location_visits WHERE user_id = ? ORDER BY arrival_at DESC",
			)
				.bind(userId)
				.all(),
			env.DB.prepare(
				"SELECT * FROM environment_daily WHERE user_id = ? ORDER BY date DESC",
			)
				.bind(userId)
				.all(),
			env.DB.prepare("SELECT * FROM motion_latest WHERE user_id = ?")
				.bind(userId)
				.first(),
			env.DB.prepare(
				"SELECT * FROM medications WHERE user_id = ? AND deleted_at IS NULL",
			)
				.bind(userId)
				.all(),
			env.DB.prepare(
				"SELECT * FROM medication_logs WHERE user_id = ? AND deleted_at IS NULL",
			)
				.bind(userId)
				.all(),
			env.DB.prepare("SELECT * FROM calendar_events WHERE user_id = ?")
				.bind(userId)
				.all(),
			env.DB.prepare("SELECT * FROM reminder_items WHERE user_id = ?")
				.bind(userId)
				.all(),
			env.DB.prepare("SELECT * FROM device_alarms WHERE user_id = ?")
				.bind(userId)
				.all(),
			env.DB.prepare("SELECT * FROM context_signals WHERE user_id = ?")
				.bind(userId)
				.all(),
		]);

		const bundle = {
			schemaVersion: 2,
			createdAt: new Date().toISOString(),
			user: {
				username: session.user.username,
				timezone: session.user.timezone,
			},
			dailyMetrics: daily.results,
			hourlyMetrics: hourly.results,
			sleepSessions: sleeps.results,
			workouts: workouts.results,
			samples: samples.results,
			latestLocation: latestLocation ?? null,
			locationVisits: locationVisits.results,
			environmentDaily: environmentDaily.results,
			motionLatest: motionLatest ?? null,
			medications: medications.results,
			medicationLogs: medicationLogs.results,
			calendarEvents: calendarEvents.results,
			reminderItems: reminderItems.results,
			deviceAlarms: deviceAlarms.results,
			contextSignals: contextSignals.results,
			rawArchives: batches.results,
		};
		const gzipped = await gzipBytes(
			new TextEncoder().encode(JSON.stringify(bundle)),
		);
		const job = await createDownloadJob(
			env,
			userId,
			`healthlens-backup-${today}.json.gz`,
			"application/gzip",
			gzipped,
		);
		return Response.json(job);
	}

	if (action === "categories" && target && request.method === "DELETE") {
		if (!isCategoryId(target)) {
			return jsonError("无效的数据分类", 400);
		}
		const stmts = [
			env.DB.prepare(
				"DELETE FROM metric_daily WHERE user_id = ? AND category = ?",
			).bind(userId, target),
			env.DB.prepare(
				"DELETE FROM metric_hourly WHERE user_id = ? AND category = ?",
			).bind(userId, target),
			env.DB.prepare(
				"DELETE FROM health_samples WHERE user_id = ? AND category = ?",
			).bind(userId, target),
		];
		if (target === "activity") {
			stmts.push(
				env.DB.prepare("DELETE FROM motion_latest WHERE user_id = ?").bind(
					userId,
				),
			);
		}
		if (target === "sleep") {
			stmts.push(
				env.DB.prepare("DELETE FROM sleep_sessions WHERE user_id = ?").bind(
					userId,
				),
			);
		}
		if (target === "workouts") {
			stmts.push(
				env.DB.prepare("DELETE FROM workouts WHERE user_id = ?").bind(userId),
			);
			await deleteR2Prefix(env.STORAGE, `workouts/${userId}/`);
		}
		if (target === "medications") {
			stmts.push(
				env.DB.prepare("DELETE FROM medications WHERE user_id = ?").bind(
					userId,
				),
				env.DB.prepare("DELETE FROM medication_logs WHERE user_id = ?").bind(
					userId,
				),
			);
		}
		if (target === "schedule") {
			stmts.push(
				env.DB.prepare("DELETE FROM calendar_events WHERE user_id = ?").bind(
					userId,
				),
				env.DB.prepare("DELETE FROM reminder_items WHERE user_id = ?").bind(
					userId,
				),
				env.DB.prepare(
					"DELETE FROM device_commands WHERE user_id = ? AND category = 'schedule'",
				).bind(userId),
			);
		}
		if (target === "alarms") {
			stmts.push(
				env.DB.prepare("DELETE FROM device_alarms WHERE user_id = ?").bind(
					userId,
				),
				env.DB.prepare(
					"DELETE FROM device_commands WHERE user_id = ? AND category = 'alarms'",
				).bind(userId),
			);
		}
		if (target === "signals") {
			stmts.push(
				env.DB.prepare("DELETE FROM context_signals WHERE user_id = ?").bind(
					userId,
				),
			);
		}
		if (target === "location") {
			stmts.push(
				env.DB.prepare("DELETE FROM location_latest WHERE user_id = ?").bind(
					userId,
				),
				env.DB.prepare("DELETE FROM location_visits WHERE user_id = ?").bind(
					userId,
				),
				env.DB.prepare("DELETE FROM environment_daily WHERE user_id = ?").bind(
					userId,
				),
			);
		} else if (
			target !== "schedule" &&
			target !== "alarms" &&
			target !== "signals"
		) {
			stmts.push(
				env.DB.prepare(
					"UPDATE users SET data_epoch = data_epoch + 1, updated_at = ? WHERE id = ?",
				).bind(Date.now(), userId),
			);
		}
		await env.DB.batch(stmts);
		return Response.json({ ok: true, deletedCategory: target });
	}

	if (action === "all" && request.method === "DELETE") {
		await Promise.all([
			deleteR2Prefix(env.STORAGE, `raw/${userId}/`),
			deleteR2Prefix(env.STORAGE, `workouts/${userId}/`),
			deleteR2Prefix(env.STORAGE, `exports/${userId}/`),
		]);
		await env.DB.batch([
			env.DB.prepare("DELETE FROM export_jobs WHERE user_id = ?").bind(userId),
			env.DB.prepare("DELETE FROM metric_daily WHERE user_id = ?").bind(userId),
			env.DB.prepare("DELETE FROM metric_hourly WHERE user_id = ?").bind(
				userId,
			),
			env.DB.prepare("DELETE FROM sleep_sessions WHERE user_id = ?").bind(
				userId,
			),
			env.DB.prepare("DELETE FROM workouts WHERE user_id = ?").bind(userId),
			env.DB.prepare("DELETE FROM health_samples WHERE user_id = ?").bind(
				userId,
			),
			env.DB.prepare("DELETE FROM location_visits WHERE user_id = ?").bind(
				userId,
			),
			env.DB.prepare("DELETE FROM location_latest WHERE user_id = ?").bind(
				userId,
			),
			env.DB.prepare("DELETE FROM environment_daily WHERE user_id = ?").bind(
				userId,
			),
			env.DB.prepare("DELETE FROM motion_latest WHERE user_id = ?").bind(
				userId,
			),
			env.DB.prepare("DELETE FROM medications WHERE user_id = ?").bind(userId),
			env.DB.prepare("DELETE FROM medication_logs WHERE user_id = ?").bind(
				userId,
			),
			env.DB.prepare("DELETE FROM calendar_events WHERE user_id = ?").bind(
				userId,
			),
			env.DB.prepare("DELETE FROM reminder_items WHERE user_id = ?").bind(
				userId,
			),
			env.DB.prepare("DELETE FROM device_alarms WHERE user_id = ?").bind(
				userId,
			),
			env.DB.prepare("DELETE FROM context_signals WHERE user_id = ?").bind(
				userId,
			),
			env.DB.prepare("DELETE FROM device_commands WHERE user_id = ?").bind(
				userId,
			),
			env.DB.prepare("DELETE FROM sync_batches WHERE user_id = ?").bind(userId),
			env.DB.prepare(
				"UPDATE users SET data_epoch = data_epoch + 1, updated_at = ? WHERE id = ?",
			).bind(Date.now(), userId),
		]);
		return Response.json({ ok: true });
	}

	return notFound();
}

async function createDownloadJob(
	env: AppEnv,
	userId: string,
	filename: string,
	contentType: string,
	bytes: Uint8Array,
) {
	const rawToken = randomToken("hldl_", 24);
	const tokenHash = await sha256Hex(rawToken);
	const now = Date.now();
	const expiresAt = now + EXPORT_LINK_TTL_MS;
	const r2Key = `exports/${userId}/${tokenHash}/${filename}`;
	await env.STORAGE.put(r2Key, bytes, {
		httpMetadata: { contentType },
	});
	await env.DB.prepare(
		`INSERT INTO export_jobs (token_hash, user_id, r2_key, filename, content_type, byte_size, expires_at, created_at)
		 VALUES (?, ?, ?, ?, ?, ?, ?, ?)`,
	)
		.bind(
			tokenHash,
			userId,
			r2Key,
			filename,
			contentType,
			bytes.byteLength,
			expiresAt,
			now,
		)
		.run();
	return {
		downloadUrl: `/downloads/${rawToken}`,
		filename,
		byteSize: bytes.byteLength,
		expiresAt,
	};
}

export async function handleDownloadRoute(
	request: Request,
	env: AppEnv,
	token: string,
): Promise<Response> {
	if (request.method !== "GET") {
		return jsonError("不支持的请求方式", 405);
	}
	const tokenHash = await sha256Hex(token);
	const job = await env.DB.prepare(
		"SELECT * FROM export_jobs WHERE token_hash = ?",
	)
		.bind(tokenHash)
		.first<{
			r2_key: string;
			filename: string;
			content_type: string;
			expires_at: number;
		}>();
	if (!job || job.expires_at <= Date.now()) {
		return jsonError("下载链接已过期，请重新生成导出文件", 410);
	}
	const obj = await env.STORAGE.get(job.r2_key);
	if (!obj) {
		return jsonError("导出文件不存在或已过期", 404);
	}
	const headers = new Headers();
	headers.set("Content-Type", job.content_type);
	headers.set(
		"Content-Disposition",
		`attachment; filename="${job.filename.replace(/"/g, "")}"`,
	);
	headers.set("Cache-Control", "no-store");
	return new Response(obj.body, { status: 200, headers });
}
