import { BarChart, LineChart } from "echarts/charts";
import {
	GridComponent,
	MarkAreaComponent,
	TooltipComponent,
} from "echarts/components";
import type { EChartsCoreOption, EChartsType } from "echarts/core";
import * as echarts from "echarts/core";
import { SVGRenderer } from "echarts/renderers";

echarts.use([
	LineChart,
	BarChart,
	GridComponent,
	TooltipComponent,
	MarkAreaComponent,
	SVGRenderer,
]);

export function escapeHtml(input: string): string {
	return input
		.replace(/&/g, "&amp;")
		.replace(/</g, "&lt;")
		.replace(/>/g, "&gt;")
		.replace(/"/g, "&quot;")
		.replace(/'/g, "&#39;");
}

export function formatDurationMin(totalMin: number): string {
	const safe = Math.max(0, Math.round(totalMin));
	const h = Math.floor(safe / 60);
	const m = safe % 60;
	if (h === 0) return `${m} 分钟`;
	return `${h} 小时 ${m} 分`;
}

export function formatShortHmMin(totalMin: number): string {
	const safe = Math.max(0, Math.round(totalMin));
	const h = Math.floor(safe / 60);
	const m = safe % 60;
	return h > 0 ? `${h}h${String(m).padStart(2, "0")}m` : `${m}m`;
}

export function formatClock(epochMs: number): string {
	const d = new Date(epochMs);
	return `${String(d.getHours()).padStart(2, "0")}:${String(d.getMinutes()).padStart(2, "0")}`;
}

export function formatDateTimeShort(epochMs: number): string {
	const d = new Date(epochMs);
	const mm = String(d.getMonth() + 1).padStart(2, "0");
	const dd = String(d.getDate()).padStart(2, "0");
	return `${mm}-${dd} ${formatClock(epochMs)}`;
}

export function formatDateYmd(epochMs: number): string {
	const d = new Date(epochMs);
	const y = d.getFullYear();
	const m = String(d.getMonth() + 1).padStart(2, "0");
	const day = String(d.getDate()).padStart(2, "0");
	return `${y}-${m}-${day}`;
}

export function formatPace(secPerKm: number | null): string {
	if (!secPerKm || secPerKm <= 0) return "—";
	const min = Math.floor(secPerKm / 60);
	const sec = Math.round(secPerKm % 60);
	return `${min}'${String(sec).padStart(2, "0")}"/公里`;
}

export function formatBytes(bytes: number): string {
	if (bytes < 1024) return `${bytes} B`;
	if (bytes < 1024 * 1024) return `${(bytes / 1024).toFixed(1)} KB`;
	return `${(bytes / (1024 * 1024)).toFixed(1)} MB`;
}

// 统一管理页面中所有 ECharts 实例的尺寸自适应、深浅色同步与销毁
interface ManagedChart {
	el: HTMLElement;
	instance: EChartsType;
	buildOption: () => EChartsCoreOption;
	lastWidth: number;
	lastHeight: number;
}

const activeCharts = new Map<HTMLElement, ManagedChart>();

const chartResizeObserver =
	typeof ResizeObserver !== "undefined"
		? new ResizeObserver((entries) => {
				for (const entry of entries) {
					const target = entry.target as HTMLElement;
					const managed = activeCharts.get(target);
					if (!managed || managed.instance.isDisposed()) continue;
					const width = Math.round(target.clientWidth);
					const height = Math.round(target.clientHeight);
					if (
						width <= 0 ||
						height <= 0 ||
						(width === managed.lastWidth && height === managed.lastHeight)
					) {
						continue;
					}
					managed.lastWidth = width;
					managed.lastHeight = height;
					managed.instance.resize();
				}
			})
		: null;

if (typeof window !== "undefined" && window.matchMedia) {
	window
		.matchMedia("(prefers-color-scheme: dark)")
		.addEventListener("change", () => {
			for (const managed of activeCharts.values()) {
				if (!managed.instance.isDisposed()) {
					managed.instance.setOption(managed.buildOption(), true);
				}
			}
		});
}

function cssVar(name: string, fallback: string): string {
	const v = getComputedStyle(document.documentElement)
		.getPropertyValue(name)
		.trim();
	return v || fallback;
}

function chartPalette() {
	return {
		text: cssVar("--text", "#18181b"),
		muted: cssVar("--muted", "#71717a"),
		border: cssVar("--border", "#e4e4e7"),
		borderStrong: cssVar("--border-strong", "#d4d4d8"),
		surface: cssVar("--surface", "#ffffff"),
		accent: cssVar("--accent", "#18181b"),
		sleepDeep: cssVar("--sleep-deep", "#4f46e5"),
		sleepRem: cssVar("--sleep-rem", "#0ea5e9"),
		sleepCore: cssVar("--sleep-core", "#60a5fa"),
		sleepAwake: cssVar("--sleep-awake", "#f59e0b"),
		sleepNap: cssVar("--sleep-nap", "#0d9488"),
		heart: cssVar("--heart", "#e11d48"),
		recovery: cssVar("--recovery", "#10b981"),
	};
}

function resolveColor(color: string): string {
	const match = /^var\((--[^)]+)\)$/.exec(color.trim());
	if (match?.[1]) {
		return cssVar(match[1], "#18181b");
	}
	return color;
}

function mountChart(
	el: HTMLElement,
	buildOption: () => EChartsCoreOption,
): EChartsType {
	const existing = activeCharts.get(el);
	if (existing && !existing.instance.isDisposed()) {
		existing.buildOption = buildOption;
		existing.instance.setOption(buildOption(), true);
		return existing.instance;
	}
	const instance = echarts.init(el, undefined, { renderer: "svg" });
	const managed: ManagedChart = {
		el,
		instance,
		buildOption,
		lastWidth: Math.round(el.clientWidth),
		lastHeight: Math.round(el.clientHeight),
	};
	activeCharts.set(el, managed);
	chartResizeObserver?.observe(el);
	instance.setOption(buildOption(), true);
	return instance;
}

export function disposeChartsIn(root: HTMLElement): void {
	for (const [el, managed] of [...activeCharts.entries()]) {
		if (!root.contains(el) && el.isConnected) continue;
		if (root.contains(el) || !el.isConnected) {
			chartResizeObserver?.unobserve(el);
			if (!managed.instance.isDisposed()) {
				managed.instance.dispose();
			}
			activeCharts.delete(el);
		}
	}
}

export function mountTrendLineChart(
	el: HTMLElement,
	opts: {
		dates: string[];
		labels: string[];
		values: number[];
		unit: string;
		seriesName: string;
		color: string;
		baseLow: number | null;
		baseHigh: number | null;
		compact?: boolean;
	},
): void {
	const {
		dates,
		labels,
		values,
		unit,
		seriesName,
		color,
		baseLow,
		baseHigh,
		compact = false,
	} = opts;
	mountChart(el, () => {
		const p = chartPalette();
		const stroke = resolveColor(color);
		const allNums = [...values];
		if (baseLow !== null) allNums.push(baseLow);
		if (baseHigh !== null) allNums.push(baseHigh);
		const rawMin = Math.min(...allNums);
		const rawMax = Math.max(...allNums);
		const pad =
			rawMin === rawMax
				? Math.max(Math.abs(rawMax) < 5 ? 0.5 : 2, Math.abs(rawMax) * 0.12)
				: (rawMax - rawMin) * 0.14;
		const flooredMin = Math.floor((rawMin - pad) * 10) / 10;
		const yMin = rawMin < 0 ? flooredMin : Math.max(0, flooredMin);
		const yMax = Math.ceil((rawMax + pad) * 10) / 10;

		return {
			animation: false,
			grid: compact
				? { top: 10, right: 10, bottom: 24, left: 36 }
				: { top: 16, right: 14, bottom: 28, left: 46 },
			tooltip: {
				trigger: "axis",
				confine: true,
				backgroundColor: p.surface,
				borderColor: p.border,
				borderWidth: 1,
				textStyle: { color: p.text, fontSize: 12 },
				axisPointer: {
					type: "line",
					lineStyle: { color: p.borderStrong, width: 1, type: "dashed" },
				},
				formatter: (params: unknown) => {
					const list = Array.isArray(params) ? params : [params];
					const first = list[0] as
						| { dataIndex?: number; value?: number }
						| undefined;
					const idx = first?.dataIndex ?? 0;
					const dateLabel = dates[idx] ?? labels[idx] ?? "";
					const val = first?.value;
					const unitSuffix = unit ? ` ${escapeHtml(unit)}` : "";
					return `<div style="font-weight:600;margin-bottom:2px">${escapeHtml(dateLabel)}</div><div style="color:${p.muted}">${escapeHtml(seriesName)}：<strong style="color:${p.text}">${val ?? "—"}</strong>${unitSuffix}</div>`;
				},
			},
			xAxis: {
				type: "category",
				boundaryGap: false,
				data: labels,
				axisLine: { lineStyle: { color: p.border } },
				axisTick: { show: false },
				axisLabel: {
					color: p.muted,
					fontSize: 11,
					hideOverlap: true,
				},
			},
			yAxis: {
				type: "value",
				min: yMin,
				max: yMax,
				splitNumber: compact ? 3 : 4,
				axisLine: { show: false },
				axisTick: { show: false },
				splitLine: { lineStyle: { color: p.border, type: "dashed" } },
				axisLabel: {
					color: p.muted,
					fontSize: 11,
					formatter: (val: number) =>
						val >= 10000
							? `${(val / 1000).toFixed(0)}k`
							: val >= 1000
								? `${(val / 1000).toFixed(1)}k`
								: `${Math.round(val * 10) / 10}`,
				},
			},
			series: [
				{
					name: seriesName,
					type: "line",
					smooth: 0.25,
					showSymbol: values.length <= 28,
					symbol: "circle",
					symbolSize: values.length <= 12 ? 6 : 4.5,
					data: values,
					itemStyle: {
						color: stroke,
						borderColor: p.surface,
						borderWidth: 1.5,
					},
					lineStyle: { color: stroke, width: 2.2 },
					areaStyle: {
						color: {
							type: "linear",
							x: 0,
							y: 0,
							x2: 0,
							y2: 1,
							colorStops: [
								{ offset: 0, color: stroke },
								{ offset: 1, color: stroke },
							],
						},
						opacity: 0.09,
					},
					markArea:
						baseLow !== null && baseHigh !== null
							? {
									silent: true,
									itemStyle: { color: stroke, opacity: 0.1 },
									data: [[{ yAxis: baseLow }, { yAxis: baseHigh }]],
								}
							: undefined,
				},
			],
		};
	});
}

export function mountStepsBarChart(
	el: HTMLElement,
	days: Array<{ date: string; steps: number }>,
): void {
	mountChart(el, () => {
		const p = chartPalette();
		return {
			animationDuration: 220,
			grid: { top: 10, right: 6, bottom: 22, left: 36 },
			tooltip: {
				trigger: "axis",
				confine: true,
				backgroundColor: p.surface,
				borderColor: p.border,
				borderWidth: 1,
				textStyle: { color: p.text, fontSize: 12 },
				axisPointer: { type: "none" },
				formatter: (params: unknown) => {
					const list = Array.isArray(params) ? params : [params];
					const first = list[0] as
						| { dataIndex?: number; value?: number }
						| undefined;
					const idx = first?.dataIndex ?? 0;
					const item = days[idx];
					if (!item) return "";
					return `<div style="font-weight:600;margin-bottom:2px">${escapeHtml(item.date)}</div><div style="color:${p.muted}">步数：<strong style="color:${p.text}">${item.steps.toLocaleString()}</strong> 步</div>`;
				},
			},
			xAxis: {
				type: "category",
				data: days.map((d) => d.date.slice(8)),
				axisLine: { show: false },
				axisTick: { show: false },
				axisLabel: { color: p.muted, fontSize: 11 },
			},
			yAxis: {
				type: "value",
				splitNumber: 2,
				axisLine: { show: false },
				axisTick: { show: false },
				splitLine: { lineStyle: { color: p.border, type: "dashed" } },
				axisLabel: {
					color: p.muted,
					fontSize: 10.5,
					formatter: (val: number) =>
						val === 0
							? "0"
							: val >= 1000
								? `${Math.round((val / 1000) * 10) / 10}k`
								: `${val}`,
				},
			},
			series: [
				{
					type: "bar",
					barMaxWidth: 24,
					data: days.map((d, i) => ({
						value: d.steps,
						itemStyle: {
							color: i === days.length - 1 ? p.accent : p.borderStrong,
							borderRadius: [5, 5, 0, 0],
						},
					})),
				},
			],
		};
	});
}

export function mountSleepStagesChart(
	el: HTMLElement,
	nights: Array<{
		date: string;
		deepMin: number;
		remMin: number;
		coreMin: number;
		awakeMin: number;
		asleepMin: number;
		startAt?: number;
		endAt?: number;
		avgHr?: number | null;
		minHr?: number | null;
		naps?: Array<{
			startAt: number;
			endAt: number;
			asleepMin: number;
			avgHr?: number | null;
			minHr?: number | null;
		}>;
	}>,
): void {
	const ordered = [...nights].reverse();
	const formatHrText = (
		avgHr?: number | null,
		minHr?: number | null,
	): string => {
		if (avgHr != null && minHr != null) {
			return `${Math.round(avgHr)} / ${Math.round(minHr)} bpm`;
		}
		if (avgHr != null) return `${Math.round(avgHr)} bpm`;
		return "";
	};
	mountChart(el, () => {
		const p = chartPalette();
		return {
			animationDuration: 220,
			grid: { top: 8, right: 14, bottom: 24, left: 46 },
			tooltip: {
				trigger: "axis",
				axisPointer: { type: "shadow" },
				confine: true,
				backgroundColor: p.surface,
				borderColor: p.border,
				borderWidth: 1,
				textStyle: { color: p.text, fontSize: 12 },
				formatter: (params: unknown) => {
					const list = Array.isArray(params) ? params : [params];
					const first = list[0] as { dataIndex?: number } | undefined;
					const n = ordered[first?.dataIndex ?? 0];
					if (!n) return "";
					const windowStr =
						n.startAt && n.endAt
							? ` · ${formatClock(n.startAt)}→${formatClock(n.endAt)}`
							: "";
					const primaryHr = formatHrText(n.avgHr, n.minHr);
					const primaryHrLine = primaryHr
						? `<div style="color:${p.muted};margin-top:2px">夜间心率：${escapeHtml(primaryHr)}</div>`
						: "";
					const napLines = (n.naps ?? [])
						.map((nap) => {
							const napHr = formatHrText(nap.avgHr, nap.minHr);
							const napHrPart = napHr ? ` · 心率 ${escapeHtml(napHr)}` : "";
							return `<div style="margin-top:3px;color:${p.muted}"><span style="display:inline-block;width:7px;height:7px;border-radius:2px;background:${p.sleepNap};margin-right:5px;vertical-align:middle"></span>小睡 ${formatClock(nap.startAt)}→${formatClock(nap.endAt)}：<strong style="color:${p.text}">${formatDurationMin(nap.asleepMin)}</strong>${napHrPart}</div>`;
						})
						.join("");
					return `<div style="font-weight:600;margin-bottom:4px">${escapeHtml(n.date)}${escapeHtml(windowStr)}</div>
						<div>夜间主睡眠：<strong>${formatDurationMin(n.asleepMin)}</strong></div>
						<div style="color:${p.muted};margin-top:2px">深睡 ${formatShortHmMin(n.deepMin)} · REM ${formatShortHmMin(n.remMin)} · 核心 ${formatShortHmMin(n.coreMin)} · 清醒 ${formatShortHmMin(n.awakeMin)}</div>${primaryHrLine}${napLines}`;
				},
			},
			xAxis: {
				type: "value",
				axisLine: { show: false },
				axisTick: { show: false },
				splitLine: { lineStyle: { color: p.border, type: "dashed" } },
				axisLabel: {
					color: p.muted,
					fontSize: 10.5,
					formatter: (val: number) => `${Math.round((val / 60) * 10) / 10}h`,
				},
			},
			yAxis: {
				type: "category",
				data: ordered.map((n) => n.date.slice(5)),
				axisLine: { show: false },
				axisTick: { show: false },
				axisLabel: { color: p.muted, fontSize: 11.5 },
			},
			series: [
				{
					name: "深睡",
					type: "bar",
					stack: "sleep",
					barMaxWidth: 14,
					itemStyle: { color: p.sleepDeep, borderRadius: [3, 0, 0, 3] },
					data: ordered.map((n) => n.deepMin),
				},
				{
					name: "REM",
					type: "bar",
					stack: "sleep",
					barMaxWidth: 14,
					itemStyle: { color: p.sleepRem },
					data: ordered.map((n) => n.remMin),
				},
				{
					name: "核心",
					type: "bar",
					stack: "sleep",
					barMaxWidth: 14,
					itemStyle: { color: p.sleepCore },
					data: ordered.map((n) => n.coreMin),
				},
				{
					name: "清醒",
					type: "bar",
					stack: "sleep",
					barMaxWidth: 14,
					itemStyle: { color: p.sleepAwake },
					data: ordered.map((n) => n.awakeMin),
				},
				{
					name: "小睡",
					type: "bar",
					stack: "sleep",
					barMaxWidth: 14,
					itemStyle: { color: p.sleepNap, borderRadius: [0, 3, 3, 0] },
					data: ordered.map((n) =>
						(n.naps ?? []).reduce((acc, nap) => acc + nap.asleepMin, 0),
					),
				},
			],
		};
	});
}

export function mountHrZonesChart(el: HTMLElement, zones: number[]): void {
	const zoneNames = ["热身", "燃脂", "有氧", "乳酸阈", "极限"];
	const zoneColors = ["#94a3b8", "#3b82f6", "#10b981", "#f59e0b", "#e11d48"];
	mountChart(el, () => {
		const p = chartPalette();
		return {
			animationDuration: 200,
			grid: { top: 6, right: 38, bottom: 6, left: 52 },
			tooltip: {
				trigger: "axis",
				axisPointer: { type: "none" },
				confine: true,
				backgroundColor: p.surface,
				borderColor: p.border,
				borderWidth: 1,
				textStyle: { color: p.text, fontSize: 12 },
				formatter: (params: unknown) => {
					const list = Array.isArray(params) ? params : [params];
					const first = list[0] as
						| { name?: string; value?: number }
						| undefined;
					return `${escapeHtml(first?.name ?? "")}：<strong>${first?.value ?? 0}%</strong>`;
				},
			},
			xAxis: {
				type: "value",
				max: 100,
				show: false,
			},
			yAxis: {
				type: "category",
				inverse: true,
				data: zoneNames,
				axisLine: { show: false },
				axisTick: { show: false },
				axisLabel: { color: p.muted, fontSize: 12 },
			},
			series: [
				{
					type: "bar",
					barWidth: 10,
					showBackground: true,
					backgroundStyle: { color: p.border, borderRadius: 5, opacity: 0.45 },
					label: {
						show: true,
						position: "right",
						color: p.muted,
						fontSize: 11.5,
						formatter: "{c}%",
					},
					data: zoneNames.map((_, i) => ({
						value: zones[i] ?? 0,
						itemStyle: { color: zoneColors[i], borderRadius: 5 },
					})),
				},
			],
		};
	});
}
