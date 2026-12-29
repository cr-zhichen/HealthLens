import * as z from "zod";
import { requireSession } from "./auth.ts";
import { readPossiblyGzippedJson } from "./crypto.ts";
import { authenticateDevice } from "./devices.ts";
import {
	formatLocalIso,
	formatRelativeAge,
	isInDndWindow,
	isSameOrigin,
	jsonError,
	localDateInTimezone,
	notFound,
	readJson,
} from "./http.ts";
import { type PushProvider, pushProviderFor } from "./push.ts";
import { parseJsonCategories } from "./taxonomy.ts";
import type {
	AgentGrantRow,
	AppEnv,
	CalendarEventRow,
	ContextSignalRow,
	DeviceAlarmRow,
	DeviceCommandRow,
	DeviceCommandStatus,
	DeviceRow,
	MotionLatestRow,
	ReminderItemRow,
	UserRow,
} from "./types.ts";

const MotionReportSchema = z.object({
	syncRequestId: z.string().min(1).max(128).nullable().optional(),
	recordedAt: z.number().int(),
	currentActivity: z.enum([
		"stationary",
		"walking",
		"running",
		"cycling",
		"automotive",
		"unknown",
	]),
	confidence: z.enum(["low", "medium", "high"]).default("medium"),
	stationarySince: z.number().int().nullable().optional(),
	stationaryMinutes: z.number().int().min(0).max(10080).nullable().optional(),
	todaySteps: z.number().int().min(0).max(500_000).nullable().optional(),
	todayDistanceM: z.number().min(0).max(500_000).nullable().optional(),
	todayFloors: z.number().int().min(0).max(10_000).nullable().optional(),
	automotiveMinutes24h: z.number().int().min(0).max(1440).nullable().optional(),
	walkingMinutes24h: z.number().int().min(0).max(1440).nullable().optional(),
});

const CalendarEventInput = z.object({
	id: z.string().min(1).max(160),
	calendarTitle: z.string().max(120).default(""),
	title: z.string().min(1).max(200),
	location: z.string().max(240).nullable().optional(),
	notes: z.string().max(600).nullable().optional(),
	startAt: z.number().int(),
	endAt: z.number().int(),
	localDate: z.string().regex(/^\d{4}-\d{2}-\d{2}$/),
	isAllDay: z.boolean().default(false),
	availability: z
		.enum(["busy", "free", "tentative", "unavailable"])
		.default("busy"),
});

const ReminderItemInput = z.object({
	id: z.string().min(1).max(160),
	listTitle: z.string().max(120).default(""),
	title: z.string().min(1).max(200),
	notes: z.string().max(600).nullable().optional(),
	dueAt: z.number().int().nullable().optional(),
	hasTime: z.boolean().default(false),
	priority: z.number().int().min(0).max(9).default(0),
	isCompleted: z.boolean().default(false),
	completedAt: z.number().int().nullable().optional(),
});

const ScheduleSyncSchema = z.object({
	syncRequestId: z.string().min(1).max(128).nullable().optional(),
	windowStartAt: z.number().int().optional(),
	windowEndAt: z.number().int().optional(),
	events: z.array(CalendarEventInput).max(400).default([]),
	reminders: z.array(ReminderItemInput).max(300).default([]),
	clearAll: z.boolean().optional(),
});

const DeviceAlarmInput = z.object({
	id: z.string().min(1).max(128),
	title: z.string().min(1).max(160),
	kind: z.enum(["fixed", "relative", "timer"]),
	state: z.enum([
		"scheduled",
		"countdown",
		"paused",
		"alerting",
		"pending_sync",
	]),
	fixedAt: z.number().int().nullable().optional(),
	hour: z.number().int().min(0).max(23).nullable().optional(),
	minute: z.number().int().min(0).max(59).nullable().optional(),
	weekdays: z.array(z.number().int().min(1).max(7)).max(7).default([]),
	durationSec: z.number().int().min(1).max(86_400).nullable().optional(),
	snoozeSec: z.number().int().min(60).max(3600).nullable().optional(),
});

const AlarmsSyncSchema = z.object({
	syncRequestId: z.string().min(1).max(128).nullable().optional(),
	alarms: z.array(DeviceAlarmInput).max(100).default([]),
	clearAll: z.boolean().optional(),
});

const ContextSignalInput = z.object({
	id: z.string().min(1).max(128).optional(),
	source: z
		.enum(["shortcut", "siri", "action_button", "manual", "web"])
		.default("shortcut"),
	signalKind: z.string().min(1).max(64),
	title: z.string().min(1).max(160),
	valueText: z.string().max(240).nullable().optional(),
	note: z.string().max(600).nullable().optional(),
	recordedAt: z.number().int().optional(),
	localDate: z
		.string()
		.regex(/^\d{4}-\d{2}-\d{2}$/)
		.optional(),
});

const SignalsReportSchema = z.object({
	signals: z.array(ContextSignalInput).max(100).default([]),
	clearAll: z.boolean().optional(),
});

const CommandResultSchema = z.object({
	status: z.enum(["executed", "locked_pending", "failed"]),
	result: z.record(z.string(), z.unknown()).optional(),
	error: z.string().max(300).nullable().optional(),
});

const SIGNAL_RETENTION_MS = 90 * 86_400_000;
const SIGNAL_MAX_ROWS = 500;
const COMMAND_RETENTION_MS = 7 * 86_400_000;

function cleanText(v: string | null | undefined, maxLen = 240): string | null {
	const trimmed = v?.trim();
	return trimmed ? trimmed.slice(0, maxLen) : null;
}

