#!/usr/bin/env python3
"""
Print Notifier relay.

Optional add-on to the iPhone app. The app works on its own: while open it reads
the printer directly and runs the Live Activity from the printer's time estimate.
This relay adds what the app can't do while iOS has it suspended.

Runs on an always-on computer on the same network as the Snapmaker U1. It polls
the printer's Moonraker API and talks to Apple Push Notification service (APNs):

  * print starts   -> push-to-start a Live Activity on the phone, subscribed to a
                      new broadcast channel for this job (iOS 18+)
  * while printing -> broadcast Live Activity updates on that channel
  * paused         -> Live Activity update + a regular alert notification
  * finished       -> end the Live Activity + a regular "Print finished" alert

The phone registers its tokens once with POST /register while on home Wi-Fi.
After that the phone can be anywhere: everything goes through Apple.

If the app starts a Live Activity itself (it was open when the print began), it
first calls POST /claim. The relay then creates the job and its broadcast channel
without a push-to-start, and the app subscribes its activity to that channel, so
there's only ever one Live Activity. Alerts carry "printEvent" and
"mutable-content", so the app's notification extension can drop its estimated
"should be done" backup when the real alert arrives.

Usage:  python3 relay.py --config config.toml
        python3 relay.py --config config.toml --test-alert   # send a test notification
"""
from __future__ import annotations

import argparse
import json
import logging
import os
import threading
import time
import tomllib
import urllib.parse
import uuid
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path

import httpx
import jwt

log = logging.getLogger("relay")

ACTIVE_STATES = {"printing", "paused"}
FINISHED_STATES = {"complete", "cancelled", "error"}
QUERY_OBJECTS = [
    "print_stats", "virtual_sdcard", "display_status", "toolhead", "heater_bed",
    "extruder", "extruder1", "extruder2", "extruder3", "webhooks",
]
# Must match `struct PrintActivityAttributes` in ios/Shared/PrintActivityAttributes.swift
ATTRIBUTES_TYPE = "PrintActivityAttributes"


# --------------------------------------------------------------------------- state

class State:
    """Small JSON file so a relay restart mid-print doesn't start a second Live Activity."""

    def __init__(self, path: Path):
        self.path = path
        self.lock = threading.Lock()
        self.data: dict = {}
        if path.exists():
            try:
                self.data = json.loads(path.read_text())
            except Exception:
                log.warning("Couldn't read %s, starting fresh", path)

    def get(self, key, default=None):
        with self.lock:
            return self.data.get(key, default)

    def update(self, **kw):
        with self.lock:
            self.data.update(kw)
            tmp = self.path.with_suffix(".tmp")
            tmp.write_text(json.dumps(self.data, indent=2))
            os.replace(tmp, self.path)


# --------------------------------------------------------------------------- printer

