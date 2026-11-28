import { action, type KeyDownEvent } from "@elgato/streamdeck";

import { ptzState, send, type PTZState } from "../ptzflow";
import { COLORS, iconKey, type Look, shotKey, textKey } from "../render";
import { LiveAction } from "./base";

const UUID = "io.github.ntschetterny.ptzflow";

function same(a?: string | null, b?: string | null): boolean {
	return !!a && !!b && a.localeCompare(b, undefined, { sensitivity: "accent" }) === 0;
}

/** How a move's key looks: amber while gliding there, green once it's the last move that ran. */
function moveLook(state: PTZState | null, id: string | undefined): { look: Look; progress?: number } {
	if (!state) return { look: "offline" };
	if (id && state.running === id) return { look: "running", progress: Math.max(0.04, state.progress) };
	if (id && state.lastMove === id) return { look: "ready" };
	return { look: "idle" };
}

// MARK: Scene

type SceneSettings = { scene?: string };

/** Switches Ecamm to a scene and runs the camera move mapped to it. Lit red while that scene is live. */
@action({ UUID: `${UUID}.scene` })
export class SceneAction extends LiveAction<SceneSettings> {
	protected draw(settings: SceneSettings, state: PTZState | null): string {
		const scene = settings.scene ?? "";
		if (!state) return textKey({ caption: "Offline", name: scene, look: "offline" });
		const live = same(state.scene, scene);
		const move = state.moves.find((m) => same(m.scene, scene));
		const running = !!move && state.running === move.id;
		return textKey({
			caption: live ? "Live" : "Scene",
			name: scene,
			look: live ? "live" : "idle",
			progress: running ? Math.max(0.04, state.progress) : undefined,
		});
	}

	override async onKeyDown(ev: KeyDownEvent<SceneSettings>): Promise<void> {
		const scene = ev.payload.settings.scene;
		if (!scene) return ev.action.showAlert();
		await this.command(ev.action, send("scene", scene));
	}
}

// MARK: Preset

type PresetSettings = { preset?: string };

/** Recalls preset 1 to 4 (the first four moves in PTZ Flow), showing its end-point picture. */
@action({ UUID: `${UUID}.preset` })
export class PresetAction extends LiveAction<PresetSettings> {
	protected async draw(settings: PresetSettings, state: PTZState | null): Promise<string> {
		const n = Number(settings.preset ?? "1") || 1;
		const move = state?.moves.find((m) => m.preset === n);
		const { look, progress } = moveLook(state, move?.id);
		const thumb = move?.hasThumbnail ? await ptzState.thumbnail(move.id) : null;
		return shotKey({ badge: String(n), name: move?.name ?? (state ? `Preset ${n}` : "Offline"), look, thumbJPEG: thumb, progress });
	}

	override async onKeyDown(ev: KeyDownEvent<PresetSettings>): Promise<void> {
		await this.command(ev.action, send("preset", Number(ev.payload.settings.preset ?? "1") || 1));
	}
}

// MARK: Move

type MoveSettings = { move?: string };

/** Runs any saved move by name (without switching Ecamm). */
@action({ UUID: `${UUID}.move` })
export class MoveAction extends LiveAction<MoveSettings> {
	protected async draw(settings: MoveSettings, state: PTZState | null): Promise<string> {
		const move = state?.moves.find((m) => m.id === settings.move);
		const { look, progress } = moveLook(state, move?.id);
		const thumb = move?.hasThumbnail ? await ptzState.thumbnail(move.id) : null;
		const name = move?.name ?? (!state ? "Offline" : settings.move ? "Move not found" : "Choose a move");
		return shotKey({ badge: "▶", name, look, thumbJPEG: thumb, progress });
	}

	override async onKeyDown(ev: KeyDownEvent<MoveSettings>): Promise<void> {
		const id = ev.payload.settings.move;
		if (!id) return ev.action.showAlert();
		await this.command(ev.action, send("move", id));
	}
}

// MARK: Tracking

type TrackingSettings = { mode?: "toggle" | "on" | "off" };

/** AI tracking on / off. Lit blue while PTZ Flow is following someone. */
@action({ UUID: `${UUID}.tracking` })
export class TrackingAction extends LiveAction<TrackingSettings> {
	protected draw(settings: TrackingSettings, state: PTZState | null): string {
		const mode = settings.mode ?? "toggle";
		if (!state) return iconKey({ icon: "track", label: "Tracking", look: "offline", sub: "PTZ Flow offline" });
		const on = state.tracking;
		const label = mode === "on" ? "Track on" : mode === "off" ? "Track off" : on ? "Tracking" : "Track";
		return iconKey({ icon: "track", label, look: on ? "live" : "idle", accent: COLORS.tracking, sub: on ? "ON" : "OFF" });
	}

	override async onKeyDown(ev: KeyDownEvent<TrackingSettings>): Promise<void> {
		await this.command(ev.action, send("track", ev.payload.settings.mode ?? "toggle"));
	}
}

// MARK: Stop, Refocus, Power

/** Holds the camera where it is (stops a glide or tracking). */
@action({ UUID: `${UUID}.stop` })
export class StopAction extends LiveAction<Record<string, never>> {
	protected draw(_: Record<string, never>, state: PTZState | null): string {
		const moving = !!state?.running || !!state?.tracking;
		return iconKey({ icon: "stop", label: "Stop", look: state ? "idle" : "offline", accent: moving ? COLORS.live : COLORS.text });
	}

	override async onKeyDown(ev: KeyDownEvent<Record<string, never>>): Promise<void> {
		await this.command(ev.action, send("stop"));
	}
}

/** One-push focus on the current shot, then hold it. */
@action({ UUID: `${UUID}.focus` })
export class FocusAction extends LiveAction<Record<string, never>> {
	protected draw(_: Record<string, never>, state: PTZState | null): string {
		return iconKey({ icon: "focus", label: "Refocus", look: state ? "idle" : "offline", sub: state?.focusMode });
	}

	override async onKeyDown(ev: KeyDownEvent<Record<string, never>>): Promise<void> {
		await this.command(ev.action, send("focus"));
	}
}

type PowerSettings = { mode?: "on" | "off" };

/** Turn On (wake, then go to the Turn On shot) or Turn Off (park, then standby). */
@action({ UUID: `${UUID}.power` })
export class PowerAction extends LiveAction<PowerSettings> {
	protected draw(settings: PowerSettings, state: PTZState | null): string {
		const mode = settings.mode ?? "on";
		const label = mode === "on" ? "Turn On" : "Turn Off";
		if (!state) return iconKey({ icon: "power", label, look: "offline", sub: "PTZ Flow offline" });
		if (state.power) return iconKey({ icon: "power", label, look: "running", accent: COLORS.running, sub: state.power });
		const sub = state.connected ? "Camera on" : "Camera off";
		return iconKey({ icon: "power", label, look: "idle", accent: state.connected ? COLORS.ready : COLORS.dim, sub });
	}

	override async onKeyDown(ev: KeyDownEvent<PowerSettings>): Promise<void> {
		await this.command(ev.action, send("power", ev.payload.settings.mode ?? "on"));
	}
}
