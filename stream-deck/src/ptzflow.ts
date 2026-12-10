/**
 * Talks to the PTZ Flow app over its local HTTP server (127.0.0.1:7350), and keeps a shared,
 * regularly refreshed copy of its state that every key and dial renders from.
 */

export const BASE_URL = "http://127.0.0.1:7350";

/** One move as PTZ Flow reports it in `GET /state`. The first four are presets 1 to 4. */
export type MoveInfo = {
	id: string;
	name: string;
	scene?: string | null;
	preset?: number | null;
	hasThumbnail: boolean;
};

/** `GET /state` from PTZ Flow 0.6.0 or later. */
export type PTZState = {
	version: string;
	connected: boolean;
	running?: string | null;
	progress: number;
	lastMove?: string | null;
	scene?: string | null;
	tracking: boolean;
	power?: string | null;
	focusMode: string;
	scenes: string[];
	moves: MoveInfo[];
	/** Ecamm scene name -> id of the shot it uses; several scenes can share a shot. PTZ Flow 0.15.0 or later. */
	sceneShots?: Record<string, string> | null;
};

/** The shot a scene key moves to: from PTZ Flow's scene map, else (older PTZ Flow) the move naming that scene. */
export function shotForScene(state: PTZState, scene: string): MoveInfo | undefined {
	const key = scene.trim().toLowerCase();
	if (state.sceneShots) {
		const entry = Object.entries(state.sceneShots).find(([name]) => name.trim().toLowerCase() === key);
		return entry ? state.moves.find((m) => m.id === entry[1]) : undefined;
	}
	return state.moves.find((m) => (m.scene ?? "").trim().toLowerCase() === key);
}

/** Sends a command, e.g. `send("scene", "Sermon")` -> GET /scene/Sermon. Resolves to true when PTZ Flow accepted it. */
export async function send(...path: (string | number)[]): Promise<boolean> {
	try {
		const url = `${BASE_URL}/${path.map((p) => encodeURIComponent(String(p))).join("/")}`;
		const res = await fetch(url, { signal: AbortSignal.timeout(1500) });
		return res.ok;
	} catch {
		return false;
	}
}

type Listener = (state: PTZState | null) => void;

/**
 * Polls `GET /state` while anything is listening. `null` means PTZ Flow isn't running (or is older than 0.6.0).
 */
export class StateStore {
	#state: PTZState | null = null;
	#listeners = new Set<Listener>();
	#timer: ReturnType<typeof setTimeout> | undefined;
	#polling = false;
	#inFlight = false;
	#lastJSON = "";
	#thumbs = new Map<string, { data: string | null; at: number }>();

	readonly intervalMs: number;

	constructor(intervalMs = 500) {
		this.intervalMs = intervalMs;
	}

	get current(): PTZState | null {
		return this.#state;
	}

	/** Starts polling on the first listener and stops after the last one leaves. */
	subscribe(listener: Listener): () => void {
		this.#listeners.add(listener);
		if (!this.#polling) {
			this.#polling = true;
			void this.#poll();
		} else {
			listener(this.#state);
		}
		return () => {
			this.#listeners.delete(listener);
		};
	}

	/** Fetches soon instead of waiting for the next poll (e.g. right after a key press). */
	refreshSoon(delayMs = 150): void {
		if (!this.#polling || this.#inFlight) return;
		clearTimeout(this.#timer);
		this.#timer = setTimeout(() => void this.#poll(), delayMs);
	}

	async #poll(): Promise<void> {
		this.#inFlight = true;
		let next: PTZState | null = null;
		try {
			const res = await fetch(`${BASE_URL}/state`, { signal: AbortSignal.timeout(1000) });
			if (res.ok) next = (await res.json()) as PTZState;
		} catch {
			next = null;
		}
		this.#inFlight = false;
		const json = JSON.stringify(next);
		if (json !== this.#lastJSON) {
			this.#lastJSON = json;
			this.#state = next;
			for (const l of [...this.#listeners]) l(next);
		}
		if (this.#listeners.size === 0) {
			this.#polling = false;
			return;
		}
		// Poll gently while PTZ Flow is closed.
		this.#timer = setTimeout(() => void this.#poll(), next ? this.intervalMs : this.intervalMs * 4);
	}

	/**
	 * The end-point picture of a move, as a base64 JPEG, or null. Cached; refetched after `maxAgeMs`
	 * so a re-saved preset picks up its new picture.
	 */
	async thumbnail(id: string, maxAgeMs = 30_000): Promise<string | null> {
		const cached = this.#thumbs.get(id);
		if (cached && Date.now() - cached.at < maxAgeMs) return cached.data;
		let data: string | null = null;
		try {
			const res = await fetch(`${BASE_URL}/thumbnail/${encodeURIComponent(id)}`, { signal: AbortSignal.timeout(1500) });
			if (res.ok) data = Buffer.from(await res.arrayBuffer()).toString("base64");
		} catch {
			data = cached?.data ?? null;
		}
		this.#thumbs.set(id, { data, at: Date.now() });
		return data;
	}

	/** Forget a cached picture so the next render fetches it again. */
	invalidateThumbnail(id: string): void {
		this.#thumbs.delete(id);
	}
}

export const ptzState = new StateStore();
