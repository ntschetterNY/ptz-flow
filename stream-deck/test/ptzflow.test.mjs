// Talks to a stand-in PTZ Flow on 127.0.0.1:7350 to check the URLs the plugin sends and how it reads /state.
import assert from "node:assert/strict";
import http from "node:http";
import { test } from "node:test";

const { send, StateStore } = await import("../src/ptzflow.ts");

test("commands, state polling and thumbnails", async (t) => {
	const hits = [];
	let state = { version: "0.6.0", connected: true, running: null, progress: 0, lastMove: null, scene: null, tracking: false,
		power: null, focusMode: "Smooth auto", scenes: ["Sermon Close"], moves: [{ id: "a", name: "Pulpit", scene: "Sermon Close", preset: 1, hasThumbnail: true }] };
	const server = http.createServer((req, res) => {
		hits.push(req.url);
		if (req.url === "/state") return res.end(JSON.stringify(state));
		if (req.url === "/thumbnail/a") return res.end(Buffer.from([0xff, 0xd8, 0xff]));
		if (req.url.startsWith("/scene/") || req.url.startsWith("/jog/")) return res.end('{"ok":true}');
		res.statusCode = 404;
		res.end("{}");
	});
	try {
		await new Promise((resolve, reject) => server.once("error", reject).listen(7350, "127.0.0.1", resolve));
	} catch {
		t.skip("port 7350 is in use (PTZ Flow running?)");
		return;
	}
	try {
		assert.equal(await send("scene", "Sermon Close"), true);
		assert.equal(hits.at(-1), "/scene/Sermon%20Close");
		assert.equal(await send("jog", "0.500", "-0.250", "0.000"), true);
		assert.equal(hits.at(-1), "/jog/0.500/-0.250/0.000");
		assert.equal(await send("nope"), false);

		const store = new StateStore(50);
		const seen = [];
		const done = new Promise((resolve) => {
			const off = store.subscribe((s) => {
				seen.push(s?.tracking);
				if (seen.length === 1) state = { ...state, tracking: true };
				if (seen.length === 2) { off(); resolve(); }
			});
		});
		await done;
		assert.deepEqual(seen, [false, true], "listeners hear each change once");
		assert.equal(await store.thumbnail("a"), Buffer.from([0xff, 0xd8, 0xff]).toString("base64"));
		const before = hits.length;
		await store.thumbnail("a");
		assert.equal(hits.length, before, "thumbnail is cached");
		await new Promise((r) => setTimeout(r, 150));
	} finally {
		server.close();
	}
	assert.equal(await send("stop"), false, "PTZ Flow gone: commands report failure instead of throwing");
});

test("scene keys find their shot through the scene map, several scenes per shot", async () => {
	const { shotForScene } = await import("../src/ptzflow.ts");
	const moves = [{ id: "a", name: "Pulpit", scene: "Sermon", preset: 1, hasThumbnail: false }, { id: "b", name: "Wide", preset: 2, hasThumbnail: false }];
	const state = { moves, sceneShots: { Sermon: "a", "Sermon + notes": "a", Walkin: "b" } };
	assert.equal(shotForScene(state, "sermon + NOTES")?.id, "a");
	assert.equal(shotForScene(state, "Walkin")?.id, "b");
	assert.equal(shotForScene(state, "Other"), undefined);
	// Older PTZ Flow without a scene map: the move that names the scene.
	assert.equal(shotForScene({ moves }, "Sermon")?.id, "a");
});
