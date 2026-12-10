# Print Notifier (v0.2) for the Snapmaker U1

An iPhone app that talks to your U1 directly over your home network, plus an optional helper ("relay") for an always-on home computer.

- **Print running:** a Live Activity on your Lock Screen and in the Dynamic Island shows the file name, percent done, a progress bar, a countdown to the finish time, nozzle and bed temps, the active toolhead, and the layer.
- **Print finishes:** you get a notification and the Live Activity shows its final state.
- **Print paused or failed:** you get a notification (with the relay; without it, you see it next time you open the app).

## Two modes

The app is local-first. It works with no relay at all, and gets better when the relay is running.

| | App only | App + relay |
|---|---|---|
| Live status while the app is open | ✓ read straight from the printer every 3 s | ✓ same |
| Live Activity starts | when you open the app during a print | on its own when a print begins, even if the app is closed |
| Live Activity while the app is closed | progress bar and countdown keep moving from the printer's time estimate | real updates pushed from the relay |
| "Done" alert | local notification at the estimated finish time | accurate alert when the print actually ends |
| Paused / failed alerts | shown next time you open the app | ✓ |
| Works away from home | Live Activity keeps counting down; no new data | ✓ everything goes through Apple push |

The app shows which mode it's in under **Background updates**: *Live updates via relay* or *Local only*.

### Why the split

iOS suspends an app about 30 seconds after you leave it, so the app can't keep polling the printer. To keep moving anyway, the Live Activity uses a timer-based progress bar and countdown. iOS animates them toward the estimated finish without running any app code. The app also schedules a local "Print should be done" notification for that time. The catch: if the print pauses, fails or runs long, the phone doesn't know until you open the app again.

The relay fixes that. It watches the printer all the time and uses Apple's push service to start and update the Live Activity and send real alerts.

### How the two work together

```
                    ┌──────────── LAN (app open) ────────────┐
                    ▼                                         │
Snapmaker U1 (Moonraker)                               iPhone app ── starts/updates Live Activity
                    ▲                                         ▲       schedules estimated "done" alert
                    │ polls every 5 s                         │
Home computer: relay.py ──► Apple Push (APNs) ───────────────┘  (optional)
```

- **One Live Activity, never two.** If the app starts the Live Activity itself, it first tells the relay (`POST /claim`). The relay creates the job's broadcast channel without sending its own push-to-start, and the app subscribes the activity to that channel so the relay can keep updating it. If the relay started it first, the app just updates the existing one. If a duplicate ever slips through, the app removes it the next time it's open.
- **One "done" alert, never two.** Without the relay, the local alert fires at the estimated finish. With the relay connected, the local alert moves to 30 minutes after the estimate, as a safety net in case the relay goes quiet. When the relay's real alert arrives, a small notification extension removes the local one. That extension runs even if the app has been force-quit.
- **Relay goes down mid-print:** the Live Activity keeps counting down from the last estimate and shows "No update" once that runs out. The safety-net alert still fires.

Relay details: it sends a **push-to-start** when a print begins (iOS 17.2+, using iOS 18 *broadcast channels*), **channel updates** about every 30 s or when progress moves 1% or the estimate shifts 2+ minutes, and an **end** update plus a normal **alert** when the print finishes.

## What you need

