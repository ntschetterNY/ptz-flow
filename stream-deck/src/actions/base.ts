import streamDeck, {
	type Action,
	type DidReceiveSettingsEvent,
	type SendToPluginEvent,
	SingletonAction,
	type WillAppearEvent,
	type WillDisappearEvent,
} from "@elgato/streamdeck";
import type { JsonObject, JsonValue } from "@elgato/utils";

import { ptzState, type PTZState } from "../ptzflow";
import { toDataURL } from "../render";

/**
 * Shared plumbing for every PTZ Flow key: re-draws each visible key whenever PTZ Flow's state changes,
 * and answers the property inspector's request for the current scene / preset / move lists.
 */
export abstract class LiveAction<T extends JsonObject> extends SingletonAction<T> {
	#settings = new Map<string, T>();
	#lastImage = new Map<string, string>();
	#unsubscribe: (() => void) | undefined;

	/** Returns the key's SVG for these settings and this state (`null` state: PTZ Flow isn't running). */
	protected abstract draw(settings: T, state: PTZState | null, id?: string): Promise<string> | string;

	override onWillAppear(ev: WillAppearEvent<T>): void {
		this.#settings.set(ev.action.id, ev.payload.settings);
		this.#unsubscribe ??= ptzState.subscribe(() => void this.redrawAll());
		void this.redraw(ev.action);
	}

	override onWillDisappear(ev: WillDisappearEvent<T>): void {
		this.#settings.delete(ev.action.id);
		this.#lastImage.delete(ev.action.id);
		if (this.#settings.size === 0) {
			this.#unsubscribe?.();
			this.#unsubscribe = undefined;
		}
	}

	override onDidReceiveSettings(ev: DidReceiveSettingsEvent<T>): void {
		this.#settings.set(ev.action.id, ev.payload.settings);
		void this.redraw(ev.action);
	}

	/** Send the lists as soon as the settings panel opens, rather than waiting to be asked. */
	override async onPropertyInspectorDidAppear(): Promise<void> {
		await answerOptions({ event: "options" });
	}

	/** The property inspector asks for the lists it shows in its dropdowns. */
	override async onSendToPlugin(ev: SendToPluginEvent<JsonValue, T>): Promise<void> {
		const saved = savedSettings<T>(ev.payload);
		if (saved) {
			this.#settings.set(ev.action.id, saved);
			await ev.action.setSettings(saved);
			await this.redraw(ev.action);
			return;
		}
		await answerOptions(ev.payload);
	}

	protected settingsFor(id: string): T {
		return this.#settings.get(id) ?? ({} as T);
	}

	protected async redrawAll(): Promise<void> {
		for (const action of this.actions) await this.redraw(action);
	}

	protected async redraw(action: Action<T>): Promise<void> {
		if (!action.isKey()) return;
		try {
			const image = toDataURL(await this.draw(this.settingsFor(action.id), ptzState.current, action.id));
			if (this.#lastImage.get(action.id) === image) return;
			this.#lastImage.set(action.id, image);
			await action.setImage(image);
		} catch (err) {
			streamDeck.logger.error(`Couldn't draw ${action.manifestId}: ${String(err)}`);
		}
	}

	/** Runs a command; flashes the key's warning triangle if PTZ Flow didn't take it. */
	protected async command(action: Action<T>, ok: Promise<boolean>): Promise<void> {
		if (!(await ok)) {
			if (action.isKey() || action.isDial()) await action.showAlert();
			streamDeck.logger.warn("PTZ Flow didn't accept the command (is it running?)");
		}
		ptzState.refreshSoon();
	}
}

/** Replies to a property inspector's `{ event: "options" }` with PTZ Flow's scenes and moves. */
export async function answerOptions(payload: JsonValue): Promise<void> {
	if ((payload as { event?: string } | null)?.event !== "options") return;
	const state = ptzState.current;
	await streamDeck.ui.sendToPropertyInspector({
		event: "options",
		online: state !== null,
		version: state?.version ?? null,
		scenes: state?.scenes ?? [],
		moves: (state?.moves ?? []).map((m) => ({ id: m.id, name: m.name, preset: m.preset ?? null, scene: m.scene ?? null })),
	});
}

/** The settings in a property inspector's `{ event: "save", settings }` message, if that's what it is. */
export function savedSettings<T extends JsonObject>(payload: JsonValue): T | null {
	const p = payload as { event?: string; settings?: unknown } | null;
	if (p?.event !== "save" || !p.settings || typeof p.settings !== "object" || Array.isArray(p.settings)) return null;
	return p.settings as T;
}
