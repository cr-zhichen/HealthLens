/**
 * D1 数据库表结构自动迁移。
 * 通过模块级 WeakMap 按数据库实例缓存初始化状态，确保一键部署和自动构建开箱即用，
 * 无需手动执行迁移命令。
 */

interface Migration {
	version: number;
	statements: readonly string[];
}

export const MIGRATIONS: readonly Migration[] = [
	{
		version: 1,
		statements: [
			`CREATE TABLE IF NOT EXISTS users (
				id TEXT PRIMARY KEY,
				username TEXT NOT NULL UNIQUE,
				email TEXT UNIQUE,
				password_hash TEXT NOT NULL,
				must_change_password INTEGER NOT NULL DEFAULT 1,
				disabled INTEGER NOT NULL DEFAULT 0,
				timezone TEXT NOT NULL DEFAULT 'Asia/Shanghai',
				dnd_enabled INTEGER NOT NULL DEFAULT 1,
				dnd_start TEXT NOT NULL DEFAULT '23:00',
				dnd_end TEXT NOT NULL DEFAULT '08:00',
				notify_cooldown_min INTEGER NOT NULL DEFAULT 60,
				created_at INTEGER NOT NULL,
				updated_at INTEGER NOT NULL
			)`,
			`CREATE TABLE IF NOT EXISTS user_sessions (
				token_hash TEXT PRIMARY KEY,
				user_id TEXT NOT NULL REFERENCES users(id) ON DELETE CASCADE,
				expires_at INTEGER NOT NULL,
				created_at INTEGER NOT NULL
			)`,
			`CREATE INDEX IF NOT EXISTS idx_user_sessions_user ON user_sessions (user_id)`,
			`CREATE TABLE IF NOT EXISTS rate_limits (
				key TEXT PRIMARY KEY,
				failures INTEGER NOT NULL,
				window_start INTEGER NOT NULL,
				blocked_until INTEGER NOT NULL DEFAULT 0
			)`,
			`CREATE TABLE IF NOT EXISTS pairing_codes (
				id TEXT PRIMARY KEY,
				code_hash TEXT NOT NULL UNIQUE,
				user_id TEXT NOT NULL REFERENCES users(id) ON DELETE CASCADE,
				paired_device_id TEXT,
				expires_at INTEGER NOT NULL,
				created_at INTEGER NOT NULL
			)`,
			`CREATE INDEX IF NOT EXISTS idx_pairing_codes_user ON pairing_codes (user_id, created_at DESC)`,
			`CREATE TABLE IF NOT EXISTS devices (
				id TEXT PRIMARY KEY,
				user_id TEXT NOT NULL REFERENCES users(id) ON DELETE CASCADE,
				name TEXT NOT NULL,
				device_model TEXT NOT NULL DEFAULT '',
				system_version TEXT NOT NULL DEFAULT '',
				app_version TEXT NOT NULL DEFAULT '',
				token_hash TEXT NOT NULL UNIQUE,
				apns_token TEXT,
				apns_env TEXT NOT NULL DEFAULT 'production',
				push_capable INTEGER NOT NULL DEFAULT 0,
				notification_auth TEXT NOT NULL DEFAULT 'notDetermined',
				enabled_categories_json TEXT NOT NULL DEFAULT '[]',
				backfill_progress INTEGER NOT NULL DEFAULT 0,
				backfill_done INTEGER NOT NULL DEFAULT 0,
				today_uploaded_count INTEGER NOT NULL DEFAULT 0,
				today_date TEXT NOT NULL DEFAULT '',
				last_sync_at INTEGER,
				last_seen_at INTEGER NOT NULL,
				revoked_at INTEGER,
				created_at INTEGER NOT NULL
			)`,
			`CREATE INDEX IF NOT EXISTS idx_devices_user ON devices (user_id, revoked_at)`,
			`CREATE TABLE IF NOT EXISTS agent_grants (
				id TEXT PRIMARY KEY,
				user_id TEXT NOT NULL REFERENCES users(id) ON DELETE CASCADE,
				kind TEXT NOT NULL,
				oauth_client_id TEXT,
				token_hash TEXT UNIQUE,
				display_name TEXT NOT NULL,
				source_domain TEXT NOT NULL DEFAULT '',
				redirect_host TEXT NOT NULL DEFAULT '',
				allowed_categories_json TEXT NOT NULL DEFAULT '[]',
				can_request_sync INTEGER NOT NULL DEFAULT 0,
				can_notify_user INTEGER NOT NULL DEFAULT 0,
				last_used_at INTEGER,
				last_notified_at INTEGER,
				revoked_at INTEGER,
				created_at INTEGER NOT NULL
			)`,
			`CREATE INDEX IF NOT EXISTS idx_agent_grants_user ON agent_grants (user_id, revoked_at)`,
			`CREATE TABLE IF NOT EXISTS sync_requests (
				id TEXT PRIMARY KEY,
				user_id TEXT NOT NULL REFERENCES users(id) ON DELETE CASCADE,
				agent_grant_id TEXT,
				initiator_label TEXT NOT NULL,
				device_id TEXT REFERENCES devices(id) ON DELETE SET NULL,
				requested_categories_json TEXT NOT NULL DEFAULT '[]',
				reason TEXT NOT NULL DEFAULT '',
				notify_if_locked INTEGER NOT NULL DEFAULT 1,
				status TEXT NOT NULL,
				delivery_mode TEXT NOT NULL,
				uploaded_count INTEGER NOT NULL DEFAULT 0,
				note TEXT NOT NULL DEFAULT '',
				alert_payload_json TEXT,
				created_at INTEGER NOT NULL,
				updated_at INTEGER NOT NULL,
				completed_at INTEGER
			)`,
			`CREATE INDEX IF NOT EXISTS idx_sync_requests_user_time ON sync_requests (user_id, created_at DESC)`,
			`CREATE TABLE IF NOT EXISTS metric_daily (
				user_id TEXT NOT NULL REFERENCES users(id) ON DELETE CASCADE,
				date TEXT NOT NULL,
				metric TEXT NOT NULL,
				category TEXT NOT NULL,
				unit TEXT NOT NULL,
				sum_value REAL,
				avg_value REAL,
				min_value REAL,
				max_value REAL,
				latest_value REAL,
				sample_count INTEGER NOT NULL DEFAULT 1,
				updated_at INTEGER NOT NULL,
				PRIMARY KEY (user_id, date, metric)
			)`,
			`CREATE INDEX IF NOT EXISTS idx_metric_daily_user_cat_date ON metric_daily (user_id, category, date)`,
			`CREATE TABLE IF NOT EXISTS metric_hourly (
				user_id TEXT NOT NULL REFERENCES users(id) ON DELETE CASCADE,
				hour_start INTEGER NOT NULL,
				local_date TEXT NOT NULL,
				metric TEXT NOT NULL,
				category TEXT NOT NULL,
				unit TEXT NOT NULL,
				sum_value REAL,
				avg_value REAL,
				min_value REAL,
				max_value REAL,
				sample_count INTEGER NOT NULL DEFAULT 1,
				updated_at INTEGER NOT NULL,
				PRIMARY KEY (user_id, hour_start, metric)
			)`,
			`CREATE INDEX IF NOT EXISTS idx_metric_hourly_user_metric_time ON metric_hourly (user_id, metric, hour_start)`,
			`CREATE TABLE IF NOT EXISTS sleep_sessions (
				id TEXT PRIMARY KEY,
				user_id TEXT NOT NULL REFERENCES users(id) ON DELETE CASCADE,
				date TEXT NOT NULL,
				start_at INTEGER NOT NULL,
				end_at INTEGER NOT NULL,
				in_bed_sec INTEGER NOT NULL,
				asleep_sec INTEGER NOT NULL,
				deep_sec INTEGER NOT NULL DEFAULT 0,
				rem_sec INTEGER NOT NULL DEFAULT 0,
				core_sec INTEGER NOT NULL DEFAULT 0,
				awake_sec INTEGER NOT NULL DEFAULT 0,
				efficiency REAL NOT NULL,
				avg_hr REAL,
				min_hr REAL,
				avg_hrv REAL,
				wrist_temp_delta REAL,
				respiratory_rate REAL,
				breathing_disturbances REAL,
				stages_json TEXT NOT NULL DEFAULT '[]',
				source_device_id TEXT,
				deleted_at INTEGER,
				updated_at INTEGER NOT NULL,
				UNIQUE (user_id, date)
			)`,
			`CREATE INDEX IF NOT EXISTS idx_sleep_sessions_user_date ON sleep_sessions (user_id, date DESC)`,
			`CREATE TABLE IF NOT EXISTS workouts (
				id TEXT NOT NULL,
				user_id TEXT NOT NULL REFERENCES users(id) ON DELETE CASCADE,
				activity_type TEXT NOT NULL,
				activity_label TEXT NOT NULL,
				start_at INTEGER NOT NULL,
				end_at INTEGER NOT NULL,
				local_date TEXT NOT NULL,
				duration_sec REAL NOT NULL,
				active_energy_kcal REAL,
				total_distance_m REAL,
				elevation_ascended_m REAL,
				avg_hr REAL,
				max_hr REAL,
				avg_pace_sec_per_km REAL,
				avg_power_w REAL,
				hr_zones_json TEXT NOT NULL DEFAULT '[0,0,0,0,0]',
				metadata_json TEXT NOT NULL DEFAULT '{}',
				detail_r2_key TEXT,
				source_device_id TEXT,
				deleted_at INTEGER,
				updated_at INTEGER NOT NULL,
				PRIMARY KEY (user_id, id)
			)`,
			`CREATE INDEX IF NOT EXISTS idx_workouts_user_start ON workouts (user_id, start_at DESC)`,
			`CREATE TABLE IF NOT EXISTS health_samples (
				id TEXT NOT NULL,
				user_id TEXT NOT NULL REFERENCES users(id) ON DELETE CASCADE,
				category TEXT NOT NULL,
				type TEXT NOT NULL,
				start_at INTEGER NOT NULL,
				end_at INTEGER NOT NULL,
				local_date TEXT NOT NULL,
				value_num REAL,
				value_num2 REAL,
				value_text TEXT,
				unit TEXT NOT NULL DEFAULT '',
				source_name TEXT NOT NULL DEFAULT '',
				payload_json TEXT NOT NULL DEFAULT '{}',
				deleted_at INTEGER,
				updated_at INTEGER NOT NULL,
				PRIMARY KEY (user_id, id)
			)`,
			`CREATE INDEX IF NOT EXISTS idx_health_samples_user_cat_time ON health_samples (user_id, category, start_at DESC)`,
			`CREATE TABLE IF NOT EXISTS sync_batches (
				id TEXT NOT NULL,
				user_id TEXT NOT NULL REFERENCES users(id) ON DELETE CASCADE,
				device_id TEXT NOT NULL,
				sync_request_id TEXT,
				categories_json TEXT NOT NULL,
				record_count INTEGER NOT NULL,
				deleted_count INTEGER NOT NULL DEFAULT 0,
				r2_key TEXT,
				byte_size INTEGER NOT NULL DEFAULT 0,
				created_at INTEGER NOT NULL,
				PRIMARY KEY (user_id, id)
			)`,
			`CREATE INDEX IF NOT EXISTS idx_sync_batches_user_time ON sync_batches (user_id, created_at DESC)`,
			`CREATE TABLE IF NOT EXISTS export_jobs (
				token_hash TEXT PRIMARY KEY,
				user_id TEXT NOT NULL REFERENCES users(id) ON DELETE CASCADE,
				r2_key TEXT NOT NULL,
				filename TEXT NOT NULL,
				content_type TEXT NOT NULL,
				byte_size INTEGER NOT NULL,
				expires_at INTEGER NOT NULL,
				created_at INTEGER NOT NULL
			)`,
		],
	},
	{
		version: 2,
		statements: [
			`CREATE TABLE IF NOT EXISTS sleep_sessions_v2 (
				id TEXT NOT NULL,
				user_id TEXT NOT NULL REFERENCES users(id) ON DELETE CASCADE,
				date TEXT NOT NULL,
				is_primary INTEGER NOT NULL DEFAULT 1,
				start_at INTEGER NOT NULL,
				end_at INTEGER NOT NULL,
				in_bed_sec INTEGER NOT NULL,
				asleep_sec INTEGER NOT NULL,
				deep_sec INTEGER NOT NULL DEFAULT 0,
				rem_sec INTEGER NOT NULL DEFAULT 0,
				core_sec INTEGER NOT NULL DEFAULT 0,
				awake_sec INTEGER NOT NULL DEFAULT 0,
				efficiency REAL NOT NULL,
				avg_hr REAL,
				min_hr REAL,
				avg_hrv REAL,
				wrist_temp_delta REAL,
				respiratory_rate REAL,
				breathing_disturbances REAL,
				stages_json TEXT NOT NULL DEFAULT '[]',
				source_device_id TEXT,
				deleted_at INTEGER,
				updated_at INTEGER NOT NULL,
				PRIMARY KEY (user_id, id)
			)`,
			`INSERT OR IGNORE INTO sleep_sessions_v2 (
				id, user_id, date, is_primary, start_at, end_at, in_bed_sec, asleep_sec,
				deep_sec, rem_sec, core_sec, awake_sec, efficiency, avg_hr, min_hr, avg_hrv,
				wrist_temp_delta, respiratory_rate, breathing_disturbances, stages_json,
				source_device_id, deleted_at, updated_at
			)
			SELECT
				id, user_id, date, 1, start_at, end_at, in_bed_sec, asleep_sec,
				deep_sec, rem_sec, core_sec, awake_sec, efficiency, avg_hr, min_hr, avg_hrv,
				wrist_temp_delta, respiratory_rate, breathing_disturbances, stages_json,
				source_device_id, deleted_at, updated_at
			FROM sleep_sessions`,
			`DROP TABLE sleep_sessions`,
			`ALTER TABLE sleep_sessions_v2 RENAME TO sleep_sessions`,
			`CREATE INDEX IF NOT EXISTS idx_sleep_sessions_user_date ON sleep_sessions (user_id, date DESC, is_primary DESC)`,
		],
	},
	{
		version: 3,
		statements: [
			`CREATE TABLE IF NOT EXISTS email_flows (
				id TEXT PRIMARY KEY,
				purpose TEXT NOT NULL,
				email TEXT NOT NULL,
				user_id TEXT,
				username TEXT,
				password_hash TEXT,
				session_hash TEXT NOT NULL DEFAULT '',
				code_hash TEXT NOT NULL,
				expires_at INTEGER NOT NULL,
				attempts INTEGER NOT NULL DEFAULT 0
			)`,
			`CREATE INDEX IF NOT EXISTS idx_email_flows_expiry ON email_flows (expires_at)`,
			`CREATE INDEX IF NOT EXISTS idx_email_flows_user ON email_flows (user_id, purpose)`,
			`CREATE TABLE IF NOT EXISTS email_sends (
				id TEXT PRIMARY KEY,
				email TEXT NOT NULL,
				ip TEXT NOT NULL,
				sent_at INTEGER NOT NULL
			)`,
			`CREATE INDEX IF NOT EXISTS idx_email_sends_time ON email_sends (sent_at)`,
			`CREATE INDEX IF NOT EXISTS idx_email_sends_email ON email_sends (email, sent_at)`,
			`CREATE INDEX IF NOT EXISTS idx_email_sends_ip ON email_sends (ip, sent_at)`,
			`DELETE FROM rate_limits WHERE key LIKE 'login:%' OR key LIKE 'admin:%'`,
		],
	},
	{
		version: 4,
		statements: [
			`ALTER TABLE agent_grants ADD COLUMN can_read_exact_location INTEGER NOT NULL DEFAULT 0`,
			`CREATE TABLE IF NOT EXISTS location_latest (
				user_id TEXT PRIMARY KEY REFERENCES users(id) ON DELETE CASCADE,
				device_id TEXT REFERENCES devices(id) ON DELETE SET NULL,
				source TEXT NOT NULL,
				recorded_at INTEGER NOT NULL,
				latitude REAL NOT NULL,
				longitude REAL NOT NULL,
				horizontal_accuracy_m REAL,
				country TEXT,
				region TEXT,
				city TEXT,
				district TEXT,
				locality_detail TEXT,
				place_label TEXT,
				location_timezone TEXT,
				updated_at INTEGER NOT NULL
			)`,
			`CREATE TABLE IF NOT EXISTS location_visits (
				id TEXT NOT NULL,
				user_id TEXT NOT NULL REFERENCES users(id) ON DELETE CASCADE,
				device_id TEXT REFERENCES devices(id) ON DELETE SET NULL,
				arrival_at INTEGER NOT NULL,
				departure_at INTEGER,
				latitude REAL NOT NULL,
				longitude REAL NOT NULL,
				horizontal_accuracy_m REAL,
				country TEXT,
				region TEXT,
				city TEXT,
				district TEXT,
				locality_detail TEXT,
				place_label TEXT,
				location_timezone TEXT,
				updated_at INTEGER NOT NULL,
				PRIMARY KEY (user_id, id)
			)`,
			`CREATE INDEX IF NOT EXISTS idx_location_visits_user_arrival ON location_visits (user_id, arrival_at DESC)`,
		],
	},
	{
		version: 5,
		statements: [
			`ALTER TABLE users ADD COLUMN data_epoch INTEGER NOT NULL DEFAULT 1`,
			`ALTER TABLE agent_grants ADD COLUMN location_precision TEXT NOT NULL DEFAULT 'area'`,
			`UPDATE agent_grants SET location_precision = CASE WHEN can_read_exact_location = 1 THEN 'exact' ELSE 'area' END`,
			`ALTER TABLE agent_grants DROP COLUMN can_read_exact_location`,
			`ALTER TABLE location_latest ADD COLUMN street TEXT`,
			`ALTER TABLE location_latest ADD COLUMN landmark TEXT`,
			`ALTER TABLE location_latest ADD COLUMN nearby_places_json TEXT NOT NULL DEFAULT '[]'`,
			`UPDATE location_latest SET landmark = locality_detail WHERE locality_detail IS NOT NULL`,
			`ALTER TABLE location_latest DROP COLUMN locality_detail`,
			`ALTER TABLE location_visits ADD COLUMN street TEXT`,
			`ALTER TABLE location_visits ADD COLUMN landmark TEXT`,
			`ALTER TABLE location_visits ADD COLUMN nearby_places_json TEXT NOT NULL DEFAULT '[]'`,
			`UPDATE location_visits SET landmark = locality_detail WHERE locality_detail IS NOT NULL`,
			`ALTER TABLE location_visits DROP COLUMN locality_detail`,
		],
	},
	{
		version: 6,
		statements: [
			`ALTER TABLE agent_grants ADD COLUMN can_write_device INTEGER NOT NULL DEFAULT 0`,
			`ALTER TABLE devices ADD COLUMN device_timezone TEXT`,
			`ALTER TABLE devices ADD COLUMN battery_level INTEGER`,
			`ALTER TABLE devices ADD COLUMN battery_state TEXT`,
			`ALTER TABLE devices ADD COLUMN low_power_mode INTEGER`,
			`ALTER TABLE devices ADD COLUMN audio_route TEXT`,
			`ALTER TABLE devices ADD COLUMN runtime_updated_at INTEGER`,
			`CREATE TABLE IF NOT EXISTS environment_daily (
				user_id TEXT NOT NULL REFERENCES users(id) ON DELETE CASCADE,
				date TEXT NOT NULL,
				city TEXT,
				district TEXT,
				latitude REAL,
				longitude REAL,
				elevation_m REAL,
				weather_code INTEGER,
				weather_text TEXT,
				temp_min_c REAL,
				temp_max_c REAL,
				feels_like_c REAL,
				humidity_pct REAL,
				precipitation_mm REAL,
				pressure_hpa REAL,
				uv_index_max REAL,
				aqi INTEGER,
				pm25 REAL,
				sunrise_local TEXT,
				sunset_local TEXT,
				updated_at INTEGER NOT NULL,
				PRIMARY KEY (user_id, date)
			)`,
			`CREATE TABLE IF NOT EXISTS motion_latest (
				user_id TEXT PRIMARY KEY REFERENCES users(id) ON DELETE CASCADE,
				device_id TEXT REFERENCES devices(id) ON DELETE SET NULL,
				recorded_at INTEGER NOT NULL,
				current_activity TEXT NOT NULL,
				confidence TEXT NOT NULL DEFAULT 'medium',
				stationary_since INTEGER,
				stationary_minutes INTEGER,
				today_steps INTEGER,
				today_distance_m REAL,
				today_floors INTEGER,
				automotive_minutes_24h INTEGER,
				walking_minutes_24h INTEGER,
				updated_at INTEGER NOT NULL
			)`,
			`CREATE TABLE IF NOT EXISTS medications (
				id TEXT NOT NULL,
				user_id TEXT NOT NULL REFERENCES users(id) ON DELETE CASCADE,
				display_name TEXT NOT NULL,
				nickname TEXT,
				general_form TEXT NOT NULL DEFAULT 'unknown',
				is_archived INTEGER NOT NULL DEFAULT 0,
				has_schedule INTEGER NOT NULL DEFAULT 0,
				deleted_at INTEGER,
				updated_at INTEGER NOT NULL,
				PRIMARY KEY (user_id, id)
			)`,
			`CREATE TABLE IF NOT EXISTS medication_logs (
				id TEXT NOT NULL,
				user_id TEXT NOT NULL REFERENCES users(id) ON DELETE CASCADE,
				medication_id TEXT NOT NULL,
				medication_name TEXT NOT NULL,
				status TEXT NOT NULL,
				schedule_type TEXT NOT NULL,
				scheduled_at INTEGER,
				logged_at INTEGER NOT NULL,
				local_date TEXT NOT NULL,
				dose_quantity REAL,
				scheduled_quantity REAL,
				unit TEXT NOT NULL DEFAULT '',
				deleted_at INTEGER,
				updated_at INTEGER NOT NULL,
				PRIMARY KEY (user_id, id)
			)`,
			`CREATE INDEX IF NOT EXISTS idx_medication_logs_user_date ON medication_logs (user_id, local_date DESC, logged_at DESC)`,
			`CREATE TABLE IF NOT EXISTS calendar_events (
				id TEXT NOT NULL,
				user_id TEXT NOT NULL REFERENCES users(id) ON DELETE CASCADE,
				calendar_title TEXT NOT NULL DEFAULT '',
				title TEXT NOT NULL,
				location TEXT,
				notes TEXT,
				start_at INTEGER NOT NULL,
				end_at INTEGER NOT NULL,
				local_date TEXT NOT NULL,
				is_all_day INTEGER NOT NULL DEFAULT 0,
				availability TEXT NOT NULL DEFAULT 'busy',
				updated_at INTEGER NOT NULL,
				PRIMARY KEY (user_id, id)
			)`,
			`CREATE INDEX IF NOT EXISTS idx_calendar_events_user_start ON calendar_events (user_id, start_at ASC)`,
			`CREATE TABLE IF NOT EXISTS reminder_items (
				id TEXT NOT NULL,
				user_id TEXT NOT NULL REFERENCES users(id) ON DELETE CASCADE,
				list_title TEXT NOT NULL DEFAULT '',
				title TEXT NOT NULL,
				notes TEXT,
				due_at INTEGER,
				has_time INTEGER NOT NULL DEFAULT 0,
				priority INTEGER NOT NULL DEFAULT 0,
				is_completed INTEGER NOT NULL DEFAULT 0,
				completed_at INTEGER,
				updated_at INTEGER NOT NULL,
				PRIMARY KEY (user_id, id)
			)`,
			`CREATE INDEX IF NOT EXISTS idx_reminder_items_user_due ON reminder_items (user_id, is_completed ASC, due_at ASC)`,
			`CREATE TABLE IF NOT EXISTS device_alarms (
				id TEXT NOT NULL,
				user_id TEXT NOT NULL REFERENCES users(id) ON DELETE CASCADE,
				device_id TEXT REFERENCES devices(id) ON DELETE SET NULL,
				title TEXT NOT NULL,
				kind TEXT NOT NULL,
				state TEXT NOT NULL,
				fixed_at INTEGER,
				hour INTEGER,
				minute INTEGER,
				weekdays_json TEXT NOT NULL DEFAULT '[]',
				duration_sec INTEGER,
				snooze_sec INTEGER,
				updated_at INTEGER NOT NULL,
				PRIMARY KEY (user_id, id)
			)`,
			`CREATE INDEX IF NOT EXISTS idx_device_alarms_user_updated ON device_alarms (user_id, updated_at DESC)`,
			`CREATE TABLE IF NOT EXISTS context_signals (
				id TEXT NOT NULL,
				user_id TEXT NOT NULL REFERENCES users(id) ON DELETE CASCADE,
				device_id TEXT REFERENCES devices(id) ON DELETE SET NULL,
				source TEXT NOT NULL,
				signal_kind TEXT NOT NULL,
				title TEXT NOT NULL,
				value_text TEXT,
				note TEXT,
				recorded_at INTEGER NOT NULL,
				local_date TEXT NOT NULL,
				created_at INTEGER NOT NULL,
				PRIMARY KEY (user_id, id)
			)`,
			`CREATE INDEX IF NOT EXISTS idx_context_signals_user_time ON context_signals (user_id, recorded_at DESC)`,
			`CREATE TABLE IF NOT EXISTS device_commands (
				id TEXT PRIMARY KEY,
				user_id TEXT NOT NULL REFERENCES users(id) ON DELETE CASCADE,
				device_id TEXT REFERENCES devices(id) ON DELETE SET NULL,
				agent_grant_id TEXT,
				initiator_label TEXT NOT NULL,
				category TEXT NOT NULL,
				kind TEXT NOT NULL,
				payload_json TEXT NOT NULL,
				status TEXT NOT NULL,
				result_json TEXT,
				error_text TEXT,
				created_at INTEGER NOT NULL,
				updated_at INTEGER NOT NULL,
				executed_at INTEGER
			)`,
			`CREATE INDEX IF NOT EXISTS idx_device_commands_user_status ON device_commands (user_id, status, created_at ASC)`,
		],
	},
	{
		version: 7,
		statements: [
			`ALTER TABLE devices ADD COLUMN wearable_sources_json TEXT NOT NULL DEFAULT '[]'`,
			`ALTER TABLE metric_daily ADD COLUMN source_provider TEXT`,
			`ALTER TABLE metric_daily ADD COLUMN source_name TEXT`,
			`ALTER TABLE sleep_sessions ADD COLUMN source_provider TEXT`,
			`ALTER TABLE sleep_sessions ADD COLUMN source_name TEXT`,
			`ALTER TABLE sleep_sessions ADD COLUMN supplement_sources_json TEXT NOT NULL DEFAULT '{}'`,
			`ALTER TABLE workouts ADD COLUMN source_provider TEXT`,
			`ALTER TABLE workouts ADD COLUMN source_name TEXT`,
			`ALTER TABLE health_samples ADD COLUMN source_provider TEXT`,
		],
	},
	{
		version: 8,
		statements: [
			`INSERT OR IGNORE INTO metric_daily (
				user_id, date, metric, category, unit, sum_value, avg_value, min_value, max_value, latest_value, sample_count, updated_at, source_provider, source_name
			)
			SELECT
				user_id, date, 'hrv_rmssd', category, unit, sum_value, avg_value, min_value, max_value, latest_value, sample_count, updated_at, source_provider, source_name
			FROM metric_daily
			WHERE metric = 'hrv_sdnn' AND source_provider IS NOT NULL`,
			`DELETE FROM metric_daily WHERE metric = 'hrv_sdnn' AND source_provider IS NOT NULL`,
		],
	},
	{
		version: 9,
		statements: [
			`DELETE FROM metric_daily WHERE metric = 'stress_score' AND source_provider IS NOT NULL`,
			`DELETE FROM health_samples WHERE type = 'stress_reading' AND source_provider IS NOT NULL`,
		],
	},
];

const initialized = new WeakMap<D1Database, Promise<void>>();

export function ensureSchema(db: D1Database): Promise<void> {
	const cached = initialized.get(db);
	if (cached) return cached;

	const run = (async () => {
		await db
			.prepare(
				`CREATE TABLE IF NOT EXISTS schema_migrations (
					version INTEGER PRIMARY KEY,
					applied_at INTEGER NOT NULL
				)`,
			)
			.run();
		const row = await db
			.prepare(
				"SELECT COALESCE(MAX(version), 0) AS version FROM schema_migrations",
			)
			.first<{ version: number }>();
		const currentVersion = Number(row?.version ?? 0);

		for (const migration of MIGRATIONS) {
			if (migration.version <= currentVersion) continue;
			const stmts = [
				...migration.statements.map((sql) => db.prepare(sql)),
				db
					.prepare(
						"INSERT OR IGNORE INTO schema_migrations (version, applied_at) VALUES (?, ?)",
					)
					.bind(migration.version, Date.now()),
			];
			await db.batch(stmts);
		}
	})().catch((err) => {
		initialized.delete(db);
		throw err;
	});

	initialized.set(db, run);
	return run;
}