class Printer:
    def __init__(self, cfg: dict):
        self.host = cfg["host"]
        port = cfg.get("port")
        # Reports say the U1 serves Moonraker on port 80 in LAN mode; stock Moonraker is 7125.
        self.ports = [int(port)] if port else [80, 7125]
        self.api_key = cfg.get("api_key") or None
        self.use_layer_progress = bool(cfg.get("use_layer_progress", False))
        self.client = httpx.Client(timeout=5)
        self.meta_cache: dict[str, float | None] = {}

    def _get(self, path: str) -> dict:
        headers = {"X-Api-Key": self.api_key} if self.api_key else {}
        last_err: Exception | None = None
        for port in list(self.ports):
            try:
                r = self.client.get(f"http://{self.host}:{port}{path}", headers=headers)
                if r.status_code in (401, 403):
                    raise RuntimeError(
                        "Printer refused the request (401). Add this computer's network to "
                        "trusted_clients in moonraker.conf, or set api_key.")
                r.raise_for_status()
                if self.ports[0] != port:  # remember the port that worked
                    self.ports.remove(port)
                    self.ports.insert(0, port)
                return r.json()
            except RuntimeError:
                raise
            except Exception as e:
                last_err = e
        raise last_err or RuntimeError("no ports to try")

    def estimated_time(self, filename: str) -> float | None:
        if filename not in self.meta_cache:
            try:
                q = urllib.parse.quote(filename)
                res = self._get(f"/server/files/metadata?filename={q}").get("result", {})
                self.meta_cache[filename] = res.get("estimated_time")
            except Exception:
                return None  # retry next poll
        return self.meta_cache[filename]

    def snapshot(self) -> dict:
        res = self._get("/printer/objects/query?" + "&".join(QUERY_OBJECTS))
        status = res.get("result", {}).get("status", {})
        obj = lambda k: status.get(k) or {}

        ps = obj("print_stats")
        state = ps.get("state") or "standby"
        filename = ps.get("filename") or ""
        elapsed = int(ps.get("print_duration") or 0)
        info = ps.get("info") or {}
        cur_layer, total_layers = info.get("current_layer"), info.get("total_layer")

        progress = obj("display_status").get("progress") or 0
        if progress <= 0:
            progress = obj("virtual_sdcard").get("progress") or 0
        if self.use_layer_progress and cur_layer and total_layers:
            progress = cur_layer / total_layers
        if state == "complete":
            progress = 1.0
        progress = max(0.0, min(1.0, float(progress)))

        active_name = obj("toolhead").get("extruder") or "extruder"
        ext = obj(active_name)
        tool_idx = int(active_name.replace("extruder", "") or 0)
        bed = obj("heater_bed")

        remaining = None
        est = self.estimated_time(filename) if filename else None
        if est:
            remaining = max(est - elapsed, 0)
        elif progress > 0.03 and elapsed > 60:
            remaining = elapsed / progress - elapsed
        eta = time.time() + remaining if (remaining is not None and state in ACTIVE_STATES) else None

        return {
            "fileName": filename,
            "content": {
                "progress": round(progress, 4),
                "state": state,
                "elapsed": elapsed,
                "etaUnix": round(eta) if eta else None,
                "nozzleTemp": round(float(ext.get("temperature") or 0), 1),
                "nozzleTarget": round(float(ext.get("target") or 0), 1),
                "bedTemp": round(float(bed.get("temperature") or 0), 1),
                "bedTarget": round(float(bed.get("target") or 0), 1),
                "currentLayer": cur_layer,
                "totalLayers": total_layers,
                "activeTool": tool_idx + 1,
                "message": ps.get("message") or None,
                "updatedUnix": round(time.time()),
            },
        }


# --------------------------------------------------------------------------- APNs

