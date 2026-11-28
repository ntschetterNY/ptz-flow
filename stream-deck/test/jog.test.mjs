// Run with: npm test   (Node 22.6+; it loads the TypeScript sources directly)
import assert from "node:assert/strict";
import { test } from "node:test";

const { JogMixer } = await import("../src/jog.ts");
const { wrap, shotKey, textKey, escapeXML } = await import("../src/render.ts");

function harness() {
	let now = 0;
	const timers = [];
	const sent = [];
	let stops = 0;
	const mixer = new JogMixer(
		async (p, t, z) => sent.push([p, t, z]),
		async () => stops++,
		{ now: () => now, setTimer: (fn) => (timers.push(fn), timers.length), clearTimer: () => timers.splice(0) },
	);
	const tick = (ms = 80) => {
		now += ms;
		const fn = timers.shift();
		fn?.();
	};
	return { mixer, sent, tick, stops: () => stops, pending: () => timers.length, advance: (ms) => (now += ms) };
}

test("speed ramps up with turning, glides to a stop, then sends one stop", async () => {
	const h = harness();
	h.mixer.turn("pan", 3); // first click starts the beat right away
	const first = h.mixer.value("pan");
	assert.ok(first > 0 && first < 0.2, `eases in, got ${first}`);
	for (let i = 0; i < 4; i++) {
		h.mixer.turn("pan", 3);
		h.tick();
	}
	const peak = h.mixer.value("pan");
	assert.ok(peak > first, "keeps speeding up while turning");
	assert.equal(h.mixer.value("tilt"), 0);
	// Stop turning: it eases down, never reversing, and ends with exactly one stop.
	let last = peak;
	let beats = 0;
	while (h.pending() > 0 && beats < 100) {
		h.tick();
		const v = h.mixer.value("pan");
		assert.ok(v <= last + 1e-9 && v >= 0, "eases out without bouncing");
		last = v;
		beats++;
	}
	await new Promise((r) => setImmediate(r));
	assert.equal(h.mixer.value("pan"), 0);
	assert.equal(h.stops(), 1);
	assert.ok(beats > 3, "glides over several beats rather than halting");
});

test("counter-clockwise is negative and speed is capped at 1", () => {
	const h = harness();
	for (let i = 0; i < 40; i++) {
		h.mixer.turn("zoom", -20);
		h.tick();
	}
	assert.equal(Math.round(h.mixer.value("zoom") * 1000) / 1000, -1);
});

test("two dials mix into one command", async () => {
	const h = harness();
	h.mixer.turn("pan", 5);
	h.mixer.turn("tilt", -5);
	await new Promise((r) => setImmediate(r));
	h.tick();
	await new Promise((r) => setImmediate(r));
	const [p, t, z] = h.sent.at(-1);
	assert.ok(p > 0 && t < 0 && z === 0);
});

test("stopAll halts immediately", () => {
	const h = harness();
	h.mixer.turn("pan", 10);
	h.mixer.stopAll();
	assert.equal(h.mixer.value("pan"), 0);
	assert.equal(h.mixer.moving, false);
});

test("names wrap onto at most three short lines", () => {
	assert.deepEqual(wrap("Full stage wide", 10, 3), ["Full stage", "wide"]);
	assert.equal(wrap("Prayer slow push-in close up on the pulpit", 10, 3).length, 3);
	assert.deepEqual(wrap("Sermon"), ["Sermon"]);
});

test("key pictures are well-formed SVG and escape names", () => {
	const a = textKey({ caption: "Live", name: "Q&A <Panel>", look: "live" });
	assert.match(a, /^<svg [^>]*width="144"/);
	assert.ok(a.includes(">Q&amp;A<") && a.includes(">&lt;Panel&gt;<") && !a.includes("<Panel>"));
	const b = shotKey({ badge: "2", name: "Pulpit", look: "running", progress: 0.5, thumbJPEG: "AAAA" });
	assert.ok(b.includes('xlink:href="data:image/jpeg;base64,AAAA"'));
	assert.equal(escapeXML(`"'`), "&quot;&apos;");
});

test("holding a key eases up to its speed, and letting go glides to a stop", async () => {
	const h = harness();
	h.mixer.hold("tilt", 0.6);
	const first = h.mixer.value("tilt");
	assert.ok(first > 0 && first < 0.6, "eases in");
	for (let i = 0; i < 30; i++) h.tick();
	assert.equal(h.mixer.value("tilt"), 0.6, "settles exactly on the held speed and keeps sending");
	assert.ok(h.pending() > 0, "still beating while held");
	h.mixer.hold("pan", -0.35);
	await new Promise((r) => setImmediate(r)); // let the previous command finish
	h.tick();
	await new Promise((r) => setImmediate(r));
	const [p, t] = h.sent.at(-1);
	assert.ok(p < 0 && t > 0, "two held keys combine");
	h.mixer.release("tilt");
	h.mixer.release("pan");
	let beats = 0;
	while (h.pending() > 0 && beats < 100) { h.tick(); beats++; }
	await new Promise((r) => setImmediate(r));
	assert.equal(h.mixer.value("tilt"), 0);
	assert.ok(beats > 3, "glides rather than halting");
	assert.equal(h.stops(), 1);
});
