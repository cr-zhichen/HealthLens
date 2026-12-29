import { mountAdminApp } from "./admin.ts";
import { apiFetch, type CategoryMeta, type UserInfo } from "./api.ts";
import {
	disposeChartsIn,
	escapeHtml,
	formatBytes,
	formatClock,
	formatDateTimeShort,
	formatDurationMin,
	formatPace,
	formatShortHmMin,
	mountHrZonesChart,
	mountSleepStagesChart,
	mountStepsBarChart,
	mountTrendLineChart,
} from "./charts.ts";

type WebTab = "overview" | "trends" | "devices" | "agents" | "data";

const TREND_METRICS = [
	{ key: "resting_heart_rate", name: "静息心率", color: "var(--heart)" },
	{ key: "heart_rate", name: "平均心率", color: "var(--heart)" },
	{ key: "hrv", name: "心率变异性 HRV", color: "var(--recovery)" },
	{ key: "sleep_duration", name: "睡眠时长", color: "var(--sleep-deep)" },
	{
		key: "sleeping_wrist_temperature",
		name: "夜间手腕温度",
		color: "var(--sleep-rem)",
	},
	{ key: "steps", name: "每日步数", color: "var(--text)" },
	{ key: "stress_score", name: "压力指数", color: "var(--heart)" },
	{ key: "body_mass", name: "体重", color: "var(--sleep-rem)" },
] as const;

const MCP_GUIDES: Record<string, string> = {
	claude:
		"在 Claude 网页版或桌面端打开「设置 → 连接器 → 添加自定义连接器」，粘贴下方地址并按页面提示完成授权。",
	chatgpt:
		"在 ChatGPT 中打开「应用与连接器 → 新建连接器」，填入下方地址，身份验证选择 OAuth。",
	gemini:
		"在支持远程 MCP 的 Gemini 客户端中添加下方地址并完成 OAuth 登录授权。",
	code: "在 Claude Code、Codex 或 Cursor 的 MCP 配置中添加远程地址（type: http），首次连接会自动拉起授权页。",
};

const SYNC_STATUS_LABEL: Record<string, { text: string; cls: string }> = {
	completed: { text: "已完成", cls: "ok" },
	silent_sent: { text: "已发静默唤醒", cls: "" },
	notified_user: { text: "已发解锁通知", cls: "warn" },
	skipped_dnd: { text: "免打扰跳过", cls: "warn" },
	skipped_cooldown: { text: "冷却跳过", cls: "warn" },
	no_push_channel: { text: "等待客户端拉取", cls: "" },
	failed: { text: "发送失败", cls: "danger" },
};

const appRoot = document.getElementById("app") as HTMLElement;
const modalRoot = document.getElementById("modal-root") as HTMLElement;
const toastRoot = document.getElementById("toast-root") as HTMLElement;

function toast(msg: string) {
	const el = document.createElement("div");
	el.className = "toast";
	el.textContent = msg;
	toastRoot.appendChild(el);
	window.setTimeout(() => {
		el.style.opacity = "0";
		el.style.transition = "opacity .2s";
		window.setTimeout(() => el.remove(), 220);
	}, 2600);
}

let pairPollTimer: number | undefined;
let modalCooldownTimer: number | undefined;
function closeModal() {
	disposeChartsIn(modalRoot);
	modalRoot.hidden = true;
	modalRoot.innerHTML = "";
	if (pairPollTimer) {
		window.clearInterval(pairPollTimer);
		pairPollTimer = undefined;
	}
	if (modalCooldownTimer) {
		window.clearInterval(modalCooldownTimer);
		modalCooldownTimer = undefined;
	}
}
function openModal(html: string) {
	modalRoot.innerHTML = `<div class="modal-card">${html}</div>`;
	modalRoot.hidden = false;
}
modalRoot.addEventListener("click", (e) => {
	if (e.target === modalRoot) closeModal();
});

function openConfirmModal(
	title: string,
	desc: string,
	confirmLabel: string,
	onConfirm: () => Promise<void>,
) {
	openModal(`
		<h3 style="margin:0 0 8px;font-size:17px">${escapeHtml(title)}</h3>
		<p style="margin:0;font-size:13.5px;color:var(--muted);line-height:1.55">${escapeHtml(desc)}</p>
		<div class="modal-actions">
			<button class="btn" id="confirm-cancel">取消</button>
			<button class="btn danger-solid" id="confirm-ok">${escapeHtml(confirmLabel)}</button>
		</div>
	`);
	document
		.getElementById("confirm-cancel")
		?.addEventListener("click", closeModal);
	document.getElementById("confirm-ok")?.addEventListener("click", async () => {
		closeModal();
		try {
			await onConfirm();
		} catch (err) {
			toast(err instanceof Error ? err.message : "操作失败");
		}
	});
}

function copyText(text: string, msg: string) {
	if (navigator.clipboard?.writeText) {
		void navigator.clipboard.writeText(text).then(() => toast(msg));
	} else {
		toast(msg);
	}
}

const brandSvg = `<svg width="16" height="16" viewBox="0 0 100 100" fill="none" stroke="currentColor" stroke-width="7.5" stroke-linecap="round" stroke-linejoin="round" aria-hidden="true"><circle cx="50" cy="50" r="32"/><path d="M30 50H40L46 36.5L54 63.5L60 50H70"/></svg>`;

// 主应用状态
let categories: CategoryMeta[] = [];
let currentUser: UserInfo | null = null;
let authOptions = { emailAvailable: false, registrationOpen: false };
type AuthView = "login" | "register" | "reset";
let authView: AuthView = "login";
let authStep: "start" | "finish" = "start";
let authFlow = "";
let authEmailTarget = "";
let authPendingUsername = "";
let authPrefillIdentifier = "";
let authCooldownUntil = 0;
let authCooldownTimer: number | undefined;
let currentTab: WebTab = "overview";
let trendMetric = "resting_heart_rate";
let trendRange = "30d";
let overviewHrvMethod: "sdnn" | "rmssd" | null = null;
let trendsHrvMethod: "sdnn" | "rmssd" | null = null;
let mcpPlatform = "claude";
let syncBannerNote = "";
let shellMounted = false;
let navSeq = 0;
let prefetchedTabs = false;

interface BaselineRange {
	low: number;
	high: number;
}

interface DataOrigin {
	isThirdParty: true;
	provider: string;
	sourceName: string;
}

interface WearableSourceStatus {
	provider: string;
	sourceName: string;
	accountLabel?: string | null;
	status: "connected" | "expired" | "error";
	connectedAt: number;
	lastSyncAt?: number | null;
}

function collectOriginNames(
	origins?: ReadonlyArray<DataOrigin | null | undefined>,
): string[] {
	if (!origins || origins.length === 0) return [];
	const seen = new Set<string>();
	const names: string[] = [];
	for (const origin of origins) {
		if (!origin?.isThirdParty || seen.has(origin.provider)) continue;
		seen.add(origin.provider);
		names.push(origin.sourceName);
	}
	return names;
}

function renderOriginTag(
	origins?: ReadonlyArray<DataOrigin | null | undefined>,
): string {
	const names = collectOriginNames(origins);
	if (names.length === 0) return "";
	return `<span class="origin-tag">来自 ${names.map(escapeHtml).join("、")}</span>`;
}

function renderInlineOrigin(origin?: DataOrigin | null): string {
	if (!origin?.isThirdParty) return "";
	return `<span class="origin-inline">· ${escapeHtml(origin.sourceName)}</span>`;
}

function uniformListOrigin(
	origins: ReadonlyArray<DataOrigin | null | undefined>,
): DataOrigin | null {
	if (origins.length === 0) return null;
	const first = origins[0];
	if (!first?.isThirdParty) return null;
	for (let i = 1; i < origins.length; i++) {
		const cur = origins[i];
		if (!cur?.isThirdParty || cur.provider !== first.provider) return null;
	}
	return first;
}

function renderDeviceWearableTag(ws: WearableSourceStatus): string {
	if (ws.status === "connected") {
		return `<span class="origin-tag">已接入 ${escapeHtml(ws.sourceName)}</span>`;
	}
	const label =
		ws.status === "expired"
			? `${ws.sourceName}登录已过期`
			: `${ws.sourceName}同步异常`;
	return `<span class="badge warn">${escapeHtml(label)}</span>`;
}

interface MetricReading {
	value: number;
	date?: string;
	unit?: string;
	origin?: DataOrigin | null;
}

interface WorkoutItem {
	id: string;
	activityLabel: string;
	startAt: number;
	durationMin: number;
	totalDistanceM?: number | null;
	elevationAscendedM?: number | null;
	activeEnergyKcal?: number | null;
	avgHr?: number | null;
	maxHr?: number | null;
	avgPaceSecPerKm?: number | null;
	avgPowerW?: number | null;
	avgStrideLengthM?: number | null;
	avgCadenceSpm?: number | null;
	effortScore?: number | null;
	isIndoor?: boolean;
	weatherTempC?: number | null;
	weatherHumidityPct?: number | null;
	hasDetail?: boolean;
	hrZones?: number[];
	origin?: DataOrigin | null;
}

interface WorkoutDetailResponse {
	workout: WorkoutItem;
	detail?: {
		splits?: Array<{
			index: number;
			distanceM: number;
			durationSec: number;
			paceSecPerKm?: number | null;
			avgHr?: number | null;
		}>;
		heartRateSeries?: Array<{
			tSec: number;
			bpm: number;
		}>;
		routePoints?: Array<{
			lat: number;
			lon: number;
			eleM?: number | null;
			tSec?: number;
		}>;
	} | null;
}

interface SleepNapItem {
	startAt: number;
	endAt: number;
	inBedMin: number;
	asleepMin: number;
	avgHr?: number | null;
	minHr?: number | null;
	avgHrv?: number | null;
}

interface SleepOverview {
	inBedMin: number;
	asleepMin: number;
	deepMin: number;
	remMin: number;
	coreMin: number;
	awakeMin: number;
	efficiency: number;
	startAt: number;
	endAt: number;
	deltaVs30dMin: number | null;
	avgHr?: number | null;
	minHr?: number | null;
	avgHrv?: number | null;
	hrvMethod?: "SDNN" | "RMSSD" | null;
	wristTempDelta?: number | null;
	respiratoryRate?: number | null;
	breathingDisturbances?: number | null;
	regularity?: {
		avgBedtimeClock?: string | null;
		avgWakeClock?: string | null;
		bedtimeStdDevMin?: number | null;
		socialJetlagMin?: number | null;
	} | null;
	origin?: DataOrigin | null;
	supplementOrigins?: Record<string, DataOrigin>;
	naps?: SleepNapItem[];
}

type LocationPrecision = "area" | "landmark" | "exact";

interface NearbyPlaceItem {
	name: string;
	category?: string | null;
	distanceM: number;
}

interface LocationSnapshotPayload {
	country?: string | null;
	region?: string | null;
	city?: string | null;
	district?: string | null;
	street?: string | null;
	landmark?: string | null;
	nearbyPlaces?: NearbyPlaceItem[];
	placeLabel?: string | null;
	locationTimezone?: string | null;
	source?: string;
	latitude?: number;
	longitude?: number;
	horizontalAccuracyM?: number | null;
}

interface LocationVisitPayload {
	arrivalAt: number;
	departureAt?: number | null;
	durationMin: number;
	isOngoing: boolean;
	city?: string | null;
	district?: string | null;
	placeLabel?: string | null;
	street?: string | null;
	landmark?: string | null;
	nearbyPlaces?: NearbyPlaceItem[];
}

interface LocationContextPayload {
	hasLocation: boolean;
	precision: LocationPrecision;
	freshness: {
		recordedAt?: number | null;
		ageText: string;
		isStale: boolean;
		deviceName?: string | null;
	};
	current?: LocationSnapshotPayload | null;
	recentVisits?: LocationVisitPayload[];
	weather?: {
		current: {
			tempC?: number | null;
			feelsLikeC?: number | null;
			humidityPct?: number | null;
			weatherText?: string | null;
			pressureHpa?: number | null;
			elevationM?: number | null;
		};
		next12h?: {
			minTempC?: number | null;
			maxTempC?: number | null;
			maxPrecipitationProbPct?: number | null;
			dominantWeatherText?: string | null;
		} | null;
		airQuality?: {
			usAqi?: number | null;
			pm25?: number | null;
			levelText?: string | null;
		} | null;
	} | null;
}

interface DeviceRuntimeSummary {
	deviceTimezone?: string | null;
	utcOffsetDeltaHours?: number | null;
	isTravelingAcrossTimezones?: boolean | null;
	batteryLevel?: number | null;
	batteryState?: string | null;
	lowPowerMode?: boolean | null;
	audioRoute?: string | null;
}

interface HrvVariantPayload {
	method: "SDNN" | "RMSSD";
	metric: "hrv_sdnn" | "hrv_rmssd";
	latest?: MetricReading | null;
	baseline30d?: BaselineRange | null;
	series7d?: Array<{ date: string; value: number | null }>;
}

interface OverviewPayload {
	freshness?: {
		hasDevice?: boolean;
		primaryDeviceName?: string;
		lastSyncText?: string;
		deviceRuntime?: DeviceRuntimeSummary | null;
		wearableSources?: WearableSourceStatus[];
	};
	sleep?: SleepOverview | null;
	heart?: {
		hrvMethod?: "SDNN" | "RMSSD" | null;
		defaultHrvMethod?: "sdnn" | "rmssd" | null;
		hrvVariants?: {
			sdnn?: HrvVariantPayload | null;
			rmssd?: HrvVariantPayload | null;
		};
		hrvBaseline30d?: BaselineRange | null;
		latestHrv?: MetricReading | null;
		latestRestingHr?: MetricReading | null;
		latestHeartRate?: MetricReading | null;
		latestSpo2?: MetricReading | null;
		hrvSeries7d?: Array<{ date: string; value: number | null }>;
		restingHrBaseline30d?: BaselineRange | null;
		restingHrSeries7d?: Array<{ date: string; value: number | null }>;
		heartRateSeries7d?: Array<{ date: string; value: number | null }>;
	};
	activity?: {
		steps?: number;
		distanceMeters?: number;
		activeEnergyKcal?: number;
		exerciseMinutes?: number;
		standMinutes?: number;
		series7d?: Array<{ date: string; steps: number }>;
		origin?: DataOrigin | null;
		liveMotion?: {
			currentActivity: string;
			stationaryMinutes?: number | null;
			todaySteps?: number | null;
			todayFloors?: number | null;
			ageText?: string;
		} | null;
	};
	bodyAndVitals?: {
		weightKg?: MetricReading | null;
		weightDelta30dKg?: number | null;
		bodyFatPct?: MetricReading | null;
		bmi?: MetricReading | null;
		bloodPressure?: {
			systolic: number;
			diastolic: number;
			date: string;
			origin?: DataOrigin | null;
		} | null;
		vo2Max?: MetricReading | null;
	};
	workouts?: {
		weekCount: number;
		weekMinutes: number;
		recentWindowDays?: number;
		recentItems: WorkoutItem[];
	};
	location?: LocationContextPayload | null;
	mood?: {
		recentItems: Array<{
			startAt: number;
			valence?: number | null;
			valenceClassification?: string;
			labels?: string[];
			associations?: string[];
		}>;
	} | null;
	stress?: {
		latest?: MetricReading | null;
	} | null;
	medications?: {
		summary: {
			activeCount: number;
			takenCount: number;
			skippedCount: number;
			adherencePct?: number | null;
		};
		medications: Array<{
			id: string;
			displayName: string;
			nickname?: string | null;
		}>;
		logs: Array<{
			medicationName: string;
			status: string;
			loggedAt: number;
		}>;
	} | null;
	schedule?: {
		eventCount: number;
		incompleteReminderCount: number;
		upcomingEvents: Array<{
			id: string;
			title: string;
			startAt: number;
			endAt: number;
			isAllDay: boolean;
			location?: string | null;
		}>;
		reminders: Array<{
			id: string;
			title: string;
			dueAt?: number | null;
			listTitle?: string;
		}>;
	} | null;
	alarms?: Array<{
		id: string;
		title: string;
		kind: string;
		state: string;
		fixedAt?: number | null;
		hour?: number | null;
		minute?: number | null;
		durationSec?: number | null;
	}> | null;
	signals?: Array<{
		id: string;
		signalKind: string;
		title: string;
		valueText?: string | null;
		recordedAt: number;
	}> | null;
}

interface SleepNightItem {
	date: string;
	startAt?: number;
	endAt?: number;
	deepMin: number;
	remMin: number;
	coreMin: number;
	awakeMin: number;
	asleepMin: number;
	avgHr?: number | null;
	minHr?: number | null;
	origin?: DataOrigin | null;
	supplementOrigins?: Record<string, DataOrigin>;
	naps?: SleepNapItem[];
}

interface TrendsSeriesPayload {
	metric?: string;
	name?: string;
	unit?: string;
	origins?: DataOrigin[];
	points?: Array<{
		date: string;
		value: number | null;
		origin?: DataOrigin | null;
	}>;
	stats?: { mean?: number | null; min?: number | null; max?: number | null };
	baseline30d?: BaselineRange | null;
	deltaPct?: number | null;
}

interface TrendsPayload {
	metric?: string;
	series?: TrendsSeriesPayload | null;
	hrvVariants?: {
		sdnn?: TrendsSeriesPayload | null;
		rmssd?: TrendsSeriesPayload | null;
	};
	recentSleepNights?: SleepNightItem[];
	workouts?: WorkoutItem[];
}

interface DeviceItem {
	id: string;
	name: string;
	pushCapable: boolean;
	systemVersion?: string | null;
	enabledCategories?: string[];
	lastSyncText: string;
	runtime?: DeviceRuntimeSummary | null;
	wearableSources?: WearableSourceStatus[];
}

