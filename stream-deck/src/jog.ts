/**
 * Turns Stream Deck + dial clicks, and held "nudge" keys, into a smooth joystick speed for each axis.
 *
 * The speed follows how fast the dial is turning (clicks per second over a short window), eased so it
 * ramps up and glides back down to a stop instead of jumping. While anything is moving, the combined
 * pan / tilt / zoom speed is sent to PTZ Flow on a steady beat; PTZ Flow stops the camera by itself if
 * that beat stops (for example if Stream Deck quits mid-turn).
 */

export type Axis = "pan" | "tilt" | "zoom";

type Click = { at: number; amount: number };

export type JogOptions = {
	/** Milliseconds between commands while moving. */
	beatMs: number;
	/** Clicks counted over this window to measure turning speed. */
	windowMs: number;
	/** Clicks per second that mean full speed. */
	fullSpeedRate: number;
	/** 0...1: how much of the gap to the target speed is closed each beat (lower is smoother). */
	easing: number;
	now: () => number;
	setTimer: (fn: () => void, ms: number) => unknown;
	clearTimer: (handle: unknown) => void;
};

const DEFAULTS: JogOptions = {
	beatMs: 80,
	windowMs: 300,
	fullSpeedRate: 30,
	easing: 0.35,
	now: () => Date.now(),
	setTimer: (fn, ms) => setTimeout(fn, ms),
	clearTimer: (h) => clearTimeout(h as ReturnType<typeof setTimeout>),
};

export class JogMixer {
	readonly #clicks: Record<Axis, Click[]> = { pan: [], tilt: [], zoom: [] };
	readonly #speed: Record<Axis, number> = { pan: 0, tilt: 0, zoom: 0 };
	/** Speeds asked for by keys being held down; they take priority over dial turning. */
	readonly #held: Record<Axis, number | undefined> = { pan: undefined, tilt: undefined, zoom: undefined };
	readonly #opts: JogOptions;
	#timer: unknown;
	#inFlight = false;
	/** Called after every beat, so dials can show the current speed. */
	onChange: (() => void) | undefined;

	readonly #sendSpeed: (pan: number, tilt: number, zoom: number) => Promise<unknown>;
	readonly #sendStop: () => Promise<unknown>;

	constructor(
		sendSpeed: (pan: number, tilt: number, zoom: number) => Promise<unknown>,
		sendStop: () => Promise<unknown>,
		options: Partial<JogOptions> = {},
	) {
		this.#sendSpeed = sendSpeed;
		this.#sendStop = sendStop;
		this.#opts = { ...DEFAULTS, ...options };
	}

	get moving(): boolean {
		return this.#timer !== undefined;
	}

	/** The current eased speed of an axis, -1...1. */
	value(axis: Axis): number {
		return this.#speed[axis];
	}

	/** A dial turned by `amount` clicks (negative is counter-clockwise). */
	turn(axis: Axis, amount: number): void {
		if (!Number.isFinite(amount) || amount === 0) return;
		this.#clicks[axis].push({ at: this.#opts.now(), amount });
		if (this.#timer === undefined) this.beat();
	}

	/** A key is held: move this axis at `speed` (-1...1), easing in, until `release`. */
	hold(axis: Axis, speed: number): void {
		this.#held[axis] = Math.max(-1, Math.min(1, speed));
		if (this.#timer === undefined) this.beat();
	}

	/** Let go of an axis (key released, or the dial switched to another axis); it eases to a stop. */
	release(axis: Axis): void {
		this.#clicks[axis] = [];
		this.#held[axis] = undefined;
	}

	/** Stop everything at once. */
	stopAll(): void {
		for (const a of ["pan", "tilt", "zoom"] as Axis[]) {
			this.#clicks[a] = [];
			this.#held[a] = undefined;
			this.#speed[a] = 0;
		}
		if (this.#timer !== undefined) this.#opts.clearTimer(this.#timer);
		this.#timer = undefined;
		this.onChange?.();
	}

	/** One step: update speeds and send them. Exposed for tests; normally driven by its own timer. */
	beat(): void {
		const { now, windowMs, fullSpeedRate, easing } = this.#opts;
		const t = now();
		let anyMoving = false;
		for (const axis of ["pan", "tilt", "zoom"] as Axis[]) {
			const recent = this.#clicks[axis].filter((c) => t - c.at <= windowMs);
			this.#clicks[axis] = recent;
			const rate = (recent.reduce((sum, c) => sum + c.amount, 0) * 1000) / windowMs;
			const held = this.#held[axis];
			const target = held ?? Math.max(-1, Math.min(1, rate / fullSpeedRate));
			let v = this.#speed[axis] + (target - this.#speed[axis]) * easing;
			if (target === 0 && Math.abs(v) < 0.02) v = 0;
			if (held !== undefined && Math.abs(v - held) < 0.005) v = held;
			this.#speed[axis] = v;
			if (v !== 0 || recent.length > 0 || (held !== undefined && held !== 0)) anyMoving = true;
		}

		if (anyMoving) {
			if (!this.#inFlight) {
				this.#inFlight = true;
				void this.#sendSpeed(this.#speed.pan, this.#speed.tilt, this.#speed.zoom).finally(() => (this.#inFlight = false));
			}
			this.#timer = this.#opts.setTimer(() => this.beat(), this.#opts.beatMs);
		} else {
			this.#timer = undefined;
			void this.#sendStop();
		}
		this.onChange?.();
	}
}