class APNs:
    HOSTS = {
        "sandbox": {
            "device": "https://api.sandbox.push.apple.com",
            "broadcast": ["https://api.sandbox.push.apple.com", "https://api-broadcast.sandbox.push.apple.com"],
            "manage": "https://api-manage-broadcast.sandbox.push.apple.com:2195",
        },
        "production": {
            "device": "https://api.push.apple.com",
            "broadcast": ["https://api.push.apple.com", "https://api-broadcast.push.apple.com"],
            "manage": "https://api-manage-broadcast.push.apple.com:2196",
        },
    }

    def __init__(self, cfg: dict):
        self.team_id = cfg["team_id"]
        self.key_id = cfg["key_id"]
        self.bundle_id = cfg["bundle_id"]
        self.key = Path(cfg["key_path"]).expanduser().read_text()
        self.client = httpx.Client(http2=True, timeout=15)
        self._token, self._token_at = "", 0.0

    def _jwt(self) -> str:
        # APNs wants a token refreshed at most every 20 min and at least every 60 min.
        if time.time() - self._token_at > 40 * 60:
            self._token = jwt.encode({"iss": self.team_id, "iat": int(time.time())},
                                     self.key, algorithm="ES256", headers={"kid": self.key_id})
            self._token_at = time.time()
        return self._token

    def _post(self, url: str, headers: dict, body: dict | None) -> httpx.Response:
        headers = {"authorization": f"bearer {self._jwt()}", **headers}
        data = json.dumps(body, separators=(",", ":")) if body is not None else None
        r = self.client.post(url, headers=headers, content=data)
        if r.status_code >= 300:
            log.warning("APNs %s -> %s %s", url.split("/")[2], r.status_code, r.text)
        return r

    def create_channel(self, env: str) -> str | None:
        url = f"{self.HOSTS[env]['manage']}/1/apps/{self.bundle_id}/channels"
        # Policy 0 = no message storage: higher publish budget; a missed update is
        # replaced by the next one anyway.
        r = self._post(url, {}, {"message-storage-policy": 0, "push-type": "LiveActivity"})
        return r.headers.get("apns-channel-id") if r.status_code == 201 else None

    def delete_channel(self, env: str, channel: str):
        url = f"{self.HOSTS[env]['manage']}/1/apps/{self.bundle_id}/channels"
        headers = {"authorization": f"bearer {self._jwt()}", "apns-channel-id": channel}
        try:
            self.client.delete(url, headers=headers)
        except Exception as e:
            log.info("Channel delete failed (harmless): %s", e)

    def push_to_start(self, env: str, token: str, payload: dict) -> bool:
        r = self._post(f"{self.HOSTS[env]['device']}/3/device/{token}", {
            "apns-push-type": "liveactivity",
            "apns-topic": f"{self.bundle_id}.push-type.liveactivity",
            "apns-priority": "10",
        }, payload)
        return r.status_code == 200

    def broadcast(self, env: str, channel: str, payload: dict, priority: int) -> bool:
        hosts = self.HOSTS[env]["broadcast"]
        for host in list(hosts):
            try:
                r = self._post(f"{host}/4/broadcasts/apps/{self.bundle_id}", {
                    "apns-push-type": "liveactivity",
                    "apns-channel-id": channel,
                    "apns-priority": str(priority),
                    "apns-expiration": "0",
                }, payload)
            except httpx.HTTPError as e:
                log.warning("Broadcast via %s failed: %s", host, e)
                continue
            if r.status_code == 200:
                if hosts[0] != host:  # remember which documented host works
                    hosts.remove(host)
                    hosts.insert(0, host)
                return True
            if r.status_code != 404:
                return False
        return False

    def alert(self, env: str, device_token: str, title: str, body: str, event: str | None = None) -> bool:
        payload: dict = {"aps": {"alert": {"title": title, "body": body}, "sound": "default"}}
        if event:
            # Lets the app's notification service extension remove its estimated
            # "should be done" notification, so the user gets only this one.
            payload["aps"]["mutable-content"] = 1
            payload["printEvent"] = event
        r = self._post(f"{self.HOSTS[env]['device']}/3/device/{device_token}", {
            "apns-push-type": "alert",
            "apns-topic": self.bundle_id,
            "apns-priority": "10",
        }, payload)
        return r.status_code == 200


# --------------------------------------------------------------------------- relay logic

def display_name(filename: str) -> str:
    base = os.path.basename(filename)
    return base[:-6] if base.lower().endswith(".gcode") else base


def fmt_duration(sec: int) -> str:
    h, m = sec // 3600, (sec % 3600) // 60
    return f"{h}h {m}m" if h else f"{m}m"