- A Mac with Xcode 16 or later, and [XcodeGen](https://github.com/yonaskolb/XcodeGen) (`brew install xcodegen`)
- An iPhone on iOS 18 or later
- A paid Apple Developer account
- Python 3.11 or later on the home computer

## Setup

### 1. Apple Developer portal (one time)

1. **Identifiers → App ID** `com.<you>.printnotifier`. Turn on **Push Notifications**. In its configuration, also turn on **Broadcast Capability**. Xcode can't do this step.
2. **Keys → +** and create a key with **Apple Push Notifications service (APNs)** enabled. Download the `.p8` file (you can only download it once). Note the **Key ID** and your **Team ID**.

### 2. iOS app

```bash
cd ios
# edit project.yml: bundleIdPrefix, PRODUCT_BUNDLE_IDENTIFIER (all three targets), DEVELOPMENT_TEAM
xcodegen
open PrintNotifier.xcodeproj
```

Run it on your iPhone. Allow notifications and Live Activities. Open Settings (the gear icon) and enter:
- **Printer IP**, from the U1's screen under network settings. Set a DHCP reservation on your router so the address doesn't change.
- **Home relay** (optional): `<home computer IP>:8787`. Do this after step 3, or leave it blank to use the app on its own.

That's all you need for **app-only mode**. Step 1's Broadcast setting and step 3 are only for the relay.

### 3. Relay on the home computer (optional)

```bash
mkdir -p ~/print-notifier && cp -r relay ~/print-notifier/ && cd ~/print-notifier/relay
python3 -m venv .venv && .venv/bin/pip install -r requirements.txt
cp config.example.toml config.toml   # fill in printer IP, team_id, key_id, key_path, bundle_id
.venv/bin/python relay.py --config config.toml
```

Next, open the app on home Wi-Fi. The relay log should show `Phone registered`, and the app should show **Live updates via relay**. To test, run `.venv/bin/python relay.py --config config.toml --test-alert`. A notification should arrive.

To keep the relay running all the time, use `print-notifier-relay.service` (Linux/systemd) or `com.printnotifier.relay.plist` (macOS/launchd). Setup steps are inside each file. You can check on it with `curl http://<home computer>:8787/status`.

## Unverified so far

- **Port:** reports differ (80 vs. 7125). Both the app and the relay try 80 first, then 7125.
- **Moonraker field names** on the U1 (`print_stats`, `display_status`, `toolhead.extruder`, `extruder1..3`, `print_stats.info.current_layer/total_layer`) follow stock Klipper. If the percent looks wrong, turn on **Use layer count for %** in the app and `use_layer_progress` in the relay config.
- **401 errors** from the printer mean your network range isn't in `trusted_clients` in `moonraker.conf`.
- **Broadcast host:** Apple's docs show two hostnames for broadcast pushes. The relay tries both and remembers which one works.
- **Builds:** none of the Swift code has been compiled yet, because this was written on Linux. Expect a small fix or two on the first build in Xcode.
- **Notification extension:** Apple documents removing pending notifications from the app; doing it from a notification service extension is widely used but worth confirming on the device. If it doesn't work, the worst case is a "Check your print" alert 30 minutes after a print the relay already reported.
- **Sandbox vs. production:** builds run from Xcode use the APNs sandbox. TestFlight builds use production. The app tells the relay which one to use when it registers.

## Files

| Path | What |
|---|---|
| `ios/project.yml` | XcodeGen spec (app, widget extension, notification extension; iOS 18) |
| `ios/Shared/PrintActivityAttributes.swift` | Live Activity data model. Must match the relay's JSON |
| `ios/App/MoonrakerClient.swift` | Reads printer status |
| `ios/App/PrintMonitor.swift` | Foreground polling, Live Activity start/update/end, estimated "done" notification, relay hand-off |
| `ios/App/RelayClient.swift` | Optional relay: `/status`, `/claim`, `/register` |
| `ios/Shared/NotificationIDs.swift` | Notification ids shared by the app and the extension |
| `ios/NotificationService/NotificationService.swift` | Removes the estimated alert when the relay's real one arrives |
| `ios/App/ContentView.swift` | Status screen + settings |
| `ios/Widget/PrintLiveActivity.swift` | Lock Screen and Dynamic Island UI |
| `relay/relay.py` | The optional relay (printer polling, APNs, `/register`, `/claim` and `/status`) |
| `docs/snapmaker-u1-lan-api.md` | Research notes on the U1's LAN API, with a checklist to verify on the real printer |
