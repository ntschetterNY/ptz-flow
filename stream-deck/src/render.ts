/**
 * Key pictures, drawn as 144 x 144 SVG so they stay sharp on every Stream Deck model.
 * Kept to simple shapes and text (no filters or CSS) so Stream Deck's SVG renderer draws them faithfully.
 */

export const COLORS = {
	bg: "#16181d",
	panel: "#22252c",
	text: "#f2f3f5",
	dim: "#8b9099",
	live: "#e5484d", // on air
	running: "#f5a524", // gliding
	ready: "#30a46c", // arrived / selected
	tracking: "#3e8ef7",
	offline: "#5b6069",
} as const;

export type Look = "idle" | "live" | "running" | "ready" | "offline";

const SIZE = 144;

export function escapeXML(text: string): string {
	return text.replace(/[<>&"']/g, (c) => ({ "<": "&lt;", ">": "&gt;", "&": "&amp;", '"': "&quot;", "'": "&apos;" })[c]!);
}

/** Splits a name over up to `maxLines` lines of about `width` characters, shortening the last line with "…". */
export function wrap(text: string, width = 11, maxLines = 3): string[] {
	const words = text.trim().split(/\s+/).filter(Boolean);
	const lines: string[] = [];
	let line = "";
	for (const word of words) {
		const candidate = line ? `${line} ${word}` : word;
		if (candidate.length <= width || !line) {
			line = candidate;
		} else {
			lines.push(line);
			line = word;
		}
	}
	if (line) lines.push(line);
	const out = lines.slice(0, maxLines).map((l) => (l.length > width + 2 ? `${l.slice(0, width)}…` : l));
	if (lines.length > maxLines) out[maxLines - 1] = `${out[maxLines - 1]!.replace(/…$/, "").slice(0, width - 1)}…`;
	return out;
}

export function toDataURL(svg: string): string {
	return `data:image/svg+xml;charset=utf8,${encodeURIComponent(svg)}`;
}

function svg(body: string): string {
	return `<svg xmlns="http://www.w3.org/2000/svg" xmlns:xlink="http://www.w3.org/1999/xlink" width="${SIZE}" height="${SIZE}" viewBox="0 0 ${SIZE} ${SIZE}">${body}</svg>`;
}

function lookColor(look: Look): string | null {
	switch (look) {
		case "live":
			return COLORS.live;
		case "running":
			return COLORS.running;
		case "ready":
			return COLORS.ready;
		default:
			return null;
	}
}

function frame(look: Look): string {
	const color = lookColor(look);
	return color ? `<rect x="4" y="4" width="136" height="136" rx="14" fill="none" stroke="${color}" stroke-width="8"/>` : "";
}

function progressBar(progress: number | undefined): string {
	if (progress === undefined || progress <= 0) return "";
	const w = Math.round(Math.min(1, progress) * 120);
	return `<rect x="12" y="124" width="120" height="8" rx="4" fill="#000000" fill-opacity="0.55"/><rect x="12" y="124" width="${w}" height="8" rx="4" fill="${COLORS.running}"/>`;
}

function textLines(lines: string[], centerY: number, size: number, color: string = COLORS.text, weight = 700): string {
	const lineHeight = size * 1.15;
	const top = centerY - ((lines.length - 1) * lineHeight) / 2;
	return lines
		.map(
			(l, i) =>
				`<text x="72" y="${(top + i * lineHeight + size * 0.36).toFixed(1)}" text-anchor="middle" font-family="Helvetica Neue, Helvetica, Arial, sans-serif" font-size="${size}" font-weight="${weight}" fill="${color}">${escapeXML(l)}</text>`,
		)
		.join("");
}

function badge(text: string, look: Look): string {
	const color = lookColor(look) ?? COLORS.panel;
	const w = 16 + text.length * 11;
	return `<rect x="10" y="10" width="${w}" height="26" rx="8" fill="${color}"/><text x="${10 + w / 2}" y="29" text-anchor="middle" font-family="Helvetica Neue, Helvetica, Arial, sans-serif" font-size="18" font-weight="700" fill="#ffffff">${escapeXML(text)}</text>`;
}

/** A scene or plain text key: the name big in the middle, a small caption on top. */
export function textKey(opts: { caption: string; name: string; look: Look; progress?: number }): string {
	const { caption, name, look } = opts;
	const fill = look === "live" ? COLORS.live : COLORS.bg;
	const nameColor = look === "offline" ? COLORS.offline : COLORS.text;
	const lines = wrap(name || "Choose…", 10, 3);
	const size = lines.length === 1 && name.length <= 7 ? 30 : lines.length >= 3 ? 21 : 24;
	return svg(
		`<rect width="144" height="144" rx="18" fill="${fill}"/>` +
			textLines([caption.toUpperCase()], 22, 15, look === "live" ? "#ffffff" : COLORS.dim, 700) +
			textLines(lines, 80, size, nameColor) +
			(look === "live" ? "" : frame(look)) +
			progressBar(opts.progress),
	);
}

/** A preset or move key: its end-point picture (when PTZ Flow has one), a number badge and the name. */
export function shotKey(opts: { badge: string; name: string; look: Look; thumbJPEG?: string | null; progress?: number }): string {
	const { look } = opts;
	let picture: string;
	if (opts.thumbJPEG) {
		// Thumbnails are 16:9. Fill the key's height and crop the sides, without relying on preserveAspectRatio.
		const w = Math.round((SIZE * 16) / 9);
		const x = Math.round((SIZE - w) / 2);
		const href = `data:image/jpeg;base64,${opts.thumbJPEG}`;
		picture =
			`<image x="${x}" y="0" width="${w}" height="${SIZE}" xlink:href="${href}" href="${href}"/>` +
			`<rect x="0" y="92" width="144" height="52" fill="#000000" fill-opacity="0.6"/>` +
			(opts.progress ? textLines(wrap(opts.name, 13, 1), 106, 17) : textLines(wrap(opts.name, 13, 2), 116, 17));
	} else {
		picture = textLines(wrap(opts.name, 10, 3), 84, 22, look === "offline" ? COLORS.offline : COLORS.text);
	}
	return svg(`<rect width="144" height="144" rx="18" fill="${COLORS.bg}"/>${picture}${badge(opts.badge, look)}${frame(look)}${progressBar(opts.progress)}`);
}

/** Icon keys: Stop, Refocus, Tracking, Power. */
export function iconKey(opts: { icon: Icon; label: string; look: Look; accent?: string; sub?: string }): string {
	const accent = opts.look === "offline" ? COLORS.offline : (opts.accent ?? COLORS.text);
	const fill = opts.look === "live" ? (opts.accent ?? COLORS.live) : COLORS.bg;
	const iconColor = opts.look === "live" ? "#ffffff" : accent;
	return svg(
		`<rect width="144" height="144" rx="18" fill="${fill}"/>` +
			`<g transform="translate(72 ${opts.sub ? 54 : 60})">${ICONS[opts.icon](iconColor)}</g>` +
			textLines([opts.label], opts.sub ? 104 : 116, 19, opts.look === "live" ? "#ffffff" : COLORS.text) +
			(opts.sub ? textLines([opts.sub.length > 16 ? `${opts.sub.slice(0, 15)}…` : opts.sub], 124, 13, opts.look === "live" ? "#ffffff" : COLORS.dim, 600) : "") +
			(opts.look === "live" ? "" : frame(opts.look)),
	);
}

export type Icon = "stop" | "focus" | "track" | "power" | "camera" | "dial" | "scene" | "preset" | "move" | "left" | "right" | "up" | "down" | "zoomin" | "zoomout";

// Each icon is drawn around (0, 0), about 64 px across.
const ICONS: Record<Icon, (c: string) => string> = {
	stop: (c) => `<rect x="-26" y="-26" width="52" height="52" rx="8" fill="${c}"/>`,
	focus: (c) =>
		`<path d="M-30 -14 V-30 H-14 M14 -30 H30 V-14 M30 14 V30 H14 M-14 30 H-30 V14" fill="none" stroke="${c}" stroke-width="6" stroke-linecap="round" stroke-linejoin="round"/>` +
		`<circle cx="0" cy="0" r="9" fill="${c}"/>`,
	track: (c) =>
		`<circle cx="0" cy="-12" r="11" fill="${c}"/><path d="M-20 24 C-20 6 20 6 20 24 Z" fill="${c}"/>` +
		`<path d="M-32 -20 V-32 H-20 M20 -32 H32 V-20 M32 20 V32 H20 M-20 32 H-32 V20" fill="none" stroke="${c}" stroke-width="5" stroke-linecap="round" stroke-linejoin="round"/>`,
	power: (c) =>
		`<path d="M-17 -19 A26 26 0 1 0 17 -19" fill="none" stroke="${c}" stroke-width="7" stroke-linecap="round"/>` +
		`<line x1="0" y1="-32" x2="0" y2="-2" stroke="${c}" stroke-width="7" stroke-linecap="round"/>`,
	camera: (c) =>
		`<rect x="-30" y="-18" width="42" height="36" rx="7" fill="${c}"/><path d="M14 -6 L30 -16 V16 L14 6 Z" fill="${c}"/>`,
	scene: (c) =>
		`<rect x="-32" y="-24" width="64" height="42" rx="6" fill="none" stroke="${c}" stroke-width="6"/><line x1="-14" y1="30" x2="14" y2="30" stroke="${c}" stroke-width="6" stroke-linecap="round"/><circle cx="0" cy="-3" r="8" fill="${c}"/>`,
	preset: (c) =>
		`<rect x="-30" y="-30" width="26" height="26" rx="5" fill="${c}"/><rect x="4" y="-30" width="26" height="26" rx="5" fill="none" stroke="${c}" stroke-width="5"/>` +
		`<rect x="-30" y="4" width="26" height="26" rx="5" fill="none" stroke="${c}" stroke-width="5"/><rect x="4" y="4" width="26" height="26" rx="5" fill="none" stroke="${c}" stroke-width="5"/>`,
	move: (c) =>
		`<path d="M-30 18 C-12 -22 12 -22 30 18" fill="none" stroke="${c}" stroke-width="6" stroke-linecap="round" stroke-dasharray="1 11"/><circle cx="-30" cy="18" r="7" fill="${c}"/><path d="M20 4 L34 20 L14 24 Z" fill="${c}"/>`,
	left: (c) => `<path d="M-28 0 L4 -28 V-12 H28 V12 H4 V28 Z" fill="${c}" transform="rotate(0)"/>`,
	right: (c) => `<path d="M-28 0 L4 -28 V-12 H28 V12 H4 V28 Z" fill="${c}" transform="rotate(180)"/>`,
	up: (c) => `<path d="M-28 0 L4 -28 V-12 H28 V12 H4 V28 Z" fill="${c}" transform="rotate(90)"/>`,
	down: (c) => `<path d="M-28 0 L4 -28 V-12 H28 V12 H4 V28 Z" fill="${c}" transform="rotate(270)"/>`,
	zoomin: (c) =>
		`<circle cx="-6" cy="-6" r="22" fill="none" stroke="${c}" stroke-width="6"/><line x1="10" y1="10" x2="28" y2="28" stroke="${c}" stroke-width="8" stroke-linecap="round"/>` +
		`<path d="M-17 -6 H5 M-6 -17 V5" stroke="${c}" stroke-width="6" stroke-linecap="round"/>`,
	zoomout: (c) =>
		`<circle cx="-6" cy="-6" r="22" fill="none" stroke="${c}" stroke-width="6"/><line x1="10" y1="10" x2="28" y2="28" stroke="${c}" stroke-width="8" stroke-linecap="round"/>` +
		`<path d="M-17 -6 H5" stroke="${c}" stroke-width="6" stroke-linecap="round"/>`,
	dial: (c) =>
		`<circle cx="0" cy="0" r="26" fill="none" stroke="${c}" stroke-width="6"/><line x1="0" y1="-4" x2="0" y2="-20" stroke="${c}" stroke-width="6" stroke-linecap="round"/>`,
};

/** A bare icon (white on transparent) for Stream Deck's action list, `size` px square. */
export function listIcon(icon: Icon, size = 40, color = "#ffffff"): string {
	return `<svg xmlns="http://www.w3.org/2000/svg" width="${size}" height="${size}" viewBox="-36 -36 72 72">${ICONS[icon](color)}</svg>`;
}
