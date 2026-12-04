# Stream Deck plugin

PTZ Flow has its own Stream Deck plugin. Instead of typing URLs into a Web Requests key, you drag a **PTZ Flow** action onto a key and pick the scene or preset from a list. The keys show what's happening live. **Hold to Move** keys pan, tilt and zoom the camera smoothly on any Stream Deck, and on a Stream Deck + the dials do the same.

The plugin talks to PTZ Flow on the same Mac (`127.0.0.1:7350`), so **Stream Deck and PTZ Flow must run on the same computer**, and PTZ Flow must be open. It needs **PTZ Flow 0.6.0 or later** and **Stream Deck 7.1 or later**.

## Install

A printable, step-by-step version of this guide is published at https://claude.ai/artifact/7LBFXWbEypNyacdGRpBW8F (private until shared).

### From a fresh clone (recommended)

You need Apple's developer tools (`xcode-select --install`) and **Node.js 20 or later** (`node -v` to check; install the LTS from nodejs.org or `brew install node`).

1. Open Terminal and start in your home folder. Working from `~` avoids the Desktop and Documents folders, which macOS protects:

   ```bash
   cd ~
   ```

   If Terminal says **Operation not permitted**, open System Settings › Privacy & Security › **Full Disk Access**, turn on **Terminal** (add it with **+** from Applications › Utilities if it isn't listed), quit Terminal with ⌘Q, reopen it and run `cd ~` again.

2. Get the code (or `cd ~/ptz-flow && git pull` if you cloned it here before):

   ```bash
   git clone https://github.com/ntschetterNY/ptz-flow.git
   cd ptz-flow
   ```

3. Build and install the app. This quits the old copy, replaces `/Applications/PTZ Flow.app` and opens the new one:

   ```bash
   scripts/update-from-source.sh
   ```

   Check it: `http://127.0.0.1:7350/state` in Safari on the same Mac should start with `{"connected"` and show version 0.6.0 or later.

4. With the Stream Deck app open, build and install the plugin. Stream Deck asks whether to install **PTZ Flow**; click **Install**:

   ```bash
   scripts/build-stream-deck-plugin.sh --install
   ```

5. In Stream Deck's action list on the right, open the **PTZ Flow** group.

To update later, run the same two scripts again from `~/ptz-flow`. Your keys keep their settings.

### From a release file

When a [GitHub release](https://github.com/ntschetterNY/ptz-flow/releases) has `PTZ-Flow-Stream-Deck-v<version>.streamDeckPlugin` attached, double-click it and click **Install**. You can also double-click `build/io.github.ntschetterny.ptzflow.streamDeckPlugin` from a build to install it on another Mac.

No Elgato account or Marketplace approval is needed.

## The actions

| Action | Press does | The key shows |
| --- | --- | --- |
| **Ecamm Scene** | Switches Ecamm to the scene and glides the camera to the move mapped to that scene | **Red** with "LIVE" while that scene is the one PTZ Flow last switched to, plus an amber bar while the camera glides |
| **Preset** | Goes to preset 1, 2, 3 or 4 (the four tiles in PTZ Flow) | The preset's picture and name. **Amber** frame with a progress bar while gliding, **green** frame once it's there |
| **Move** | Runs any saved move, without changing the Ecamm scene | Same as Preset |
| **AI Tracking** | Toggles tracking (or just on, or just off) | **Blue** while PTZ Flow is following someone |
| **Stop** | Holds the camera where it is | Turns red while something is moving |
| **Refocus** | Focuses once on the current shot and holds it | The focus mode |
| **Camera Power** | Turn On (wake, then go to the Turn On shot) or Turn Off (park, then standby) | "Waking camera…" etc. while it works, and whether the camera is on |
| **Hold to Move** | Hold to pan left/right, tilt up/down or zoom in/out (Fine, Normal or Fast). The camera eases in and glides to a stop when you let go. Hold two together to move diagonally | Amber while held |
| **Pan / Tilt / Zoom Dial** (Stream Deck + only) | Turn to move; press to switch between pan, tilt and zoom; tap the screen to stop | The axis and current speed |

When PTZ Flow isn't running, the keys go grey and say *Offline*. Pressing one then shows Stream Deck's warning triangle.

### Choosing a scene, preset or move

Click the key in the Stream Deck app. The settings panel underneath lists PTZ Flow's real scenes, presets and moves.

- **Scenes** are the Ecamm scene names you typed on your moves in PTZ Flow, plus any scene PTZ Flow has switched to before. For a scene that isn't listed yet, pick **Type a name…** and type it exactly as it's spelled in Ecamm.
- **Presets** are listed as `1: Full stage wide` and so on. If you reorder moves in PTZ Flow, the preset keys follow the new order.
- **Moves** are listed by name. A Move key stays linked to that move even if you rename it.

The lists fill in only while PTZ Flow is running. The top of the panel says *PTZ Flow 0.6.0* when it's connected.

### Dials (Stream Deck +)

This section only applies to the Stream Deck +. On other models, use **Hold to Move** keys.

Put the **Pan / Tilt / Zoom Dial** action on one, two or three dials, and set each one's axis (or press the dial to step through pan, tilt and zoom).

- Turn slowly for a slow, fine creep, and faster for a faster move. Let go and the camera glides to a stop instead of halting.
- Turning two dials at once moves both axes together (for example, a diagonal pan and tilt).
- **Speed** in the dial's settings (Fine, Normal or Fast) scales how much a turn does. PTZ Flow's joystick **Fine / Fast** setting also applies.
- Tap the touch screen above a dial to stop the camera.
- If Stream Deck quits while a dial is turning, PTZ Flow stops the camera by itself within half a second.

## Suggested layout (15-key Stream Deck, 5 x 3)

Two pages: the service page you use every week, and a **Camera** folder with manual controls. To make the folder, drag **Create Folder** (in the action list under *Stream Deck › Navigation*) onto a key, then double-click it to fill it. Stream Deck puts a Back key in its top-left corner.

**Service page**

| | | | | |
| --- | --- | --- | --- | --- |
| Scene: Walk-in | Scene: Worship | Scene: Sermon | Scene: Prayer | Scene: Slides |
| Preset 1 | Preset 2 | Preset 3 | Preset 4 | AI Tracking |
| Camera Power: On | Camera Power: Off | Refocus | 📁 Camera | Stop |

**Camera folder** (arrows around Stop, like a joystick)

| | | | | |
| --- | --- | --- | --- | --- |
| ‹ Back | Hold to Move: Tilt up, Fine | Hold to Move: Tilt up | | Hold to Move: Zoom in |
| Refocus | Hold to Move: Pan left | Stop | Hold to Move: Pan right | AI Tracking |
| | Hold to Move: Tilt down, Fine | Hold to Move: Tilt down | | Hold to Move: Zoom out |

Swap in your own scene names, and use the Fine keys for small framing touch-ups while live. Keep **Stop** in the same place on both pages so it's easy to find.

**Sharing the layout.** Once it's set up, you can save it as a file: Stream Deck › Settings › Profiles, right-click the profile, **Export**. Double-clicking that `.streamDeckProfile` on another Mac imports it. It can also be bundled into the plugin so it installs with it.

## Coming from Web Requests keys

The plugin replaces the Web Requests keys from the earlier setup guide. Both work at the same time, so you can switch over one key at a time. Delete a Web Requests key once its PTZ Flow key is in place. The rest of the earlier setup still applies:

- In Ecamm, remove the camera-preset recall from each scene, so the camera isn't moved twice.
- Turn on AppleScript in Ecamm › Preferences › Remote Control, and click **Allow** the first time macOS asks whether PTZ Flow may control Ecamm Live.

## Troubleshooting

- **Terminal says "Operation not permitted".** Give Terminal Full Disk Access (see Install), quit it with ⌘Q, reopen it and start with `cd ~`.
- **`npm: command not found`, or the plugin build fails on Node.** Install Node.js 20 or later, reopen Terminal, and run the plugin build again.
- **Stream Deck won't install the plugin.** Update the Stream Deck app to 7.1 or later.
- **Every key says Offline.** Open PTZ Flow. If it is open, check `http://127.0.0.1:7350/state` in a browser on the same Mac. It should show a page of text starting with `{"connected"`. If it says "unknown route", PTZ Flow is older than 0.6.0; update it.
- **A scene key never turns red.** PTZ Flow lights the scene it last switched to. If someone changes scenes in Ecamm directly, the key doesn't know. Also check the Ecamm switch worked: PTZ Flow's log shows "Ecamm scene → …".
- **A preset key has no picture.** In PTZ Flow, press **Save end point** on that preset (or Go to it once). The key picks up the new picture within about 30 seconds.
- **The settings panel lists nothing.** PTZ Flow isn't running, or has no moves yet.

## For developers

The plugin lives in [`stream-deck/`](../stream-deck) and uses Elgato's official Node.js SDK (`@elgato/streamdeck` v3). The key pictures are drawn as SVG in `src/render.ts`.

```bash
scripts/build-stream-deck-plugin.sh            # builds build/io.github.ntschetterny.ptzflow.streamDeckPlugin
scripts/build-stream-deck-plugin.sh --install  # ...and opens it, so Stream Deck installs it

cd stream-deck
npm ci
npm test            # dial easing, key pictures, and the HTTP calls (against a stand-in PTZ Flow)
npm run watch       # live-reload while developing (after: npx streamdeck link io.github.ntschetterny.ptzflow.sdPlugin)
npm run icons       # re-draw the static icons in imgs/ after changing src/render.ts
```

### What PTZ Flow exposes for it

These routes were added in 0.6.0 alongside the existing ones (`/scene`, `/preset`, `/move`, `/track`, `/stop`, `/focus`, `/power`, `/status`):

| Route | What it does |
| --- | --- |
| `/state` | JSON: version, camera connected, running move and its progress, last move, live scene, tracking, power status, focus mode, every known scene, and every move (with its preset number and whether it has a picture) |
| `/thumbnail/<move id>` | The move's end-point picture (JPEG) |
| `/jog/<pan>/<tilt>/<zoom>` | Joystick speed, each -1 to 1. The plugin repeats it about every 80 ms while a dial turns or a Hold to Move key is held. PTZ Flow stops the camera if no new one arrives for 0.4 s |
| `/jog/stop` | Stop jogging now |

The plugin checks `/state` twice a second while any PTZ Flow key is on screen, and every two seconds while PTZ Flow is closed.