export async function handleMotionReport(
	request: Request,
	env: AppEnv,
	nowMs = Date.now(),
): Promise<Response> {
	if (request.method !== "POST") {
		return jsonError("不支持的请求方式", 405);
	}
	const auth = await authenticateDevice(request, env.DB);
	if (auth instanceof Response) return auth;
	const { device, user } = auth;

	let raw: unknown;
	try {
		raw = await readPossiblyGzippedJson(request);
	} catch {
		return jsonError("动作数据格式无效", 400);
	}
	const parsed = MotionReportSchema.safeParse(raw);
	if (!parsed.success) {
		return jsonError("动作数据字段校验失败", 400);
	}
	const m = parsed.data;
	const stmts: D1PreparedStatement[] = [
		env.DB.prepare("UPDATE devices SET last_seen_at = ? WHERE id = ?").bind(
			nowMs,
			device.id,
		),
		env.DB.prepare(
			`INSERT INTO motion_latest (
				user_id, device_id, recorded_at, current_activity, confidence,
				stationary_since, stationary_minutes, today_steps, today_distance_m,
				today_floors, automotive_minutes_24h, walking_minutes_24h, updated_at
			) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
			ON CONFLICT(user_id) DO UPDATE SET
				device_id = excluded.device_id,
				recorded_at = excluded.recorded_at,
				current_activity = excluded.current_activity,
				confidence = excluded.confidence,
				stationary_since = excluded.stationary_since,
				stationary_minutes = excluded.stationary_minutes,
				today_steps = COALESCE(excluded.today_steps, motion_latest.today_steps),
				today_distance_m = COALESCE(excluded.today_distance_m, motion_latest.today_distance_m),
				today_floors = COALESCE(excluded.today_floors, motion_latest.today_floors),
				automotive_minutes_24h = COALESCE(excluded.automotive_minutes_24h, motion_latest.automotive_minutes_24h),
				walking_minutes_24h = COALESCE(excluded.walking_minutes_24h, motion_latest.walking_minutes_24h),
				updated_at = excluded.updated_at`,
		).bind(
			user.id,
			device.id,
			m.recordedAt,
			m.currentActivity,
			m.confidence,
			m.stationarySince ?? null,
			m.stationaryMinutes ?? null,
			m.todaySteps ?? null,
			m.todayDistanceM ?? null,
			m.todayFloors ?? null,
			m.automotiveMinutes24h ?? null,
			m.walkingMinutes24h ?? null,
			nowMs,
		),
	];
	if (m.syncRequestId) {
		stmts.push(
			env.DB.prepare(
				`UPDATE sync_requests
				 SET uploaded_count = uploaded_count + 1, updated_at = ?
				 WHERE id = ? AND user_id = ? AND status != 'completed'`,
			).bind(nowMs, m.syncRequestId, user.id),
		);
	}
	await env.DB.batch(stmts);
	return Response.json({ ok: true, updatedAt: nowMs });
}

export async function handleScheduleSync(
	request: Request,
	env: AppEnv,
	nowMs = Date.now(),
): Promise<Response> {
	if (request.method !== "POST") {
		return jsonError("不支持的请求方式", 405);
	}
	const auth = await authenticateDevice(request, env.DB);
	if (auth instanceof Response) return auth;
	const { device, user } = auth;

	let raw: unknown;
	try {
		raw = await readPossiblyGzippedJson(request);
	} catch {
		return jsonError("日程数据格式无效", 400);
	}
	const parsed = ScheduleSyncSchema.safeParse(raw);
	if (!parsed.success) {
		return jsonError("日程数据字段校验失败", 400);
	}
	const payload = parsed.data;
	const stmts: D1PreparedStatement[] = [
		env.DB.prepare("UPDATE devices SET last_seen_at = ? WHERE id = ?").bind(
			nowMs,
			device.id,
		),
	];

	if (payload.clearAll) {
		stmts.push(
			env.DB.prepare("DELETE FROM calendar_events WHERE user_id = ?").bind(
				user.id,
			),
			env.DB.prepare("DELETE FROM reminder_items WHERE user_id = ?").bind(
				user.id,
			),
		);
	} else {
		const winStart = payload.windowStartAt ?? nowMs - 14 * 86_400_000;
		const winEnd = payload.windowEndAt ?? nowMs + 14 * 86_400_000;
		// 幂等替换当前滑动窗口内的日历事件，并自动裁剪超出 30 天保留范围的陈旧记录
		stmts.push(
			env.DB.prepare(
				"DELETE FROM calendar_events WHERE user_id = ? AND ((start_at >= ? AND start_at <= ?) OR end_at < ? OR start_at > ?)",
			).bind(
				user.id,
				winStart,
				winEnd,
				nowMs - 30 * 86_400_000,
				nowMs + 30 * 86_400_000,
			),
		);
		for (const ev of payload.events) {
			stmts.push(
				env.DB.prepare(
					`INSERT INTO calendar_events (
						id, user_id, calendar_title, title, location, notes,
						start_at, end_at, local_date, is_all_day, availability, updated_at
					) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
					ON CONFLICT(user_id, id) DO UPDATE SET
						calendar_title = excluded.calendar_title,
						title = excluded.title,
						location = excluded.location,
						notes = excluded.notes,
						start_at = excluded.start_at,
						end_at = excluded.end_at,
						local_date = excluded.local_date,
						is_all_day = excluded.is_all_day,
						availability = excluded.availability,
						updated_at = excluded.updated_at`,
				).bind(
					ev.id,
					user.id,
					ev.calendarTitle.trim().slice(0, 120),
					ev.title.trim().slice(0, 200),
					cleanText(ev.location, 240),
					cleanText(ev.notes, 600),
					ev.startAt,
					ev.endAt,
					ev.localDate,
					ev.isAllDay ? 1 : 0,
					ev.availability,
					nowMs,
				),
			);
		}

		// 全量快照替换当前待办提醒列表（未完成 + 近 7 天已完成）
		stmts.push(
			env.DB.prepare("DELETE FROM reminder_items WHERE user_id = ?").bind(
				user.id,
			),
		);
		for (const rem of payload.reminders) {
			stmts.push(
				env.DB.prepare(
					`INSERT INTO reminder_items (
						id, user_id, list_title, title, notes, due_at, has_time,
						priority, is_completed, completed_at, updated_at
					) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
					ON CONFLICT(user_id, id) DO UPDATE SET
						list_title = excluded.list_title,
						title = excluded.title,
						notes = excluded.notes,
						due_at = excluded.due_at,
						has_time = excluded.has_time,
						priority = excluded.priority,
						is_completed = excluded.is_completed,
						completed_at = excluded.completed_at,
						updated_at = excluded.updated_at`,
				).bind(
					rem.id,
					user.id,
					rem.listTitle.trim().slice(0, 120),
					rem.title.trim().slice(0, 200),
					cleanText(rem.notes, 600),
					rem.dueAt ?? null,
					rem.hasTime ? 1 : 0,
					rem.priority,
					rem.isCompleted ? 1 : 0,
					rem.completedAt ?? null,
					nowMs,
				),
			);
		}
	}

	if (payload.syncRequestId) {
		const count = payload.events.length + payload.reminders.length;
		stmts.push(
			env.DB.prepare(
				`UPDATE sync_requests
				 SET status = CASE WHEN requested_categories_json = '["schedule"]' THEN 'completed' ELSE status END,
				     uploaded_count = uploaded_count + ?,
				     completed_at = CASE WHEN requested_categories_json = '["schedule"]' THEN ? ELSE completed_at END,
				     updated_at = ?,
				     note = CASE WHEN requested_categories_json = '["schedule"]' THEN '已刷新日程与提醒事项' ELSE note END
				 WHERE id = ? AND user_id = ?`,
			).bind(count, nowMs, nowMs, payload.syncRequestId, user.id),
		);
	}

	for (let i = 0; i < stmts.length; i += 120) {
		await env.DB.batch(stmts.slice(i, i + 120));
	}

	return Response.json({
		ok: true,
		eventCount: payload.events.length,
		reminderCount: payload.reminders.length,
		updatedAt: nowMs,
	});
}

