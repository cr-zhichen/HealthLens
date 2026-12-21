export function escapeHtml(input: string): string {
	return input
		.replace(/&/g, "&amp;")
		.replace(/</g, "&lt;")
		.replace(/>/g, "&gt;")
		.replace(/"/g, "&quot;")
		.replace(/'/g, "&#39;");
}

export function formatDurationSec(sec: number): string {
	const totalMin = Math.max(0, Math.round(sec / 60));
	const h = Math.floor(totalMin / 60);
	const m = totalMin % 60;
	if (h === 0) return `${m} 分钟`;
	return `${h} 小时 ${m} 分`;
}

export function formatShortHm(sec: number): string {
	const totalMin = Math.max(0, Math.round(sec / 60));
	const h = Math.floor(totalMin / 60);
	const m = totalMin % 60;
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

export function buildLineChart(
	vals: number[],
	labels: string[],
	baseLow: number | null,
	baseHigh: number | null,
	color: string,
	height = 170,
): string {
	if (vals.length === 0) {
		return `<div class="empty-box" style="padding:28px 12px">暂无趋势数据</div>`;
	}
	const w = 640;
	const h = height;
	const padL = 42;
	const padR = 14;
	const padT = 14;
	const padB = 26;
	const allVals = [...vals];
	if (baseLow !== null) allVals.push(baseLow);
	if (baseHigh !== null) allVals.push(baseHigh);
	const rawMin = Math.min(...allVals);
	const rawMax = Math.max(...allVals);
	const minV = rawMin === rawMax ? rawMin * 0.9 : rawMin * 0.94;
	const maxV = rawMin === rawMax ? rawMax * 1.1 || 10 : rawMax * 1.05;
	const span = maxV - minV || 1;
	const xOf = (i: number) =>
		vals.length === 1
			? (padL + w - padR) / 2
			: padL + (i / (vals.length - 1)) * (w - padL - padR);
	const yOf = (v: number) => padT + (1 - (v - minV) / span) * (h - padT - padB);
	const pts = vals
		.map((v, i) => `${xOf(i).toFixed(1)},${yOf(v).toFixed(1)}`)
		.join(" ");

	const baselineRect =
		baseLow !== null && baseHigh !== null
			? `<rect x="${padL}" y="${yOf(baseHigh).toFixed(1)}" width="${w - padL - padR}" height="${Math.max(2, yOf(baseLow) - yOf(baseHigh)).toFixed(1)}" fill="${color}" opacity="0.11" rx="3"/>`
			: "";

	const pickedLabels: Array<{ idx: number; text: string }> = [];
	const maxTicks = Math.min(labels.length, 6);
	for (let t = 0; t < maxTicks; t++) {
		const idx =
			maxTicks === 1
				? 0
				: Math.round((t / (maxTicks - 1)) * (labels.length - 1));
		pickedLabels.push({ idx, text: labels[idx] ?? "" });
	}
	const labelSvg = pickedLabels
		.map((item, i) => {
			const x = xOf(item.idx);
			const anchor =
				i === 0 ? "start" : i === pickedLabels.length - 1 ? "end" : "middle";
			return `<text x="${x.toFixed(1)}" y="${h - 6}" text-anchor="${anchor}" fill="var(--muted)" font-size="11">${escapeHtml(item.text)}</text>`;
		})
		.join("");

	const dots =
		vals.length <= 32
			? vals
					.map(
						(v, i) =>
							`<circle cx="${xOf(i).toFixed(1)}" cy="${yOf(v).toFixed(1)}" r="3" fill="var(--surface)" stroke="${color}" stroke-width="2"/>`,
					)
					.join("")
			: "";

	return `
		<svg viewBox="0 0 ${w} ${h}" style="width:100%;height:auto;display:block">
			${baselineRect}
			<line x1="${padL}" y1="${yOf(maxV).toFixed(1)}" x2="${w - padR}" y2="${yOf(maxV).toFixed(1)}" stroke="var(--border)" stroke-dasharray="3 3"/>
			<line x1="${padL}" y1="${yOf((minV + maxV) / 2).toFixed(1)}" x2="${w - padR}" y2="${yOf((minV + maxV) / 2).toFixed(1)}" stroke="var(--border)" stroke-dasharray="3 3"/>
			<line x1="${padL}" y1="${yOf(minV).toFixed(1)}" x2="${w - padR}" y2="${yOf(minV).toFixed(1)}" stroke="var(--border)"/>
			<text x="2" y="${(yOf(maxV) + 4).toFixed(1)}" fill="var(--muted)" font-size="10.5">${Math.round(maxV)}</text>
			<text x="2" y="${(yOf(minV) + 4).toFixed(1)}" fill="var(--muted)" font-size="10.5">${Math.round(minV)}</text>
			<polyline fill="none" stroke="${color}" stroke-width="2.2" stroke-linecap="round" stroke-linejoin="round" points="${pts}"/>
			${dots}
			${labelSvg}
		</svg>
	`;
}
