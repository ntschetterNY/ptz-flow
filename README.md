# PTZ Flow

A Mac app that gives a BirdDog PTZ camera smooth, eased moves. It's built for a church stream: Stream Deck → Ecamm Live → Restream.

Today, recalling a camera preset makes the camera jump. With PTZ Flow, each Ecamm scene gets a **move**: an optional start point, an end point, a duration and an easing curve. The app plays the move by streaming small speed commands to the camera over VISCA-over-IP, and it corrects against the camera's reported position as it goes.

- **Interactive mockup:** [`site/`](site/index.html) (hosted on Vercel)
- **Research and open questions:** [`docs/RESEARCH.md`](docs/RESEARCH.md)

## Status

Early starter. It compiles and its unit tests run on GitHub Actions (macOS). **It hasn't been tested against a camera yet.**

| Piece | State |
| --- | --- |
| VISCA-over-IP client (pan/tilt/zoom drive, position read-back, focus) | written, unit-tested packet bytes |
| Eased move engine: A → B, 6 curves incl. "Swift" and "Silk", acceleration-limited, latency-aware correction, gentle settle | written, simulated in tests, needs on-camera calibration |
| Move editor: set/go to A and B, duration slider, add/delete moves | written |
| NDI preview (loads the NDI runtime at launch; low-bandwidth stream) | written, needs the NDI SDK for Apple installed |
| AI tracking (Apple Vision on-device, 1€ filter, dead zone, zoom-aware, eased start/stop) | written, needs tuning on the real stage |
| Stream Deck / script trigger (`http://127.0.0.1:7350/scene/<name>`) | written |
| Stream Deck plugin: scene/preset/move keys with dropdowns and live state, Stream Deck + dials | written, plugin unit-tested, needs a try on the real Stream Deck |
| Ecamm scene switch (AppleScript) | written, AppleScript wording to verify |
| Follow Ecamm: a scene picked in Ecamm itself runs its move (Ecamm Remote API) | written, needs a try with Ecamm |
| Focus modes (manual / smooth auto / one-push) | written |
| Update notice with a link to GitHub releases | written |
| Recording | not started |

## Run it on the Mac

You need macOS 14+ and Xcode (or `xcode-select --install`).

```bash
git clone https://github.com/ntschetterNY/ptz-flow.git
cd ptz-flow
scripts/build-app.sh          # builds build/PTZ Flow.app
cp -R "build/PTZ Flow.app" /Applications/
```

Then enter the camera's IP address in the app and press **Connect**. VISCA over IP has to be enabled on the camera (UDP 52381).

For the preview and AI tracking, install the free **NDI SDK for Apple** (ndi.video → For Developers → NDI SDK, pick *Apple*). PTZ Flow finds `libndi.dylib` in `/Library/NDI SDK for Apple/lib/macOS/` on its own; without it the app still runs, just without video. NDI® is a registered trademark of Vizrt NDI AB.

**Over a VPN:** NDI normally finds sources with Bonjour, which doesn't cross a VPN. PTZ Flow asks the camera's IP directly, and you can add other NDI machines under *Extra NDI addresses*. Use *Standard* preview quality on a slow link.

### Presets and moves

The left side is split: four **preset tiles** on top (each shows a picture of where it ends), and the selected move's settings below.

1. Jog the camera to the shot and press **Save end point**. That also grabs the tile's picture.
2. Pick a time and a curve. **Swift** is the quick one: it speeds up and slows down smoothly but doesn't crawl at the end. **Silk** is softer and slower to settle.
   To keep a scene's focus, get the shot sharp (**Refocus now**, or **Nearer** / **Farther**) and press **Save focus**. That move then goes to exactly that focus every time instead of autofocusing on arrival.
3. Click the tile (or press **Go**) to glide there. If the glide ends a few units off, it rolls in slowly at one steady speed; only a big miss uses the camera's own position move.
4. Optionally type the Ecamm scene name, and tick *Start AI tracking when it arrives* for shots like the sermon. A start point is optional and tucked away; most moves don't need one.

### Motion test and move records

Under **Motion**, press **Run motion test** once, off-air. For about a minute and a half the camera moves around where it is and then comes back. The test measures every speed step's real speed, how long the camera takes to change speed, whether it holds a steady speed, how far it coasts after stopping, and whether zoom changes pan speed. PTZ Flow then plans every glide from those numbers. The report is saved to `~/Library/Logs/PTZ Flow/`.

Two things the test found on the BirdDog shape how moves run:

- **Zoom runs at one steady speed per move.** The camera has only 15 zoom speeds, each 5–30% apart, so easing through them shows as surges. PTZ Flow picks the one zoom speed that fits the move, runs it through the middle of the move, and lets the camera's own ramp soften the start and stop.
- **Speed by zoom is allowed for.** With the camera's "speed by zoom" setting on, pan and tilt run about half as fast zoomed in. PTZ Flow plans pan and tilt for the zoom they'll be at. Turning the setting off in the BirdDog web page is still the cleanest.

Every glide is also recorded (each speed command and each position reading) as a CSV in `~/Library/Logs/PTZ Flow/Moves/`, and the app shows a one-line verdict for the last move: jerks, how much the speed wobbled, how far it got from the plan, and where it ended.