export async function handleAlarmsSync(
	request: Request,
	env: AppEnv,
	nowMs = Date.now(),
): Promise<Response> {
	if (request.method !== "POST") {
		return jsonError("不支持的请求方式", 405);
	}
	const auth = await authenticateDevice(request, env.DB);
	if (auth instanceof Response) return auth;
	const { device, user } = auth;

	let raw: unknown;
	try {
		raw = await readPossiblyGzippedJson(request);
	} catch {
		return jsonError("闹钟数据格式无效", 400);
	}
	const parsed = AlarmsSyncSchema.safeParse(raw);
	if (!parsed.success) {
		return jsonError("闹钟数据字段校验失败", 400);
	}
	const payload = parsed.data;
	const stmts: D1PreparedStatement[] = [
		env.DB.prepare("UPDATE devices SET last_seen_at = ? WHERE id = ?").bind(
			nowMs,
			device.id,
		),
	];

	if (payload.clearAll) {
		stmts.push(
			env.DB.prepare("DELETE FROM device_alarms WHERE user_id = ?").bind(
				user.id,
			),
		);
	} else {
		// 保留最近 5 分钟内刚由 AI 入队尚未消费的 pending_sync 占位，避免竞态覆盖
		stmts.push(
			env.DB.prepare(
				"DELETE FROM device_alarms WHERE user_id = ? AND NOT (state = 'pending_sync' AND updated_at >= ?)",
			).bind(user.id, nowMs - 5 * 60_000),
		);
		for (const alarm of payload.alarms) {
			stmts.push(
				env.DB.prepare(
					`INSERT INTO device_alarms (
						id, user_id, device_id, title, kind, state, fixed_at,
						hour, minute, weekdays_json, duration_sec, snooze_sec, updated_at
					) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
					ON CONFLICT(user_id, id) DO UPDATE SET
						device_id = excluded.device_id,
						title = excluded.title,
						kind = excluded.kind,
						state = excluded.state,
						fixed_at = excluded.fixed_at,
						hour = excluded.hour,
						minute = excluded.minute,
						weekdays_json = excluded.weekdays_json,
						duration_sec = excluded.duration_sec,
						snooze_sec = excluded.snooze_sec,
						updated_at = excluded.updated_at`,
				).bind(
					alarm.id,
					user.id,
					device.id,
					alarm.title.trim().slice(0, 160),
					alarm.kind,
					alarm.state,
					alarm.fixedAt ?? null,
					alarm.hour ?? null,
					alarm.minute ?? null,
					JSON.stringify(alarm.weekdays),
					alarm.durationSec ?? null,
					alarm.snoozeSec ?? null,
					nowMs,
				),
			);
		}
	}

	if (payload.syncRequestId) {
		stmts.push(
			env.DB.prepare(
				`UPDATE sync_requests
				 SET status = CASE WHEN requested_categories_json = '["alarms"]' THEN 'completed' ELSE status END,
				     uploaded_count = uploaded_count + ?,
				     completed_at = CASE WHEN requested_categories_json = '["alarms"]' THEN ? ELSE completed_at END,
				     updated_at = ?,
				     note = CASE WHEN requested_categories_json = '["alarms"]' THEN '已刷新系统闹钟状态' ELSE note END
				 WHERE id = ? AND user_id = ?`,
			).bind(
				Math.max(1, payload.alarms.length),
				nowMs,
				nowMs,
				payload.syncRequestId,
				user.id,
			),
		);
	}

	await env.DB.batch(stmts);
	return Response.json({
		ok: true,
		alarmCount: payload.alarms.length,
		updatedAt: nowMs,
	});
}