interface SyncRequestItem {
	createdAt: number;
	initiator: string;
	deliveryMode: string;
	status: string;
}

interface DevicesPayload {
	devices?: DeviceItem[];
	recentSyncRequests?: SyncRequestItem[];
	notificationSettings: {
		timezone: string;
		dndEnabled: boolean;
		dndStart: string;
		dndEnd: string;
		notifyCooldownMin: number;
	};
}

interface AgentItem {
	id: string;
	displayName: string;
	sourceDomain?: string;
	canRequestSync: boolean;
	canNotifyUser: boolean;
	canWriteDevice?: boolean;
	locationPrecision?: LocationPrecision;
	allowedCategories?: string[];
	lastUsedText: string;
}

interface AgentsPayload {
	mcpUrl: string;
	agents?: AgentItem[];
}

interface DataStatsPayload {
	archivedDays: number;
	compressedBytes: number;
}

// 缓存各 Tab 的服务端数据（stale-while-revalidate，实现 0ms 瞬时切换）
let overviewData: OverviewPayload | null = null;
let trendsData: TrendsPayload | null = null;
const trendsCache = new Map<string, TrendsPayload>();
let devicesData: DevicesPayload | null = null;
let agentsData: AgentsPayload | null = null;
let dataStats: DataStatsPayload | null = null;

function trendsCacheKey(metric: string, range: string): string {
	return `${metric}::${range}`;
}

function safeNextFromQuery(): string | null {
	const next = new URLSearchParams(window.location.search).get("next");
	if (!next?.startsWith("/") || next.startsWith("//") || next.startsWith("/\\"))
		return null;
	try {
		const resolved = new URL(next, window.location.origin);
		if (resolved.origin !== window.location.origin) return null;
		return resolved.pathname + resolved.search + resolved.hash;
	} catch {
		return null;
	}
}

async function boot() {
	if (window.location.pathname.startsWith("/admin")) {
		mountAdminApp(appRoot, {
			toast,
			openModal,
			closeModal,
			openConfirmModal,
			copyText,
		});
		return;
	}

	const [meta, me] = await Promise.all([
		apiFetch<{ categories: CategoryMeta[] }>("/api/meta"),
		apiFetch<{
			authenticated: boolean;
			user: UserInfo | null;
			emailAvailable?: boolean;
			registrationOpen?: boolean;
		}>("/api/auth/me"),
	]);
	categories = meta.categories;
	currentUser = me.user;
	authOptions = {
		emailAvailable: Boolean(me.emailAvailable),
		registrationOpen: Boolean(me.registrationOpen),
	};

	if (
		!currentUser ||
		currentUser.mustChangePassword ||
		window.location.pathname === "/login"
	) {
		renderLoginPage();
		return;
	}

	await loadAndRenderTab();
	void prefetchOtherTabs();
}

function stopAuthCooldown() {
	if (authCooldownTimer) {
		window.clearInterval(authCooldownTimer);
		authCooldownTimer = undefined;
	}
	authCooldownUntil = 0;
}

function syncResendButtonState(
	btn: HTMLButtonElement | null,
	until: number,
	onExpire: () => void,
) {
	if (!btn) return;
	const left = Math.ceil((until - Date.now()) / 1000);
	if (left > 0) {
		btn.textContent = `重新发送 (${left}s)`;
		btn.disabled = true;
	} else {
		btn.textContent = "重新发送";
		btn.disabled = false;
		onExpire();
	}
}

function startAuthCooldown() {
	stopAuthCooldown();
	authCooldownUntil = Date.now() + 60_000;
	const tick = () => {
		const btn = document.getElementById(
			"auth-email-resend",
		) as HTMLButtonElement | null;
		syncResendButtonState(btn, authCooldownUntil, stopAuthCooldown);
	};
	tick();
	authCooldownTimer = window.setInterval(tick, 1000);
}

function resetAuthFlowState(nextView: AuthView = "login") {
	authView = nextView;
	authStep = "start";
	authFlow = "";
	authEmailTarget = "";
	authPendingUsername = "";
	stopAuthCooldown();
}

function renderLoginPage(errorMsg = "") {
	disposeChartsIn(appRoot);
	shellMounted = false;
	const forcePasswordMode = Boolean(currentUser?.mustChangePassword);
	if (forcePasswordMode) {
		stopAuthCooldown();
	}

	const brandHead = `
		<div style="display:flex;align-items:center;margin-bottom:18px">
			<div class="brand"><span class="brand-logo">${brandSvg}</span><span>健康透镜</span></div>
		</div>
	`;

	let cardBody = "";
	if (forcePasswordMode) {
		cardBody = `
			<h1 style="margin:0 0 4px;font-size:20px">设置新密码</h1>
			<p style="margin:0 0 18px;font-size:13px;color:var(--muted)">首次登录请先修改管理员分配的初始密码。</p>
			${errorMsg ? `<div class="error-banner">${escapeHtml(errorMsg)}</div>` : ""}
			<form id="pw-form">
				<div style="margin-bottom:12px">
					<label class="label" for="pw-cur">当前密码</label>
					<input id="pw-cur" class="input" type="password" autocomplete="current-password" required />
				</div>
				<div style="margin-bottom:12px">
					<label class="label" for="pw-new">新密码</label>
					<input id="pw-new" class="input" type="password" placeholder="至少 10 位" autocomplete="new-password" minlength="10" required />
				</div>
				<div style="margin-bottom:18px">
					<label class="label" for="pw-confirm">确认新密码</label>
					<input id="pw-confirm" class="input" type="password" autocomplete="new-password" minlength="10" required />
				</div>
				<button class="btn primary wide" type="submit">保存并进入控制台</button>
			</form>
		`;
	} else if (authView === "register") {
		cardBody =
			authStep === "start"
				? `
				<h1 style="margin:0 0 4px;font-size:20px">注册账号</h1>
				<p style="margin:0 0 20px;font-size:13px;color:var(--muted)">创建健康透镜账号，需通过邮箱验证。</p>
				${errorMsg ? `<div class="error-banner">${escapeHtml(errorMsg)}</div>` : ""}
				<form id="register-start-form">
					<div style="margin-bottom:12px">
						<label class="label" for="reg-username">用户名</label>
						<input id="reg-username" class="input" placeholder="2–32 位字母、数字或 _ . -" autocomplete="username" autocapitalize="none" spellcheck="false" minlength="2" maxlength="32" value="${escapeHtml(authPendingUsername)}" required />
					</div>
					<div style="margin-bottom:12px">
						<label class="label" for="reg-email">邮箱</label>
						<input id="reg-email" class="input" type="email" placeholder="name@example.com" autocomplete="email" maxlength="254" value="${escapeHtml(authEmailTarget)}" required />
					</div>
					<div style="margin-bottom:20px">
						<label class="label" for="reg-pw">密码</label>
						<input id="reg-pw" class="input" type="password" placeholder="至少 10 位" autocomplete="new-password" minlength="10" maxlength="128" required />
					</div>
					<button class="btn primary wide" type="submit">发送验证码</button>
				</form>
				<div class="auth-links">
					<span>已有账号？</span>
					<button class="link-btn" type="button" data-auth-switch="login" style="color:var(--text);font-weight:500">返回登录</button>
				</div>
			`
				: `
				<h1 style="margin:0 0 4px;font-size:20px">验证邮箱</h1>
				<p style="margin:0 0 20px;font-size:13px;color:var(--muted)">验证码已发送至 <span class="email-target">${escapeHtml(authEmailTarget)}</span>，15 分钟内有效。</p>
				${errorMsg ? `<div class="error-banner">${escapeHtml(errorMsg)}</div>` : ""}
				<form id="register-finish-form">
					<div style="margin-bottom:20px">
						<label class="label" for="reg-code">验证码</label>
						<input id="reg-code" class="input input-code" placeholder="输入邮件中的 8 位验证码" autocomplete="one-time-code" autocapitalize="characters" spellcheck="false" maxlength="12" required />
					</div>
					<button class="btn primary wide" type="submit">完成注册</button>
				</form>
				<div class="auth-links">
					<button class="link-btn" type="button" id="auth-email-back">修改信息</button>
					<span class="auth-sep" aria-hidden="true">·</span>
					<button class="link-btn" type="button" id="auth-email-resend">重新发送</button>
				</div>
			`;
	} else if (authView === "reset") {
		cardBody =
			authStep === "start"
				? `
				<h1 style="margin:0 0 4px;font-size:20px">找回密码</h1>
				<p style="margin:0 0 20px;font-size:13px;color:var(--muted)">输入已绑定的邮箱获取验证码，未绑定请联系管理员。</p>
				${errorMsg ? `<div class="error-banner">${escapeHtml(errorMsg)}</div>` : ""}
				<form id="reset-start-form">
					<div style="margin-bottom:20px">
						<label class="label" for="reset-email">邮箱</label>
						<input id="reset-email" class="input" type="email" placeholder="name@example.com" autocomplete="email" maxlength="254" value="${escapeHtml(authEmailTarget)}" required />
					</div>
					<button class="btn primary wide" type="submit">发送验证码</button>
				</form>
				<div class="auth-links">
					<button class="link-btn" type="button" data-auth-switch="login">返回登录</button>
				</div>
			`
				: `
				<h1 style="margin:0 0 4px;font-size:20px">重置密码</h1>
				<p style="margin:0 0 20px;font-size:13px;color:var(--muted)">如果 <span class="email-target">${escapeHtml(authEmailTarget)}</span> 已绑定账号，你将收到验证码。</p>
				${errorMsg ? `<div class="error-banner">${escapeHtml(errorMsg)}</div>` : ""}
				<form id="reset-finish-form">
					<div style="margin-bottom:12px">
						<label class="label" for="reset-code">验证码</label>
						<input id="reset-code" class="input input-code" placeholder="输入邮件中的 8 位验证码" autocomplete="one-time-code" autocapitalize="characters" spellcheck="false" maxlength="12" required />
					</div>
					<div style="margin-bottom:20px">
						<label class="label" for="reset-pw">新密码</label>
						<input id="reset-pw" class="input" type="password" placeholder="至少 10 位" autocomplete="new-password" minlength="10" maxlength="128" required />
					</div>
					<button class="btn primary wide" type="submit">重置密码</button>
				</form>
				<div class="auth-links">
					<button class="link-btn" type="button" id="auth-email-back">更换邮箱</button>
					<span class="auth-sep" aria-hidden="true">·</span>
					<button class="link-btn" type="button" id="auth-email-resend">重新发送</button>
				</div>
			`;
	} else {
		const footerLinks: string[] = [];
		if (authOptions.registrationOpen) {
			footerLinks.push(
				'<button class="link-btn" type="button" data-auth-switch="register" style="color:var(--text);font-weight:500">注册账号</button>',
			);
		}
		if (authOptions.emailAvailable) {
			footerLinks.push(
				'<button class="link-btn" type="button" data-auth-switch="reset">找回密码</button>',
			);
		} else {
			footerLinks.push("<span>忘记密码请联系管理员重置</span>");
		}
		footerLinks.push(
			'<a href="/admin" style="color:var(--muted)">管理后台</a>',
		);

		cardBody = `
			<h1 style="margin:0 0 4px;font-size:20px">登录</h1>
			<p style="margin:0 0 20px;font-size:13px;color:var(--muted)">登录你的健康透镜个人健康数据中心。</p>
			${errorMsg ? `<div class="error-banner">${escapeHtml(errorMsg)}</div>` : ""}
			<form id="login-form">
				<div style="margin-bottom:14px">
					<label class="label" for="login-id">用户名或邮箱</label>
					<input id="login-id" class="input" autocomplete="username" autocapitalize="none" spellcheck="false" value="${escapeHtml(authPrefillIdentifier)}" required />
				</div>
				<div style="margin-bottom:20px">
					<label class="label" for="login-pw">密码</label>
					<input id="login-pw" class="input" type="password" autocomplete="current-password" required />
				</div>
				<button class="btn primary wide" type="submit">登录</button>
			</form>
			<div class="auth-links">
				${footerLinks.join('<span class="auth-sep" aria-hidden="true">·</span>')}
			</div>
		`;
	}

	appRoot.innerHTML = `
		<div class="auth-wrap">
			<div class="card" style="padding:26px">
				${brandHead}
				${cardBody}
			</div>
		</div>
	`;

	if (authView === "login" && authPrefillIdentifier) {
		(document.getElementById("login-pw") as HTMLInputElement | null)?.focus();
	}

	if (authStep === "finish" && authCooldownUntil > Date.now()) {
		const btn = document.getElementById(
			"auth-email-resend",
		) as HTMLButtonElement | null;
		syncResendButtonState(btn, authCooldownUntil, stopAuthCooldown);
	}

	for (const btn of appRoot.querySelectorAll<HTMLButtonElement>(
		"[data-auth-switch]",
	)) {
		btn.addEventListener("click", () => {
			const next = (btn.dataset.authSwitch as AuthView) ?? "login";
			resetAuthFlowState(next);
			renderLoginPage();
		});
	}

	document.getElementById("auth-email-back")?.addEventListener("click", () => {
		authStep = "start";
		authFlow = "";
		stopAuthCooldown();
		renderLoginPage();
	});

	document
		.getElementById("auth-email-resend")
		?.addEventListener("click", async () => {
			if (authView !== "register" && authView !== "reset") return;
			const btn = document.getElementById(
				"auth-email-resend",
			) as HTMLButtonElement | null;
			if (btn) btn.disabled = true;
			try {
				const res = await apiFetch<{ flow: string }>(
					`/api/auth/email/${authView}/resend`,
					{ method: "POST", body: JSON.stringify({ flow: authFlow }) },
				);
				authFlow = res.flow;
				startAuthCooldown();
				toast(
					authView === "reset"
						? "如果该邮箱已绑定账号，你将收到验证码"
						: "验证码已重新发送",
				);
			} catch (err) {
				if (btn) btn.disabled = false;
				renderLoginPage(
					err instanceof Error ? err.message : "重新发送验证码失败",
				);
			}
		});

	document
		.getElementById("register-start-form")
		?.addEventListener("submit", async (e) => {
			e.preventDefault();
			const username = (
				document.getElementById("reg-username") as HTMLInputElement
			).value.trim();
			const email = (
				document.getElementById("reg-email") as HTMLInputElement
			).value.trim();
			const password = (document.getElementById("reg-pw") as HTMLInputElement)
				.value;
			authPendingUsername = username;
			authEmailTarget = email;
			try {
				const res = await apiFetch<{ flow: string }>(
					"/api/auth/email/register/start",
					{
						method: "POST",
						body: JSON.stringify({ username, email, password }),
					},
				);
				authFlow = res.flow;
				authStep = "finish";
				renderLoginPage();
				startAuthCooldown();
				(
					document.getElementById("reg-code") as HTMLInputElement | null
				)?.focus();
			} catch (err) {
				renderLoginPage(err instanceof Error ? err.message : "发送验证码失败");
			}
		});

	document
		.getElementById("register-finish-form")
		?.addEventListener("submit", async (e) => {
			e.preventDefault();
			const code = (
				document.getElementById("reg-code") as HTMLInputElement
			).value.trim();
			let timezone = "Asia/Shanghai";
			try {
				timezone = Intl.DateTimeFormat().resolvedOptions().timeZone || timezone;
			} catch {
				// 忽略不支持时区探测的环境
			}
			try {
				await apiFetch("/api/auth/email/register/finish", {
					method: "POST",
					body: JSON.stringify({ flow: authFlow, code, timezone }),
				});
				const nextId = authPendingUsername;
				resetAuthFlowState("login");
				authPrefillIdentifier = nextId;
				renderLoginPage();
				toast("账号已创建，请登录");
			} catch (err) {
				renderLoginPage(err instanceof Error ? err.message : "完成注册失败");
			}
		});

	document
		.getElementById("reset-start-form")
		?.addEventListener("submit", async (e) => {
			e.preventDefault();
			const email = (
				document.getElementById("reset-email") as HTMLInputElement
			).value.trim();
			authEmailTarget = email;
			try {
				const res = await apiFetch<{ flow: string }>(
					"/api/auth/email/reset/start",
					{ method: "POST", body: JSON.stringify({ email }) },
				);
				authFlow = res.flow;
				authStep = "finish";
				renderLoginPage();
				startAuthCooldown();
				(
					document.getElementById("reset-code") as HTMLInputElement | null
				)?.focus();
			} catch (err) {
				renderLoginPage(err instanceof Error ? err.message : "发送验证码失败");
			}
		});

	document
		.getElementById("reset-finish-form")
		?.addEventListener("submit", async (e) => {
			e.preventDefault();
			const code = (
				document.getElementById("reset-code") as HTMLInputElement
			).value.trim();
			const password = (document.getElementById("reset-pw") as HTMLInputElement)
				.value;
			try {
				await apiFetch("/api/auth/email/reset/finish", {
					method: "POST",
					body: JSON.stringify({ flow: authFlow, code, password }),
				});
				const nextId = authEmailTarget;
				resetAuthFlowState("login");
				authPrefillIdentifier = nextId;
				renderLoginPage();
				toast("密码已重置，请登录");
			} catch (err) {
				renderLoginPage(err instanceof Error ? err.message : "重置密码失败");
			}
		});

	document
		.getElementById("login-form")
		?.addEventListener("submit", async (e) => {
			e.preventDefault();
			const identifier = (
				document.getElementById("login-id") as HTMLInputElement
			).value.trim();
			const password = (document.getElementById("login-pw") as HTMLInputElement)
				.value;
			authPrefillIdentifier = identifier;
			try {
				const res = await apiFetch<{ user: UserInfo }>("/api/auth/login", {
					method: "POST",
					body: JSON.stringify({ identifier, password }),
				});
				currentUser = res.user;
				authPrefillIdentifier = "";
				resetAuthFlowState("login");
				if (currentUser.mustChangePassword) {
					renderLoginPage();
					return;
				}
				const next = safeNextFromQuery();
				if (next) {
					window.location.href = next;
					return;
				}
				window.history.replaceState({}, "", "/");
				await loadAndRenderTab();
				void prefetchOtherTabs();
			} catch (err) {
				renderLoginPage(err instanceof Error ? err.message : "登录失败");
			}
		});

	document.getElementById("pw-form")?.addEventListener("submit", async (e) => {
		e.preventDefault();
		const currentPassword = (
			document.getElementById("pw-cur") as HTMLInputElement
		).value;
		const newPassword = (document.getElementById("pw-new") as HTMLInputElement)
			.value;
		const confirm = (document.getElementById("pw-confirm") as HTMLInputElement)
			.value;
		if (newPassword !== confirm) {
			renderLoginPage("两次输入的新密码不一致");
			return;
		}
		try {
			const res = await apiFetch<{ user: UserInfo }>("/api/auth/password", {
				method: "POST",
				body: JSON.stringify({ currentPassword, newPassword }),
			});
			currentUser = res.user;
			toast("已保存新密码");
			const next = safeNextFromQuery();
			if (next) {
				window.location.href = next;
				return;
			}
			window.history.replaceState({}, "", "/");
			await loadAndRenderTab();
			void prefetchOtherTabs();
		} catch (err) {
			renderLoginPage(err instanceof Error ? err.message : "修改密码失败");
		}
	});
}

