export interface AppEnv extends Omit<Env, "EMAIL"> {
	EMAIL?: SendEmail;
	EMAIL_FROM?: string;
	ALLOW_REGISTRATION?: string;
	ADMIN_KEY?: string;
	APNS_KEY?: string;
	APNS_KEY_ID?: string;
	APNS_TEAM_ID?: string;
	APNS_TOPIC?: string;
	DISABLE_EXTERNAL_WEATHER?: string;
}

export type CategoryId =
	| "activity"
	| "heart"
	| "sleep"
	| "vitals"
	| "workouts"
	| "body"
	| "nutrition"
	| "hearing_mobility"
	| "mindfulness"
	| "cycle"
	| "location"
	| "medications"
	| "schedule"
	| "alarms"
	| "signals";

export type LocationPrecision = "area" | "landmark" | "exact";

export interface DataOrigin {
	isThirdParty: true;
	provider: string;
	sourceName: string;
}

export interface WearableSourceStatus {
	provider: string;
	sourceName: string;
	accountLabel?: string | null;
	status: "connected" | "expired" | "error";
	connectedAt: number;
	lastSyncAt?: number | null;
}

export interface NearbyPlaceItem {
	name: string;
	category?: string | null;
	distanceM: number;
}

export interface UserRow {
	id: string;
	username: string;
	email: string | null;
	password_hash: string;
	must_change_password: number;
	disabled: number;
	timezone: string;
	dnd_enabled: number;
	dnd_start: string;
	dnd_end: string;
	notify_cooldown_min: number;
	data_epoch: number;
	created_at: number;
	updated_at: number;
}

export interface DeviceRow {
	id: string;
	user_id: string;
	name: string;
	device_model: string;
	system_version: string;
	app_version: string;
	token_hash: string;
	apns_token: string | null;
	apns_env: "sandbox" | "production";
	push_capable: number;
	notification_auth: "granted" | "denied" | "notDetermined";
	enabled_categories_json: string;
	backfill_progress: number;
	backfill_done: number;
	today_uploaded_count: number;
	today_date: string;
	last_sync_at: number | null;
	last_seen_at: number;
	revoked_at: number | null;
	device_timezone?: string | null;
	battery_level?: number | null;
	battery_state?: string | null;
	low_power_mode?: number | null;
	audio_route?: string | null;
	runtime_updated_at?: number | null;
	wearable_sources_json?: string;
	created_at: number;
}

export interface AgentGrantRow {
	id: string;
	user_id: string;
	kind: "oauth" | "key_url";
	oauth_client_id: string | null;
	token_hash: string | null;
	display_name: string;
	source_domain: string;
	redirect_host: string;
	allowed_categories_json: string;
	can_request_sync: number;
	can_notify_user: number;
	can_write_device?: number;
	location_precision: LocationPrecision;
	last_used_at: number | null;
	last_notified_at: number | null;
	revoked_at: number | null;
	created_at: number;
}

export type SyncRequestStatus =
	| "silent_sent"
	| "notified_user"
	| "skipped_dnd"
	| "skipped_cooldown"
	| "no_push_channel"
	| "completed"
	| "failed";

export interface SyncRequestRow {
	id: string;
	user_id: string;
	agent_grant_id: string | null;
	initiator_label: string;
	device_id: string | null;
	requested_categories_json: string;
	reason: string;
	notify_if_locked: number;
	status: SyncRequestStatus;
	delivery_mode: "silent" | "alert" | "pull";
	uploaded_count: number;
	note: string;
	alert_payload_json: string | null;
	created_at: number;
	updated_at: number;
	completed_at: number | null;
}

export interface LocationLatestRow {
	user_id: string;
	device_id: string | null;
	source: string;
	recorded_at: number;
	latitude: number;
	longitude: number;
	horizontal_accuracy_m: number | null;
	country: string | null;
	region: string | null;
	city: string | null;
	district: string | null;
	street: string | null;
	landmark: string | null;
	nearby_places_json: string;
	place_label: string | null;
	location_timezone: string | null;
	updated_at: number;
}

