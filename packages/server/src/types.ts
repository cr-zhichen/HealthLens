export interface AppEnv extends Omit<Env, "EMAIL"> {
	EMAIL?: SendEmail;
	EMAIL_FROM?: string;
	ALLOW_REGISTRATION?: string;
	ADMIN_KEY?: string;
	APNS_KEY?: string;
	APNS_KEY_ID?: string;
	APNS_TEAM_ID?: string;
	APNS_TOPIC?: string;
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
	| "location";

export type LocationPrecision = "area" | "landmark" | "exact";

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