function hasCacheForTab(tab: WebTab): boolean {
	if (tab === "overview") return overviewData !== null;
	if (tab === "trends") {
		const cached = trendsCache.get(trendsCacheKey(trendMetric, trendRange));
		if (cached) {
			trendsData = cached;
			return true;
		}
		return false;
	}
	if (tab === "devices") return devicesData !== null;
	if (tab === "agents") return agentsData !== null;
	return dataStats !== null;
}

function getTabCacheSnapshot(tab: WebTab): string {
	if (tab === "overview") return JSON.stringify(overviewData);
	if (tab === "trends") return JSON.stringify(trendsData);
	if (tab === "devices") return JSON.stringify(devicesData);
	if (tab === "agents") return JSON.stringify(agentsData);
	return JSON.stringify(dataStats);
}

async function fetchTabData(
	tab: WebTab,
	metric = trendMetric,
	range = trendRange,
): Promise<void> {
	if (tab === "overview") {
		const data = await apiFetch<OverviewPayload>("/api/dashboard/overview");
		overviewData = data;
		// 根据真实数据自动选择默认趋势指标，避免用户无 HRV 时进入趋势页一片空白
		if (!prefetchedTabs) {
			if (data.heart?.latestHrv) trendMetric = "hrv";
			else if (data.heart?.latestRestingHr) trendMetric = "resting_heart_rate";
			else if (data.heart?.latestHeartRate) trendMetric = "heart_rate";
			else trendMetric = "steps";
		}
	} else if (tab === "trends") {
		const data = await apiFetch<TrendsPayload>(
			`/api/dashboard/trends?metric=${encodeURIComponent(metric)}&range=${encodeURIComponent(range)}`,
		);
		trendsCache.set(trendsCacheKey(metric, range), data);
		if (metric === trendMetric && range === trendRange) {
			trendsData = data;
		}
	} else if (tab === "devices") {
		devicesData = await apiFetch<DevicesPayload>("/api/devices");
	} else if (tab === "agents") {
		agentsData = await apiFetch<AgentsPayload>("/api/agents");
	} else if (tab === "data") {
		dataStats = await apiFetch<DataStatsPayload>("/api/data/stats");
	}
}

async function prefetchOtherTabs(): Promise<void> {
	if (prefetchedTabs || !currentUser) return;
	prefetchedTabs = true;
	const metric = trendMetric;
	const range = trendRange;
	await Promise.allSettled([
		fetchTabData("trends", metric, range),
		fetchTabData("devices"),
		fetchTabData("agents"),
		fetchTabData("data"),
	]);
}

function ensureShell(): HTMLElement {
	if (!shellMounted) {
		const tabs: Array<[WebTab, string]> = [
			["overview", "概览"],
			["trends", "趋势与记录"],
			["devices", "设备与同步"],
			["agents", "AI 应用"],
			["data", "数据管理"],
		];
		appRoot.innerHTML = `
			<div class="web-shell">
				<header class="web-header">
					<div style="display:flex;align-items:center;gap:18px;flex-wrap:wrap">
						<div class="brand"><span class="brand-logo">${brandSvg}</span><span>健康透镜</span></div>
						<nav class="web-nav" aria-label="用户控制台导航">
							${tabs
								.map(
									([id, label]) =>
										`<button type="button" data-tab="${id}" class="${currentTab === id ? "active" : ""}">${label}</button>`,
								)
								.join("")}
						</nav>
					</div>
					<div style="display:flex;align-items:center;gap:12px;font-size:13px;color:var(--muted)">
						<span>${escapeHtml(currentUser?.username ?? "")}</span>
						${
							authOptions.emailAvailable || currentUser?.email
								? `<button class="link-btn" id="btn-account-email" type="button">${currentUser?.email ? "账号邮箱" : "绑定邮箱"}</button>`
								: ""
						}
						<button class="link-btn" id="btn-change-pw" type="button">修改密码</button>
						<button class="link-btn" id="btn-logout" type="button">退出登录</button>
					</div>
				</header>
				<main id="tab-body"></main>
			</div>
		`;
		for (const btn of appRoot.querySelectorAll<HTMLButtonElement>(
			"[data-tab]",
		)) {
			btn.addEventListener("click", () => {
				const next = btn.dataset.tab as WebTab;
				if (next === currentTab) return;
				currentTab = next;
				syncBannerNote = "";
				void loadAndRenderTab();
			});
		}
		document
			.getElementById("btn-account-email")
			?.addEventListener("click", openAccountEmailModal);
		document
			.getElementById("btn-change-pw")
			?.addEventListener("click", openChangePasswordModal);
		document
			.getElementById("btn-logout")
			?.addEventListener("click", async () => {
				await apiFetch("/api/auth/logout", { method: "POST" });
				currentUser = null;
				overviewData = null;
				trendsData = null;
				trendsCache.clear();
				devicesData = null;
				agentsData = null;
				dataStats = null;
				prefetchedTabs = false;
				resetAuthFlowState("login");
				renderLoginPage();
			});
		shellMounted = true;
	}

	const emailBtn = document.getElementById("btn-account-email");
	if (emailBtn && currentUser) {
		emailBtn.textContent = currentUser.email ? "账号邮箱" : "绑定邮箱";
	}

	for (const btn of appRoot.querySelectorAll<HTMLButtonElement>("[data-tab]")) {
		btn.classList.toggle("active", btn.dataset.tab === currentTab);
	}
	return document.getElementById("tab-body") as HTMLElement;
}

function openChangePasswordModal() {
	openModal(`
		<h3 style="margin:0 0 6px;font-size:17px">修改密码</h3>
		<p style="margin:0 0 14px;font-size:13px;color:var(--muted)">修改后其他设备的网页登录状态会自动退出。</p>
		<form id="modal-pw-form">
			<div style="margin-bottom:12px">
				<label class="label" for="m-pw-cur">当前密码</label>
				<input id="m-pw-cur" class="input" type="password" autocomplete="current-password" required />
			</div>
			<div style="margin-bottom:12px">
				<label class="label" for="m-pw-new">新密码</label>
				<input id="m-pw-new" class="input" type="password" placeholder="至少 10 位" autocomplete="new-password" minlength="10" maxlength="128" required />
			</div>
			<div style="margin-bottom:16px">
				<label class="label" for="m-pw-confirm">确认新密码</label>
				<input id="m-pw-confirm" class="input" type="password" autocomplete="new-password" minlength="10" maxlength="128" required />
			</div>
			<div class="modal-actions">
				<button class="btn" type="button" id="m-pw-cancel">取消</button>
				<button class="btn primary" type="submit">保存新密码</button>
			</div>
		</form>
	`);
	document.getElementById("m-pw-cancel")?.addEventListener("click", closeModal);
	document
		.getElementById("modal-pw-form")
		?.addEventListener("submit", async (e) => {
			e.preventDefault();
			const currentPassword = (
				document.getElementById("m-pw-cur") as HTMLInputElement
			).value;
			const newPassword = (
				document.getElementById("m-pw-new") as HTMLInputElement
			).value;
			const confirm = (
				document.getElementById("m-pw-confirm") as HTMLInputElement
			).value;
			if (newPassword !== confirm) {
				toast("两次输入的新密码不一致");
				return;
			}
			try {
				const res = await apiFetch<{ user: UserInfo }>("/api/auth/password", {
					method: "POST",
					body: JSON.stringify({ currentPassword, newPassword }),
				});
				currentUser = res.user;
				closeModal();
				toast("已修改密码");
			} catch (err) {
				toast(err instanceof Error ? err.message : "修改密码失败");
			}
		});
}

function openAccountEmailModal() {
	const existing = currentUser?.email;
	if (existing) {
		openModal(`
			<h3 style="margin:0 0 6px;font-size:17px">账号邮箱</h3>
			<p style="margin:0 0 14px;font-size:13px;color:var(--muted)">可用于登录账号和找回密码。</p>
			<div class="verified-email-box">
				<span class="email-target">${escapeHtml(existing)}</span>
				<span class="badge ok">已验证</span>
			</div>
			<div class="modal-actions">
				<button class="btn" type="button" id="close-email-modal">关闭窗口</button>
			</div>
		`);
		document
			.getElementById("close-email-modal")
			?.addEventListener("click", closeModal);
		return;
	}

	let bindFlow = "";
	let bindTarget = "";
	let bindCooldownUntil = 0;

	const clearBindTimer = () => {
		if (modalCooldownTimer) {
			window.clearInterval(modalCooldownTimer);
			modalCooldownTimer = undefined;
		}
		bindCooldownUntil = 0;
	};

	const startBindCooldown = () => {
		clearBindTimer();
		bindCooldownUntil = Date.now() + 60_000;
		const tick = () => {
			const btn = document.getElementById(
				"bind-email-resend",
			) as HTMLButtonElement | null;
			syncResendButtonState(btn, bindCooldownUntil, clearBindTimer);
		};
		tick();
		modalCooldownTimer = window.setInterval(tick, 1000);
	};

	const renderBindStart = (errorMsg = "") => {
		clearBindTimer();
		openModal(`
			<h3 style="margin:0 0 6px;font-size:17px">绑定邮箱</h3>
			<p style="margin:0 0 14px;font-size:13px;color:var(--muted)">绑定后可用于登录账号和找回密码。</p>
			${errorMsg ? `<div class="error-banner">${escapeHtml(errorMsg)}</div>` : ""}
			<form id="bind-start-form">
				<div style="margin-bottom:12px">
					<label class="label" for="bind-email">邮箱</label>
					<input id="bind-email" class="input" type="email" placeholder="name@example.com" autocomplete="email" maxlength="254" value="${escapeHtml(bindTarget)}" required />
				</div>
				<div style="margin-bottom:16px">
					<label class="label" for="bind-pw">当前密码</label>
					<input id="bind-pw" class="input" type="password" autocomplete="current-password" required />
				</div>
				<div class="modal-actions">
					<button class="btn" type="button" id="bind-cancel">取消</button>
					<button class="btn primary" type="submit">发送验证码</button>
				</div>
			</form>
		`);
		document
			.getElementById("bind-cancel")
			?.addEventListener("click", closeModal);
		document
			.getElementById("bind-start-form")
			?.addEventListener("submit", async (e) => {
				e.preventDefault();
				const email = (
					document.getElementById("bind-email") as HTMLInputElement
				).value.trim();
				const password = (
					document.getElementById("bind-pw") as HTMLInputElement
				).value;
				bindTarget = email;
				try {
					const res = await apiFetch<{ flow: string }>(
						"/api/auth/email/bind/start",
						{ method: "POST", body: JSON.stringify({ email, password }) },
					);
					bindFlow = res.flow;
					renderBindFinish();
					startBindCooldown();
				} catch (err) {
					renderBindStart(
						err instanceof Error ? err.message : "发送验证码失败",
					);
				}
			});
	};

	const renderBindFinish = (errorMsg = "") => {
		openModal(`
			<h3 style="margin:0 0 6px;font-size:17px">输入验证码</h3>
			<p style="margin:0 0 14px;font-size:13px;color:var(--muted)">验证码已发送至 <span class="email-target">${escapeHtml(bindTarget)}</span>，15 分钟内有效。</p>
			${errorMsg ? `<div class="error-banner">${escapeHtml(errorMsg)}</div>` : ""}
			<form id="bind-finish-form">
				<div style="margin-bottom:16px">
					<label class="label" for="bind-code">验证码</label>
					<input id="bind-code" class="input input-code" placeholder="输入邮件中的 8 位验证码" autocomplete="one-time-code" autocapitalize="characters" spellcheck="false" maxlength="12" required />
				</div>
				<div class="modal-actions" style="justify-content:space-between;align-items:center">
					<div style="display:flex;align-items:center;gap:10px;font-size:12.5px">
						<button class="link-btn" type="button" id="bind-back">返回修改</button>
						<span class="auth-sep" aria-hidden="true">·</span>
						<button class="link-btn" type="button" id="bind-email-resend">重新发送</button>
					</div>
					<button class="btn primary" type="submit">确认绑定</button>
				</div>
			</form>
		`);
		if (bindCooldownUntil > Date.now()) {
			const btn = document.getElementById(
				"bind-email-resend",
			) as HTMLButtonElement | null;
			syncResendButtonState(btn, bindCooldownUntil, clearBindTimer);
		}
		document
			.getElementById("bind-back")
			?.addEventListener("click", () => renderBindStart());
		document
			.getElementById("bind-email-resend")
			?.addEventListener("click", async () => {
				try {
					const res = await apiFetch<{ flow: string }>(
						"/api/auth/email/bind/resend",
						{ method: "POST", body: JSON.stringify({ flow: bindFlow }) },
					);
					bindFlow = res.flow;
					startBindCooldown();
					toast("验证码已重新发送");
				} catch (err) {
					renderBindFinish(err instanceof Error ? err.message : "重新发送失败");
				}
			});
		document
			.getElementById("bind-finish-form")
			?.addEventListener("submit", async (e) => {
				e.preventDefault();
				const code = (
					document.getElementById("bind-code") as HTMLInputElement
				).value.trim();
				try {
					const res = await apiFetch<{ user: UserInfo }>(
						"/api/auth/email/bind/finish",
						{ method: "POST", body: JSON.stringify({ flow: bindFlow, code }) },
					);
					currentUser = res.user;
					closeModal();
					ensureShell();
					toast("邮箱已绑定");
				} catch (err) {
					renderBindFinish(err instanceof Error ? err.message : "绑定邮箱失败");
				}
			});
	};

	renderBindStart();
}

function renderActiveTabBody(body: HTMLElement): void {
	disposeChartsIn(body);
	if (currentTab === "overview") renderOverviewTab(body);
	else if (currentTab === "trends") renderTrendsTab(body);
	else if (currentTab === "devices") renderDevicesTab(body);
	else if (currentTab === "agents") renderAgentsTab(body);
	else renderDataTab(body);
}

async function loadAndRenderTab(): Promise<void> {
	const targetTab = currentTab;
	const targetMetric = trendMetric;
	const targetRange = trendRange;
	const seq = ++navSeq;
	const body = ensureShell();

	// 命中缓存时 0ms 瞬时渲染，后台静默刷新；未命中时也立即切换高亮与占位，不再阻塞点击反馈
	const hadCache = hasCacheForTab(targetTab);
	const beforeSnapshot = hadCache ? getTabCacheSnapshot(targetTab) : "";
	if (hadCache) {
		renderActiveTabBody(body);
	} else {
		disposeChartsIn(body);
		body.innerHTML =
			'<div class="empty-box" style="margin-top:24px">正在加载…</div>';
	}

	try {
		await fetchTabData(targetTab, targetMetric, targetRange);
	} catch (err) {
		if (seq === navSeq) {
			toast(err instanceof Error ? err.message : "加载数据失败");
		}
		return;
	}

	if (
		seq !== navSeq ||
		currentTab !== targetTab ||
		(targetTab === "trends" &&
			(trendMetric !== targetMetric || trendRange !== targetRange))
	) {
		return;
	}
	const afterSnapshot = getTabCacheSnapshot(targetTab);
	if (!hadCache || afterSnapshot !== beforeSnapshot) {
		renderActiveTabBody(body);
	}
}