class Relay:
    def __init__(self, cfg: dict, state: State):
        self.cfg = cfg
        self.state = state
        self.printer = Printer(cfg["printer"])
        self.apns = APNs(cfg["apns"])
        self.printer_name = cfg["printer"].get("name", "Snapmaker U1")
        self.poll = float(cfg.get("relay", {}).get("poll_seconds", 5))
        self.update_every = float(cfg.get("relay", {}).get("update_seconds", 30))
        self.last_snapshot: dict | None = None
        self.last_error: str | None = None
        self._last_push = 0.0
        self._last_pushed: dict | None = None
        # The poll loop and the phone's /claim requests both create jobs.
        self.lock = threading.RLock()

    @property
    def env(self) -> str:
        return self.state.get("environment") or self.cfg["apns"].get("environment", "sandbox")

    # -- main loop
    def run_forever(self):
        log.info("Watching printer at %s", self.printer.host)
        while True:
            try:
                snap = self.printer.snapshot()
                self.last_snapshot, self.last_error = snap, None
                with self.lock:
                    self.handle(snap)
            except Exception as e:
                if str(e) != self.last_error:
                    log.warning("Poll failed: %s", e)
                self.last_error = str(e)
            time.sleep(self.poll)

    def handle(self, snap: dict):
        c = snap["content"]
        st = c["state"]
        job = self.state.get("job")  # {"file":..., "channel":..., "state":...}

        if st in ACTIVE_STATES:
            if not job or job.get("file") != snap["fileName"]:
                if job:
                    self.finish(job, snap, override_state="cancelled", notify=False)
                self.start(snap)
                return
            if job.get("state") != st:
                self.state.update(job={**job, "state": st})
                if st == "paused":
                    self.notify("Print paused", f"{display_name(snap['fileName'])} at {round(c['progress']*100)}%."
                                + (f" {c['message']}" if c.get("message") else ""), event="paused")
                self.update(job, c, priority=10, force=True)
            else:
                self.update(job, c)
        elif job:
            # Finished, or went back to standby (e.g. relay missed the end state)
            self.finish(job, snap)

    def start(self, snap: dict):
        token = self.state.get("push_to_start_token")
        c = snap["content"]
        name = display_name(snap["fileName"])
        log.info("Print started: %s", name)
        job = {"file": snap["fileName"], "state": c["state"], "channel": None, "started": time.time(),
               "pushToStartSent": False, "claimed": False}
        if not token:
            log.warning("No phone registered yet; open the app on home Wi-Fi to register.")
            self.state.update(job=job)
            return
        channel = self.apns.create_channel(self.env)
        if not channel:
            log.error("Couldn't create a broadcast channel. Is Broadcast enabled for the App ID?")
        job["channel"] = channel
        aps = {
            "timestamp": int(time.time()),
            "event": "start",
            "content-state": c,
            "stale-date": int(time.time() + 5 * 60),
            "attributes-type": ATTRIBUTES_TYPE,
            "attributes": {"fileName": name, "printerName": self.printer_name, "channelId": channel},
            "alert": {"title": "Print started", "body": f"{name} on {self.printer_name}"},
        }
        if channel:
            aps["input-push-channel"] = channel
        ok = self.apns.push_to_start(self.env, token, {"aps": aps})
        log.info("Push-to-start %s", "sent" if ok else "FAILED")
        job["pushToStartSent"] = ok
        self.state.update(job=job)
        self._last_push, self._last_pushed = time.time(), c

    def claim(self, filename: str) -> dict:
        """The app is starting its own Live Activity for this print. Create (or
        return) the job and its channel, without a push-to-start."""
        with self.lock:
            job = self.state.get("job")
            if job and job.get("file") == filename:
                if not job.get("channel"):
                    job = {**job, "channel": self.apns.create_channel(self.env)}
                    self.state.update(job=job)
                return job
            if job:  # leftover from an earlier print
                snap = self.last_snapshot or {"fileName": job["file"], "content": {
                    "progress": 0, "state": "cancelled", "elapsed": 0, "etaUnix": None,
                    "nozzleTemp": 0, "nozzleTarget": 0, "bedTemp": 0, "bedTarget": 0}}
                self.finish(job, snap, override_state="cancelled", notify=False)
            channel = self.apns.create_channel(self.env)
            if not channel:
                log.error("Couldn't create a broadcast channel. Is Broadcast enabled for the App ID?")
            job = {"file": filename, "state": "printing", "channel": channel, "started": time.time(),
                   "pushToStartSent": False, "claimed": True}
            log.info("App started its own Live Activity for %s; relay will push updates", display_name(filename))
            self.state.update(job=job)
            self._last_push, self._last_pushed = 0.0, None
            return job

    def update(self, job: dict, c: dict, priority: int = 5, force: bool = False):
        if not job.get("channel"):
            return
        now = time.time()
        prev = self._last_pushed or {}
        eta_moved = abs((c.get("etaUnix") or 0) - (prev.get("etaUnix") or 0)) >= 120
        changed = (abs(c["progress"] - prev.get("progress", -1)) >= 0.01
                   or c.get("currentLayer") != prev.get("currentLayer") or eta_moved)
        if not force and (now - self._last_push < self.update_every or not changed) and now - self._last_push < 5 * 60:
            return
        payload = {"aps": {"timestamp": int(now), "event": "update", "content-state": c,
                           "stale-date": int(now + 5 * 60)}}
        if self.apns.broadcast(self.env, job["channel"], payload, priority):
            self._last_push, self._last_pushed = now, c

    def finish(self, job: dict, snap: dict, override_state: str | None = None, notify: bool = True):
        c = dict(snap["content"])
        st = override_state or c["state"]
        if st not in FINISHED_STATES:
            st = "cancelled"  # back to standby without a clear end state
        c["state"], c["etaUnix"] = st, None
        if st == "complete":
            c["progress"] = 1.0
        name = display_name(job["file"])
        log.info("Print %s: %s", st, name)
        if job.get("channel"):
            now = int(time.time())
            payload = {"aps": {"timestamp": now, "event": "end", "content-state": c,
                               "dismissal-date": now + 30 * 60}}
            self.apns.broadcast(self.env, job["channel"], payload, 10)
            self.apns.delete_channel(self.env, job["channel"])
        if notify:
            if st == "complete":
                self.notify("Print finished", f"{name} finished in {fmt_duration(c['elapsed'])}.", event=st)
            elif st == "cancelled":
                self.notify("Print cancelled", name, event=st)
            else:
                self.notify("Print failed", c.get("message") or name, event="error")
        self.state.update(job=None)
        self._last_pushed = None

    def notify(self, title: str, body: str, event: str | None = None):
        token = self.state.get("device_token")
        if not token:
            log.warning("No device token registered; can't send '%s'", title)
            return
        ok = self.apns.alert(self.env, token, title, body, event)
        log.info("Alert '%s' %s", title, "sent" if ok else "FAILED")


