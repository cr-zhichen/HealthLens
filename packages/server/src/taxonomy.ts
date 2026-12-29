import type { CategoryId } from "./types.ts";

export interface CategoryMeta {
	id: CategoryId;
	name: string;
	defaultEnabled: boolean;
	sensitive: boolean;
	items: readonly string[];
}

export const CATEGORIES: readonly CategoryMeta[] = [
	{
		id: "activity",
		name: "活动与步数",
		defaultEnabled: true,
		sensitive: false,
		items: [
			"步数",
			"活动消耗",
			"静息消耗",
			"锻炼时长",
			"站立时长",
			"步行与跑步距离",
			"爬楼层数",
			"日照时长",
			"实时动作与锁屏步数",
		],
	},
	{
		id: "heart",
		name: "心脏与心率",
		defaultEnabled: true,
		sensitive: false,
		items: [
			"心率",
			"静息心率",
			"心率变异性 HRV（SDNN / RMSSD）",
			"步行平均心率",
			"1 分钟心率恢复",
			"心律异常通知",
			"心电图记录",
		],
	},
	{
		id: "sleep",
		name: "睡眠与恢复",
		defaultEnabled: true,
		sensitive: false,
		items: [
			"睡眠阶段（深睡 / REM / 核心 / 清醒）",
			"在床时长",
			"夜间手腕温度",
			"睡眠呼吸紊乱",
		],
	},
	{
		id: "vitals",
		name: "生命体征",
		defaultEnabled: true,
		sensitive: false,
		items: [
			"血氧饱和度",
			"呼吸频率",
			"体温",
			"血压（收缩压 / 舒张压）",
			"血糖",
		],
	},
	{
		id: "workouts",
		name: "运动记录",
		defaultEnabled: true,
		sensitive: false,
		items: [
			"全部运动类型",
			"时长与消耗",
			"距离与爬升",
			"运动心率区间",
			"配速 / 功率 / 步频",
			"户外路线",
		],
	},
	{
		id: "body",
		name: "身体测量",
		defaultEnabled: true,
		sensitive: false,
		items: ["体重", "体脂率", "BMI", "去脂体重", "身高", "腰围", "最大摄氧量"],
	},
	{
		id: "nutrition",
		name: "饮食与水分",
		defaultEnabled: false,
		sensitive: false,
		items: [
			"饮水量",
			"膳食热量",
			"蛋白质 / 碳水 / 脂肪",
			"膳食纤维",
			"咖啡因",
			"酒精饮品",
		],
	},
	{
		id: "hearing_mobility",
		name: "听力与步态",
		defaultEnabled: false,
		sensitive: false,
		items: [
			"环境音量",
			"耳机音量",
			"步行速度",
			"步长",
			"步行稳定性",
			"听力图测试",
			"噪音超标与步态预警",
		],
	},
	{
		id: "mindfulness",
		name: "身心状态与症状",
		defaultEnabled: false,
		sensitive: false,
		items: [
			"正念时长",
			"每日心情与情绪记录",
			"身体症状记录",
			"心理量表自评（PHQ-9 / GAD-7）",
			"压力指数（第三方穿戴）",
		],
	},
	{
		id: "cycle",
		name: "生理周期",
		defaultEnabled: false,
		sensitive: true,
		items: ["经期记录", "排卵记录"],
	},
	{
		id: "location",
		name: "位置与停留",
		defaultEnabled: false,
		sensitive: true,
		items: [
			"当前城市与行政区",
			"停留地点摘要",
			"自定义地点围栏",
			"按需精确坐标",
			"实时天气与空气质量",
			"每日环境历史快照",
		],
	},
	{
		id: "medications",
		name: "用药与补剂",
		defaultEnabled: false,
		sensitive: true,
		items: [
			"在用药物与补剂清单",
			"每日服用与漏服记录",
			"剂量与计划时间",
			"服药依从率统计",
		],
	},
	{
		id: "schedule",
		name: "日历与提醒事项",
		defaultEnabled: false,
		sensitive: true,
		items: [
			"近期与未来日程快照",
			"未完成与近期已完成待办",
			"AI 写入日程与系统提醒",
		],
	},
	{
		id: "alarms",
		name: "系统闹钟与倒计时",
		defaultEnabled: false,
		sensitive: true,
		items: [
			"穿透静音与专注模式系统闹钟",
			"灵动岛与锁屏倒计时",
			"AI 远程设闹钟与取消",
		],
	},
	{
		id: "signals",
		name: "场景信号与随手记",
		defaultEnabled: false,
		sensitive: true,
		items: [
			"快捷指令自动化状态上报",
			"专注模式与通勤节点",
			"Siri 与操作按钮随手记",
		],
	},
] as const;

