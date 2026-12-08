# Snapmaker U1 LAN status API

As of 2026-12-08. Live version: [Snapmaker U1 LAN status API](https://claude.ai/artifact/AFJVnNH6ReWShEPZbzEvwQ)

## Summary

The U1 runs Klipper with Snapmaker's fork of Moonraker, and in LAN mode Moonraker's standard API is reachable on port 80 at `http://<printer-ip>/` (proxied by nginx). Community tools such as [ha-snapmaker-u1](https://github-users.yhajoa.workers.dev/kbaker827/ha-snapmaker-u1), [Printago](https://docs.printago.io/docs/connecting-printers/snapmaker) and SimplyPrint all read status this way, with nothing installed on the printer.

Recommended approach: keep one websocket open to `ws://<printer-ip>/websocket`, subscribe to `print_stats`, `virtual_sdcard`, `display_status`, the extruders and `heater_bed`, and react to `print_stats.state` changes. Because an iPhone can't hold that socket open in the background, Mike's always-on home computer should hold it and push updates to the Live Activity through APNs.

There is no MQTT broker or Snapmaker-specific status protocol needed for this; it is all plain Moonraker JSON-RPC and HTTP.

## Connection and auth

On stock firmware, requests from private LAN addresses need no API key, because Moonraker's `trusted_clients` list allows them.

| Item | Value | Confidence |
| --- | --- | --- |
| Enable | Turn on LAN mode in the U1's touchscreen menu | Confirmed by users ([forum](https://forum.snapmaker.com/t/lan-mode-and-vlans/40541)) |
| HTTP base | `http://<printer-ip>/` (port 80, nginx proxy to Moonraker) | Confirmed ([ha-snapmaker-u1](https://github-users.yhajoa.workers.dev/kbaker827/ha-snapmaker-u1)) |
| Websocket | `ws://<printer-ip>/websocket`, JSON-RPC 2.0 | Confirmed (same source) |
| Port 7125 | Moonraker's default port; users report only port 80 is open on the U1 | Treat 80 as primary, 7125 as a guess |
| Auth on stock firmware | None for clients on standard private ranges (192.168.x, 10.x, 172.16-31.x) | Confirmed |
| Auth if your subnet is unusual | 401 Unauthorized; fix by adding the subnet to `trusted_clients` in `moonraker.conf` | Confirmed ([forum fix](https://forum.snapmaker.com/t/resolved-snapmaker-orca-and-u1-issue-error-401-unauthorized-see-solution/41047)) |
| Auth with API key | Header `X-Api-Key: <key>`, or `?token=<key>` on the websocket URL. Needed only with Extended Firmware forced logins or from another VLAN | Standard Moonraker; key location on the U1 web page is reported by one user |
| Discovery | mDNS on UDP 5353, or just enter the IP; a DHCP reservation is recommended | Confirmed |

Cross-VLAN or IPv6-global clients are not trusted by default, so the relay computer should sit on the same subnet as the printer.

## Field map

Every value the app needs comes from standard Klipper objects ([Moonraker printer objects](https://moonraker.readthedocs.io/en/stable/printer_objects/)); only time remaining has to be computed.

| App needs | Source | Notes |
| --- | --- | --- |
| Print started | `print_stats.state` changes to `printing` (from `standby`, `complete`, `cancelled` or `error`) | Also `notify_history_changed` with `action: added` |
| Print finished | `print_stats.state` becomes `complete`, `cancelled` or `error` | `notify_history_changed` with `action: finished` fires for all three; read `job.status` |
| Paused | `print_stats.state` = `paused` | |
| Percent complete | `virtual_sdcard.progress` (0.0 to 1.0, by file bytes) or `display_status.progress` (set by M73 if the slicer emits it) | One U1 user found progress far off and used layers instead ([HA thread](https://community.home-assistant.io/t/snapmaker-u1-integration-with-full-camera-wakeup-support/1012758)) |
| Layer | `print_stats.info.current_layer` / `total_layer` | Null unless the slicer sends `SET_PRINT_STATS_INFO`; Mike slices in Snapmaker Orca, which appears to send it, so layer count is the planned fallback for percent |
| Filename | `print_stats.filename` | Thumbnail and slicer estimate via `GET /server/files/metadata?filename=...` |
| Elapsed time | `print_stats.print_duration` (seconds printing, excludes pauses) | `total_duration` includes pauses |
| Time remaining | Computed: metadata `estimated_time` minus `print_duration`, or `print_duration / progress - print_duration` | Not a native field; the slicer estimate is usually steadier early in a print |
| Nozzle temps | `extruder`, `extruder1`, `extruder2`, `extruder3` -> `temperature`, `target` | U1 has four toolheads |
| Bed temp | `heater_bed.temperature`, `target` | |
| Filament used | `print_stats.filament_used` (mm) | |
| Error text | `print_stats.message`, `webhooks.state_message` | Snapmaker adds extra error objects (untested) |
| Printer online | `webhooks.state` = `ready` | `shutdown`, `error`, `startup` otherwise |

## Example requests

Replace `192.168.1.50` with the printer's IP. These are standard Moonraker calls ([JSON-RPC notifications](https://moonraker.readthedocs.io/en/latest/external_api/jsonrpc_notifications/)).

One-shot status over HTTP, good for a first test from the relay computer:

```bash
curl "http://192.168.1.50/printer/objects/query?print_stats&virtual_sdcard&display_status&heater_bed&extruder=temperature,target&extruder1=temperature,target&webhooks"
```

Slicer metadata for the current file (estimated time, layer count, thumbnails):

```bash
curl "http://192.168.1.50/server/files/metadata?filename=<print_stats.filename>"
```

Push updates over the websocket. Connect to `ws://192.168.1.50/websocket` (append `?token=<key>` only if auth is on), then send:

```json
{"jsonrpc": "2.0", "id": 1, "method": "printer.objects.subscribe",
 "params": {"objects": {
   "print_stats": null, "virtual_sdcard": ["progress"], "display_status": null,
   "heater_bed": ["temperature", "target"],
   "extruder": ["temperature", "target"], "extruder1": ["temperature", "target"],
   "extruder2": ["temperature", "target"], "extruder3": ["temperature", "target"],
   "webhooks": null}}}
```

The reply holds a full snapshot. After that, Moonraker sends only changed fields:

```json
{"jsonrpc": "2.0", "method": "notify_status_update",
 "params": [{"print_stats": {"state": "complete"}}, 578243.57]}
```

It also sends job events without any subscription:

```json
{"jsonrpc": "2.0", "method": "notify_history_changed",
 "params": [{"action": "finished", "job": {"filename": "part.gcode", "status": "completed"}}]}
```

Merge each partial update into a cached state object, and treat a socket drop as "printer offline" with reconnect and re-subscribe.

## Guesses and things to verify

None of this was tested against a real U1. These checks on Mike's printer settle the open points in about five minutes.

- [ ] Run the HTTP query above from the home computer and confirm it returns JSON without a 401.
- [ ] Start a short print and check whether `print_stats.info.current_layer` and `total_layer` are filled (expected: yes, since Mike slices in Snapmaker Orca).
- [ ] Compare `virtual_sdcard.progress` with `display_status.progress` and the layer ratio mid-print, then pick the one that tracks the screen best; the layer ratio is the fallback.
- [ ] Confirm the toolhead objects are named `extruder` through `extruder3` via `GET /printer/objects/list`.
- [ ] Check whether `estimated_time` appears in the file metadata.
- [ ] Check whether port 7125 answers (guess: closed, port 80 only).

Other guesses: Snapmaker's Moonraker fork is assumed to match upstream for these endpoints, since its changes aren't documented. The stock camera has no MJPEG stream; a snapshot needs `camera.start_monitor` over the websocket, then `/server/files/camera/monitor.jpg`.

## Sources

- [ha-snapmaker-u1 integration](https://github-users.yhajoa.workers.dev/kbaker827/ha-snapmaker-u1)
- [Printago: connecting a Snapmaker U1](https://docs.printago.io/docs/connecting-printers/snapmaker)
- [Snapmaker forum: 401 Unauthorized fix](https://forum.snapmaker.com/t/resolved-snapmaker-orca-and-u1-issue-error-401-unauthorized-see-solution/41047)
- [Snapmaker forum: LAN mode and VLANs](https://forum.snapmaker.com/t/lan-mode-and-vlans/40541)
- [Home Assistant community: U1 integration with camera wakeup](https://community.home-assistant.io/t/snapmaker-u1-integration-with-full-camera-wakeup-support/1012758)
- [Level1Techs: U1 bringup log](https://forum.level1techs.com/t/my-snapmaker-u1-bringup-log/255873)
- [Snapmaker u1-moonraker repository](https://github-users.yhajoa.workers.dev/Snapmaker/u1-moonraker)
- [Moonraker printer objects](https://moonraker.readthedocs.io/en/stable/printer_objects/)
- [Moonraker JSON-RPC notifications](https://moonraker.readthedocs.io/en/latest/external_api/jsonrpc_notifications/)