export async function handleSignalsReport(
	request: Request,
	env: AppEnv,
	nowMs = Date.now(),
): Promise<Response> {
	if (request.method !== "POST") {
		return jsonError("不支持的请求方式", 405);
	}
	const auth = await authenticateDevice(request, env.DB);
	if (auth instanceof Response) return auth;
	const { device, user } = auth;

	let raw: unknown;
	try {
		raw = await readPossiblyGzippedJson(request);
	} catch {
		return jsonError("场景信号格式无效", 400);
	}
	const parsed = SignalsReportSchema.safeParse(raw);
	if (!parsed.success) {
		return jsonError("场景信号字段校验失败", 400);
	}
	const payload = parsed.data;
	const stmts: D1PreparedStatement[] = [
		env.DB.prepare("UPDATE devices SET last_seen_at = ? WHERE id = ?").bind(
			nowMs,
			device.id,
		),
	];

	if (payload.clearAll) {
		stmts.push(
			env.DB.prepare("DELETE FROM context_signals WHERE user_id = ?").bind(
				user.id,
			),
		);
	}

	for (const sig of payload.signals) {
		const recordedAt = sig.recordedAt ?? nowMs;
		const id = sig.id ?? crypto.randomUUID();
		const localDate =
			sig.localDate ?? localDateInTimezone(recordedAt, user.timezone);
		stmts.push(
			env.DB.prepare(
				`INSERT INTO context_signals (
					id, user_id, device_id, source, signal_kind, title, value_text, note,
					recorded_at, local_date, created_at
				) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
				ON CONFLICT(user_id, id) DO UPDATE SET
					source = excluded.source,
					signal_kind = excluded.signal_kind,
					title = excluded.title,
					value_text = excluded.value_text,
					note = excluded.note,
					recorded_at = excluded.recorded_at,
					local_date = excluded.local_date`,
			).bind(
				id,
				user.id,
				device.id,
				sig.source,
				sig.signalKind.trim().slice(0, 64),
				sig.title.trim().slice(0, 160),
				cleanText(sig.valueText, 240),
				cleanText(sig.note, 600),
				recordedAt,
				localDate,
				nowMs,
			),
		);
	}

	// 自动裁剪 90 天以前或超过 500 条的历史信号，避免无限膨胀
	if (payload.signals.length > 0) {
		stmts.push(
			env.DB.prepare(
				"DELETE FROM context_signals WHERE user_id = ? AND recorded_at < ?",
			).bind(user.id, nowMs - SIGNAL_RETENTION_MS),
			env.DB.prepare(
				`DELETE FROM context_signals
				 WHERE user_id = ?
				   AND id NOT IN (
				     SELECT id FROM context_signals
				     WHERE user_id = ?
				     ORDER BY recorded_at DESC
				     LIMIT ?
				   )`,
			).bind(user.id, user.id, SIGNAL_MAX_ROWS),
		);
	}

	await env.DB.batch(stmts);
	return Response.json({
		ok: true,
		count: payload.signals.length,
		updatedAt: nowMs,
	});
}

export async function handlePendingDeviceCommands(
	request: Request,
	env: AppEnv,
	nowMs = Date.now(),
): Promise<Response> {
	if (request.method !== "GET") {
		return jsonError("不支持的请求方式", 405);
	}
	const auth = await authenticateDevice(request, env.DB);
	if (auth instanceof Response) return auth;

	const { results } = await env.DB.prepare(
		`SELECT * FROM device_commands
		 WHERE user_id = ?
		   AND (device_id IS NULL OR device_id = ?)
		   AND status IN ('queued', 'pushed', 'locked_pending')
		   AND created_at >= ?
		 ORDER BY created_at ASC
		 LIMIT 25`,
	)
		.bind(auth.user.id, auth.device.id, nowMs - COMMAND_RETENTION_MS)
		.all<DeviceCommandRow>();

	return Response.json({
		commands: results.map((c) => {
			let payload: Record<string, unknown> = {};
			try {
				payload = JSON.parse(c.payload_json) as Record<string, unknown>;
			} catch {
				payload = {};
			}
			return {
				id: c.id,
				category: c.category,
				kind: c.kind,
				initiator: c.initiator_label,
				payload,
				status: c.status,
				createdAt: c.created_at,
			};
		}),
	});
}