export interface LocationVisitRow {
	id: string;
	user_id: string;
	device_id: string | null;
	arrival_at: number;
	departure_at: number | null;
	latitude: number;
	longitude: number;
	horizontal_accuracy_m: number | null;
	country: string | null;
	region: string | null;
	city: string | null;
	district: string | null;
	street: string | null;
	landmark: string | null;
	nearby_places_json: string;
	place_label: string | null;
	location_timezone: string | null;
	updated_at: number;
}

export interface EnvironmentDailyRow {
	user_id: string;
	date: string;
	city: string | null;
	district: string | null;
	latitude: number | null;
	longitude: number | null;
	elevation_m: number | null;
	weather_code: number | null;
	weather_text: string | null;
	temp_min_c: number | null;
	temp_max_c: number | null;
	feels_like_c: number | null;
	humidity_pct: number | null;
	precipitation_mm: number | null;
	pressure_hpa: number | null;
	uv_index_max: number | null;
	aqi: number | null;
	pm25: number | null;
	sunrise_local: string | null;
	sunset_local: string | null;
	updated_at: number;
}

export interface MotionLatestRow {
	user_id: string;
	device_id: string | null;
	recorded_at: number;
	current_activity: string;
	confidence: string;
	stationary_since: number | null;
	stationary_minutes: number | null;
	today_steps: number | null;
	today_distance_m: number | null;
	today_floors: number | null;
	automotive_minutes_24h: number | null;
	walking_minutes_24h: number | null;
	updated_at: number;
}

export interface MedicationRow {
	id: string;
	user_id: string;
	display_name: string;
	nickname: string | null;
	general_form: string;
	is_archived: number;
	has_schedule: number;
	deleted_at: number | null;
	updated_at: number;
}

export interface MedicationLogRow {
	id: string;
	user_id: string;
	medication_id: string;
	medication_name: string;
	status: string;
	schedule_type: string;
	scheduled_at: number | null;
	logged_at: number;
	local_date: string;
	dose_quantity: number | null;
	scheduled_quantity: number | null;
	unit: string;
	deleted_at: number | null;
	updated_at: number;
}

export interface CalendarEventRow {
	id: string;
	user_id: string;
	calendar_title: string;
	title: string;
	location: string | null;
	notes: string | null;
	start_at: number;
	end_at: number;
	local_date: string;
	is_all_day: number;
	availability: string;
	updated_at: number;
}

export interface ReminderItemRow {
	id: string;
	user_id: string;
	list_title: string;
	title: string;
	notes: string | null;
	due_at: number | null;
	has_time: number;
	priority: number;
	is_completed: number;
	completed_at: number | null;
	updated_at: number;
}

export interface DeviceAlarmRow {
	id: string;
	user_id: string;
	device_id: string | null;
	title: string;
	kind: string;
	state: string;
	fixed_at: number | null;
	hour: number | null;
	minute: number | null;
	weekdays_json: string;
	duration_sec: number | null;
	snooze_sec: number | null;
	updated_at: number;
}

export interface ContextSignalRow {
	id: string;
	user_id: string;
	device_id: string | null;
	source: string;
	signal_kind: string;
	title: string;
	value_text: string | null;
	note: string | null;
	recorded_at: number;
	local_date: string;
	created_at: number;
}

export type DeviceCommandStatus =
	"queued" | "pushed" | "executed" | "locked_pending" | "failed";

export interface DeviceCommandRow {
	id: string;
	user_id: string;
	device_id: string | null;
	agent_grant_id: string | null;
	initiator_label: string;
	category: string;
	kind: string;
	payload_json: string;
	status: DeviceCommandStatus;
	result_json: string | null;
	error_text: string | null;
	created_at: number;
	updated_at: number;
	executed_at: number | null;
}