export const CATEGORY_IDS: readonly CategoryId[] = CATEGORIES.map((c) => c.id);
export const CATEGORY_SET = new Set<string>(CATEGORY_IDS);
export const CATEGORY_MAP = new Map<CategoryId, CategoryMeta>(
	CATEGORIES.map((c) => [c.id, c]),
);

export interface MetricMeta {
	key: string;
	category: CategoryId;
	name: string;
	unit: string;
	mode: "sum" | "discrete";
}

export const METRICS: readonly MetricMeta[] = [
	// activity
	{
		key: "steps",
		category: "activity",
		name: "每日步数",
		unit: "步",
		mode: "sum",
	},
	{
		key: "active_energy",
		category: "activity",
		name: "活动消耗",
		unit: "kcal",
		mode: "sum",
	},
	{
		key: "basal_energy",
		category: "activity",
		name: "静息消耗",
		unit: "kcal",
		mode: "sum",
	},
	{
		key: "exercise_time",
		category: "activity",
		name: "锻炼时长",
		unit: "min",
		mode: "sum",
	},
	{
		key: "stand_time",
		category: "activity",
		name: "站立时长",
		unit: "min",
		mode: "sum",
	},
	{
		key: "distance_walking_running",
		category: "activity",
		name: "步行与跑步距离",
		unit: "m",
		mode: "sum",
	},
	{
		key: "distance_cycling",
		category: "activity",
		name: "骑行距离",
		unit: "m",
		mode: "sum",
	},
	{
		key: "flights_climbed",
		category: "activity",
		name: "爬楼层数",
		unit: "层",
		mode: "sum",
	},
	{
		key: "time_in_daylight",
		category: "activity",
		name: "日照时长",
		unit: "min",
		mode: "sum",
	},
	// heart
	{
		key: "heart_rate",
		category: "heart",
		name: "心率",
		unit: "bpm",
		mode: "discrete",
	},
	{
		key: "resting_heart_rate",
		category: "heart",
		name: "静息心率",
		unit: "bpm",
		mode: "discrete",
	},
	{
		key: "hrv_sdnn",
		category: "heart",
		name: "心率变异性 HRV (SDNN)",
		unit: "ms",
		mode: "discrete",
	},
	{
		key: "hrv_rmssd",
		category: "heart",
		name: "心率变异性 HRV (RMSSD)",
		unit: "ms",
		mode: "discrete",
	},
	{
		key: "walking_heart_rate_average",
		category: "heart",
		name: "步行平均心率",
		unit: "bpm",
		mode: "discrete",
	},
	{
		key: "heart_rate_recovery_one_minute",
		category: "heart",
		name: "1 分钟心率恢复",
		unit: "bpm",
		mode: "discrete",
	},
	// sleep
	{
		key: "sleep_duration",
		category: "sleep",
		name: "睡眠时长",
		unit: "小时",
		mode: "discrete",
	},
	{
		key: "sleeping_wrist_temperature",
		category: "sleep",
		name: "夜间手腕温度",
		unit: "°C",
		mode: "discrete",
	},
	{
		key: "sleeping_breathing_disturbances",
		category: "sleep",
		name: "睡眠呼吸紊乱",
		unit: "次/时",
		mode: "discrete",
	},
	// vitals
	{
		key: "oxygen_saturation",
		category: "vitals",
		name: "血氧饱和度",
		unit: "%",
		mode: "discrete",
	},
	{
		key: "respiratory_rate",
		category: "vitals",
		name: "呼吸频率",
		unit: "次/分",
		mode: "discrete",
	},
	{
		key: "body_temperature",
		category: "vitals",
		name: "体温",
		unit: "°C",
		mode: "discrete",
	},
	{
		key: "blood_pressure_systolic",
		category: "vitals",
		name: "收缩压",
		unit: "mmHg",
		mode: "discrete",
	},
	{
		key: "blood_pressure_diastolic",
		category: "vitals",
		name: "舒张压",
		unit: "mmHg",
		mode: "discrete",
	},
	{
		key: "blood_glucose",
		category: "vitals",
		name: "血糖",
		unit: "mmol/L",
		mode: "discrete",
	},
	// body
	{
		key: "body_mass",
		category: "body",
		name: "体重",
		unit: "kg",
		mode: "discrete",
	},
	{
		key: "body_fat_percentage",
		category: "body",
		name: "体脂率",
		unit: "%",
		mode: "discrete",
	},
	{ key: "bmi", category: "body", name: "BMI", unit: "", mode: "discrete" },
	{
		key: "lean_body_mass",
		category: "body",
		name: "去脂体重",
		unit: "kg",
		mode: "discrete",
	},
	{
		key: "height",
		category: "body",
		name: "身高",
		unit: "cm",
		mode: "discrete",
	},
	{
		key: "waist_circumference",
		category: "body",
		name: "腰围",
		unit: "cm",
		mode: "discrete",
	},
	{
		key: "vo2_max",
		category: "body",
		name: "最大摄氧量",
		unit: "mL/kg/min",
		mode: "discrete",
	},
	// nutrition
	{
		key: "dietary_water",
		category: "nutrition",
		name: "饮水量",
		unit: "mL",
		mode: "sum",
	},
	{
		key: "dietary_energy",
		category: "nutrition",
		name: "膳食热量",
		unit: "kcal",
		mode: "sum",
	},
	{
		key: "dietary_protein",
		category: "nutrition",
		name: "蛋白质",
		unit: "g",
		mode: "sum",
	},
	{
		key: "dietary_carbohydrates",
		category: "nutrition",
		name: "碳水化合物",
		unit: "g",
		mode: "sum",
	},
	{
		key: "dietary_fat_total",
		category: "nutrition",
		name: "脂肪",
		unit: "g",
		mode: "sum",
	},
	{
		key: "dietary_fiber",
		category: "nutrition",
		name: "膳食纤维",
		unit: "g",
		mode: "sum",
	},
	{
		key: "dietary_caffeine",
		category: "nutrition",
		name: "咖啡因",
		unit: "mg",
		mode: "sum",
	},
	{
		key: "alcoholic_beverages",
		category: "nutrition",
		name: "酒精饮品",
		unit: "杯",
		mode: "sum",
	},
	// hearing_mobility
	{
		key: "environmental_audio_exposure",
		category: "hearing_mobility",
		name: "环境音量",
		unit: "dB",
		mode: "discrete",
	},
	{
		key: "headphone_audio_exposure",
		category: "hearing_mobility",
		name: "耳机音量",
		unit: "dB",
		mode: "discrete",
	},
	{
		key: "walking_speed",
		category: "hearing_mobility",
		name: "步行速度",
		unit: "m/s",
		mode: "discrete",
	},
	{
		key: "walking_step_length",
		category: "hearing_mobility",
		name: "步长",
		unit: "cm",
		mode: "discrete",
	},
	{
		key: "walking_asymmetry_percentage",
		category: "hearing_mobility",
		name: "步态不对称性",
		unit: "%",
		mode: "discrete",
	},
	{
		key: "walking_double_support_percentage",
		category: "hearing_mobility",
		name: "双足支撑占比",
		unit: "%",
		mode: "discrete",
	},
	{
		key: "apple_walking_steadiness",
		category: "hearing_mobility",
		name: "步行稳定性",
		unit: "%",
		mode: "discrete",
	},
	{
		key: "six_minute_walk_test_distance",
		category: "hearing_mobility",
		name: "6 分钟步行距离",
		unit: "m",
		mode: "discrete",
	},
	// mindfulness
	{
		key: "mindful_minutes",
		category: "mindfulness",
		name: "正念时长",
		unit: "min",
		mode: "sum",
	},
	{
		key: "stress_score",
		category: "mindfulness",
		name: "压力指数",
		unit: "分",
		mode: "discrete",
	},
] as const;