function renderOverviewTab(el: HTMLElement) {
	const d = overviewData;
	if (!d) {
		el.innerHTML = '<div class="empty-box">正在加载健康概览…</div>';
		return;
	}
	const freshness = d.freshness ?? {};
	const sleep = d.sleep;
	const heart = d.heart ?? {};
	const activity = d.activity ?? {};
	const bodyVitals = d.bodyAndVitals ?? {};
	const workouts = d.workouts ?? {
		weekCount: 0,
		weekMinutes: 0,
		recentItems: [],
	};
	const location = d.location?.hasLocation ? d.location : null;
	const locationCardHtml = (() => {
		if (!location?.current) return "";
		const cur = location.current;
		const areaParts = [cur.city, cur.district].filter(Boolean);
		const primaryPlace =
			areaParts.length > 0
				? areaParts.join(" · ")
				: cur.region || cur.country || "已上报位置";
		const subParts: string[] = [];
		const detailParts = [cur.street, cur.landmark].filter(Boolean);
		if (detailParts.length > 0) subParts.push(detailParts.join(" · "));
		if (location.freshness.recordedAt) {
			subParts.push(
				`更新于 ${formatDateTimeShort(location.freshness.recordedAt)}`,
			);
		}
		if (cur.horizontalAccuracyM != null) {
			subParts.push(`精度约 ${Math.round(cur.horizontalAccuracyM)} m`);
		}
		const nearbyPlaces = (cur.nearbyPlaces ?? []).slice(0, 5);
		const nearbyHtml =
			nearbyPlaces.length > 0
				? `<div style="display:flex;flex-wrap:wrap;gap:6px;margin-top:8px">${nearbyPlaces
						.map((p) => {
							const meta = p.category
								? `${p.category} ${p.distanceM}m`
								: `${p.distanceM}m`;
							return `<span class="sleep-nap-chip num">${escapeHtml(p.name)} · ${escapeHtml(meta)}</span>`;
						})
						.join("")}</div>`
				: "";
		const visits = (location.recentVisits ?? []).slice(0, 3);
		const visitsHtml =
			visits.length > 0
				? `<div class="nap-list num" style="margin-top:10px">${visits
						.map((v) => {
							const label =
								v.placeLabel ||
								[v.city, v.district].filter(Boolean).join(" ") ||
								"停留点";
							const detail = v.landmark || v.street || "";
							const span = v.isOngoing
								? `${formatClock(v.arrivalAt)} 起停留中`
								: `${formatClock(v.arrivalAt)} → ${formatClock(v.departureAt ?? v.arrivalAt)}`;
							return `<div class="nap-row">
								<span class="nap-label">${escapeHtml(label)}${detail ? ` · ${escapeHtml(detail)}` : ""}</span>
								<span style="color:var(--muted)">${span} · ${formatDurationMin(v.durationMin)}</span>
							</div>`;
						})
						.join("")}</div>`
				: "";
		const weatherBadgesHtml = (() => {
			const w = location.weather;
			if (!w) return "";
			const chips: string[] = [];
			const curW = w.current;
			if (curW.tempC != null) {
				chips.push(
					`${curW.weatherText ? `${curW.weatherText} ` : ""}${curW.tempC}°C${curW.feelsLikeC != null ? `（体感 ${curW.feelsLikeC}°C）` : ""}`,
				);
			}
			if (curW.humidityPct != null) chips.push(`湿度 ${curW.humidityPct}%`);
			if (w.airQuality?.usAqi != null) {
				chips.push(
					`AQI ${w.airQuality.usAqi}${w.airQuality.levelText ? ` · ${w.airQuality.levelText}` : ""}${w.airQuality.pm25 != null ? ` · PM2.5 ${w.airQuality.pm25}` : ""}`,
				);
			}
			if (w.next12h?.minTempC != null && w.next12h?.maxTempC != null) {
				const rainStr =
					w.next12h.maxPrecipitationProbPct != null &&
					w.next12h.maxPrecipitationProbPct >= 20
						? ` · 降水概率 ${w.next12h.maxPrecipitationProbPct}%`
						: "";
				chips.push(
					`未来 12h ${w.next12h.minTempC}–${w.next12h.maxTempC}°C${rainStr}`,
				);
			}
			if (chips.length === 0) return "";
			return `<div style="display:flex;flex-wrap:wrap;gap:6px;margin-top:8px">${chips.map((c) => `<span class="badge num">${escapeHtml(c)}</span>`).join("")}</div>`;
		})();
		return `
			<div class="card span-2">
				<div class="card-head">
					<span class="card-title">当前位置与环境</span>
					<div style="display:flex;align-items:center;gap:8px">
						<span class="badge ${location.freshness.isStale ? "warn" : "ok"}">${escapeHtml(location.freshness.ageText)}</span>
						<button class="btn small" id="btn-refresh-location">刷新位置</button>
					</div>
				</div>
				<div style="display:flex;align-items:center;gap:10px;flex-wrap:wrap">
					<div style="font-size:20px;font-weight:600">${escapeHtml(primaryPlace)}</div>
					${cur.placeLabel ? `<span class="badge ok">${escapeHtml(cur.placeLabel)}</span>` : ""}
				</div>
				${subParts.length ? `<div class="metric-delta num" style="margin-top:4px">${escapeHtml(subParts.join(" · "))}</div>` : ""}
				${weatherBadgesHtml}
				${nearbyHtml}
				${visitsHtml}
			</div>
		`;
	})();

	const scheduleAlarmsCardHtml = (() => {
		const sched = d.schedule;
		const alarms = d.alarms ?? [];
		if (!sched && alarms.length === 0) return "";
		const evRows = (sched?.upcomingEvents ?? [])
			.slice(0, 5)
			.map(
				(e) => `<div class="nap-row">
					<span class="nap-label">${escapeHtml(e.title)}${e.location ? ` · ${escapeHtml(e.location)}` : ""}</span>
					<span style="color:var(--muted)">${e.isAllDay ? "全天" : `${formatDateTimeShort(e.startAt)}`}</span>
				</div>`,
			)
			.join("");
		const remRows = (sched?.reminders ?? [])
			.slice(0, 5)
			.map(
				(r) => `<div class="nap-row">
					<span class="nap-label">待办 · ${escapeHtml(r.title)}</span>
					<span style="color:var(--muted)">${r.dueAt ? formatDateTimeShort(r.dueAt) : "无截止时间"}</span>
				</div>`,
			)
			.join("");
		const alarmRows = alarms
			.slice(0, 5)
			.map((a) => {
				const timeStr =
					a.kind === "fixed" && a.fixedAt
						? formatDateTimeShort(a.fixedAt)
						: a.kind === "relative" && a.hour != null && a.minute != null
							? `${String(a.hour).padStart(2, "0")}:${String(a.minute).padStart(2, "0")}`
							: a.durationSec
								? `倒计时 ${Math.round(a.durationSec / 60)} 分钟`
								: "定时闹钟";
				return `<div class="nap-row">
					<span class="nap-label">闹钟 · ${escapeHtml(a.title)}</span>
					<span style="display:flex;align-items:center;gap:8px">
						<span style="color:var(--muted)">${escapeHtml(timeStr)}</span>
						<button class="link-btn" style="color:var(--danger);font-size:12px" data-cancel-alarm="${escapeHtml(a.id)}">取消闹钟</button>
					</span>
				</div>`;
			})
			.join("");
		return `
			<div class="card span-2">
				<div class="card-head">
					<span class="card-title">日程、待办与系统闹钟</span>
					<div style="display:flex;gap:6px;flex-wrap:wrap">
						${sched ? `<span class="badge num">${sched.eventCount} 条日程 · ${sched.incompleteReminderCount} 项待办</span>` : ""}
						${alarms.length ? `<span class="badge ok num">${alarms.length} 个闹钟</span>` : ""}
					</div>
				</div>
				<div class="nap-list num">${alarmRows}${evRows}${remRows}</div>
			</div>
		`;
	})();

	const medSignalsCardHtml = (() => {
		const meds = d.medications;
		const sigs = d.signals ?? [];
		const moods = d.mood?.recentItems ?? [];
		const latestStress = d.stress?.latest ?? null;
		if (!meds && sigs.length === 0 && moods.length === 0 && !latestStress)
			return "";
		const stressHtml = latestStress
			? `<div style="margin-bottom:${moods.length || meds || sigs.length ? "10px" : "0"};display:flex;align-items:center;justify-content:space-between;gap:10px;flex-wrap:wrap">
					<div style="font-size:13px">压力指数 <strong class="num">${Math.round(latestStress.value)}</strong> 分${latestStress.date ? ` <span style="color:var(--muted);font-size:12px">（${escapeHtml(latestStress.date)}）</span>` : ""}</div>
					${renderOriginTag([latestStress.origin])}
				</div>`
			: "";
		const moodHtml =
			moods.length > 0
				? `<div style="margin-bottom:${meds || sigs.length ? "10px" : "0"}">
						<div style="font-size:12.5px;color:var(--muted);margin-bottom:6px">近期情绪记录</div>
						<div class="nap-list num">${moods
							.slice(0, 3)
							.map((m) => {
								const tags = [
									m.valenceClassification,
									...(m.labels ?? []).slice(0, 2),
									...(m.associations ?? []).slice(0, 2),
								].filter(Boolean);
								return `<div class="nap-row">
									<span class="nap-label">${escapeHtml(tags.join(" · ") || "情绪记录")}</span>
									<span style="color:var(--muted)">${formatDateTimeShort(m.startAt)}</span>
								</div>`;
							})
							.join("")}</div>
					</div>`
				: "";
		const medHtml = meds
			? `<div style="margin-bottom:${sigs.length ? "10px" : "0"}">
					<div style="font-size:12.5px;color:var(--muted);margin-bottom:6px">在用药物/补剂 ${meds.summary.activeCount} 种${meds.summary.adherencePct != null ? ` · 近 7 天依从率 ${meds.summary.adherencePct}%` : ""}</div>
					<div style="display:flex;flex-wrap:wrap;gap:6px">${meds.medications.map((m) => `<span class="badge">${escapeHtml(m.nickname || m.displayName)}</span>`).join("")}</div>
				</div>`
			: "";
		const sigHtml =
			sigs.length > 0
				? `<div class="nap-list num">${sigs
						.map(
							(s) => `<div class="nap-row">
								<span class="nap-label">${escapeHtml(s.title)}${s.valueText ? ` · ${escapeHtml(s.valueText)}` : ""}</span>
								<span style="color:var(--muted)">${formatDateTimeShort(s.recordedAt)}</span>
							</div>`,
						)
						.join("")}</div>`
				: "";
		return `
			<div class="card span-2">
				<div class="card-head">
					<span class="card-title">身心状态、用药与场景信号</span>
				</div>
				${stressHtml}
				${moodHtml}
				${medHtml}
				${sigHtml}
			</div>
		`;
	})();

	const connectedWearables = (freshness.wearableSources ?? []).filter(
		(w) => w.status === "connected",
	);
	const alertWearables = (freshness.wearableSources ?? []).filter(
		(w) => w.status !== "connected",
	);
	const wearableStripText =
		connectedWearables.length > 0
			? ` · 已接入 ${connectedWearables.map((w) => w.sourceName).join("、")}`
			: "";
	const stripText = syncBannerNote
		? syncBannerNote
		: freshness.hasDevice
			? `${freshness.primaryDeviceName}${wearableStripText} · 上次同步：${freshness.lastSyncText}`
			: "尚未配对 iPhone 设备，请前往「设备与同步」扫码添加。";

	const sdnnVar = heart.hrvVariants?.sdnn ?? null;
	const rmssdVar = heart.hrvVariants?.rmssd ?? null;
	const hasBothHrv = Boolean(sdnnVar && rmssdVar);
	const resolvedOvHrvKey: "sdnn" | "rmssd" | null =
		overviewHrvMethod === "sdnn" && sdnnVar
			? "sdnn"
			: overviewHrvMethod === "rmssd" && rmssdVar
				? "rmssd"
				: (heart.defaultHrvMethod ??
					(sdnnVar ? "sdnn" : rmssdVar ? "rmssd" : null));
	const activeHrvVar =
		resolvedOvHrvKey === "rmssd"
			? rmssdVar
			: resolvedOvHrvKey === "sdnn"
				? sdnnVar
				: null;
	const activeHrvReading = activeHrvVar?.latest ?? heart.latestHrv ?? null;
	const activeHrvBaseline =
		activeHrvVar?.baseline30d ?? heart.hrvBaseline30d ?? null;
	const activeHrvMethodLabel = activeHrvVar?.method ?? heart.hrvMethod ?? null;
	const hrvSeries = (activeHrvVar?.series7d ?? heart.hrvSeries7d ?? []).filter(
		(p): p is { date: string; value: number } => p.value !== null,
	);
	const rhrSeries = (heart.restingHrSeries7d ?? []).filter(
		(p): p is { date: string; value: number } => p.value !== null,
	);
	const hrSeries = (heart.heartRateSeries7d ?? []).filter(
		(p): p is { date: string; value: number } => p.value !== null,
	);

	// 优先展示当前激活口径的 HRV，无 HRV 时自动回退到近 7 天静息心率或平均心率趋势
	const heartChart =
		hrvSeries.length > 0
			? {
					points: hrvSeries,
					name: activeHrvMethodLabel ? `HRV (${activeHrvMethodLabel})` : "HRV",
					unit: "ms",
					color: "var(--recovery)",
					baseline: activeHrvBaseline,
					badge: activeHrvBaseline
						? `基线 ${activeHrvBaseline.low}–${activeHrvBaseline.high} ms`
						: "基线积累中",
				}
			: rhrSeries.length > 0
				? {
						points: rhrSeries,
						name: "静息心率",
						unit: "bpm",
						color: "var(--heart)",
						baseline: heart.restingHrBaseline30d ?? null,
						badge: heart.restingHrBaseline30d
							? `基线 ${heart.restingHrBaseline30d.low}–${heart.restingHrBaseline30d.high} bpm`
							: "近 7 天静息心率",
					}
				: {
						points: hrSeries,
						name: "平均心率",
						unit: "bpm",
						color: "var(--heart)",
						baseline: null,
						badge: hrSeries.length > 0 ? "近 7 天平均心率" : "基线积累中",
					};

	const steps7: Array<{ date: string; steps: number }> =
		activity.series7d ?? [];

	let sleepStageHtml = '<div class="empty-box">暂无睡眠记录</div>';
	if (sleep) {
		const total = Math.max(
			1,
			sleep.deepMin + sleep.remMin + sleep.coreMin + sleep.awakeMin,
		);
		const pct = (n: number) => Math.round((n / total) * 100);
		const deltaStr =
			sleep.deltaVs30dMin !== null
				? `较近 30 天均值 ${sleep.deltaVs30dMin >= 0 ? "+" : ""}${sleep.deltaVs30dMin} 分钟 · `
				: "";
		const naps = sleep.naps ?? [];
		const napsHtml =
			naps.length > 0
				? `<div class="nap-list num">${naps
						.map((nap) => {
							const hrStr =
								nap.avgHr != null && nap.minHr != null
									? `平均 ${Math.round(nap.avgHr)} / 最低 ${Math.round(nap.minHr)} bpm`
									: nap.avgHr != null
										? `平均 ${Math.round(nap.avgHr)} bpm`
										: "暂无心率";
							return `<div class="nap-row">
								<span class="nap-label"><i class="swatch" style="background:var(--sleep-nap)"></i>白天小睡 ${formatClock(nap.startAt)} → ${formatClock(nap.endAt)} · ${formatDurationMin(nap.asleepMin)}</span>
								<span style="color:var(--muted)">${hrStr}</span>
							</div>`;
						})
						.join("")}</div>`
				: "";
		sleepStageHtml = `
			<div class="metric-big num">${formatDurationMin(sleep.asleepMin)}</div>
			<div class="metric-delta good num">${deltaStr}${formatClock(sleep.startAt)} 入睡 → ${formatClock(sleep.endAt)} 醒来</div>
			<div class="sleep-bar">
				<div style="width:${pct(sleep.deepMin)}%;background:var(--sleep-deep)"></div>
				<div style="width:${pct(sleep.remMin)}%;background:var(--sleep-rem)"></div>
				<div style="width:${pct(sleep.coreMin)}%;background:var(--sleep-core)"></div>
				<div style="width:${pct(sleep.awakeMin)}%;background:var(--sleep-awake)"></div>
			</div>
			<div class="legend num">
				<span><i class="swatch" style="background:var(--sleep-deep)"></i>深睡 ${formatShortHmMin(sleep.deepMin)}</span>
				<span><i class="swatch" style="background:var(--sleep-rem)"></i>REM ${formatShortHmMin(sleep.remMin)}</span>
				<span><i class="swatch" style="background:var(--sleep-core)"></i>核心 ${formatShortHmMin(sleep.coreMin)}</span>
				<span><i class="swatch" style="background:var(--sleep-awake)"></i>清醒 ${formatShortHmMin(sleep.awakeMin)}</span>
			</div>
			<div class="stat-mini-grid num">
				<div class="stat-mini"><div class="k">夜间平均 / 最低心率</div><div class="v">${sleep.avgHr ?? "—"} / ${sleep.minHr ?? "—"} bpm</div></div>
				<div class="stat-mini"><div class="k">夜间 HRV${sleep.avgHrv != null && sleep.hrvMethod ? ` (${sleep.hrvMethod})` : ""} / 手腕温差</div><div class="v">${sleep.avgHrv ?? "—"} ms · ${sleep.wristTempDelta !== null && sleep.wristTempDelta !== undefined ? `${sleep.wristTempDelta >= 0 ? "+" : ""}${sleep.wristTempDelta}°C` : "—"}</div></div>
			</div>
			${
				sleep.respiratoryRate != null ||
				sleep.breathingDisturbances != null ||
				sleep.regularity?.bedtimeStdDevMin != null ||
				(!sleep.origin && Object.keys(sleep.supplementOrigins ?? {}).length > 0)
					? `<div class="metric-delta num" style="margin-top:8px">${[
							sleep.respiratoryRate != null
								? `夜间呼吸 ${sleep.respiratoryRate} 次/分`
								: null,
							sleep.breathingDisturbances != null
								? `呼吸紊乱 ${sleep.breathingDisturbances} 次/时`
								: null,
							sleep.regularity?.bedtimeStdDevMin != null
								? `近 14 天入睡波动 ±${sleep.regularity.bedtimeStdDevMin} 分钟`
								: null,
							sleep.regularity?.socialJetlagMin != null
								? `周末时差 ${sleep.regularity.socialJetlagMin >= 0 ? "+" : ""}${sleep.regularity.socialJetlagMin} 分钟`
								: null,
							!sleep.origin &&
							Object.keys(sleep.supplementOrigins ?? {}).length > 0
								? `补充指标来自 ${collectOriginNames(Object.values(sleep.supplementOrigins ?? {})).join("、")}`
								: null,
						]
							.filter(Boolean)
							.join(" · ")}</div>`
					: ""
			}
			${napsHtml}
		`;
	}

	const heartPrimaryHtml =
		activeHrvReading?.value !== undefined && activeHrvReading?.value !== null
			? `${Math.round(activeHrvReading.value)} <span style="font-size:14px;font-weight:500;color:var(--muted)">ms HRV${activeHrvMethodLabel ? ` (${activeHrvMethodLabel})` : ""}</span>`
			: heart.latestRestingHr?.value !== undefined &&
					heart.latestRestingHr?.value !== null
				? `${Math.round(heart.latestRestingHr.value)} <span style="font-size:14px;font-weight:500;color:var(--muted)">bpm 静息心率</span>`
				: `${heart.latestHeartRate?.value ? Math.round(heart.latestHeartRate.value) : "—"} <span style="font-size:14px;font-weight:500;color:var(--muted)">bpm 心率</span>`;

	const heartSecondaryParts: string[] = [];
	if (activeHrvReading?.value != null) {
		heartSecondaryParts.push(
			`静息心率 ${heart.latestRestingHr?.value ? Math.round(heart.latestRestingHr.value) : "—"} bpm`,
		);
	} else if (heart.latestHeartRate?.value != null) {
		heartSecondaryParts.push(
			`日均心率 ${Math.round(heart.latestHeartRate.value)} bpm`,
		);
	}
	if (heart.latestSpo2?.value != null) {
		heartSecondaryParts.push(`血氧 ${Math.round(heart.latestSpo2.value)}%`);
	}

	const wearableAlertBadges = alertWearables
		.map(renderDeviceWearableTag)
		.join("");
	const sleepOriginTag = sleep ? renderOriginTag([sleep.origin]) : "";
	const heartOriginTag = renderOriginTag([
		activeHrvReading?.origin,
		heart.latestRestingHr?.origin,
		heart.latestHeartRate?.origin,
		heart.latestSpo2?.origin,
	]);
	const activityOriginTag = renderOriginTag([activity.origin]);
	const bodyVitalsOriginTag = renderOriginTag([
		bodyVitals.weightKg?.origin,
		bodyVitals.bodyFatPct?.origin,
		bodyVitals.bmi?.origin,
		bodyVitals.bloodPressure?.origin,
		bodyVitals.vo2Max?.origin,
	]);
	const recentWorkoutsUniformOrigin = uniformListOrigin(
		(workouts.recentItems ?? []).map((w) => w.origin),
	);

	el.innerHTML = `
		<div class="sync-strip">
			<div style="display:flex;align-items:center;gap:10px;font-size:13px;flex-wrap:wrap">
				<span class="dot ${freshness.hasDevice ? "on" : ""}"></span>
				<span>${escapeHtml(stripText)}</span>
				${wearableAlertBadges}
			</div>
			<div style="display:flex;gap:8px;flex-wrap:wrap">
				${
					freshness.hasDevice
						? `<button class="btn small" id="btn-sync-now">请求手机同步</button>`
						: `<button class="btn small primary" id="btn-go-devices">添加设备</button>`
				}
			</div>
		</div>

		<div class="grid-2">
			<div class="card">
				<div class="card-head">
					<span class="card-title">昨晚睡眠与恢复</span>
					<div style="display:flex;align-items:center;gap:6px;flex-wrap:wrap">
						${sleepOriginTag}
						${sleep ? `<span class="badge ok">效率 ${sleep.efficiency}%</span>` : '<span class="badge">等待同步</span>'}
					</div>
				</div>
				${sleepStageHtml}
			</div>

			<div class="card">
				<div class="card-head">
					<span class="card-title">心脏与自主神经</span>
					<div style="display:flex;align-items:center;gap:6px;flex-wrap:wrap">
						${
							hasBothHrv
								? `<div class="seg mini"><button type="button" class="${resolvedOvHrvKey === "sdnn" ? "active" : ""}" data-ov-hrv="sdnn">SDNN</button><button type="button" class="${resolvedOvHrvKey === "rmssd" ? "active" : ""}" data-ov-hrv="rmssd">RMSSD</button></div>`
								: ""
						}
						${heartOriginTag}
						<span class="badge">${escapeHtml(heartChart.badge)}</span>
					</div>
				</div>
				<div style="display:flex;align-items:baseline;gap:14px;flex-wrap:wrap">
					<div class="metric-big num">${heartPrimaryHtml}</div>
					${heartSecondaryParts.length ? `<div class="metric-delta good num">${escapeHtml(heartSecondaryParts.join(" · "))}</div>` : ""}
				</div>
				<div style="margin-top:8px">
					${heartChart.points.length ? '<div id="chart-overview-heart" class="chart-box" style="height:152px"></div>' : '<div class="empty-box" style="padding:28px 12px">暂无趋势数据</div>'}
				</div>
			</div>

			<div class="card">
				<div class="card-head">
					<span class="card-title">今日活动</span>
					<div style="display:flex;align-items:center;gap:6px;flex-wrap:wrap">
						${activityOriginTag}
						<span class="badge num">步行 ${activity.distanceMeters ? (activity.distanceMeters / 1000).toFixed(1) : "0.0"} 公里</span>
					</div>
				</div>
				<div class="metric-big num">${Number(activity.steps ?? 0).toLocaleString()} <span style="font-size:14px;font-weight:500;color:var(--muted)">步</span></div>
				<div class="metric-delta num">活动消耗 ${activity.activeEnergyKcal ? Math.round(activity.activeEnergyKcal) : 0} 千卡 · 锻炼 ${activity.exerciseMinutes ? Math.round(activity.exerciseMinutes) : 0} 分钟 · 站立 ${activity.standMinutes ? Math.round(activity.standMinutes) : 0} 分钟</div>
				${
					activity.liveMotion
						? `<div class="metric-delta num" style="margin-top:4px">${escapeHtml(
								formatLiveMotionLabel(activity.liveMotion),
							)}</div>`
						: ""
				}
				<div style="margin-top:10px">
					${steps7.length ? '<div id="chart-overview-steps" class="chart-box" style="height:112px"></div>' : '<div class="empty-box" style="padding:22px 12px">暂无步数记录</div>'}
				</div>
			</div>

			<div class="card">
				<div class="card-head">
					<span class="card-title">身体测量与关键体征</span>
					<div style="display:flex;align-items:center;gap:6px;flex-wrap:wrap">
						${bodyVitalsOriginTag}
						<button class="link-btn" style="font-size:12px" id="btn-view-trends">查看趋势 ▸</button>
					</div>
				</div>
				<div class="stat-mini-grid num" style="margin-top:4px">
					<div class="stat-mini">
						<div class="k">体重</div>
						<div class="v">${bodyVitals.weightKg?.value ?? "—"} kg</div>
						<div style="font-size:11px;color:var(--muted)">${bodyVitals.weightDelta30dKg !== null && bodyVitals.weightDelta30dKg !== undefined ? `30 天 ${bodyVitals.weightDelta30dKg >= 0 ? "+" : ""}${bodyVitals.weightDelta30dKg} kg` : "暂无变化"}</div>
					</div>
					<div class="stat-mini">
						<div class="k">体脂率</div>
						<div class="v">${bodyVitals.bodyFatPct?.value ?? "—"}%</div>
						<div style="font-size:11px;color:var(--muted)">BMI ${bodyVitals.bmi?.value ?? "—"}</div>
					</div>
					<div class="stat-mini">
						<div class="k">最近血压</div>
						<div class="v">${bodyVitals.bloodPressure ? `${Math.round(bodyVitals.bloodPressure.systolic)} / ${Math.round(bodyVitals.bloodPressure.diastolic)}` : "—"}</div>
						<div style="font-size:11px;color:var(--muted)">${bodyVitals.bloodPressure ? `mmHg · ${bodyVitals.bloodPressure.date}` : "暂无记录"}</div>
					</div>
					<div class="stat-mini">
						<div class="k">最大摄氧量</div>
						<div class="v">${bodyVitals.vo2Max?.value ?? "—"}</div>
						<div style="font-size:11px;color:var(--muted)">mL/kg/min</div>
					</div>
				</div>
			</div>

			<div class="card span-2">
				<div class="card-head">
					<span class="card-title">近期运动记录</span>
					<div style="display:flex;align-items:center;gap:8px;flex-wrap:wrap">
						${renderOriginTag([recentWorkoutsUniformOrigin])}
						<span style="font-size:12px;color:var(--muted)">近 7 天累计 ${workouts.weekCount} 次 · ${workouts.weekMinutes} 分钟</span>
					</div>
				</div>
				${renderWorkoutsTable(workouts.recentItems ?? [], false, Boolean(recentWorkoutsUniformOrigin))}
			</div>
			${locationCardHtml}
			${scheduleAlarmsCardHtml}
			${medSignalsCardHtml}
		</div>
	`;

	const heartEl = document.getElementById("chart-overview-heart");
	if (heartEl && heartChart.points.length > 0) {
		mountTrendLineChart(heartEl, {
			dates: heartChart.points.map((p) => p.date),
			labels: heartChart.points.map((p) => p.date.slice(5)),
			values: heartChart.points.map((p) => p.value),
			unit: heartChart.unit,
			seriesName: heartChart.name,
			color: heartChart.color,
			baseLow: heartChart.baseline?.low ?? null,
			baseHigh: heartChart.baseline?.high ?? null,
			compact: true,
		});
	}

	const stepsEl = document.getElementById("chart-overview-steps");
	if (stepsEl && steps7.length > 0) {
		mountStepsBarChart(stepsEl, steps7);
	}

	document
		.getElementById("btn-sync-now")
		?.addEventListener("click", async () => {
			await triggerWebSync();
		});
	document
		.getElementById("btn-refresh-location")
		?.addEventListener("click", async () => {
			await triggerWebSync(undefined, ["location"]);
		});
	document.getElementById("btn-go-devices")?.addEventListener("click", () => {
		currentTab = "devices";
		void loadAndRenderTab();
	});
	document.getElementById("btn-view-trends")?.addEventListener("click", () => {
		currentTab = "trends";
		void loadAndRenderTab();
	});
	for (const btn of el.querySelectorAll<HTMLButtonElement>(
		"[data-cancel-alarm]",
	)) {
		btn.addEventListener("click", async () => {
			const alarmId = btn.dataset.cancelAlarm ?? "";
			if (!alarmId) return;
			try {
				await apiFetch("/api/context/commands", {
					method: "POST",
					body: JSON.stringify({
						category: "alarms",
						kind: "alarm_cancel",
						payload: { alarmId },
					}),
				});
				toast("已下发取消闹钟指令");
				await loadAndRenderTab();
			} catch (err) {
				toast(err instanceof Error ? err.message : "取消闹钟失败");
			}
		});
	}
	for (const btn of el.querySelectorAll<HTMLButtonElement>("[data-ov-hrv]")) {
		btn.addEventListener("click", () => {
			const next = btn.dataset.ovHrv === "rmssd" ? "rmssd" : "sdnn";
			if (overviewHrvMethod === next) return;
			overviewHrvMethod = next;
			disposeChartsIn(el);
			renderOverviewTab(el);
		});
	}
	bindWorkoutRows(el, workouts.recentItems ?? []);
}

