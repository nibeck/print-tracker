# Print Notifier (v0.1) for the Snapmaker U1

An iPhone app plus a small helper ("relay") for your always-on home computer.

- **Print starts:** a Live Activity appears on your Lock Screen and in the Dynamic Island. It shows the file name, percent done, a countdown to the finish time, nozzle and bed temps, the active toolhead, and the layer.
- **Print paused:** you get a notification, for example on a filament runout.
- **Print finishes, fails or is cancelled:** you get a notification and the Live Activity shows its final state.

This works with the phone locked, the app closed, and the phone away from home.

## How it works

```
Snapmaker U1 (Moonraker API, LAN)
      ▲ polls every 5 s
      │
Home computer: relay.py ──► Apple Push (APNs) ──► iPhone Live Activity + notifications
      ▲
      └── the app registers its push tokens once, while on home Wi-Fi
```

iOS suspends apps soon after they go to the background, so an app can't keep polling the printer by itself. Apple's push service is the only reliable way to keep a Live Activity updating. The relay:

1. Sends a **push-to-start** when a print begins. This creates the Live Activity without opening the app (iOS 17.2+). We use iOS 18's *broadcast channel* option.
2. Sends **channel updates** about every 30 s, or when progress moves 1% or more. Updates are low priority, and the countdown ticks on its own between them.
3. Sends an **end** update and a normal **alert notification** when the print finishes.

While the app is open on home Wi-Fi, it also reads the printer directly every 3 s. If you leave the relay address blank, the app works in **app-only mode**: it starts the Live Activity and sends the finish notification itself, but only while it is open.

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
# edit project.yml: bundleIdPrefix, PRODUCT_BUNDLE_IDENTIFIER (both targets), DEVELOPMENT_TEAM
xcodegen
open PrintNotifier.xcodeproj
```

Run it on your iPhone. Allow notifications. Open Settings (the gear icon) and enter:
- **Printer IP**, from the U1's screen under network settings. Set a DHCP reservation on your router so the address doesn't change.
- **Home relay**: `<home computer IP>:8787`. Do this after step 3.

### 3. Relay on the home computer

```bash
mkdir -p ~/print-notifier && cp -r relay ~/print-notifier/ && cd ~/print-notifier/relay
python3 -m venv .venv && .venv/bin/pip install -r requirements.txt
cp config.example.toml config.toml   # fill in printer IP, team_id, key_id, key_path, bundle_id
.venv/bin/python relay.py --config config.toml
```

Next, open the app on home Wi-Fi. The relay log should show `Phone registered`, and the app should show **Registered ✓**. To test, run `.venv/bin/python relay.py --config config.toml --test-alert`. A notification should arrive.

To keep the relay running all the time, use `print-notifier-relay.service` (Linux/systemd) or `com.printnotifier.relay.plist` (macOS/launchd). Setup steps are inside each file. You can check on it with `curl http://<home computer>:8787/status`.

## Unverified so far

- **Port:** reports differ (80 vs. 7125). Both the app and the relay try 80 first, then 7125.
- **Moonraker field names** on the U1 (`print_stats`, `display_status`, `toolhead.extruder`, `extruder1..3`, `print_stats.info.current_layer/total_layer`) follow stock Klipper. If the percent looks wrong, turn on **Use layer count for %** in the app and `use_layer_progress` in the relay config.
- **401 errors** from the printer mean your network range isn't in `trusted_clients` in `moonraker.conf`.
- **Broadcast host:** Apple's docs show two hostnames for broadcast pushes. The relay tries both and remembers which one works.
- **Builds:** none of the Swift code has been compiled yet, because this was written on Linux. Expect a small fix or two on the first build in Xcode.
- **Sandbox vs. production:** builds run from Xcode use the APNs sandbox. TestFlight builds use production. The app tells the relay which one to use when it registers.

## Files

| Path | What |
|---|---|
| `ios/project.yml` | XcodeGen spec (app + widget extension, iOS 18) |
| `ios/Shared/PrintActivityAttributes.swift` | Live Activity data model. Must match the relay's JSON |
| `ios/App/MoonrakerClient.swift` | Reads printer status |
| `ios/App/PrintMonitor.swift` | Foreground polling, local Live Activity, relay registration |
| `ios/App/ContentView.swift` | Status screen + settings |
| `ios/Widget/PrintLiveActivity.swift` | Lock Screen and Dynamic Island UI |
| `relay/relay.py` | The relay (printer polling, APNs, `/register` and `/status`) |
| `docs/snapmaker-u1-lan-api.md` | Research notes on the U1's LAN API, with a checklist to verify on the real printer |