export async function handleDeviceCommandResult(
	request: Request,
	env: AppEnv,
	commandId: string,
	pushProvider?: PushProvider,
	nowMs = Date.now(),
): Promise<Response> {
	if (request.method !== "POST") {
		return jsonError("不支持的请求方式", 405);
	}
	const auth = await authenticateDevice(request, env.DB);
	if (auth instanceof Response) return auth;

	const cmd = await env.DB.prepare(
		"SELECT * FROM device_commands WHERE id = ? AND user_id = ?",
	)
		.bind(commandId, auth.user.id)
		.first<DeviceCommandRow>();
	if (!cmd) {
		return jsonError("设备指令不存在", 404);
	}

	let raw: unknown;
	try {
		raw = await readPossiblyGzippedJson(request);
	} catch {
		return jsonError("指令回执格式无效", 400);
	}
	const parsed = CommandResultSchema.safeParse(raw);
	if (!parsed.success) {
		return jsonError("指令回执字段校验失败", 400);
	}
	const body = parsed.data;
	const executedAt = body.status === "executed" ? nowMs : cmd.executed_at;
	const resultJson = body.result
		? JSON.stringify(body.result)
		: cmd.result_json;
	const errorText = cleanText(body.error, 300);

	const stmts: D1PreparedStatement[] = [
		env.DB.prepare("UPDATE devices SET last_seen_at = ? WHERE id = ?").bind(
			nowMs,
			auth.device.id,
		),
		env.DB.prepare(
			`UPDATE device_commands
			 SET status = ?, result_json = ?, error_text = ?, updated_at = ?, executed_at = ?
			 WHERE id = ? AND user_id = ?`,
		).bind(
			body.status,
			resultJson,
			errorText,
			nowMs,
			executedAt,
			cmd.id,
			auth.user.id,
		),
	];

	let cmdPayload: Record<string, unknown> = {};
	try {
		cmdPayload = JSON.parse(cmd.payload_json) as Record<string, unknown>;
	} catch {
		cmdPayload = {};
	}

	// 指令成功落地后，立即同步更新服务端投影表，避免等待整窗重传
	if (body.status === "executed") {
		const nativeId =
			typeof body.result?.nativeId === "string" ? body.result.nativeId : null;
		if (cmd.kind === "alarm_schedule") {
			const alarmId =
				nativeId ??
				(typeof cmdPayload.alarmId === "string" ? cmdPayload.alarmId : null);
			if (alarmId) {
				const alarmState =
					typeof body.result?.state === "string"
						? body.result.state
						: cmdPayload.kind === "timer"
							? "countdown"
							: "scheduled";
				stmts.push(
					env.DB.prepare(
						"UPDATE device_alarms SET state = ?, device_id = ?, updated_at = ? WHERE user_id = ? AND id = ?",
					).bind(alarmState, auth.device.id, nowMs, auth.user.id, alarmId),
				);
			}
		} else if (cmd.kind === "alarm_cancel") {
			const alarmId =
				nativeId ??
				(typeof cmdPayload.alarmId === "string" ? cmdPayload.alarmId : null);
			if (alarmId) {
				stmts.push(
					env.DB.prepare(
						"DELETE FROM device_alarms WHERE user_id = ? AND id = ?",
					).bind(auth.user.id, alarmId),
				);
			}
		} else if (cmd.kind === "calendar_upsert") {
			const eventId =
				nativeId ??
				(typeof cmdPayload.eventId === "string"
					? cmdPayload.eventId
					: `cmd:${cmd.id}`);
			const existing = await env.DB.prepare(
				"SELECT * FROM calendar_events WHERE user_id = ? AND id = ?",
			)
				.bind(auth.user.id, eventId)
				.first<CalendarEventRow>();
			const resData = body.result ?? {};
			const title =
				typeof resData.title === "string"
					? resData.title
					: typeof cmdPayload.title === "string"
						? cmdPayload.title
						: (existing?.title ?? "日程");
			const calendarTitle =
				typeof resData.calendarTitle === "string"
					? resData.calendarTitle
					: typeof cmdPayload.calendarTitle === "string"
						? cmdPayload.calendarTitle
						: (existing?.calendar_title ?? "");
			const startAt =
				typeof resData.startAt === "number"
					? resData.startAt
					: typeof cmdPayload.startAt === "number"
						? cmdPayload.startAt
						: (existing?.start_at ?? nowMs);
			const endAt =
				typeof resData.endAt === "number"
					? resData.endAt
					: typeof cmdPayload.endAt === "number"
						? cmdPayload.endAt
						: (existing?.end_at ?? startAt + 3_600_000);
			const location =
				typeof resData.location === "string"
					? cleanText(resData.location, 240)
					: typeof cmdPayload.location === "string"
						? cleanText(cmdPayload.location, 240)
						: (existing?.location ?? null);
			const notes =
				typeof resData.notes === "string"
					? cleanText(resData.notes, 600)
					: typeof cmdPayload.notes === "string"
						? cleanText(cmdPayload.notes, 600)
						: (existing?.notes ?? null);
			const isAllDay =
				typeof resData.isAllDay === "boolean"
					? resData.isAllDay
						? 1
						: 0
					: typeof cmdPayload.isAllDay === "boolean"
						? cmdPayload.isAllDay
							? 1
							: 0
						: (existing?.is_all_day ?? 0);
			stmts.push(
				env.DB.prepare(
					`INSERT INTO calendar_events (
						id, user_id, calendar_title, title, location, notes,
						start_at, end_at, local_date, is_all_day, availability, updated_at
					) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, 'busy', ?)
					ON CONFLICT(user_id, id) DO UPDATE SET
						calendar_title = excluded.calendar_title,
						title = excluded.title,
						location = excluded.location,
						notes = excluded.notes,
						start_at = excluded.start_at,
						end_at = excluded.end_at,
						local_date = excluded.local_date,
						is_all_day = excluded.is_all_day,
						updated_at = excluded.updated_at`,
				).bind(
					eventId,
					auth.user.id,
					calendarTitle,
					title,
					location,
					notes,
					startAt,
					endAt,
					localDateInTimezone(startAt, auth.user.timezone),
					isAllDay,
					nowMs,
				),
			);
		} else if (cmd.kind === "calendar_delete") {
			const eventId =
				nativeId ??
				(typeof cmdPayload.eventId === "string" ? cmdPayload.eventId : null);
			if (eventId) {
				stmts.push(
					env.DB.prepare(
						"DELETE FROM calendar_events WHERE user_id = ? AND id = ?",
					).bind(auth.user.id, eventId),
				);
			}
		} else if (cmd.kind === "reminder_upsert") {
			const remId =
				nativeId ??
				(typeof cmdPayload.reminderId === "string"
					? cmdPayload.reminderId
					: `cmd:${cmd.id}`);
			const existing = await env.DB.prepare(
				"SELECT * FROM reminder_items WHERE user_id = ? AND id = ?",
			)
				.bind(auth.user.id, remId)
				.first<ReminderItemRow>();
			const resData = body.result ?? {};
			const title =
				typeof resData.title === "string"
					? resData.title
					: typeof cmdPayload.title === "string"
						? cmdPayload.title
						: (existing?.title ?? "提醒事项");
			const listTitle =
				typeof resData.listTitle === "string"
					? resData.listTitle
					: typeof cmdPayload.listTitle === "string"
						? cmdPayload.listTitle
						: (existing?.list_title ?? "");
			const notes =
				typeof resData.notes === "string"
					? cleanText(resData.notes, 600)
					: typeof cmdPayload.notes === "string"
						? cleanText(cmdPayload.notes, 600)
						: (existing?.notes ?? null);
			const dueAt =
				typeof resData.dueAt === "number"
					? resData.dueAt
					: typeof cmdPayload.dueAt === "number"
						? cmdPayload.dueAt
						: (existing?.due_at ?? null);
			const hasTime =
				typeof resData.hasTime === "boolean"
					? resData.hasTime
						? 1
						: 0
					: typeof cmdPayload.hasTime === "boolean"
						? cmdPayload.hasTime
							? 1
							: 0
						: (existing?.has_time ?? (dueAt !== null ? 1 : 0));
			const priority =
				typeof resData.priority === "number"
					? resData.priority
					: typeof cmdPayload.priority === "number"
						? cmdPayload.priority
						: (existing?.priority ?? 0);
			stmts.push(
				env.DB.prepare(
					`INSERT INTO reminder_items (
						id, user_id, list_title, title, notes, due_at, has_time,
						priority, is_completed, completed_at, updated_at
					) VALUES (?, ?, ?, ?, ?, ?, ?, ?, 0, NULL, ?)
					ON CONFLICT(user_id, id) DO UPDATE SET
						list_title = excluded.list_title,
						title = excluded.title,
						notes = excluded.notes,
						due_at = excluded.due_at,
						has_time = excluded.has_time,
						priority = excluded.priority,
						updated_at = excluded.updated_at`,
				).bind(
					remId,
					auth.user.id,
					listTitle,
					title,
					notes,
					dueAt,
					hasTime,
					priority,
					nowMs,
				),
			);
		} else if (cmd.kind === "reminder_complete") {
			const remId =
				nativeId ??
				(typeof cmdPayload.reminderId === "string"
					? cmdPayload.reminderId
					: null);
			const completed = cmdPayload.completed !== false;
			if (remId) {
				stmts.push(
					env.DB.prepare(
						"UPDATE reminder_items SET is_completed = ?, completed_at = ?, updated_at = ? WHERE user_id = ? AND id = ?",
					).bind(
						completed ? 1 : 0,
						completed ? nowMs : null,
						nowMs,
						auth.user.id,
						remId,
					),
				);
			}
		} else if (cmd.kind === "reminder_delete") {
			const remId =
				nativeId ??
				(typeof cmdPayload.reminderId === "string"
					? cmdPayload.reminderId
					: null);
			if (remId) {
				stmts.push(
					env.DB.prepare(
						"DELETE FROM reminder_items WHERE user_id = ? AND id = ?",
					).bind(auth.user.id, remId),
				);
			}
		}
	}

	await env.DB.batch(stmts);

	// 当 EventKit 写入遭遇锁屏时，若用户及授权允许通知且不在免打扰/冷却期内，发送一条温和解锁提醒
	if (body.status === "locked_pending" && auth.device.apns_token) {
		let grant: AgentGrantRow | null = null;
		if (cmd.agent_grant_id) {
			grant = await env.DB.prepare(
				"SELECT * FROM agent_grants WHERE id = ? AND user_id = ? AND revoked_at IS NULL",
			)
				.bind(cmd.agent_grant_id, auth.user.id)
				.first<AgentGrantRow>();
		}
		const allowNotify =
			auth.device.notification_auth !== "denied" &&
			(grant === null || grant.can_notify_user === 1) &&
			!(
				auth.user.dnd_enabled === 1 &&
				isInDndWindow(
					nowMs,
					auth.user.timezone,
					auth.user.dnd_start,
					auth.user.dnd_end,
				)
			) &&
			!(
				grant?.last_notified_at &&
				nowMs - grant.last_notified_at < auth.user.notify_cooldown_min * 60_000
			);
		if (allowNotify) {
			const provider = pushProvider ?? pushProviderFor(env);
			const titleText =
				typeof cmdPayload.title === "string" ? cmdPayload.title : "日程与待办";
			const alertMsg = {
				kind: "alert" as const,
				syncRequestId: cmd.id,
				initiator: cmd.initiator_label,
				title: `${cmd.initiator_label} 待写入系统日历/提醒`,
				body: `「${titleText}」已就绪，点击解锁即可自动写入手机。`,
				ttlSeconds: 1800,
			};
			const pushRes = await provider.send(
				{ token: auth.device.apns_token, apnsEnv: auth.device.apns_env },
				alertMsg,
			);
			if (pushRes.outcome === "ok" && grant) {
				await env.DB.prepare(
					"UPDATE agent_grants SET last_notified_at = ? WHERE id = ?",
				)
					.bind(nowMs, grant.id)
					.run();
			}
		}
	}

	return Response.json({
		ok: true,
		id: cmd.id,
		status: body.status,
		updatedAt: nowMs,
	});
}

