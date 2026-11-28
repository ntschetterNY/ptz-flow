// Writes the plugin's static pictures (action-list icons and default key images) from src/render.ts,
// and the PNG plugin icon. Run with: npm run icons   (Node 22.6+; PNGs need Playwright's Chromium).
import { mkdirSync, writeFileSync } from "node:fs";
import { createRequire } from "node:module";
import path from "node:path";
import url from "node:url";

const root = path.resolve(path.dirname(url.fileURLToPath(import.meta.url)), "..");
const r = await import(path.join(root, "src/render.ts"));
const imgs = path.join(root, "io.github.ntschetterny.ptzflow.sdPlugin/imgs");
mkdirSync(path.join(imgs, "actions"), { recursive: true });
mkdirSync(path.join(imgs, "plugin"), { recursive: true });
const write = (rel, text) => writeFileSync(path.join(imgs, rel), text);

const actions = {
	scene: { list: "scene", key: r.textKey({ caption: "Scene", name: "Ecamm Scene", look: "idle" }) },
	preset: { list: "preset", key: r.shotKey({ badge: "1", name: "Preset", look: "idle" }) },
	move: { list: "move", key: r.shotKey({ badge: "▶", name: "Move", look: "idle" }) },
	tracking: { list: "track", key: r.iconKey({ icon: "track", label: "Track", look: "idle", accent: r.COLORS.tracking }) },
	stop: { list: "stop", key: r.iconKey({ icon: "stop", label: "Stop", look: "idle" }) },
	focus: { list: "focus", key: r.iconKey({ icon: "focus", label: "Refocus", look: "idle" }) },
	power: { list: "power", key: r.iconKey({ icon: "power", label: "Camera", look: "idle" }) },
	nudge: { list: "right", key: r.iconKey({ icon: "right", label: "Pan right", look: "idle" }) },
	dial: { list: "dial", key: r.iconKey({ icon: "dial", label: "PTZ", look: "idle" }) },
};
for (const [name, a] of Object.entries(actions)) {
	write(`actions/${name}.svg`, r.listIcon(a.list, 40));
	write(`actions/${name}-key.svg`, a.key);
}
write("plugin/category.svg", r.listIcon("camera", 56));

// Plugin icon (must be PNG, 256 and 512): a camera on the app's dark tile with an amber glide arc.
const tile = `<svg xmlns="http://www.w3.org/2000/svg" width="512" height="512" viewBox="0 0 144 144">
<rect width="144" height="144" rx="30" fill="${r.COLORS.bg}"/>
<path d="M22 108 C48 52 96 52 122 108" fill="none" stroke="${r.COLORS.running}" stroke-width="7" stroke-linecap="round"/>
<g transform="translate(76 62) scale(0.9)">${'<rect x="-30" y="-18" width="42" height="36" rx="7" fill="#ffffff"/><path d="M14 -6 L30 -16 V16 L14 6 Z" fill="#ffffff"/>'}</g>
</svg>`;
write("plugin/icon.svg", tile);
try {
	const { chromium } = await import("playwright").catch(() => createRequire(import.meta.url)("playwright"));
	const browser = await chromium.launch();
	for (const [file, px] of [["icon.png", 256], ["icon@2x.png", 512]]) {
		const page = await browser.newPage({ viewport: { width: px, height: px }, deviceScaleFactor: 1 });
		await page.setContent(`<html><body style="margin:0;background:transparent">${tile.replace('width="512" height="512"', `width="${px}" height="${px}"`)}</body></html>`);
		await page.screenshot({ path: path.join(imgs, "plugin", file), omitBackground: true });
		await page.close();
	}
	await browser.close();
} catch (err) {
	console.warn(`Skipped PNG plugin icon (${err.message}). The existing PNGs are kept.`);
}
console.log("Icons written to", imgs);