### Stream Deck setup (Stream Deck → PTZ Flow → Ecamm + camera)

**Recommended: the PTZ Flow Stream Deck plugin.** Double-click `PTZ-Flow-Stream-Deck-v<version>.streamDeckPlugin` from a release (or build it with `scripts/build-stream-deck-plugin.sh`). You get scene, preset, move, tracking, stop, refocus and camera-power keys with dropdowns of your real scenes and presets, keys that light up for the live scene and running preset, and smooth hold-to-move pan/tilt/zoom keys (or Stream Deck + dials). See [docs/STREAM-DECK.md](docs/STREAM-DECK.md).

Either way, also:

1. In Ecamm, remove the camera-preset recall from each scene, so the camera isn't moved twice.
2. Turn on AppleScript in Ecamm › Preferences › Remote Control. The first time PTZ Flow switches a scene, macOS asks "PTZ Flow wants to control Ecamm Live". Click **Allow**.
3. In PTZ Flow, Settings › Ecamm scenes, pick the shot for each Ecamm scene.

**Without the plugin**, any tool that can open a URL works. For example, install **Web Requests** (by Adrian Mullings) from the Stream Deck Marketplace, drag its **HTTP** action onto a key, and set it to `GET http://127.0.0.1:7350/scene/Sermon` (write spaces as `%20`). Remove the old Ecamm scene action from those keys; PTZ Flow switches the Ecamm scene itself.

### Changing scenes in Ecamm (Ecamm → PTZ Flow → camera)

Scenes picked in Ecamm itself also move the camera: clicking a scene in Ecamm, Ecamm's own Stream Deck keys, next/previous scene. Settings › **Ecamm scenes** › **Pick shots for scenes…** opens a window listing every Ecamm scene with a picker for the PTZ Flow shot it uses; several scenes can share one shot (say three Sermon scenes all on Pulpit close). The same list drives `/scene/<name>` Stream Deck keys. It also has the on/off switch and shows whether PTZ Flow is connected. (Before 0.15.0 each move named one scene; those names are moved into this list on the first launch.)

- The first time, Ecamm asks whether to allow **PTZ Flow**. Click **Allow** (or tick PTZ Flow later in Ecamm › Settings › Remote Control).
- PTZ Flow finds Ecamm on the same Mac over Bonjour and asks for the live scene twice a second, so a move starts up to about half a second after the click. A PTZ Flow Stream Deck key is still instant.
- No double moves: when a PTZ Flow Stream Deck key switches the scene, PTZ Flow already started the move, so it ignores Ecamm reporting that same scene. PTZ Flow only reads the scene from Ecamm here; it never switches it back.
- Opening PTZ Flow (or Ecamm) doesn't move the camera: the scene that's already live is just noted.
- As above, remove the camera-preset recall from each Ecamm scene, or the camera gets two moves at once.

PTZ Flow has to be running. To check that it's listening, open `http://127.0.0.1:7350/status` in a browser on that Mac.

| Route | What it does |
| --- | --- |
| `/scene/<name>` | switch Ecamm to `<name>` and run the move mapped to it |
| `/move/<id>` | run a move without touching Ecamm |
| `/preset/1` … `/preset/4` | go to a preset tile |
| `/power/on` | wake the camera, wait for start-up, go to the Turn On shot (default: Pulpit close) |
| `/power/off` | tilt all the way down, zoom all the way out, then standby (keeps dust off the lens) |
| `/track/on`, `/track/off`, `/track/toggle` | AI tracking (it eases in and out) |
| `/stop` | hold the camera where it is |
| `/focus` | focus once on the current shot (One Push) and hold it |
| `/focus/fixed` | send the lens back to the fixed focus point (Settings › Focus › Fixed focus point) |
| `/status` | JSON status |
| `/state` | full JSON state for the Stream Deck plugin (scenes, presets, moves, what's live) |
| `/thumbnail/<move id>` | a move's end-point picture (JPEG) |
| `/jog/<pan>/<tilt>/<zoom>`, `/jog/stop` | joystick speed, each -1 to 1; stops by itself after 0.4 s without a new one |

## Updating

There's no Apple Developer account yet, so updates are manual but easy:

- The app checks GitHub releases on launch and every 6 hours. When a newer one exists, it shows a banner with a **link to the release**.
- To update in place, run `scripts/update-from-source.sh`. It pulls, rebuilds and reinstalls on this Mac.

### Releasing a new version

1. Bump `AppVersion.current` in `Sources/PTZFlowCore/AppVersion.swift`.
2. Merge to `main`, then publish a GitHub release tagged `v<version>`, e.g. `v0.2.0`.
3. The **Release** workflow builds `PTZ-Flow-<version>.zip` and the Stream Deck plugin, and attaches both to the release.

## Layout

```
Sources/PTZFlowCore/   camera protocol, motion math, update checks, control server (unit-tested)
Sources/PTZFlow/       SwiftUI app
Tests/                 XCTest
scripts/               build and local-update scripts (app and Stream Deck plugin)
stream-deck/           Stream Deck plugin (Elgato Node.js SDK, TypeScript)
site/                  static mockup + notes (Vercel)
docs/                  research notes, Stream Deck plugin guide
```