export interface EnqueueCommandOptions {
	user: UserRow;
	grant: AgentGrantRow | null;
	initiatorLabel: string;
	category: "schedule" | "alarms";
	kind:
		| "calendar_upsert"
		| "calendar_delete"
		| "reminder_upsert"
		| "reminder_complete"
		| "reminder_delete"
		| "alarm_schedule"
		| "alarm_cancel";
	payload: Record<string, unknown>;
	deviceId?: string;
	pushProvider?: PushProvider;
	nowMs?: number;
}

export async function enqueueDeviceCommand(
	env: AppEnv,
	opts: EnqueueCommandOptions,
) {
	const now = opts.nowMs ?? Date.now();
	const { results: activeDevices } = await env.DB.prepare(
		`SELECT * FROM devices
		 WHERE user_id = ? AND revoked_at IS NULL
		 ORDER BY push_capable DESC, COALESCE(last_seen_at, 0) DESC, created_at DESC`,
	)
		.bind(opts.user.id)
		.all<DeviceRow>();

	if (activeDevices.length === 0) {
		throw new Error("尚未配对任何 iPhone 设备，请先在「设备与同步」中添加设备");
	}

	const device = opts.deviceId
		? activeDevices.find((d) => d.id === opts.deviceId)
		: (activeDevices.find((d) =>
				parseJsonCategories(d.enabled_categories_json).includes(opts.category),
			) ?? activeDevices[0]);
	if (!device) {
		throw new Error("指定的设备不存在或已断开配对");
	}

	const commandId = crypto.randomUUID();
	let status: DeviceCommandStatus = "queued";
	let deliveryMode: "silent" | "pull" = "pull";
	let note = "指令已入队，手机联网打开或后台刷新时将自动执行";
	let pushPayload: Record<string, unknown> | null = null;

	const provider = opts.pushProvider ?? pushProviderFor(env);
	if (device.apns_token) {
		const pushRes = await provider.send(
			{ token: device.apns_token, apnsEnv: device.apns_env },
			{
				kind: "command",
				commandId,
				category: opts.category,
				initiator: opts.initiatorLabel,
				ttlSeconds: 600,
			},
		);
		pushPayload = pushRes.payload;
		if (pushRes.outcome === "ok") {
			status = "pushed";
			deliveryMode = "silent";
			note =
				opts.category === "alarms"
					? "已发送静默推送唤醒手机设置系统闹钟（锁屏亦可生效）"
					: "已发送静默推送唤醒手机写入日历/提醒事项";
		} else if (pushRes.outcome === "gone") {
			await env.DB.prepare(
				"UPDATE devices SET apns_token = NULL, push_capable = 0 WHERE id = ?",
			)
				.bind(device.id)
				.run();
			note = "推送令牌已失效，指令已入队待打开手机客户端执行";
		}
	}

	const stmts: D1PreparedStatement[] = [
		env.DB.prepare(
			`INSERT INTO device_commands (
				id, user_id, device_id, agent_grant_id, initiator_label, category, kind,
				payload_json, status, created_at, updated_at
			) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)`,
		).bind(
			commandId,
			opts.user.id,
			device.id,
			opts.grant?.id ?? null,
			opts.initiatorLabel,
			opts.category,
			opts.kind,
			JSON.stringify(opts.payload),
			status,
			now,
			now,
		),
	];

	if (opts.kind === "alarm_schedule") {
		const alarmId =
			typeof opts.payload.alarmId === "string"
				? opts.payload.alarmId
				: crypto.randomUUID();
		stmts.push(
			env.DB.prepare(
				`INSERT INTO device_alarms (
					id, user_id, device_id, title, kind, state, fixed_at,
					hour, minute, weekdays_json, duration_sec, snooze_sec, updated_at
				) VALUES (?, ?, ?, ?, ?, 'pending_sync', ?, ?, ?, ?, ?, ?, ?)
				ON CONFLICT(user_id, id) DO UPDATE SET
					device_id = excluded.device_id,
					title = excluded.title,
					kind = excluded.kind,
					state = 'pending_sync',
					fixed_at = excluded.fixed_at,
					hour = excluded.hour,
					minute = excluded.minute,
					weekdays_json = excluded.weekdays_json,
					duration_sec = excluded.duration_sec,
					snooze_sec = excluded.snooze_sec,
					updated_at = excluded.updated_at`,
			).bind(
				alarmId,
				opts.user.id,
				device.id,
				String(opts.payload.title ?? "健康透镜闹钟").slice(0, 160),
				String(opts.payload.kind ?? "fixed"),
				typeof opts.payload.fixedAt === "number" ? opts.payload.fixedAt : null,
				typeof opts.payload.hour === "number" ? opts.payload.hour : null,
				typeof opts.payload.minute === "number" ? opts.payload.minute : null,
				JSON.stringify(
					Array.isArray(opts.payload.weekdays) ? opts.payload.weekdays : [],
				),
				typeof opts.payload.durationSec === "number"
					? opts.payload.durationSec
					: null,
				typeof opts.payload.snoozeSec === "number"
					? opts.payload.snoozeSec
					: null,
				now,
			),
		);
	}

	await env.DB.batch(stmts);

	return {
		commandId,
		status,
		deliveryMode,
		deviceName: device.name,
		note,
		...(pushPayload ? { pushPayload } : {}),
		createdAt: now,
	};
}

