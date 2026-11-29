// Shared property-inspector logic for the PTZ Flow plugin (no external libraries, so it works offline).
//
// Markup conventions:
//   <select data-setting="scene" data-source="scenes" data-custom>   filled from PTZ Flow's scene list;
//                                                                   data-custom adds "Type a name…"
//   <select data-setting="preset" data-source="presets">             presets 1 to 4 with their move names
//   <select data-setting="move" data-source="moves">                 every saved move
//   <select data-setting="mode"> with static <option>s               plain choice
(() => {
	let socket;
	let context; // the property inspector's own id from Stream Deck (not the action's), used on every message
	let actionUUID;
	let settings = {};
	let options = null;

	const $ = (sel) => document.querySelector(sel);
	const fields = () => [...document.querySelectorAll("[data-setting]")];

	function send(event, payload) {
		if (socket?.readyState === WebSocket.OPEN) socket.send(JSON.stringify({ event, context, action: actionUUID, payload }));
	}

	function save() {
		send("setSettings", settings);
		// Also hand the settings to the plugin, which saves them on the key itself (belt and braces:
		// some Stream Deck versions are picky about which id a property inspector's setSettings uses).
		send("sendToPlugin", { event: "save", settings });
	}

	function option(value, label) {
		const o = document.createElement("option");
		o.value = value;
		o.textContent = label;
		return o;
	}

	function fill(select) {
		const source = select.dataset.source;
		if (!source) return;
		const key = select.dataset.setting;
		const current = settings[key];
		select.replaceChildren();
		const moves = options?.moves ?? [];
		if (source === "scenes") {
			select.append(option("", options?.scenes?.length ? "Choose a scene…" : "No scenes yet"));
			for (const s of options?.scenes ?? []) select.append(option(s, s));
		} else if (source === "presets") {
			for (let n = 1; n <= 4; n++) {
				const m = moves.find((x) => x.preset === n);
				select.append(option(String(n), m ? `${n}: ${m.name}` : `Preset ${n}`));
			}
		} else if (source === "moves") {
			select.append(option("", moves.length ? "Choose a move…" : "No moves yet"));
			for (const m of moves) select.append(option(m.id, m.scene ? `${m.name} (${m.scene})` : m.name));
		}
		if ("custom" in select.dataset) select.append(option("__custom__", "Type a name…"));
		// Keep a saved value that PTZ Flow doesn't list (yet), so nothing is lost while it's closed.
		if (current && ![...select.options].some((o) => o.value === current)) {
			select.insertBefore(option(current, source === "moves" ? "(saved move)" : current), select.options[1] ?? null);
		}
		select.value = current ?? select.options[0]?.value ?? "";
		const custom = document.querySelector(`[data-custom-for="${key}"]`);
		if (custom) custom.hidden = true;
	}

	function render() {
		for (const el of fields()) {
			if (el.tagName === "SELECT" && el.dataset.source) fill(el);
			else if (settings[el.dataset.setting] !== undefined) el.value = settings[el.dataset.setting];
		}
		const status = $("#status");
		if (status && options) {
			status.className = `status ${options.online ? "ok" : "off"}`;
			status.textContent = options.online ? `PTZ Flow ${options.version}` : "PTZ Flow isn't running (lists will fill in when it is)";
		}
	}

	function wire() {
		for (const el of fields()) {
			el.addEventListener("change", () => {
				const key = el.dataset.setting;
				if (el.value === "__custom__") {
					const input = document.querySelector(`[data-custom-for="${key}"]`);
					input.hidden = false;
					input.value = "";
					input.focus();
					return;
				}
				settings[key] = el.value;
				save();
			});
		}
		for (const input of document.querySelectorAll("[data-custom-for]")) {
			input.addEventListener("change", () => {
				const key = input.dataset.customFor;
				const name = input.value.trim();
				if (!name) return;
				settings[key] = name;
				save();
				const select = document.querySelector(`[data-setting="${key}"]`);
				fill(select);
			});
		}
	}

	window.connectElgatoStreamDeckSocket = (port, uuid, registerEvent, _info, actionInfo) => {
		const info = JSON.parse(actionInfo);
		// Messages from the property inspector must carry the id Stream Deck gave it at registration;
		// with the action's id instead, Stream Deck ignores setSettings and nothing is saved.
		context = uuid;
		actionUUID = info.action;
		settings = info.payload?.settings ?? {};
		wire();
		render();
		socket = new WebSocket(`ws://127.0.0.1:${port}`);
		// If the plugin never answers, say so instead of "Looking for PTZ Flow…" forever.
		setTimeout(() => {
			if (options) return;
			const status = $("#status");
			if (status) {
				status.className = "status off";
				status.textContent = "No answer from the PTZ Flow plugin. Quit and reopen Stream Deck.";
			}
		}, 6000);
		socket.onopen = () => {
			socket.send(JSON.stringify({ event: registerEvent, uuid }));
			send("sendToPlugin", { event: "options" });
		};
		socket.onmessage = (msg) => {
			const data = JSON.parse(msg.data);
			if (data.event === "sendToPropertyInspector" && data.payload?.event === "options") {
				options = data.payload;
				render();
			} else if (data.event === "didReceiveSettings") {
				settings = data.payload?.settings ?? {};
				render();
			}
		};
		// Pick up new scenes / moves while the inspector stays open.
		setInterval(() => {
			if (!document.activeElement || document.activeElement.tagName !== "SELECT") send("sendToPlugin", { event: "options" });
		}, 3000);
	};
})();