export const METRIC_MAP = new Map<string, MetricMeta>(
	METRICS.map((m) => [m.key, m]),
);

export const ACTIVITY_LABELS: Record<string, string> = {
	running: "户外跑步",
	indoor_running: "室内跑步",
	walking: "步行",
	cycling: "户外骑行",
	indoor_cycling: "室内骑行",
	traditional_strength_training: "力量训练",
	functional_strength_training: "功能性力量训练",
	swimming: "游泳",
	hiit: "高强度间歇训练",
	yoga: "瑜伽",
	hiking: "徒步",
	rowing: "划船",
	elliptical: "椭圆机",
	badminton: "羽毛球",
	basketball: "篮球",
	tennis: "网球",
	other: "其他运动",
};

export function isCategoryId(value: string): value is CategoryId {
	return CATEGORY_SET.has(value);
}

export function sanitizeCategories(input: unknown): CategoryId[] {
	if (!Array.isArray(input)) return [];
	const out: CategoryId[] = [];
	const seen = new Set<string>();
	for (const item of input) {
		if (typeof item === "string" && isCategoryId(item) && !seen.has(item)) {
			seen.add(item);
			out.push(item);
		}
	}
	return out;
}

export function parseJsonCategories(jsonText: string): CategoryId[] {
	try {
		return sanitizeCategories(JSON.parse(jsonText));
	} catch {
		return [];
	}
}