export async function getMotionLatestView(
	db: D1Database,
	user: UserRow,
	nowMs = Date.now(),
) {
	const row = await db
		.prepare("SELECT * FROM motion_latest WHERE user_id = ?")
		.bind(user.id)
		.first<MotionLatestRow>();
	if (!row) return null;
	const ageMinutes = Math.max(
		0,
		Math.floor((nowMs - row.recorded_at) / 60_000),
	);
	return {
		recordedAt: row.recorded_at,
		recordedLocal: formatLocalIso(row.recorded_at, user.timezone),
		ageMinutes,
		ageText: formatRelativeAge(row.recorded_at, nowMs),
		currentActivity: row.current_activity,
		confidence: row.confidence,
		stationarySince: row.stationary_since,
		stationarySinceLocal: formatLocalIso(row.stationary_since, user.timezone),
		stationaryMinutes: row.stationary_minutes,
		todaySteps: row.today_steps,
		todayDistanceM: row.today_distance_m,
		todayFloors: row.today_floors,
		automotiveMinutes24h: row.automotive_minutes_24h,
		walkingMinutes24h: row.walking_minutes_24h,
	};
}

export async function getScheduleSnapshotView(
	db: D1Database,
	user: UserRow,
	opts: { pastDays?: number; futureDays?: number; nowMs?: number } = {},
) {
	const now = opts.nowMs ?? Date.now();
	const pastMs = Math.min(30, Math.max(0, opts.pastDays ?? 1)) * 86_400_000;
	const futureMs = Math.min(30, Math.max(1, opts.futureDays ?? 7)) * 86_400_000;

	const [evRes, remRes] = await Promise.all([
		db
			.prepare(
				`SELECT * FROM calendar_events
				 WHERE user_id = ? AND end_at >= ? AND start_at <= ?
				 ORDER BY start_at ASC
				 LIMIT 120`,
			)
			.bind(user.id, now - pastMs, now + futureMs)
			.all<CalendarEventRow>(),
		db
			.prepare(
				`SELECT * FROM reminder_items
				 WHERE user_id = ? AND (is_completed = 0 OR completed_at >= ?)
				 ORDER BY is_completed ASC, CASE WHEN due_at IS NULL THEN 1 ELSE 0 END ASC, due_at ASC
				 LIMIT 120`,
			)
			.bind(user.id, now - 7 * 86_400_000)
			.all<ReminderItemRow>(),
	]);

	const events = evRes.results.map((e) => ({
		id: e.id,
		calendarTitle: e.calendar_title,
		title: e.title,
		location: e.location,
		notes: e.notes,
		startAt: e.start_at,
		startLocal: formatLocalIso(e.start_at, user.timezone),
		endAt: e.end_at,
		endLocal: formatLocalIso(e.end_at, user.timezone),
		localDate: e.local_date,
		isAllDay: e.is_all_day === 1,
		availability: e.availability,
	}));

	const reminders = remRes.results.map((r) => ({
		id: r.id,
		listTitle: r.list_title,
		title: r.title,
		notes: r.notes,
		dueAt: r.due_at,
		dueLocal: formatLocalIso(r.due_at, user.timezone),
		hasTime: r.has_time === 1,
		priority: r.priority,
		isCompleted: r.is_completed === 1,
		completedAt: r.completed_at,
		completedLocal: formatLocalIso(r.completed_at, user.timezone),
	}));

	const incompleteCount = reminders.filter((r) => !r.isCompleted).length;
	return {
		eventCount: events.length,
		incompleteReminderCount: incompleteCount,
		events,
		reminders,
	};
}

