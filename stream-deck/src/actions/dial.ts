import streamDeck, {
	action,
	type DialAction,
	type DialDownEvent,
	type DialRotateEvent,
	SingletonAction,
	type TouchTapEvent,
	type WillAppearEvent,
	type WillDisappearEvent,
	type DidReceiveSettingsEvent,
	type SendToPluginEvent,
} from "@elgato/streamdeck";
import type { JsonValue } from "@elgato/utils";

import { mixer } from "../mixer";
import { ptzState, send } from "../ptzflow";
import { COLORS, toDataURL } from "../render";
import type { Axis } from "../jog";
import { answerOptions, savedSettings } from "./base";

type DialSettings = { axis?: Axis; speed?: "fine" | "normal" | "fast" };

const AXES: Axis[] = ["pan", "tilt", "zoom"];
const LABEL: Record<Axis, string> = { pan: "Pan", tilt: "Tilt", zoom: "Zoom" };
const GAIN = { fine: 0.5, normal: 1, fast: 2 } as const;

function icon(axis: Axis): string {
	const c = COLORS.text;
	const arrows: Record<Axis, string> = {
		pan: `<path d="M8 24 L18 14 V34 Z M40 24 L30 14 V34 Z" fill="${c}"/>`,
		tilt: `<path d="M24 8 L14 18 H34 Z M24 40 L14 30 H34 Z" fill="${c}"/>`,
		zoom: `<circle cx="21" cy="21" r="11" fill="none" stroke="${c}" stroke-width="4"/><line x1="29" y1="29" x2="40" y2="40" stroke="${c}" stroke-width="5" stroke-linecap="round"/><path d="M16 21 H26 M21 16 V26" stroke="${c}" stroke-width="3"/>`,
	};
	return toDataURL(`<svg xmlns="http://www.w3.org/2000/svg" width="48" height="48" viewBox="0 0 48 48">${arrows[axis]}</svg>`);
}

function describe(axis: Axis, v: number): string {
	if (Math.abs(v) < 0.02) return "–";
	const dir = axis === "pan" ? (v > 0 ? "→" : "←") : axis === "tilt" ? (v > 0 ? "↑" : "↓") : v > 0 ? "+" : "−";
	return `${dir} ${Math.round(Math.abs(v) * 100)}%`;
}

/** Stream Deck + dial: turn to pan, tilt or zoom smoothly (faster turn, faster move); press to switch axis; tap to stop. */
@action({ UUID: "io.github.ntschetterny.ptzflow.ptz" })
export class PTZDialAction extends SingletonAction<DialSettings> {
	#settings = new Map<string, DialSettings>();
	#dials = new Map<string, DialAction<DialSettings>>();
	#described = new Map<string, Axis>();

	constructor() {
		super();
		mixer.onChange = () => {
			if (this.#dials.size > 0) void this.#refreshAll();
		};
	}

	override async onWillAppear(ev: WillAppearEvent<DialSettings>): Promise<void> {
		if (!ev.action.isDial()) return;
		this.#settings.set(ev.action.id, ev.payload.settings);
		this.#dials.set(ev.action.id, ev.action);
		await this.#refresh(ev.action);
	}

	override onWillDisappear(ev: WillDisappearEvent<DialSettings>): void {
		this.#settings.delete(ev.action.id);
		this.#dials.delete(ev.action.id);
		this.#described.delete(ev.action.id);
	}

	override async onDidReceiveSettings(ev: DidReceiveSettingsEvent<DialSettings>): Promise<void> {
		if (!ev.action.isDial()) return;
		this.#settings.set(ev.action.id, ev.payload.settings);
		await this.#refresh(ev.action);
	}

	override onDialRotate(ev: DialRotateEvent<DialSettings>): void {
		const s = this.#settings.get(ev.action.id) ?? ev.payload.settings;
		mixer.turn(s.axis ?? "pan", ev.payload.ticks * GAIN[s.speed ?? "normal"]);
	}

	/** Press the dial to step through pan, tilt and zoom. */
	override async onDialDown(ev: DialDownEvent<DialSettings>): Promise<void> {
		const s = { ...(this.#settings.get(ev.action.id) ?? ev.payload.settings) };
		const current = s.axis ?? "pan";
		mixer.release(current);
		s.axis = AXES[(AXES.indexOf(current) + 1) % AXES.length];
		this.#settings.set(ev.action.id, s);
		await ev.action.setSettings(s);
		await this.#refresh(ev.action);
	}

	override async onPropertyInspectorDidAppear(): Promise<void> {
		await answerOptions({ event: "options" });
	}

	override async onSendToPlugin(ev: SendToPluginEvent<JsonValue, DialSettings>): Promise<void> {
		const saved = savedSettings<DialSettings>(ev.payload);
		if (saved) {
			this.#settings.set(ev.action.id, saved);
			await ev.action.setSettings(saved);
			if (ev.action.isDial()) await this.#refresh(ev.action);
			return;
		}
		await answerOptions(ev.payload);
	}

	/** Tap the touch strip to stop the camera. */
	override async onTouchTap(ev: TouchTapEvent<DialSettings>): Promise<void> {
		mixer.stopAll();
		if (!(await send("stop"))) await ev.action.showAlert();
		ptzState.refreshSoon();
	}

	async #refreshAll(): Promise<void> {
		for (const dial of this.#dials.values()) await this.#refresh(dial);
	}

	async #refresh(dial: DialAction<DialSettings>): Promise<void> {
		const axis = this.#settings.get(dial.id)?.axis ?? "pan";
		const v = mixer.value(axis);
		try {
			if (this.#described.get(dial.id) !== axis) {
				this.#described.set(dial.id, axis);
				await dial.setTriggerDescription({ rotate: LABEL[axis], push: "Switch pan / tilt / zoom", touch: "Stop camera" });
			}
			await dial.setFeedback({
				title: LABEL[axis],
				icon: icon(axis),
				value: describe(axis, v),
				indicator: { value: Math.round(50 + v * 50) },
			});
		} catch (err) {
			streamDeck.logger.error(`Couldn't update dial: ${String(err)}`);
		}
	}
}