export function metricCategoryOf(metric: string): CategoryId | null {
	return METRIC_MAP.get(metric)?.category ?? null;
}

export function categoryNameOf(id: CategoryId): string {
	return CATEGORY_MAP.get(id)?.name ?? id;
}

export const WEARABLE_PROVIDER_NAMES: Record<string, string> = {
	oppo: "OPPO 健康",
	huawei: "华为运动健康",
	xiaomi: "小米运动健康",
	garmin: "Garmin Connect",
	oura: "Oura",
};

export function normalizeProviderSlug(
	provider: string | null | undefined,
): string | null {
	if (!provider) return null;
	const slug = provider.trim().toLowerCase();
	return /^[a-z0-9_-]{2,32}$/.test(slug) ? slug : null;
}

export function formatDataOrigin(
	provider: string | null | undefined,
	sourceName?: string | null,
): import("./types.ts").DataOrigin | null {
	const slug = normalizeProviderSlug(provider);
	if (!slug) return null;
	const cleanName = sourceName?.trim() || WEARABLE_PROVIDER_NAMES[slug] || slug;
	return {
		isThirdParty: true,
		provider: slug,
		sourceName: cleanName,
	};
}

export function parseSupplementOrigins(
	jsonText: string | null | undefined,
): Record<string, import("./types.ts").DataOrigin> {
	if (!jsonText) return {};
	try {
		const parsed = JSON.parse(jsonText);
		if (!parsed || typeof parsed !== "object" || Array.isArray(parsed)) {
			return {};
		}
		const out: Record<string, import("./types.ts").DataOrigin> = {};
		for (const [field, val] of Object.entries(
			parsed as Record<string, unknown>,
		)) {
			if (!val || typeof val !== "object" || Array.isArray(val)) continue;
			const obj = val as Record<string, unknown>;
			const origin = formatDataOrigin(
				typeof obj.provider === "string" ? obj.provider : null,
				typeof obj.sourceName === "string" ? obj.sourceName : null,
			);
			if (origin) out[field] = origin;
		}
		return out;
	} catch {
		return {};
	}
}

export function sanitizeWearableSources(
	input: unknown,
): import("./types.ts").WearableSourceStatus[] {
	if (!Array.isArray(input)) return [];
	const out: import("./types.ts").WearableSourceStatus[] = [];
	for (const item of input) {
		if (!item || typeof item !== "object" || Array.isArray(item)) continue;
		const obj = item as Record<string, unknown>;
		const slug = normalizeProviderSlug(
			typeof obj.provider === "string" ? obj.provider : null,
		);
		if (!slug) continue;
		const status =
			obj.status === "connected" ||
			obj.status === "expired" ||
			obj.status === "error"
				? obj.status
				: "connected";
		out.push({
			provider: slug,
			sourceName:
				(typeof obj.sourceName === "string" && obj.sourceName.trim()) ||
				WEARABLE_PROVIDER_NAMES[slug] ||
				slug,
			accountLabel:
				typeof obj.accountLabel === "string" && obj.accountLabel.trim()
					? obj.accountLabel.trim().slice(0, 64)
					: null,
			status,
			connectedAt:
				typeof obj.connectedAt === "number" && Number.isFinite(obj.connectedAt)
					? Math.round(obj.connectedAt)
					: 0,
			lastSyncAt:
				typeof obj.lastSyncAt === "number" && Number.isFinite(obj.lastSyncAt)
					? Math.round(obj.lastSyncAt)
					: null,
		});
	}
	return out;
}

export function parseWearableSources(
	jsonText: string | null | undefined,
): import("./types.ts").WearableSourceStatus[] {
	if (!jsonText) return [];
	try {
		return sanitizeWearableSources(JSON.parse(jsonText));
	} catch {
		return [];
	}
}