# --------------------------------------------------------------------------- HTTP API for the phone

def make_handler(relay: Relay, secret: str | None):
    class Handler(BaseHTTPRequestHandler):
        def _send(self, code: int, body: dict):
            data = json.dumps(body).encode()
            self.send_response(code)
            self.send_header("Content-Type", "application/json")
            self.send_header("Content-Length", str(len(data)))
            self.end_headers()
            self.wfile.write(data)

        def _authorized(self) -> bool:
            return not secret or self.headers.get("X-Relay-Secret") == secret

        def do_GET(self):
            if self.path == "/status":
                if not self._authorized():
                    return self._send(401, {"error": "bad secret"})
                return self._send(200, {
                    "registered": bool(relay.state.get("push_to_start_token")),
                    "environment": relay.env,
                    "job": relay.state.get("job"),
                    "printer": relay.last_snapshot,
                    "error": relay.last_error,
                })
            self._send(404, {"error": "not found"})

        def do_POST(self):
            if self.path not in ("/register", "/claim"):
                return self._send(404, {"error": "not found"})
            if not self._authorized():
                return self._send(401, {"error": "bad secret"})
            try:
                n = int(self.headers.get("Content-Length") or 0)
                body = json.loads(self.rfile.read(n) or b"{}")
            except Exception:
                return self._send(400, {"error": "bad json"})
            if self.path == "/claim":
                filename = body.get("fileName")
                if not isinstance(filename, str) or not filename:
                    return self._send(400, {"error": "fileName required"})
                try:
                    return self._send(200, relay.claim(filename))
                except Exception as e:
                    log.warning("Claim failed: %s", e)
                    return self._send(500, {"error": str(e)})
            updates = {}
            if body.get("pushToStartToken"):
                updates["push_to_start_token"] = body["pushToStartToken"]
            if body.get("deviceToken"):
                updates["device_token"] = body["deviceToken"]
            if body.get("environment") in ("sandbox", "production"):
                updates["environment"] = body["environment"]
            if not updates:
                return self._send(400, {"error": "no tokens"})
            relay.state.update(**updates)
            log.info("Phone registered (%s)", ", ".join(sorted(updates)))
            self._send(200, {"ok": True})

        def log_message(self, fmt, *args):
            log.debug("http: " + fmt, *args)

    return Handler


def main():
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("--config", default="config.toml")
    ap.add_argument("--test-alert", action="store_true", help="send a test notification and exit")
    ap.add_argument("-v", "--verbose", action="store_true")
    args = ap.parse_args()
    logging.basicConfig(level=logging.DEBUG if args.verbose else logging.INFO,
                        format="%(asctime)s %(levelname)s %(message)s")

    cfg_path = Path(args.config).expanduser()
    cfg = tomllib.loads(cfg_path.read_text())
    rcfg = cfg.get("relay", {})
    state = State(Path(rcfg.get("state_file", cfg_path.parent / "state.json")).expanduser())
    relay = Relay(cfg, state)

    if args.test_alert:
        relay.notify("Print Notifier", "Test notification from your relay.")
        return

    port = int(rcfg.get("listen_port", 8787))
    server = ThreadingHTTPServer(("0.0.0.0", port), make_handler(relay, rcfg.get("shared_secret") or None))
    threading.Thread(target=server.serve_forever, daemon=True).start()
    log.info("Listening for the phone on port %d", port)
    relay.run_forever()


if __name__ == "__main__":
    main()