function formatLiveMotionLabel(m: {
	currentActivity: string;
	stationaryMinutes?: number | null;
	todaySteps?: number | null;
}): string {
	const actMap: Record<string, string> = {
		stationary: "静止中",
		walking: "步行中",
		running: "跑步中",
		cycling: "骑行中",
		automotive: "乘车/驾车中",
		unknown: "状态更新",
	};
	const parts: string[] = [actMap[m.currentActivity] ?? m.currentActivity];
	if (
		m.currentActivity === "stationary" &&
		m.stationaryMinutes != null &&
		m.stationaryMinutes >= 10
	) {
		parts.push(`已连续静止 ${m.stationaryMinutes} 分钟`);
	}
	if (m.todaySteps != null) {
		parts.push(`实时步数 ${m.todaySteps.toLocaleString()} 步`);
	}
	return parts.join(" · ");
}

function renderWorkoutsTable(
	items: WorkoutItem[],
	compact = false,
	suppressRowOrigins = false,
) {
	if (items.length === 0) {
		return '<div class="empty-box" style="padding:24px">暂无运动记录</div>';
	}
	return `
		<table class="clean">
			<thead><tr>
				<th>时间</th><th>类型</th><th>时长</th>
				${compact ? "" : "<th>距离</th><th>活动消耗</th>"}
				<th>平均心率</th>
			</tr></thead>
			<tbody class="num">
				${items
					.map(
						(w) => `
					<tr class="clickable" data-workout-id="${escapeHtml(w.id)}">
						<td>${formatDateTimeShort(w.startAt)}</td>
						<td style="font-weight:500"><span style="display:inline-flex;align-items:center;gap:5px;flex-wrap:wrap"><span>${escapeHtml(w.activityLabel)}</span>${suppressRowOrigins ? "" : renderInlineOrigin(w.origin)}</span></td>
						<td>${w.durationMin} 分钟</td>
						${compact ? "" : `<td>${w.totalDistanceM ? `${(w.totalDistanceM / 1000).toFixed(2)} 公里` : "—"}</td><td>${w.activeEnergyKcal ? `${w.activeEnergyKcal} 千卡` : "—"}</td>`}
						<td>${w.avgHr ? `${w.avgHr} bpm` : "—"}</td>
					</tr>`,
					)
					.join("")}
			</tbody>
		</table>
	`;
}