export async function getDeviceAlarmsView(db: D1Database, user: UserRow) {
	const { results } = await db
		.prepare(
			"SELECT * FROM device_alarms WHERE user_id = ? ORDER BY updated_at DESC LIMIT 50",
		)
		.bind(user.id)
		.all<DeviceAlarmRow>();
	return results.map((a) => {
		let weekdays: number[] = [];
		try {
			const parsed = JSON.parse(a.weekdays_json);
			if (Array.isArray(parsed)) {
				weekdays = parsed.map(Number).filter((n) => n >= 1 && n <= 7);
			}
		} catch {
			weekdays = [];
		}
		return {
			id: a.id,
			title: a.title,
			kind: a.kind,
			state: a.state,
			fixedAt: a.fixed_at,
			fixedLocal: formatLocalIso(a.fixed_at, user.timezone),
			hour: a.hour,
			minute: a.minute,
			weekdays,
			durationSec: a.duration_sec,
			snoozeSec: a.snooze_sec,
			updatedAt: a.updated_at,
			updatedLocal: formatLocalIso(a.updated_at, user.timezone),
		};
	});
}

export async function getContextSignalsView(
	db: D1Database,
	user: UserRow,
	opts: { days?: number; limit?: number; nowMs?: number } = {},
) {
	const now = opts.nowMs ?? Date.now();
	const days = Math.min(90, Math.max(1, opts.days ?? 7));
	const limit = Math.min(100, Math.max(1, opts.limit ?? 30));
	const { results } = await db
		.prepare(
			`SELECT * FROM context_signals
			 WHERE user_id = ? AND recorded_at >= ?
			 ORDER BY recorded_at DESC
			 LIMIT ?`,
		)
		.bind(user.id, now - days * 86_400_000, limit)
		.all<ContextSignalRow>();
	return results.map((s) => ({
		id: s.id,
		source: s.source,
		signalKind: s.signal_kind,
		title: s.title,
		valueText: s.value_text,
		note: s.note,
		recordedAt: s.recorded_at,
		recordedLocal: formatLocalIso(s.recorded_at, user.timezone),
		localDate: s.local_date,
	}));
}

const WebCommandSchema = z.discriminatedUnion("kind", [
	z.object({
		category: z.literal("schedule"),
		kind: z.literal("calendar_upsert"),
		payload: z.object({
			eventId: z.string().min(1).max(160).optional(),
			title: z.string().min(1).max(200).optional(),
			calendarTitle: z.string().max(120).optional(),
			startAt: z.number().int().optional(),
			endAt: z.number().int().optional(),
			isAllDay: z.boolean().optional(),
			location: z.string().max(240).optional(),
			notes: z.string().max(600).optional(),
		}),
	}),
	z.object({
		category: z.literal("schedule"),
		kind: z.literal("calendar_delete"),
		payload: z.object({
			eventId: z.string().min(1).max(160),
		}),
	}),
	z.object({
		category: z.literal("schedule"),
		kind: z.literal("reminder_upsert"),
		payload: z.object({
			reminderId: z.string().min(1).max(160).optional(),
			title: z.string().min(1).max(200).optional(),
			listTitle: z.string().max(120).optional(),
			notes: z.string().max(600).optional(),
			dueAt: z.number().int().optional(),
			hasTime: z.boolean().optional(),
			priority: z.number().int().min(0).max(9).optional(),
		}),
	}),
	z.object({
		category: z.literal("schedule"),
		kind: z.literal("reminder_complete"),
		payload: z.object({
			reminderId: z.string().min(1).max(160),
			completed: z.boolean().optional(),
		}),
	}),
	z.object({
		category: z.literal("schedule"),
		kind: z.literal("reminder_delete"),
		payload: z.object({
			reminderId: z.string().min(1).max(160),
		}),
	}),
	z.object({
		category: z.literal("alarms"),
		kind: z.literal("alarm_schedule"),
		payload: z.object({
			alarmId: z.string().uuid().optional(),
			title: z.string().min(1).max(160).optional(),
			kind: z.enum(["fixed", "relative", "timer"]),
			fixedAt: z.number().int().optional(),
			hour: z.number().int().min(0).max(23).optional(),
			minute: z.number().int().min(0).max(59).optional(),
			weekdays: z.array(z.number().int().min(1).max(7)).max(7).optional(),
			durationSec: z.number().int().min(5).max(86_400).optional(),
			snoozeSec: z.number().int().min(60).max(3600).optional(),
		}),
	}),
	z.object({
		category: z.literal("alarms"),
		kind: z.literal("alarm_cancel"),
		payload: z.object({
			alarmId: z.string().uuid(),
		}),
	}),
]);

export async function handleContextWebRoute(
	request: Request,
	env: AppEnv,
	parts: string[],
): Promise<Response> {
	const session = await requireSession(request, env.DB);
	if (session instanceof Response) return session;
	const [sub] = parts;

	if (!isSameOrigin(request)) {
		return jsonError("非法跨站请求", 403);
	}

	if (sub === "commands" && request.method === "POST") {
		const rawBody = await readJson(request);
		const parsed = WebCommandSchema.safeParse(rawBody);
		if (!parsed.success) {
			return jsonError("设备指令参数格式无效或分类与操作不匹配", 400);
		}
		const { category, kind } = parsed.data;
		const payload: Record<string, unknown> = { ...parsed.data.payload };
		if (kind === "alarm_schedule" && typeof payload.alarmId !== "string") {
			payload.alarmId = crypto.randomUUID();
		}
		try {
			const res = await enqueueDeviceCommand(env, {
				user: session.user,
				grant: null,
				initiatorLabel: "健康透镜控制台",
				category,
				kind,
				payload,
			});
			return Response.json({ ok: true, ...res });
		} catch (err) {
			return jsonError(
				err instanceof Error ? err.message : "下发设备指令失败",
				400,
			);
		}
	}

	return notFound();
}

export async function handleCommandsRoute(
	request: Request,
	env: AppEnv,
	parts: string[],
): Promise<Response> {
	const [first, second] = parts;
	if (first === "pending" && !second) {
		return handlePendingDeviceCommands(request, env);
	}
	if (first && second === "result") {
		return handleDeviceCommandResult(request, env, first);
	}
	return notFound();
}
