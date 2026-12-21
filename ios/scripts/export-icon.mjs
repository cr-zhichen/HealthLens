import { mkdirSync, readdirSync, readFileSync, writeFileSync } from "node:fs";
import { dirname, join, resolve } from "node:path";
import { fileURLToPath } from "node:url";
import { deflateSync } from "node:zlib";
import { Resvg } from "@resvg/resvg-js";

const SCRIPT_DIR = dirname(fileURLToPath(import.meta.url));
const ICONS_DIR = resolve(SCRIPT_DIR, "../design/icons");
const APP_ICON_DIR = resolve(
	SCRIPT_DIR,
	"../HealthLens/Assets.xcassets/AppIcon.appiconset",
);

const CRC_TABLE = new Uint32Array(256).map((_, n) => {
	let c = n;
	for (let k = 0; k < 8; k++) {
		c = c & 1 ? 0xedb88320 ^ (c >>> 1) : c >>> 1;
	}
	return c >>> 0;
});

function crc32(buf) {
	let c = 0xffffffff;
	for (const b of buf) {
		c = CRC_TABLE[(c ^ b) & 0xff] ^ (c >>> 8);
	}
	return (c ^ 0xffffffff) >>> 0;
}

function pngChunk(type, data) {
	const len = Buffer.alloc(4);
	len.writeUInt32BE(data.length, 0);
	const td = Buffer.concat([Buffer.from(type, "ascii"), data]);
	const crc = Buffer.alloc(4);
	crc.writeUInt32BE(crc32(td), 0);
	return Buffer.concat([len, td, crc]);
}

/** 将 RGBA 渲染结果重新编码为 App Store 要求的 24-bit 无 Alpha 通道 RGB PNG。 */
function renderOpaquePng(svg, size = 1024) {
	const rendered = new Resvg(svg, {
		fitTo: { mode: "width", value: size },
	}).render();
	const { width, height, pixels } = rendered;
	const rowBytes = width * 3 + 1;
	const raw = Buffer.alloc(rowBytes * height);
	for (let y = 0; y < height; y++) {
		raw[y * rowBytes] = 0;
		for (let x = 0; x < width; x++) {
			const src = (y * width + x) * 4;
			const dst = y * rowBytes + 1 + x * 3;
			raw[dst] = pixels[src];
			raw[dst + 1] = pixels[src + 1];
			raw[dst + 2] = pixels[src + 2];
		}
	}
	const ihdr = Buffer.alloc(13);
	ihdr.writeUInt32BE(width, 0);
	ihdr.writeUInt32BE(height, 4);
	ihdr[8] = 8;
	ihdr[9] = 2; // Truecolor RGB (no alpha)
	ihdr[10] = 0;
	ihdr[11] = 0;
	ihdr[12] = 0;
	return Buffer.concat([
		Buffer.from([137, 80, 78, 71, 13, 10, 26, 10]),
		pngChunk("IHDR", ihdr),
		pngChunk("IDAT", deflateSync(raw, { level: 9 })),
		pngChunk("IEND", Buffer.alloc(0)),
	]);
}

const args = process.argv.slice(2);
const selected = args.find((a) => !a.startsWith("--")) ?? "01-ink-pulse";
const previewIdx = args.indexOf("--all-previews");
const previewDir = previewIdx >= 0 ? args[previewIdx + 1] : null;

const svgPath = join(ICONS_DIR, `${selected}.svg`);
const svgContent = readFileSync(svgPath, "utf8");

mkdirSync(APP_ICON_DIR, { recursive: true });
writeFileSync(join(APP_ICON_DIR, "AppIcon.png"), renderOpaquePng(svgContent));
writeFileSync(
	join(APP_ICON_DIR, "Contents.json"),
	`${JSON.stringify(
		{
			images: [
				{
					filename: "AppIcon.png",
					idiom: "universal",
					platform: "ios",
					size: "1024x1024",
				},
			],
			info: { author: "xcode", version: 1 },
		},
		null,
		2,
	)}\n`,
);
console.log(`Exported ${selected}.svg -> ${join(APP_ICON_DIR, "AppIcon.png")}`);

if (previewDir) {
	mkdirSync(previewDir, { recursive: true });
	const files = readdirSync(ICONS_DIR)
		.filter((f) => f.endsWith(".svg"))
		.sort();
	for (const file of files) {
		const num = file.slice(0, 2);
		const out = join(previewDir, `svg-icon-${num}.png`);
		writeFileSync(
			out,
			renderOpaquePng(readFileSync(join(ICONS_DIR, file), "utf8")),
		);
		console.log(`Preview: ${file} -> ${out}`);
	}
}