function bindWorkoutRows(container: HTMLElement, items: WorkoutItem[]) {
	const map = new Map(items.map((w) => [w.id, w]));
	for (const row of container.querySelectorAll<HTMLTableRowElement>(
		"[data-workout-id]",
	)) {
		row.addEventListener("click", () => {
			const w = map.get(row.dataset.workoutId ?? "");
			if (!w) return;
			const zones: number[] = Array.isArray(w.hrZones)
				? w.hrZones
				: [0, 0, 0, 0, 0];
			openModal(`
				<div style="display:flex;justify-content:space-between;align-items:flex-start;gap:10px">
					<div>
						<div style="display:flex;align-items:center;gap:8px;flex-wrap:wrap">
							<h3 style="margin:0;font-size:18px">${escapeHtml(w.activityLabel)}</h3>
							${renderOriginTag([w.origin])}
						</div>
						<div style="font-size:12.5px;color:var(--muted);margin-top:2px">${formatDateTimeShort(w.startAt)}</div>
					</div>
					<span class="badge">${w.durationMin} 分钟</span>
				</div>
				<div class="grid-3 num" style="margin-top:14px">
					<div class="stat-mini"><div class="k">活动消耗</div><div class="v">${w.activeEnergyKcal ?? "—"} 千卡</div></div>
					<div class="stat-mini"><div class="k">平均 / 最高心率</div><div class="v">${w.avgHr ?? "—"} / ${w.maxHr ?? "—"}</div></div>
					<div class="stat-mini"><div class="k">距离 / 配速</div><div class="v" style="font-size:14px">${w.totalDistanceM ? `${(w.totalDistanceM / 1000).toFixed(2)} km` : "—"} · ${formatPace(w.avgPaceSecPerKm ?? null)}</div></div>
				</div>
				${
					w.effortScore != null ||
					w.elevationAscendedM != null ||
					w.weatherTempC != null ||
					w.avgPowerW != null ||
					w.avgStrideLengthM != null ||
					w.avgCadenceSpm != null ||
					w.isIndoor !== undefined
						? `<div style="display:flex;flex-wrap:wrap;gap:6px;margin-top:10px" class="num">
								${w.effortScore != null ? `<span class="badge ok">吃力程度 ${w.effortScore} / 10</span>` : ""}
								${w.isIndoor !== undefined ? `<span class="badge">${w.isIndoor ? "室内" : "户外"}</span>` : ""}
								${w.avgPowerW != null ? `<span class="badge">平均功率 ${Math.round(w.avgPowerW)} W</span>` : ""}
								${w.avgCadenceSpm != null ? `<span class="badge">步频 ${Math.round(w.avgCadenceSpm)} 步/分</span>` : ""}
								${w.avgStrideLengthM != null ? `<span class="badge">步幅 ${w.avgStrideLengthM} m</span>` : ""}
								${w.elevationAscendedM != null ? `<span class="badge">爬升 ${Math.round(w.elevationAscendedM)} m</span>` : ""}
								${w.weatherTempC != null ? `<span class="badge">气温 ${w.weatherTempC}°C${w.weatherHumidityPct != null ? ` · 湿度 ${w.weatherHumidityPct}%` : ""}</span>` : ""}
							</div>`
						: ""
				}
				<div style="margin-top:16px">
					<div class="label">心率区间分布</div>
					<div id="chart-modal-hrzones" class="chart-box" style="height:142px;margin-top:6px"></div>
				</div>
				<div id="workout-detail-extra" style="margin-top:12px"></div>
				<div class="modal-actions"><button class="btn primary" id="close-workout-modal">关闭详情</button></div>
			`);
			const zoneEl = document.getElementById("chart-modal-hrzones");
			if (zoneEl) mountHrZonesChart(zoneEl, zones);
			if (w.hasDetail) {
				void apiFetch<WorkoutDetailResponse>(
					`/api/dashboard/workouts/${encodeURIComponent(w.id)}`,
				)
					.then((res) => {
						const extra = document.getElementById("workout-detail-extra");
						if (!extra || !res.detail) return;
						const splits = res.detail.splits ?? [];
						const hrSeries = res.detail.heartRateSeries ?? [];
						const routeCount = res.detail.routePoints?.length ?? 0;
						const parts: string[] = [];
						if (routeCount > 0) {
							parts.push(
								`<div style="font-size:12px;color:var(--muted);margin-bottom:8px">已记录户外路线轨迹（${routeCount} 个路线点）</div>`,
							);
						}
						if (hrSeries.length > 1) {
							parts.push(`
								<div style="margin-bottom:10px">
									<div class="label" style="margin-bottom:6px">运动心率曲线</div>
									<div id="chart-modal-hrseries" class="chart-box" style="height:132px"></div>
								</div>
							`);
						}
						if (splits.length > 0) {
							parts.push(`
								<div class="label" style="margin-bottom:6px">分段配速</div>
								<table class="clean">
									<thead><tr><th>分段</th><th>距离</th><th>配速</th><th>均心率</th></tr></thead>
									<tbody class="num">${splits
										.slice(0, 12)
										.map(
											(s) =>
												`<tr><td>#${s.index}</td><td>${(s.distanceM / 1000).toFixed(2)} km</td><td>${formatPace(s.paceSecPerKm ?? null)}</td><td>${s.avgHr ? `${Math.round(s.avgHr)} bpm` : "—"}</td></tr>`,
										)
										.join("")}</tbody>
								</table>
							`);
						}
						extra.innerHTML = parts.join("");
						const hrEl = document.getElementById("chart-modal-hrseries");
						if (hrEl && hrSeries.length > 1) {
							const labels = hrSeries.map(
								(pt) => `${Math.round(pt.tSec / 60)}m`,
							);
							mountTrendLineChart(hrEl, {
								dates: labels,
								labels,
								values: hrSeries.map((pt) => Math.round(pt.bpm)),
								unit: "bpm",
								seriesName: "运动心率",
								color: "var(--danger)",
								baseLow: null,
								baseHigh: null,
								compact: true,
							});
						}
					})
					.catch(() => {});
			}
			document
				.getElementById("close-workout-modal")
				?.addEventListener("click", closeModal);
		});
	}
}

function renderTrendsTab(el: HTMLElement) {
	const d = trendsData;
	const meta =
		TREND_METRICS.find((m) => m.key === trendMetric) ?? TREND_METRICS[0];
	const isHrvTab = trendMetric === "hrv";
	const trSdnn = isHrvTab ? (d?.hrvVariants?.sdnn ?? null) : null;
	const trRmssd = isHrvTab ? (d?.hrvVariants?.rmssd ?? null) : null;
	const hasBothTrendHrv = Boolean(trSdnn && trRmssd);
	const resolvedTrHrvKey: "sdnn" | "rmssd" | null = !isHrvTab
		? null
		: trendsHrvMethod === "sdnn" && trSdnn
			? "sdnn"
			: trendsHrvMethod === "rmssd" && trRmssd
				? "rmssd"
				: d?.metric === "hrv_rmssd" && trRmssd
					? "rmssd"
					: trSdnn
						? "sdnn"
						: trRmssd
							? "rmssd"
							: null;
	const series = isHrvTab
		? resolvedTrHrvKey === "rmssd"
			? trRmssd
			: resolvedTrHrvKey === "sdnn"
				? trSdnn
				: (d?.series ?? null)
		: (d?.series ?? null);
	const chartTitle =
		isHrvTab && resolvedTrHrvKey
			? `心率变异性 HRV (${resolvedTrHrvKey === "rmssd" ? "RMSSD" : "SDNN"})`
			: meta.name;

	const validPoints = (series?.points ?? []).filter(
		(p): p is { date: string; value: number } => p.value !== null,
	);
	const dates = validPoints.map((p) => p.date);
	const vals = validPoints.map((p) => p.value);
	const labels = validPoints.map((p) =>
		trendRange === "1y" || trendRange === "all"
			? p.date.slice(0, 7)
			: p.date.slice(5),
	);
	const stats = series?.stats ?? {};
	const baseline = series?.baseline30d;
	const unit = series?.unit ?? "";
	const unitHtml = escapeHtml(unit);
	const nights: SleepNightItem[] = d?.recentSleepNights ?? [];
	const workouts: WorkoutItem[] = d?.workouts ?? [];
	const uniformSleepOrigin = uniformListOrigin(nights.map((n) => n.origin));
	const uniformWorkoutOrigin = uniformListOrigin(workouts.map((w) => w.origin));

	el.innerHTML = `
		<div style="display:flex;align-items:center;justify-content:space-between;gap:12px;flex-wrap:wrap;margin-top:18px">
			<div style="display:flex;gap:6px;flex-wrap:wrap">
				${TREND_METRICS.map(
					(m) =>
						`<button type="button" class="pill ${trendMetric === m.key ? "active" : ""}" data-metric="${m.key}">${m.name}</button>`,
				).join("")}
			</div>
			<div class="seg">
				${[
					["7d", "7 天"],
					["30d", "30 天"],
					["90d", "90 天"],
					["1y", "1 年"],
					["all", "全部"],
				]
					.map(
						([k, lb]) =>
							`<button type="button" class="${trendRange === k ? "active" : ""}" data-range="${k}">${lb}</button>`,
					)
					.join("")}
			</div>
		</div>

		<div class="card" style="margin-top:14px">
			<div class="card-head">
				<div class="card-title">${escapeHtml(chartTitle)}</div>
				<div style="display:flex;align-items:center;gap:6px;flex-wrap:wrap">
					${
						hasBothTrendHrv
							? `<div class="seg mini"><button type="button" class="${resolvedTrHrvKey === "sdnn" ? "active" : ""}" data-tr-hrv="sdnn">SDNN</button><button type="button" class="${resolvedTrHrvKey === "rmssd" ? "active" : ""}" data-tr-hrv="rmssd">RMSSD</button></div>`
							: ""
					}
					${renderOriginTag(series?.origins)}
					<span class="badge">阴影区为个人近 30 天基线范围</span>
				</div>
			</div>
			${vals.length ? '<div id="chart-trends-main" class="chart-box" style="height:240px"></div>' : '<div class="empty-box" style="padding:36px 12px">当前区间暂无趋势数据</div>'}
			<div class="grid-4 num">
				<div class="stat-mini"><div class="k">区间均值</div><div class="v">${stats.mean ?? "—"} ${unitHtml}</div></div>
				<div class="stat-mini"><div class="k">最低 – 最高</div><div class="v">${stats.min ?? "—"} – ${stats.max ?? "—"}</div></div>
				<div class="stat-mini"><div class="k">较上一周期</div><div class="v">${series?.deltaPct !== null && series?.deltaPct !== undefined ? `${series.deltaPct >= 0 ? "+" : ""}${series.deltaPct}%` : "—"}</div></div>
				<div class="stat-mini"><div class="k">个人基线</div><div class="v">${baseline ? `${baseline.low}–${baseline.high} ${unitHtml}` : "积累中"}</div></div>
			</div>
		</div>

		<div class="grid-2">
			<div class="card">
				<div class="card-head">
					<div style="display:flex;align-items:center;gap:8px;flex-wrap:wrap">
						<span class="card-title">近 7 晚睡眠与小睡</span>
						${renderOriginTag([uniformSleepOrigin])}
					</div>
					<div class="legend" style="margin:0;gap:10px">
						<span><i class="swatch" style="background:var(--sleep-deep)"></i>深睡</span>
						<span><i class="swatch" style="background:var(--sleep-rem)"></i>REM</span>
						<span><i class="swatch" style="background:var(--sleep-core)"></i>核心</span>
						<span><i class="swatch" style="background:var(--sleep-awake)"></i>清醒</span>
						<span><i class="swatch" style="background:var(--sleep-nap)"></i>小睡</span>
					</div>
				</div>
				${
					nights.length
						? `<div id="chart-trends-sleep" class="chart-box" style="height:204px"></div>
							<div class="sleep-night-list num">
								${nights
									.map((n) => {
										const win =
											n.startAt && n.endAt
												? `${formatClock(n.startAt)}→${formatClock(n.endAt)}`
												: "";
										const mainHr =
											n.avgHr != null ? ` · 均 ${Math.round(n.avgHr)} bpm` : "";
										const napChips = (n.naps ?? [])
											.map((nap) => {
												const napHr =
													nap.avgHr != null
														? ` · 均 ${Math.round(nap.avgHr)} bpm`
														: "";
												return `<span class="sleep-nap-chip"><i class="swatch" style="background:var(--sleep-nap)"></i>小睡 ${formatClock(nap.startAt)}→${formatClock(nap.endAt)} · ${nap.asleepMin}m${napHr}</span>`;
											})
											.join("");
										const rowOriginInline = uniformSleepOrigin
											? ""
											: renderInlineOrigin(n.origin);
										return `<div class="sleep-night-row">
											<div style="display:flex;align-items:center;gap:8px;flex-wrap:wrap">
												<span style="font-weight:600;min-width:42px">${escapeHtml(n.date.slice(5))}</span>
												<span style="color:var(--muted)">主睡 ${win} · <strong style="color:var(--text)">${formatShortHmMin(n.asleepMin)}</strong>${mainHr}</span>
												${rowOriginInline}
											</div>
											${napChips ? `<div style="display:flex;gap:6px;flex-wrap:wrap">${napChips}</div>` : ""}
										</div>`;
									})
									.join("")}
							</div>`
						: '<div class="empty-box" style="padding:24px">暂无睡眠记录</div>'
				}
			</div>

			<div class="card">
				<div class="card-head">
					<div style="display:flex;align-items:center;gap:8px;flex-wrap:wrap">
						<span class="card-title">运动详情</span>
						${renderOriginTag([uniformWorkoutOrigin])}
					</div>
					<span style="font-size:12px;color:var(--muted)">点击任意一行查看心率区间</span>
				</div>
				${renderWorkoutsTable(workouts, true, Boolean(uniformWorkoutOrigin))}
			</div>
		</div>
	`;

	const mainChartEl = document.getElementById("chart-trends-main");
	if (mainChartEl && vals.length > 0) {
		mountTrendLineChart(mainChartEl, {
			dates,
			labels,
			values: vals,
			unit,
			seriesName: chartTitle,
			color: meta.color,
			baseLow: baseline?.low ?? null,
			baseHigh: baseline?.high ?? null,
		});
	}

	const sleepChartEl = document.getElementById("chart-trends-sleep");
	if (sleepChartEl && nights.length > 0) {
		mountSleepStagesChart(sleepChartEl, nights);
	}

	for (const btn of el.querySelectorAll<HTMLButtonElement>("[data-tr-hrv]")) {
		btn.addEventListener("click", () => {
			const next = btn.dataset.trHrv === "rmssd" ? "rmssd" : "sdnn";
			if (trendsHrvMethod === next) return;
			trendsHrvMethod = next;
			disposeChartsIn(el);
			renderTrendsTab(el);
		});
	}

	for (const btn of el.querySelectorAll<HTMLButtonElement>("[data-metric]")) {
		btn.addEventListener("click", () => {
			const nextMetric = btn.dataset.metric ?? "resting_heart_rate";
			if (nextMetric === trendMetric) return;
			trendMetric = nextMetric;
			for (const b of el.querySelectorAll<HTMLButtonElement>("[data-metric]")) {
				b.classList.toggle("active", b.dataset.metric === trendMetric);
			}
			void loadAndRenderTab();
		});
	}
	for (const btn of el.querySelectorAll<HTMLButtonElement>("[data-range]")) {
		btn.addEventListener("click", () => {
			const nextRange = btn.dataset.range ?? "30d";
			if (nextRange === trendRange) return;
			trendRange = nextRange;
			for (const b of el.querySelectorAll<HTMLButtonElement>("[data-range]")) {
				b.classList.toggle("active", b.dataset.range === trendRange);
			}
			void loadAndRenderTab();
		});
	}
	bindWorkoutRows(el, workouts);
}

function renderDevicesTab(el: HTMLElement) {
	const d = devicesData ?? {
		devices: [],
		recentSyncRequests: [],
		notificationSettings: {
			timezone: "Asia/Shanghai",
			dndEnabled: true,
			dndStart: "23:00",
			dndEnd: "08:00",
			notifyCooldownMin: 60,
		},
	};
	const devices: DeviceItem[] = d.devices ?? [];
	const reqs: SyncRequestItem[] = d.recentSyncRequests ?? [];
	const ns = d.notificationSettings;

	el.innerHTML = `
		<div style="display:flex;justify-content:space-between;align-items:flex-end;margin:20px 0 12px;gap:12px;flex-wrap:wrap">
			<div>
				<h2 style="margin:0;font-size:16px">已配对设备</h2>
				<div style="font-size:13px;color:var(--muted)">每台设备使用独立凭证，移除后立即停止上传。</div>
			</div>
			<button class="btn primary" id="btn-add-device">添加设备</button>
		</div>

		<div class="list-card">
			${
				devices.length
					? devices
							.map(
								(dev) => `
				<div class="list-row" style="flex-wrap:wrap">
					<div style="display:flex;align-items:center;gap:12px">
						<span class="dot on"></span>
						<div>
							<div style="font-weight:600;display:flex;align-items:center;gap:8px;flex-wrap:wrap">
								<span>${escapeHtml(dev.name)}</span>
								${dev.pushCapable ? '<span class="badge ok">远程唤醒已就绪</span>' : '<span class="badge">本地主动同步</span>'}
								${(dev.wearableSources ?? []).map(renderDeviceWearableTag).join("")}
								${dev.runtime?.lowPowerMode ? '<span class="badge warn">低电量模式</span>' : ""}
								${dev.runtime?.batteryLevel != null ? `<span class="badge num">电量 ${dev.runtime.batteryLevel}%${dev.runtime.batteryState === "charging" ? " · 充电中" : ""}</span>` : ""}
								${dev.runtime?.isTravelingAcrossTimezones && dev.runtime.utcOffsetDeltaHours != null ? `<span class="badge warn num">时差 ${dev.runtime.utcOffsetDeltaHours > 0 ? "+" : ""}${dev.runtime.utcOffsetDeltaHours}h</span>` : ""}
							</div>
							<div style="font-size:12px;color:var(--muted);margin-top:2px">
								${dev.systemVersion ? `iOS ${escapeHtml(dev.systemVersion)} · ` : ""}已开启 ${(dev.enabledCategories ?? []).length} / ${categories.length} 类数据 · 上次同步：${escapeHtml(dev.lastSyncText)}
							</div>
						</div>
					</div>
					<div style="display:flex;gap:8px">
						<button class="btn small" data-req-sync="${escapeHtml(dev.id)}">请求手机同步</button>
						<button class="btn small danger" data-remove-device="${escapeHtml(dev.id)}" data-device-name="${escapeHtml(dev.name)}">移除设备</button>
					</div>
				</div>`,
							)
							.join("")
					: '<div class="empty-box">还没有已配对设备，点击右上角「添加设备」扫码连接 iPhone。</div>'
			}
		</div>

		<div class="grid-2" style="margin-top:18px">
			<div class="card">
				<div class="card-head"><span class="card-title">通知与免打扰设置</span></div>
				<form id="dnd-form" style="display:grid;gap:12px">
					<div style="display:flex;justify-content:space-between;align-items:center">
						<span style="font-size:13px;font-weight:500">开启免打扰时段</span>
						<label class="switch"><input id="dnd-enabled" type="checkbox" ${ns.dndEnabled ? "checked" : ""} /></label>
					</div>
					<div style="display:grid;grid-template-columns:1fr 1fr;gap:10px">
						<div><label class="label" for="dnd-start">开始时间</label><input id="dnd-start" class="input num" type="time" value="${escapeHtml(ns.dndStart)}" ${ns.dndEnabled ? "" : "disabled"} /></div>
						<div><label class="label" for="dnd-end">结束时间</label><input id="dnd-end" class="input num" type="time" value="${escapeHtml(ns.dndEnd)}" ${ns.dndEnabled ? "" : "disabled"} /></div>
					</div>
					<div style="display:grid;grid-template-columns:1fr 1fr;gap:10px">
						<div>
							<label class="label" for="dnd-tz">所在时区</label>
							<select id="dnd-tz" class="select">
								${[
									"Asia/Shanghai",
									"Asia/Tokyo",
									"America/Los_Angeles",
									"America/New_York",
									"Europe/London",
									"UTC",
								]
									.map(
										(tz) =>
											`<option value="${tz}" ${ns.timezone === tz ? "selected" : ""}>${tz}</option>`,
									)
									.join("")}
							</select>
						</div>
						<div>
							<label class="label" for="dnd-cool">同应用通知冷却</label>
							<select id="dnd-cool" class="select">
								${[30, 60, 120]
									.map(
										(m) =>
											`<option value="${m}" ${ns.notifyCooldownMin === m ? "selected" : ""}>${m} 分钟内最多 1 次</option>`,
									)
									.join("")}
							</select>
						</div>
					</div>
					<div><button class="btn primary" type="submit">保存设置</button></div>
				</form>
			</div>

			<div class="card">
				<div class="card-head"><span class="card-title">最近同步请求</span></div>
				${
					reqs.length
						? `<table class="clean">
						<thead><tr><th>时间</th><th>发起方</th><th>方式</th><th>结果</th></tr></thead>
						<tbody class="num">
							${reqs
								.map((r) => {
									const st = SYNC_STATUS_LABEL[r.status] ?? {
										text: r.status,
										cls: "",
									};
									const mode =
										r.deliveryMode === "alert"
											? "解锁通知"
											: r.deliveryMode === "silent"
												? "静默唤醒"
												: "客户端拉取";
									return `<tr>
										<td>${formatClock(r.createdAt)}</td>
										<td>${escapeHtml(r.initiator)}</td>
										<td>${mode}</td>
										<td><span class="badge ${st.cls}">${escapeHtml(st.text)}</span></td>
									</tr>`;
								})
								.join("")}
						</tbody>
					</table>`
						: '<div class="empty-box" style="padding:24px">暂无同步请求记录</div>'
				}
			</div>
		</div>
	`;

	document
		.getElementById("btn-add-device")
		?.addEventListener("click", () => void openPairingModal());

	for (const btn of el.querySelectorAll<HTMLButtonElement>("[data-req-sync]")) {
		btn.addEventListener("click", async () => {
			await triggerWebSync(btn.dataset.reqSync || undefined);
		});
	}

	for (const btn of el.querySelectorAll<HTMLButtonElement>(
		"[data-remove-device]",
	)) {
		btn.addEventListener("click", () => {
			const id = btn.dataset.removeDevice ?? "";
			const name = btn.dataset.deviceName ?? "";
			openConfirmModal(
				"移除设备",
				`移除后，${name} 将立即停止上传健康数据；服务器上已同步的历史数据会保留。`,
				"移除设备",
				async () => {
					await apiFetch(`/api/devices/${encodeURIComponent(id)}`, {
						method: "DELETE",
					});
					toast(`已移除设备 ${name}`);
					await loadAndRenderTab();
				},
			);
		});
	}

	const dndToggle = document.getElementById("dnd-enabled") as HTMLInputElement;
	dndToggle?.addEventListener("change", () => {
		const start = document.getElementById("dnd-start") as HTMLInputElement;
		const end = document.getElementById("dnd-end") as HTMLInputElement;
		start.disabled = !dndToggle.checked;
		end.disabled = !dndToggle.checked;
	});

	document.getElementById("dnd-form")?.addEventListener("submit", async (e) => {
		e.preventDefault();
		try {
			await apiFetch("/api/settings/notifications", {
				method: "PATCH",
				body: JSON.stringify({
					dndEnabled: (
						document.getElementById("dnd-enabled") as HTMLInputElement
					).checked,
					dndStart: (document.getElementById("dnd-start") as HTMLInputElement)
						.value,
					dndEnd: (document.getElementById("dnd-end") as HTMLInputElement)
						.value,
					timezone: (document.getElementById("dnd-tz") as HTMLSelectElement)
						.value,
					notifyCooldownMin: Number(
						(document.getElementById("dnd-cool") as HTMLSelectElement).value,
					),
				}),
			});
			toast("已保存通知与免打扰设置");
		} catch (err) {
			toast(err instanceof Error ? err.message : "保存设置失败");
		}
	});
}

async function openPairingModal() {
	try {
		const pair = await apiFetch<{
			pairingId: string;
			code: string;
			pairUri: string;
			qrSvg: string;
			expiresAt: number;
		}>("/api/devices/pairings", { method: "POST" });

		openModal(`
			<div style="display:flex;justify-content:space-between;align-items:center;margin-bottom:10px">
				<h3 style="margin:0;font-size:17px">添加设备</h3>
				<span class="badge warn num" id="pair-countdown">10 分钟内有效</span>
			</div>
			<p style="margin:0 0 16px;font-size:13px;color:var(--muted)">打开 iPhone 上的「健康透镜」扫描下方二维码，或手动输入配对码。</p>
			<div style="display:flex;flex-direction:column;align-items:center;gap:12px;padding:16px;border-radius:var(--radius);background:var(--surface-2);border:1px solid var(--border)">
				<div class="qr-frame" style="padding:10px;background:#fff;border-radius:10px;border:1px solid #e4e4e7">${pair.qrSvg}</div>
				<div id="pair-code-text" class="mono" style="font-size:20px;font-weight:700;letter-spacing:.16em" data-pair-uri="${escapeHtml(pair.pairUri)}">${escapeHtml(pair.code)}</div>
				<div style="display:flex;align-items:center;gap:8px;font-size:12.5px;color:var(--muted)" id="pair-status-row">
					<span class="dot pulse"></span><span>正在等待手机扫码配对…</span>
				</div>
			</div>
			<div class="modal-actions">
				<button class="btn" id="btn-copy-pair">复制配对码</button>
				<button class="btn primary" id="btn-close-pair">关闭窗口</button>
			</div>
		`);

		document.getElementById("btn-copy-pair")?.addEventListener("click", () => {
			copyText(pair.code, "已复制配对码");
		});
		document
			.getElementById("btn-close-pair")
			?.addEventListener("click", closeModal);

		pairPollTimer = window.setInterval(async () => {
			const remainSec = Math.max(
				0,
				Math.floor((pair.expiresAt - Date.now()) / 1000),
			);
			const cd = document.getElementById("pair-countdown");
			if (cd) {
				const mm = String(Math.floor(remainSec / 60)).padStart(2, "0");
				const ss = String(remainSec % 60).padStart(2, "0");
				cd.textContent = remainSec > 0 ? `有效期 ${mm}:${ss}` : "已过期";
			}
			try {
				const st = await apiFetch<{
					paired: boolean;
					deviceName?: string;
					expired: boolean;
				}>(`/api/devices/pairings/${encodeURIComponent(pair.pairingId)}`);
				if (st.paired) {
					closeModal();
					toast(`设备 ${st.deviceName ?? "iPhone"} 配对成功`);
					await loadAndRenderTab();
				} else if (st.expired) {
					if (pairPollTimer) window.clearInterval(pairPollTimer);
				}
			} catch {
				// ignore transient poll errors
			}
		}, 2000);
	} catch (err) {
		toast(err instanceof Error ? err.message : "生成配对码失败");
	}
}

async function triggerWebSync(deviceId?: string, categoriesArg?: string[]) {
	try {
		const payload: Record<string, unknown> = {};
		if (deviceId) payload.deviceId = deviceId;
		if (categoriesArg?.length) payload.categories = categoriesArg;
		const res = await apiFetch<{
			alreadyFresh: boolean;
			syncRequest?: { note: string };
		}>("/api/sync/request", {
			method: "POST",
			body: JSON.stringify(payload),
		});
		syncBannerNote = res.syncRequest?.note ?? "已发送同步请求";
		toast(syncBannerNote);
		await loadAndRenderTab();
	} catch (err) {
		toast(err instanceof Error ? err.message : "发起同步失败");
	}
}

const CONTEXT_CATEGORY_IDS = new Set([
	"location",
	"schedule",
	"alarms",
	"signals",
]);
const expandedAgentHealthIds = new Set<string>();

function renderPermissionGrid(
	list: CategoryMeta[],
	inputName: string,
	checkedSet: Set<string>,
	inCard = false,
): string {
	return `<div class="perm-grid${inCard ? " in-card" : ""}">${list
		.map(
			(c) => `
		<label class="perm-cell">
			<input type="checkbox" name="${inputName}" value="${c.id}" data-group="${CONTEXT_CATEGORY_IDS.has(c.id) ? "context" : "health"}" data-sensitive="${c.sensitive ? "1" : "0"}" ${checkedSet.has(c.id) ? "checked" : ""} />
			<span>${escapeHtml(c.name)}</span>
		</label>`,
		)
		.join("")}</div>`;
}

function renderLocationPrecisionSeg(
	radioName: string,
	current: LocationPrecision,
	disabled: boolean,
	wrapId: string,
): string {
	const options: Array<[LocationPrecision, string]> = [
		["area", "仅城市与区县"],
		["landmark", "街道与附近地标"],
		["exact", "精确坐标与地标"],
	];
	return `<div class="seg-loc${disabled ? " is-disabled" : ""}" id="${wrapId}" role="radiogroup" aria-label="位置精度">${options
		.map(
			([val, label]) =>
				`<label class="seg-opt"><input type="radio" name="${radioName}" value="${val}" ${current === val ? "checked" : ""} ${disabled ? "disabled" : ""} /><span>${label}</span></label>`,
		)
		.join("")}</div>`;
}

function renderAgentPermissionRows(a: AgentItem): string {
	const allowedSet = new Set<string>(a.allowedCategories ?? []);
	const healthCats = categories.filter((c) => !CONTEXT_CATEGORY_IDS.has(c.id));
	const regularHealthCats = healthCats.filter((c) => !c.sensitive);
	const sensitiveHealthCats = healthCats.filter((c) => c.sensitive);
	const nonLocContextCats = categories.filter(
		(c) => CONTEXT_CATEGORY_IDS.has(c.id) && c.id !== "location",
	);

	const grantedHealth = healthCats.filter((c) => allowedSet.has(c.id));
	const grantedSensitiveHealth = sensitiveHealthCats.filter((c) =>
		allowedSet.has(c.id),
	);
	const grantedNonLocContext = nonLocContextCats.filter((c) =>
		allowedSet.has(c.id),
	);
	const hasLocation = allowedSet.has("location");
	const hasContext = grantedNonLocContext.length > 0 || hasLocation;

	const sep = '<span class="perm-sep" aria-hidden="true">·</span>';
	const rows: string[] = [];

	if (grantedHealth.length > 0 || !hasContext) {
		const allRegular =
			regularHealthCats.length > 0 &&
			regularHealthCats.every((c) => allowedSet.has(c.id));
		const isExpanded = expandedAgentHealthIds.has(a.id);
		let healthValHtml: string;
		if (grantedHealth.length === 0) {
			healthValHtml = '<span class="perm-muted">未授权</span>';
		} else if (allRegular && !isExpanded) {
			const allHealth =
				sensitiveHealthCats.length > 0 &&
				grantedSensitiveHealth.length === sensitiveHealthCats.length;
			if (allHealth) {
				healthValHtml = `<span>全部 ${healthCats.length} 类健康指标</span><span class="perm-muted">（含${grantedSensitiveHealth.map((c) => escapeHtml(c.name)).join("、")}）</span><button type="button" class="perm-toggle-btn" data-toggle-agent-health="${escapeHtml(a.id)}">查看明细</button>`;
			} else {
				const parts = [
					`<span>常规 ${regularHealthCats.length} 类健康指标</span>`,
					...grantedSensitiveHealth.map(
						(c) => `<span>${escapeHtml(c.name)}</span>`,
					),
				];
				healthValHtml = `${parts.join(sep)}<button type="button" class="perm-toggle-btn" data-toggle-agent-health="${escapeHtml(a.id)}">查看明细</button>`;
			}
		} else {
			const names = grantedHealth
				.map((c) => `<span>${escapeHtml(c.name)}</span>`)
				.join(sep);
			const collapseBtn = allRegular
				? `<button type="button" class="perm-toggle-btn" data-toggle-agent-health="${escapeHtml(a.id)}">收起</button>`
				: "";
			healthValHtml = `${names}${collapseBtn}`;
		}
		rows.push(
			`<div class="agent-perm-k">健康数据</div><div class="agent-perm-v">${healthValHtml}</div>`,
		);
	}

	if (hasContext) {
		const ctxParts: string[] = grantedNonLocContext.map(
			(c) => `<span>${escapeHtml(c.name)}</span>`,
		);
		if (hasLocation) {
			if (a.locationPrecision === "exact") {
				ctxParts.push(
					'<span class="perm-inline-loc"><span>位置与停留</span><span class="badge warn">精确坐标</span></span>',
				);
			} else if (a.locationPrecision === "landmark") {
				ctxParts.push(
					'<span class="perm-inline-loc"><span>位置与停留</span><span class="badge">街道与地标</span></span>',
				);
			} else {
				ctxParts.push(
					'<span class="perm-inline-loc"><span>位置与停留</span><span class="badge">仅城市区县</span></span>',
				);
			}
		}
		rows.push(
			`<div class="agent-perm-k">生活上下文</div><div class="agent-perm-v">${ctxParts.join(sep)}</div>`,
		);
	}

	const capParts: string[] = [];
	if (a.canRequestSync) capParts.push("<span>主动请求同步</span>");
	if (a.canNotifyUser) capParts.push("<span>发送解锁通知</span>");
	if (a.canWriteDevice) {
		capParts.push('<span class="badge warn">写入日程与闹钟</span>');
	}
	rows.push(
		`<div class="agent-perm-k">操作权限</div><div class="agent-perm-v">${capParts.length ? capParts.join(sep) : '<span class="perm-muted">仅读取已同步数据</span>'}</div>`,
	);

	return rows.join("");
}

function renderAgentsTab(el: HTMLElement) {
	const d = agentsData ?? {
		mcpUrl: `${window.location.origin}/mcp`,
		agents: [],
	};
	const agents: AgentItem[] = d.agents ?? [];
	const healthCats = categories.filter((c) => !CONTEXT_CATEGORY_IDS.has(c.id));
	const nonLocContextCats = categories.filter(
		(c) => CONTEXT_CATEGORY_IDS.has(c.id) && c.id !== "location",
	);
	const defaultCheckedSet = new Set(
		categories.filter((c) => c.defaultEnabled).map((c) => c.id),
	);

	el.innerHTML = `
		<div class="card" style="margin-top:18px">
			<div class="card-head"><span class="card-title">接入新的 AI 应用</span></div>
			<div class="underline-tabs">
				${[
					["claude", "Claude"],
					["chatgpt", "ChatGPT"],
					["gemini", "Gemini"],
					["code", "Claude Code / Cursor"],
				]
					.map(
						([k, lb]) =>
							`<button class="${mcpPlatform === k ? "active" : ""}" data-platform="${k}">${lb}</button>`,
					)
					.join("")}
			</div>
			<p style="margin:0 0 12px;font-size:13px;color:var(--muted)">${MCP_GUIDES[mcpPlatform] ?? ""}</p>
			<div class="copy-row">
				<code>${escapeHtml(d.mcpUrl)}</code>
				<button class="btn primary" id="btn-copy-mcp">复制地址</button>
			</div>

			<details class="fold">
				<summary>客户端不支持 OAuth？生成带密钥的专属地址</summary>
				<div class="fold-body">
					<form id="key-url-form" style="display:grid;gap:14px">
						<div style="display:flex;gap:8px;flex-wrap:wrap">
							<input id="key-agent-name" class="input" style="flex:1;min-width:180px" placeholder="应用名称，例如 OpenClaw" required />
							<button class="btn primary" type="submit">生成专属地址</button>
						</div>
						<div>
							<div class="perm-section-head">
								<span class="label">健康数据</span>
								<button type="button" class="link-btn" style="font-size:12px" id="key-toggle-regular">清空选择</button>
							</div>
							${renderPermissionGrid(healthCats, "key-cat", defaultCheckedSet)}
						</div>
						<div>
							<div class="perm-section-head">
								<span class="label">生活上下文与位置（可选）</span>
							</div>
							<div class="list-card">
								${renderPermissionGrid(nonLocContextCats, "key-cat", defaultCheckedSet, true)}
								<div class="perm-loc-bar">
									<label class="chk"><input type="checkbox" id="key-cat-location" name="key-cat" value="location" data-group="context" data-sensitive="1" /><span>允许读取位置与停留</span></label>
									${renderLocationPrecisionSeg("key-loc-precision", "area", true, "key-loc-seg")}
								</div>
							</div>
						</div>
						<div>
							<div class="perm-section-head">
								<span class="label">同步与写入能力</span>
							</div>
							<div class="list-card">
								<div class="list-row" style="padding:9px 12px">
									<span style="font-size:13px;font-weight:500">允许请求同步</span>
									<label class="switch"><input type="checkbox" id="key-can-sync" checked /></label>
								</div>
								<div class="list-row" style="padding:9px 12px">
									<span style="font-size:13px;font-weight:500">允许发送解锁通知</span>
									<label class="switch"><input type="checkbox" id="key-can-notify" /></label>
								</div>
								<div class="list-row" style="padding:9px 12px">
									<span style="font-size:13px;font-weight:500">允许写入日程、待办与系统闹钟</span>
									<label class="switch"><input type="checkbox" id="key-can-write" disabled /></label>
								</div>
							</div>
						</div>
						<div style="font-size:12px;color:var(--muted)">专属地址等同于访问凭证，只显示一次，泄露后请在下方立即撤销。</div>
					</form>
				</div>
			</details>
		</div>

		<div style="margin:22px 0 12px"><h2 style="margin:0;font-size:16px">已授权的 AI 应用</h2></div>
		<div class="list-card">
			${
				agents.length
					? agents
							.map(
								(a) => `
				<div class="list-row agent-item">
					<div class="agent-head">
						<div class="agent-title-group">
							<span class="agent-name">${escapeHtml(a.displayName)}</span>
							<span class="agent-meta num">${escapeHtml(a.sourceDomain || "OAuth 应用")} · 最近访问 ${escapeHtml(a.lastUsedText)}</span>
						</div>
						<div class="agent-actions">
							<button class="btn small" data-edit-agent="${escapeHtml(a.id)}">修改权限</button>
							<button class="btn small danger" data-revoke-agent="${escapeHtml(a.id)}" data-agent-name="${escapeHtml(a.displayName)}">撤销授权</button>
						</div>
					</div>
					<div class="agent-perms">${renderAgentPermissionRows(a)}</div>
				</div>`,
							)
							.join("")
					: '<div class="empty-box">暂无已授权的 AI 应用，复制上方 MCP 地址即可在 AI 客户端中连接。</div>'
			}
		</div>
	`;

	for (const btn of el.querySelectorAll<HTMLButtonElement>(
		"[data-toggle-agent-health]",
	)) {
		btn.addEventListener("click", () => {
			const id = btn.dataset.toggleAgentHealth ?? "";
			if (!id) return;
			if (expandedAgentHealthIds.has(id)) {
				expandedAgentHealthIds.delete(id);
			} else {
				expandedAgentHealthIds.add(id);
			}
			renderAgentsTab(el);
		});
	}

	for (const btn of el.querySelectorAll<HTMLButtonElement>("[data-platform]")) {
		btn.addEventListener("click", () => {
			mcpPlatform = btn.dataset.platform ?? "claude";
			renderAgentsTab(el);
		});
	}
	document.getElementById("btn-copy-mcp")?.addEventListener("click", () => {
		copyText(d.mcpUrl, "已复制 MCP 地址");
	});

	const keyLocCb = document.getElementById(
		"key-cat-location",
	) as HTMLInputElement | null;
	const keyLocSeg = document.getElementById("key-loc-seg");
	const keyLocRadios = Array.from(
		el.querySelectorAll<HTMLInputElement>('input[name="key-loc-precision"]'),
	);
	const keySyncCb = document.getElementById(
		"key-can-sync",
	) as HTMLInputElement | null;
	const keyNotifyCb = document.getElementById(
		"key-can-notify",
	) as HTMLInputElement | null;
	const keyWriteCb = document.getElementById(
		"key-can-write",
	) as HTMLInputElement | null;
	const keyToggleRegularBtn = document.getElementById(
		"key-toggle-regular",
	) as HTMLButtonElement | null;
	const syncKeyFormControls = () => {
		if (keyLocCb && keyLocSeg) {
			const locOn = keyLocCb.checked;
			keyLocSeg.classList.toggle("is-disabled", !locOn);
			for (const r of keyLocRadios) {
				r.disabled = !locOn;
				if (!locOn) r.checked = r.value === "area";
			}
		}
		if (keySyncCb && keyNotifyCb) {
			if (!keySyncCb.checked) {
				keyNotifyCb.checked = false;
				keyNotifyCb.disabled = true;
			} else {
				keyNotifyCb.disabled = false;
			}
		}
		if (keyWriteCb) {
			const hasWritable = Array.from(
				el.querySelectorAll<HTMLInputElement>('input[name="key-cat"]:checked'),
			).some((i) => i.value === "schedule" || i.value === "alarms");
			if (!hasWritable) {
				keyWriteCb.checked = false;
				keyWriteCb.disabled = true;
			} else {
				keyWriteCb.disabled = false;
			}
		}
		if (keyToggleRegularBtn) {
			const regBoxes = Array.from(
				el.querySelectorAll<HTMLInputElement>(
					'input[name="key-cat"][data-group="health"][data-sensitive="0"]',
				),
			);
			keyToggleRegularBtn.textContent =
				regBoxes.length > 0 && regBoxes.every((c) => c.checked)
					? "清空常规指标"
					: "全选常规指标";
		}
	};
	keyToggleRegularBtn?.addEventListener("click", () => {
		const healthBoxes = Array.from(
			el.querySelectorAll<HTMLInputElement>(
				'input[name="key-cat"][data-group="health"]',
			),
		);
		const regBoxes = healthBoxes.filter((c) => c.dataset.sensitive === "0");
		const allOn = regBoxes.length > 0 && regBoxes.every((c) => c.checked);
		for (const c of healthBoxes) {
			c.checked = allOn ? false : c.dataset.sensitive === "0";
		}
		syncKeyFormControls();
	});
	keyLocCb?.addEventListener("change", syncKeyFormControls);
	keySyncCb?.addEventListener("change", syncKeyFormControls);
	for (const cb of el.querySelectorAll<HTMLInputElement>(
		'input[name="key-cat"]',
	)) {
		cb.addEventListener("change", syncKeyFormControls);
	}
	syncKeyFormControls();

	document
		.getElementById("key-url-form")
		?.addEventListener("submit", async (e) => {
			e.preventDefault();
			const displayName = (
				document.getElementById("key-agent-name") as HTMLInputElement
			).value.trim();
			const allowedCategories = Array.from(
				el.querySelectorAll<HTMLInputElement>('input[name="key-cat"]:checked'),
			).map((i) => i.value);
			const canRequestSync = (
				document.getElementById("key-can-sync") as HTMLInputElement
			).checked;
			const canNotifyUser =
				canRequestSync &&
				(document.getElementById("key-can-notify") as HTMLInputElement).checked;
			const canWriteDevice =
				(allowedCategories.includes("schedule") ||
					allowedCategories.includes("alarms")) &&
				Boolean(
					(document.getElementById("key-can-write") as HTMLInputElement | null)
						?.checked,
				);
			const locationPrecision: LocationPrecision = allowedCategories.includes(
				"location",
			)
				? ((el.querySelector<HTMLInputElement>(
						'input[name="key-loc-precision"]:checked',
					)?.value as LocationPrecision | undefined) ?? "area")
				: "area";
			try {
				const res = await apiFetch<{
					displayName: string;
					connectorUrl: string;
				}>("/api/agents/key-url", {
					method: "POST",
					body: JSON.stringify({
						displayName,
						allowedCategories,
						canRequestSync,
						canNotifyUser,
						canWriteDevice,
						locationPrecision,
					}),
				});
				await loadAndRenderTab();
				openModal(`
					<h3 style="margin:0 0 8px;font-size:17px">专属连接器地址已生成</h3>
					<p style="margin:0 0 14px;font-size:13px;color:var(--muted)">此地址只显示一次，请立即复制到「${escapeHtml(res.displayName)}」的 MCP 配置中。</p>
					<div class="copy-row">
						<code>${escapeHtml(res.connectorUrl)}</code>
						<button class="btn primary" id="copy-conn-url">复制地址</button>
					</div>
					<div class="modal-actions"><button class="btn" id="close-conn-url">关闭窗口</button></div>
				`);
				document
					.getElementById("copy-conn-url")
					?.addEventListener("click", () => {
						copyText(res.connectorUrl, "已复制专属地址");
					});
				document
					.getElementById("close-conn-url")
					?.addEventListener("click", closeModal);
			} catch (err) {
				toast(err instanceof Error ? err.message : "生成专属地址失败");
			}
		});

	const agentMap = new Map(agents.map((a) => [a.id, a]));
	for (const btn of el.querySelectorAll<HTMLButtonElement>(
		"[data-edit-agent]",
	)) {
		btn.addEventListener("click", () => {
			const a = agentMap.get(btn.dataset.editAgent ?? "");
			if (!a) return;
			const allowedSet = new Set<string>(a.allowedCategories ?? []);
			openModal(`
				<h3 style="margin:0 0 14px;font-size:17px">修改 AI 应用权限</h3>
				<form id="edit-agent-form">
					<div class="perm-section">
						<label class="label" for="ed-name">显示名称（用于锁屏同步通知标题）</label>
						<input id="ed-name" class="input" value="${escapeHtml(a.displayName)}" required />
					</div>
					<div class="perm-section">
						<div class="perm-section-head">
							<span class="label">健康数据</span>
							<button type="button" class="link-btn" style="font-size:12px" id="ed-toggle-regular">全选常规指标</button>
						</div>
						${renderPermissionGrid(healthCats, "ed-cat", allowedSet)}
					</div>
					<div class="perm-section">
						<div class="perm-section-head">
							<span class="label">生活上下文与位置</span>
						</div>
						<div class="list-card">
							${renderPermissionGrid(nonLocContextCats, "ed-cat", allowedSet, true)}
							<div class="perm-loc-bar">
								<label class="chk"><input id="ed-loc" type="checkbox" ${allowedSet.has("location") ? "checked" : ""} /><span>允许读取位置与停留</span></label>
								${renderLocationPrecisionSeg("ed-loc-precision", a.locationPrecision ?? "area", !allowedSet.has("location"), "ed-loc-seg")}
							</div>
						</div>
					</div>
					<div class="perm-section" style="margin-bottom:0">
						<div class="perm-section-head">
							<span class="label">同步与写入能力</span>
						</div>
						<div class="list-card">
							<div class="list-row" style="padding:9px 12px">
								<span style="font-size:13px;font-weight:500">允许请求同步</span>
								<label class="switch"><input id="ed-sync" type="checkbox" ${a.canRequestSync ? "checked" : ""} /></label>
							</div>
							<div class="list-row" style="padding:9px 12px">
								<span style="font-size:13px;font-weight:500">允许发送解锁通知</span>
								<label class="switch"><input id="ed-notify" type="checkbox" ${a.canNotifyUser ? "checked" : ""} ${a.canRequestSync ? "" : "disabled"} /></label>
							</div>
							<div class="list-row" style="padding:9px 12px">
								<span style="font-size:13px;font-weight:500">允许写入日程、待办与系统闹钟</span>
								<label class="switch"><input id="ed-write" type="checkbox" ${a.canWriteDevice ? "checked" : ""} ${allowedSet.has("schedule") || allowedSet.has("alarms") ? "" : "disabled"} /></label>
							</div>
						</div>
					</div>
					<div class="modal-actions">
						<button class="btn" type="button" id="cancel-ed-agent">取消</button>
						<button class="btn primary" type="submit">保存权限</button>
					</div>
				</form>
			`);
			const edLoc = document.getElementById("ed-loc") as HTMLInputElement;
			const edLocSeg = document.getElementById("ed-loc-seg");
			const edLocRadios = Array.from(
				modalRoot.querySelectorAll<HTMLInputElement>(
					'input[name="ed-loc-precision"]',
				),
			);
			const edSync = document.getElementById("ed-sync") as HTMLInputElement;
			const edNotify = document.getElementById("ed-notify") as HTMLInputElement;
			const edWrite = document.getElementById("ed-write") as HTMLInputElement;
			const edToggleRegular = document.getElementById(
				"ed-toggle-regular",
			) as HTMLButtonElement | null;
			const syncEditModalControls = () => {
				if (edLocSeg) {
					const locOn = edLoc.checked;
					edLocSeg.classList.toggle("is-disabled", !locOn);
					for (const r of edLocRadios) {
						r.disabled = !locOn;
						if (!locOn) r.checked = r.value === "area";
					}
				}
				if (!edSync.checked) {
					edNotify.checked = false;
					edNotify.disabled = true;
				} else {
					edNotify.disabled = false;
				}
				const hasWritable = Array.from(
					modalRoot.querySelectorAll<HTMLInputElement>(
						'input[name="ed-cat"]:checked',
					),
				).some((i) => i.value === "schedule" || i.value === "alarms");
				if (!hasWritable) {
					edWrite.checked = false;
					edWrite.disabled = true;
				} else {
					edWrite.disabled = false;
				}
				if (edToggleRegular) {
					const regBoxes = Array.from(
						modalRoot.querySelectorAll<HTMLInputElement>(
							'input[name="ed-cat"][data-group="health"][data-sensitive="0"]',
						),
					);
					edToggleRegular.textContent =
						regBoxes.length > 0 && regBoxes.every((c) => c.checked)
							? "清空常规指标"
							: "全选常规指标";
				}
			};
			edToggleRegular?.addEventListener("click", () => {
				const healthBoxes = Array.from(
					modalRoot.querySelectorAll<HTMLInputElement>(
						'input[name="ed-cat"][data-group="health"]',
					),
				);
				const regBoxes = healthBoxes.filter((c) => c.dataset.sensitive === "0");
				const allOn = regBoxes.length > 0 && regBoxes.every((c) => c.checked);
				for (const c of healthBoxes) {
					c.checked = allOn ? false : c.dataset.sensitive === "0";
				}
				syncEditModalControls();
			});
			edLoc.addEventListener("change", syncEditModalControls);
			edSync.addEventListener("change", syncEditModalControls);
			for (const cb of modalRoot.querySelectorAll<HTMLInputElement>(
				'input[name="ed-cat"]',
			)) {
				cb.addEventListener("change", syncEditModalControls);
			}
			syncEditModalControls();
			document
				.getElementById("cancel-ed-agent")
				?.addEventListener("click", closeModal);
			document
				.getElementById("edit-agent-form")
				?.addEventListener("submit", async (e) => {
					e.preventDefault();
					const allowedCategories = Array.from(
						modalRoot.querySelectorAll<HTMLInputElement>(
							'input[name="ed-cat"]:checked',
						),
					).map((i) => i.value);
					if (edLoc.checked) {
						allowedCategories.push("location");
					}
					const locationPrecision: LocationPrecision = edLoc.checked
						? ((modalRoot.querySelector<HTMLInputElement>(
								'input[name="ed-loc-precision"]:checked',
							)?.value as LocationPrecision | undefined) ?? "area")
						: "area";
					const canRequestSync = edSync.checked;
					const canNotifyUser = canRequestSync && edNotify.checked;
					const canWriteDevice =
						(allowedCategories.includes("schedule") ||
							allowedCategories.includes("alarms")) &&
						edWrite.checked;
					const displayName = (
						document.getElementById("ed-name") as HTMLInputElement
					).value.trim();
					try {
						await apiFetch(`/api/agents/${encodeURIComponent(a.id)}`, {
							method: "PATCH",
							body: JSON.stringify({
								displayName,
								allowedCategories,
								canRequestSync,
								canNotifyUser,
								canWriteDevice,
								locationPrecision,
							}),
						});
						closeModal();
						toast(`已保存 ${displayName} 的权限设置`);
						await loadAndRenderTab();
					} catch (err) {
						toast(err instanceof Error ? err.message : "保存权限失败");
					}
				});
		});
	}

	for (const btn of el.querySelectorAll<HTMLButtonElement>(
		"[data-revoke-agent]",
	)) {
		btn.addEventListener("click", () => {
			const id = btn.dataset.revokeAgent ?? "";
			const name = btn.dataset.agentName ?? "";
			openConfirmModal(
				"撤销授权",
				`撤销后，${name} 将立即无法读取健康数据或请求同步。`,
				"撤销授权",
				async () => {
					await apiFetch(`/api/agents/${encodeURIComponent(id)}`, {
						method: "DELETE",
					});
					toast(`已撤销 ${name} 的授权`);
					await loadAndRenderTab();
				},
			);
		});
	}
}

function renderDataTab(el: HTMLElement) {
	const st = dataStats ?? { archivedDays: 0, compressedBytes: 0 };
	el.innerHTML = `
		<div class="grid-2" style="margin-top:18px">
			<div class="card">
				<div class="card-head"><span class="card-title">导出健康数据</span></div>
				<p style="margin:0 0 14px;font-size:13px;color:var(--muted)">按时间范围导出可读的报表文件，下载链接 10 分钟内有效。</p>
				<div style="display:grid;gap:12px">
					<div style="display:grid;grid-template-columns:1fr 1fr;gap:10px">
						<div>
							<label class="label" for="exp-range">时间范围</label>
							<select id="exp-range" class="select">
								<option value="30d">最近 30 天</option>
								<option value="90d">最近 90 天</option>
								<option value="1y">最近 1 年</option>
								<option value="all">全部历史</option>
							</select>
						</div>
						<div>
							<label class="label" for="exp-format">导出格式</label>
							<select id="exp-format" class="select">
								<option value="json">JSON（含明细与汇总）</option>
								<option value="csv">CSV（按日汇总表）</option>
							</select>
						</div>
					</div>
					<div><button class="btn primary" id="btn-export">生成导出文件</button></div>
				</div>
			</div>

			<div class="card">
				<div class="card-head"><span class="card-title">全量备份</span></div>
				<p style="margin:0 0 14px;font-size:13px;color:var(--muted)">打包下载账号下的全部汇总指标、睡眠与运动记录，方便离线留存或迁移。</p>
				<div style="padding:10px 12px;border-radius:var(--radius-sm);background:var(--surface-2);font-size:12.5px;color:var(--muted);margin-bottom:14px" class="num">
					当前已归档 ${st.archivedDays} 天健康记录 · 压缩体积 ${formatBytes(st.compressedBytes)}
				</div>
				<button class="btn" id="btn-backup">创建全量备份</button>
			</div>
		</div>

		<div class="risk-box" style="margin-top:16px">
			<div style="font-weight:600;color:var(--danger);margin-bottom:4px">清理健康数据</div>
			<div style="font-size:13px;color:var(--muted);margin-bottom:14px">删除后无法恢复；设备仍在配对中时，重新同步可能会再次上传对应数据。</div>
			<div style="display:flex;gap:10px;flex-wrap:wrap;align-items:center">
				<select id="wipe-cat" class="select" style="width:auto;min-width:180px">
					${categories.map((c) => `<option value="${c.id}">${escapeHtml(c.name)}</option>`).join("")}
				</select>
				<button class="btn danger" id="btn-wipe-cat">清除所选分类数据</button>
				<button class="btn danger-solid" id="btn-wipe-all">清空全部健康数据</button>
			</div>
		</div>
	`;

	document.getElementById("btn-export")?.addEventListener("click", async () => {
		const range = (document.getElementById("exp-range") as HTMLSelectElement)
			.value;
		const format = (document.getElementById("exp-format") as HTMLSelectElement)
			.value;
		try {
			const res = await apiFetch<{ downloadUrl: string; filename: string }>(
				"/api/data/export",
				{ method: "POST", body: JSON.stringify({ range, format }) },
			);
			toast("已生成导出文件，正在下载");
			window.location.href = res.downloadUrl;
		} catch (err) {
			toast(err instanceof Error ? err.message : "导出失败");
		}
	});

	document.getElementById("btn-backup")?.addEventListener("click", async () => {
		try {
			const res = await apiFetch<{ downloadUrl: string; filename: string }>(
				"/api/data/backup",
				{ method: "POST" },
			);
			toast("已创建全量备份，正在下载");
			window.location.href = res.downloadUrl;
		} catch (err) {
			toast(err instanceof Error ? err.message : "创建备份失败");
		}
	});

	document.getElementById("btn-wipe-cat")?.addEventListener("click", () => {
		const select = document.getElementById("wipe-cat") as HTMLSelectElement;
		const catId = select.value;
		const catLabel = select.selectedOptions[0]?.textContent ?? catId;
		openConfirmModal(
			"清除所选分类数据",
			`将永久删除「${catLabel}」下的全部历史汇总与原始记录，无法恢复。`,
			"清除该分类数据",
			async () => {
				await apiFetch(`/api/data/categories/${encodeURIComponent(catId)}`, {
					method: "DELETE",
				});
				toast(`已清除「${catLabel}」数据`);
				await loadAndRenderTab();
			},
		);
	});

	document.getElementById("btn-wipe-all")?.addEventListener("click", () => {
		openConfirmModal(
			"清空全部健康数据",
			"将永久删除当前账号下的所有健康数据与归档记录，无法恢复。",
			"清空全部数据",
			async () => {
				await apiFetch("/api/data/all", { method: "DELETE" });
				toast("已清空全部健康数据");
				await loadAndRenderTab();
			},
		);
	});
}

void boot();
