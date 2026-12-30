#!/usr/bin/env python3
"""Sign Voice: local helper for the Sign Voice page.

- Keeps the Sign-Speak secret key on this Mac. The page only ever gets a short-lived
  "client secret" for one live session.
- Turns English text into speech (Sign-Speak /audio/speech, or the Mac's own voice as a
  backup) for the page to play into the call app through BlackHole. (The Mac app speaks by itself.)
- Passes what the Mac app says on to Google Meet, through the Chrome extension in meet-extension/.
- Follows the mute button in Zoom, FaceTime and Google Meet: muted = Sign Voice pauses.

Listens on 127.0.0.1 only. Uses only the Python standard library.
Run the built-in tests (no Sign-Speak calls, no credit used):  python3 server.py --selftest
"""
from __future__ import annotations

import hashlib
import http.client
import json
import os
import queue
import re
import shutil
import socket
import subprocess
import sys
import tempfile
import threading
import time
from collections import OrderedDict
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path
from urllib.parse import urlparse

# =============================== 1. Settings ===============================
HOST, PORT = "127.0.0.1", 8766
ROOT = Path(__file__).resolve().parent          # the code (inside the app, or ~/sign-voice)
# Your key and settings. The desktop app keeps them in ~/Library/Application Support/Sign Voice.
DATA = Path(os.environ.get("SIGN_VOICE_DATA") or ROOT)
KEYS = DATA / ".keys"
# The audio tool (makes the "Sign Voice" microphone) is the app's own program, run with a command.
# Inside the app that's Contents/MacOS/Sign Voice; calling it directly (not a copy) means macOS only
# ever has to approve one program.
_APP_PROGRAM = ROOT.parent.parent / "MacOS" / "Sign Voice"
AUDIO_TOOL = _APP_PROGRAM if _APP_PROGRAM.exists() else ROOT / "svaudio"
PAGES = {"/": "app.html"}
# Lets Chrome install Sign Voice as its own app (own name and icon in the Dock). The icons are
# drawn by `./start.sh --build-app` into the app's copy of the code.
ICONS = {"/icon-512.png": "icon-512.png", "/icon-maskable.png": "icon-maskable.png"}
MANIFEST = {
    "id": "/", "name": "Sign Voice", "short_name": "Sign Voice", "start_url": "/", "scope": "/",
    "display": "standalone", "display_override": ["window-controls-overlay"],   # header in the title bar
    "background_color": "#F6F5F2", "theme_color": "#F6F5F2",
    "description": "Sign to your camera; Sign Voice speaks it in your call.",
    "icons": [{"src": "/icon-512.png", "sizes": "512x512", "type": "image/png", "purpose": "any"},
              {"src": "/icon-maskable.png", "sizes": "512x512", "type": "image/png", "purpose": "maskable"}],
}
INSTALLED_APP = Path.home() / "Applications" / "Chrome Apps.localized" / "Sign Voice.app"
# Requests must name this helper as the host (blocks "DNS rebinding": a website that points its
# own name at 127.0.0.1 to reach the helper), and POSTs must come from the Sign Voice page.
HOSTS = {f"127.0.0.1:{PORT}", f"localhost:{PORT}"}
ALLOWED_ORIGINS = {f"http://127.0.0.1:{PORT}", f"http://localhost:{PORT}"}
# The Google Meet extension (meet-extension/) has a fixed ID, set by the "key" in its manifest.
MEET_ORIGIN = "chrome-extension://hkecaemgikmffjcpipljmijeoaamnecp"
MAX_BODY = 8 * 1024
MAX_SOUND = 16 * 1024 * 1024   # one spoken sentence as text: about 4 minutes of speech
MAX_SPEAK = 1000

SIGNSPEAK_HOST = "api.sign-speak.com"
# Sign-Speak's live times to a finished sentence: glance 1.91 s, view 2.09 s (their pick for live
# captions), gaze 3.37 s (made for uploaded videos). The faster iris.5.glimpse can't be offered: Sign-Speak
# refuses it with sign activity detection, which every session here uses, and with continuous mode.
MODELS = {"iris.5.glance", "iris.5.view", "iris.5.gaze"}
VOICES = {"default-female", "default-male"}
# Sign-Speak's speech service answered 503 "overloaded" all of Dec 17, so the user chose the Mac's
# own voice. Set True to try Sign-Speak's voice first again (the Mac voice stays the backup).
USE_SIGNSPEAK_VOICE = False
# Best installed Mac voice wins: any "(Premium)" one from the list, then "(Enhanced)", then plain.
MAC_VOICES = {"default-female": ["Ava", "Zoe", "Allison", "Susan", "Samantha"],
              "default-male": ["Evan", "Nathan", "Tom", "Reed"]}
SPEECH_TIMEOUT = 6      # seconds to wait for Sign-Speak's voice before using the Mac's
SPEECH_BREAKER = 30     # after a Sign-Speak voice failure, use the Mac's voice for this long
SETTINGS = DATA / "settings.json"
# Settings pages the setup checklist can open (fixed list: the page can't open anything else).
OPEN_TARGETS = {
    "camera": ["open", "x-apple.systempreferences:com.apple.preference.security?Privacy_Camera"],
    "accessibility": ["open", "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility"],
    "automation": ["open", "x-apple.systempreferences:com.apple.preference.security?Privacy_Automation"],
    "voices": ["open", "x-apple.systempreferences:com.apple.Accessibility-Settings.extension?SpokenContent"],
    "extensions": ["open", "-a", "Google Chrome", "chrome://extensions"],
}
# BlackHole, the free audio driver Zoom needs, comes from its makers' own server: the same signed and
# notarized installer Homebrew uses, checked against this fingerprint, then opened in the Mac's Installer
# (which asks for the password). It isn't shipped inside Sign Voice (BlackHole is GPL-3.0).
BLACKHOLE_HOST = "existential.audio"
BLACKHOLE_PATH = "/downloads/BlackHole2ch-0.7.1.pkg"
BLACKHOLE_SHA256 = "57b540f27a3e29c37e310e01bee0fdfab76733087e47f997ef9dccf851400dcf"
BLACKHOLE_MAX = 5 * 1024 * 1024
INSTALLER = ["open", "-a", "Installer"]
# Zoom's mute button is checked only once that's wanted, because the first check makes macOS ask about
# Accessibility: already allowed (the app says so in SIGN_VOICE_AX), Setup's mute step clicked (remembered
# in this file), or Zoom open. So people who only use Google Meet are never asked.
AX_WANTED = DATA / "mute-check"


def log(msg: str) -> None:
    """One line per event. Never logs keys, headers or what the person said."""
    print(time.strftime("%H:%M:%S"), msg, file=sys.stderr, flush=True)


def api_key() -> str | None:
    if not KEYS.exists():
        return None
    for line in KEYS.read_text().splitlines():
        k, _, v = line.partition("=")
        if k.strip() == "SIGNSPEAK_API_KEY" and v.strip() and "your-key" not in v:
            return v.strip()
    return None


def saved_camera() -> str:
    try:
        cam = json.loads(SETTINGS.read_text()).get("camera")
        return cam if valid_camera(cam) else ""
    except (OSError, ValueError):
        return ""


def valid_camera(cam) -> bool:
    """"" (automatic) or a camera's name as macOS shows it. Older settings say "macbook" or "usb"."""
    return isinstance(cam, str) and len(cam) <= 120 and cam.isprintable()


def save_camera(cam: str) -> None:
    DATA.mkdir(parents=True, exist_ok=True)
    SETTINGS.write_text(json.dumps({"camera": cam}))


def save_key(key: str) -> None:
    """Saves the key readable only by you (never shown again, never sent to the page)."""
    DATA.mkdir(parents=True, exist_ok=True)
    fd = os.open(KEYS, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600)
    with os.fdopen(fd, "w") as f:
        f.write(f"SIGNSPEAK_API_KEY={key}\n")
    os.chmod(KEYS, 0o600)


# =============================== 2. Sign-Speak client ===============================
NO_KEY = json.dumps({"error": "no_key", "message": "Add your Sign-Speak key in Setup"}).encode()
NO_NETWORK = json.dumps({"error": "network", "message": "Sign-Speak can't be reached. Check your internet connection."}).encode()


def error_message(out: bytes, code: int) -> str:
    """Sign-Speak's own explanation from an error reply: {"error": {"message": "..."}}."""
    try:
        return str(json.loads(out)["error"]["message"])
    except (ValueError, KeyError, TypeError):
        return f"error {code}"


class SignSpeak:
    """All calls to Sign-Speak: one place for the key, timeouts, reused connections and errors."""

    def __init__(self) -> None:
        self._idle: list[http.client.HTTPSConnection] = []
        self._lock = threading.Lock()

    def _take(self) -> tuple[http.client.HTTPSConnection, bool]:
        with self._lock:
            if self._idle:
                return self._idle.pop(), True
        return http.client.HTTPSConnection(SIGNSPEAK_HOST), False

    def _give(self, conn: http.client.HTTPSConnection) -> None:
        with self._lock:
            if len(self._idle) < 4:
                self._idle.append(conn)
                return
        conn.close()

    def request(self, method: str, path: str, body: dict | None = None,
                beta: str | None = None, timeout: float = 15, key: str | None = None) -> tuple[int, bytes, str]:
        key = key or api_key()
        if not key:
            return 503, NO_KEY, "application/json"
        headers = {"Authorization": f"Bearer {key}"}
        data = None
        if body is not None:
            data = json.dumps(body).encode()
            headers["Content-Type"] = "application/json"
        if beta:
            headers["Sign-Speak-Beta"] = beta
        for attempt in (1, 2):
            conn, reused = self._take()
            conn.timeout = timeout
            if conn.sock:
                conn.sock.settimeout(timeout)
            try:
                conn.request(method, "/v1" + path, body=data, headers=headers)
                r = conn.getresponse()
                out = r.read()
            except (OSError, http.client.HTTPException) as e:
                conn.close()
                # A reused connection may have been closed by Sign-Speak while idle: try once more
                # on a fresh one. Never retry a timeout (that would double the wait).
                if reused and attempt == 1 and not isinstance(e, socket.timeout):
                    continue
                log(f"Sign-Speak can't be reached: {type(e).__name__}")
                return 502, NO_NETWORK, "application/json"
            if r.will_close:
                conn.close()
            else:
                self._give(conn)
            return r.status, out, r.getheader("Content-Type", "application/octet-stream")
        return 502, b'{"error":"network"}', "application/json"   # not reached


# =============================== 3. Voice ===============================
_installed = {"t": 0.0, "names": []}


def installed_voices() -> list[str]:
    """English (US) voice names from `say -v ?`, checked at most once a minute."""
    if time.time() - _installed["t"] > 60:
        try:
            lines = subprocess.run(["say", "-v", "?"], capture_output=True, text=True, timeout=10).stdout.splitlines()
        except (OSError, subprocess.SubprocessError):
            lines = []
        _installed["names"] = [m.group(1) for m in map(re.compile(r"^(.+?)\s+en_US\s").match, lines) if m]
        _installed["t"] = time.time()
    return _installed["names"]


def pick_mac_voice(voice: str, names: list[str]) -> str:
    wanted = MAC_VOICES.get(voice, MAC_VOICES["default-female"])
    for quality in ("(Premium)", "(Enhanced)", ""):
        for base in wanted:
            for n in names:
                if n.split(" (")[0] == base and quality in n:
                    return n
    return "Samantha"


def mac_voice(text: str, voice: str) -> bytes | None:
    """The Mac's own speech, saved as a full-quality WAV the page can send into the call."""
    with tempfile.TemporaryDirectory() as d:
        out = Path(d) / "speech.wav"
        try:
            subprocess.run(["say", "-v", pick_mac_voice(voice, installed_voices()), "-o", str(out),
                            "--file-format=WAVE", "--data-format=LEI16@48000", "--", text],
                           check=True, timeout=30, capture_output=True)
            return out.read_bytes()
        except (OSError, subprocess.SubprocessError):
            return None


class Voice:
    """Sign-Speak's voice first; if it fails or is slow, the Mac's voice straight away, so the
    person is never left without a voice mid-conversation. Repeats come from a small cache."""

    def __init__(self, client: SignSpeak, mac=mac_voice, use_signspeak: bool = USE_SIGNSPEAK_VOICE) -> None:
        self.client, self.mac, self.use_signspeak = client, mac, use_signspeak
        self.cache: OrderedDict[tuple[str, str], tuple[bytes, str]] = OrderedDict()
        self.skip_until = 0.0
        self.lock = threading.Lock()

    def speak(self, text: str, voice: str) -> tuple[int, bytes, str, str, int]:
        """Returns (status, audio, content type, source "sign-speak"|"mac"|"none", upstream ms)."""
        k = (voice, text)
        with self.lock:
            if k in self.cache:
                self.cache.move_to_end(k)
                audio, ctype = self.cache[k]
                return 200, audio, ctype, ("mac" if ctype == "audio/wav" else "sign-speak"), 0
            skip = time.time() < self.skip_until
        code, out, ctype, ms = 503, NO_KEY, "application/json", 0
        if self.use_signspeak and api_key() and not skip:
            t0 = time.monotonic()
            code, out, ctype = self.client.request("POST", "/audio/speech", {"input": text, "voice": voice},
                                                   timeout=SPEECH_TIMEOUT)
            ms = int((time.monotonic() - t0) * 1000)
            if code == 200 and ctype.startswith("audio/"):
                with self.lock:
                    self.cache[k] = (out, ctype)
                    while len(self.cache) > 64:
                        self.cache.popitem(last=False)
                return 200, out, ctype, "sign-speak", ms
            log(f"voice: Sign-Speak replied {code} after {ms} ms; using the Mac voice for {SPEECH_BREAKER} s")
            with self.lock:
                self.skip_until = time.time() + SPEECH_BREAKER
        wav = self.mac(text, voice)
        if wav:
            with self.lock:
                self.cache[k] = (wav, "audio/wav")
                while len(self.cache) > 64:
                    self.cache.popitem(last=False)
            return 200, wav, "audio/wav", "mac", ms
        return (code if code != 200 else 502), out, ctype, "none", ms


# =============================== 4. Following the call app's mute button ===============================
# Zoom and FaceTime: read their menus (Zoom: Meeting → Mute/Unmute audio; FaceTime: Video →
# Mute/Unmute) twice a second during a call, every 2 seconds otherwise. Only runs while the Sign
# Voice page is open. Needs Accessibility permission for Terminal (System Settings → Privacy &
# Security → Accessibility). Prints its state on every change and every 10 s as a heartbeat.
# Google Meet: the Chrome extension in meet-extension/ reports Meet's microphone button.
CALL_WATCH = r"""
const CHECK_AX = __CHECK_AX__;   // false: touch System Events only while Zoom is open (see AX_WANTED)
const se = Application('System Events');
function isRunning(id) { try { return Application(id).running(); } catch (e) { return false; } }
function permError(e) {
  return [-1719, -1743, -25211].includes(e.errorNumber) || /assistive|not allowed|not authorized/i.test(String(e));
}
function zoom() {
  if (!isRunning('us.zoom.xos')) return 'none';
  let names;
  try { names = se.processes.byName('zoom.us').menuBars[0].menuBarItems.byName('Meeting').menus[0].menuItems.name(); }
  catch (e) { if (permError(e)) throw e; return 'none'; }   // no Meeting menu = not in a meeting
  names = names.map((n) => String(n).toLowerCase());
  if (names.some((n) => n.startsWith('unmute audio'))) return 'muted';
  if (names.some((n) => n.startsWith('mute audio'))) return 'unmuted';
  return 'none';
}
function facetime() {
  if (!isRunning('com.apple.FaceTime')) return 'none';
  const items = se.processes.byName('FaceTime').menuBars[0].menuBarItems.byName('Video').menus[0].menuItems;
  const names = items.name(), enabled = items.enabled();
  for (let i = 0; i < names.length; i++) {
    if (names[i] === 'Unmute' && enabled[i]) return 'muted';
    if (names[i] === 'Mute' && enabled[i]) return 'unmuted';   // only enabled during a call
  }
  return 'none';
}
function safe(f) { try { return f(); } catch (e) { return permError(e) ? 'noperm' : 'none'; } }
function ax() {   // -1743: "Don't Allow" was clicked when macOS asked about System Events (Automation, not Accessibility)
  try { se.processes.byName('Finder').menuBars[0].menuBarItems.name(); return 'ok'; }
  catch (e) { return e.errorNumber === -1743 ? 'noauto' : permError(e) ? 'no' : 'ok'; }
}
let last = '', beat = 0, axState = '', axTime = 0;
for (;;) {
  const now = Date.now(), checking = CHECK_AX || isRunning('us.zoom.xos');
  if (!checking) axState = '';   // reported as "ax:", which means no news
  else if (now - axTime > 10000) { axState = ax(); axTime = now; }
  const z = safe(zoom), f = CHECK_AX ? safe(facetime) : 'none', s = 'zoom:' + z + ' facetime:' + f + ' ax:' + axState;
  if (s !== last || now - beat > 10000) { console.log(s); last = s; beat = now; }
  delay(z === 'none' && f === 'none' ? 2 : 0.5);
}
"""
APP_NAMES = {"zoom": "Zoom", "facetime": "FaceTime", "meet": "Google Meet"}
APP_STATES = ("none", "muted", "unmuted", "noperm")
MEET_TTL = 8   # a Meet tab that hasn't reported for this long is treated as closed


def parse_watch_line(line: str) -> dict[str, str]:
    """'zoom:muted facetime:none ax:ok' → {'zoom': 'muted', 'facetime': 'none', 'ax': 'ok'};
    ignores anything else. ax = permission to see the mute button: ok, no (Accessibility is off) or
    noauto (Automation is off)."""
    out = {}
    for part in line.split():
        app, _, s = part.partition(":")
        if (app in ("zoom", "facetime") and s in APP_STATES) or (app == "ax" and s in ("ok", "no", "noauto")):
            out[app] = s
    return out


def combine(apps: dict[str, str], meet_tabs: dict[str, tuple[str, float]], now: float) -> dict[str, str]:
    """Muted in any app = paused. Returns the call state the page sees."""
    live = [s for s, t in meet_tabs.values() if now - t <= MEET_TTL]
    states = dict(apps, meet="muted" if "muted" in live else "unmuted" if "unmuted" in live else "none")
    for wanted in ("muted", "unmuted"):
        for app, s in states.items():
            if s == wanted:
                return {"state": wanted, "app": APP_NAMES[app]}
    if "noperm" in states.values():
        return {"state": "noperm", "app": ""}
    return {"state": "nomeeting", "app": ""}


class CallWatcher:
    def __init__(self, hub: "Hub") -> None:
        self.hub = hub
        self.lock = threading.Lock()
        self.apps = {"zoom": "none", "facetime": "none"}
        self.meet_tabs: dict[str, tuple[str, float]] = {}
        self.call = {"state": "nomeeting", "app": "", "heard": False}   # heard: a Meet tab hears the voice (MeetVoice)
        self.proc: subprocess.Popen | None = None
        self.last_line = 0.0
        self.last_heard = 0.0   # the same, but not counting while the Mac sleeps, nor reset by a restart
        self.ax = "unknown"   # permission to see the mute button, as last seen by the watcher
        self.check_ax = os.environ.get("SIGN_VOICE_AX") == "1" or AX_WANTED.exists()
        self.restart_now = False

    def want_ax(self) -> None:
        """Setup's mute step was clicked: check the mute button from now on, also after a restart. The first
        check makes macOS ask, and puts Sign Voice in the Accessibility list."""
        try:
            DATA.mkdir(parents=True, exist_ok=True)
            AX_WANTED.touch()
        except OSError as e:
            log(f"mute check: {type(e).__name__}")
        if self.check_ax:
            return
        self.check_ax = True
        p = self.proc
        if p and p.poll() is None:
            self.restart_now = True
            p.terminate()   # supervise() starts it again straight away, now checking

    def current(self) -> dict[str, str]:
        with self.lock:
            return dict(self.call)

    def report_meet(self, tab: str, state: str) -> None:
        with self.lock:
            self.meet_tabs[tab] = (state, time.time())
        self.refresh()

    def _set_apps(self, new: dict[str, str]) -> None:
        with self.lock:
            self.apps.update(new)
        self.refresh()

    def refresh(self) -> None:
        now, heard = time.time(), MEET.listeners() > 0
        with self.lock:
            for tab in [t for t, (_, seen) in self.meet_tabs.items() if now - seen > MEET_TTL]:
                del self.meet_tabs[tab]
            new = dict(combine(self.apps, self.meet_tabs, now), heard=heard)
            old, self.call = self.call, new
        if new != dict(old, heard=heard):
            log(f"call: {new['state']} {new['app']}".rstrip())
        if new != old:
            self.hub.send_all({"call": new})

    def _read(self, p: subprocess.Popen) -> None:
        for line in p.stderr:
            self.last_line, self.last_heard = time.time(), time.monotonic()
            found = parse_watch_line(line)
            self.ax = found.pop("ax", self.ax)
            self._set_apps(found)

    def _stop(self) -> None:
        if self.proc and self.proc.poll() is None:
            self.proc.terminate()
        self.proc = None

    def forget_old(self, after: float = 60) -> None:
        """While the watcher restarts, its last answer still counts: muted stays muted. Not forever, though."""
        if any(s != "none" for s in self.apps.values()) and time.monotonic() - self.last_heard > after:
            self._set_apps({"zoom": "none", "facetime": "none"})

    def supervise(self) -> None:
        """Runs the menu watcher only while a Sign Voice page is open; restarts it if it dies or
        goes silent (e.g. a frozen Zoom), waiting longer after each failure (2 s up to 30 s)."""
        backoff, idle_since, started = 2.0, None, 0.0
        while True:
            time.sleep(1)
            self.forget_old()
            self.refresh()   # expires closed Meet tabs
            now = time.time()
            if self.hub.count() == 0:
                idle_since = idle_since or now
                if self.proc and now - idle_since > 30:
                    log("watcher: no page open, stopping")
                    self._stop()
                continue
            idle_since = None
            if self.proc and self.proc.poll() is None:
                if now - self.last_line > 30:
                    log("watcher: silent for 30 s, restarting")
                    self.proc.kill()
                continue
            if self.proc and self.restart_now:   # stopped on purpose (want_ax)
                self.restart_now = False
                self._stop()
            elif self.proc:   # it exited
                backoff = 2.0 if now - started > 60 else min(backoff * 2, 30.0)
                log(f"watcher: exited ({self.proc.returncode}), restarting in {backoff:.0f} s")
                self._stop()
                time.sleep(backoff)
            started = self.last_line = time.time()
            script = CALL_WATCH.replace("__CHECK_AX__", "true" if self.check_ax else "false")
            self.proc = subprocess.Popen(["osascript", "-l", "JavaScript", "-e", script],
                                         stderr=subprocess.PIPE, stdout=subprocess.DEVNULL, text=True)
            threading.Thread(target=self._read, args=(self.proc,), daemon=True).start()


# =============================== 5. Live messages to the page (/events) ===============================
class Hub:
    def __init__(self) -> None:
        self.clients: set[queue.Queue] = set()
        self.lock = threading.Lock()

    def add(self, q: queue.Queue) -> None:
        with self.lock:
            self.clients.add(q)

    def remove(self, q: queue.Queue) -> None:
        with self.lock:
            self.clients.discard(q)

    def count(self) -> int:
        with self.lock:
            return len(self.clients)

    def send_all(self, msg: dict) -> None:
        data = json.dumps(msg)
        with self.lock:
            for q in self.clients:
                q.put(data)


class MeetVoice:
    """The voice for Google Meet in Chrome, with no audio device needed: the extension adds a microphone called
    "Sign Voice" to Meet. The app hands each sentence in here (a WAV file as base64 text), and every Meet tab
    that uses that microphone waits here for the next one."""

    def __init__(self) -> None:
        self.changed = threading.Condition()
        self.tabs: dict[str, dict] = {}   # Meet tabs using the microphone: last heard from, newest wait, what to say
        self.stopped = 0      # sentences up to this number were cut off (Stop, mute): never say them late
        self.seen = False     # the extension has reported since the helper started, so it's installed

    def _tab(self, tab: str) -> dict:
        if tab not in self.tabs:
            self.tabs[tab] = {"turn": 0, "say": []}
            log("meet: the Sign Voice microphone is in use")
        self.tabs[tab]["seen"] = time.time()
        return self.tabs[tab]

    def report(self, tab: str, using: bool) -> None:
        with self.changed:
            self.seen = True
            if using:
                self._tab(tab)
            elif self.tabs.pop(tab, None):
                log("meet: the Sign Voice microphone is no longer in use")
                self.changed.notify_all()

    def listeners(self) -> int:
        with self.changed:
            for tab in [k for k, t in self.tabs.items() if time.time() - t["seen"] > MEET_TTL]:
                self.report(tab, False)   # closed without saying so
            return len(self.tabs)

    def say(self, number: int, wav: str) -> int:
        """Gives a sentence to every tab using the microphone; returns how many there are."""
        with self.changed:
            heard = self.listeners()
            if number > self.stopped:
                for t in self.tabs.values():
                    t["say"].append({"n": number, "wav": wav})
                self.changed.notify_all()
            if heard:
                log("meet: sentence sent")
            return heard

    def hush(self, number: int) -> None:
        with self.changed:
            self.stopped = max(self.stopped, number)
            for t in self.tabs.values():
                t["say"] = [s for s in t["say"] if s["n"] > number] + [{"n": number}]   # no wav = stop, up to this one
            self.changed.notify_all()

    def wait(self, tab: str, seconds: float = 20) -> list[dict]:
        """What a tab should say next: at once if there's something, otherwise as soon as there is. A newer wait
        by the same tab takes over from an older one, which may belong to a page that was reloaded."""
        with self.changed:
            t = self._tab(tab)
            t["turn"] = turn = t["turn"] + 1
            self.changed.notify_all()
            self.changed.wait_for(lambda: t["say"] or t["turn"] != turn or self.tabs.get(tab) is not t, seconds)
            if t["turn"] != turn:
                return []
            say, t["say"] = t["say"], []
            return say


class Player:
    """Plays one voice file at a time with the app's audio tool; stop() cuts it off (Stop, mute)."""

    def __init__(self) -> None:
        self.lock = threading.Lock()
        self.proc: subprocess.Popen | None = None

    def play(self, audio: bytes, suffix: str, target: str) -> str:
        if not AUDIO_TOOL.exists():
            return "failed"
        with tempfile.NamedTemporaryFile(suffix=suffix) as f:
            f.write(audio)
            f.flush()
            p = subprocess.Popen([str(AUDIO_TOOL), "play", f.name, target], stdout=subprocess.PIPE, text=True)
            with self.lock:
                self.proc = p
            try:
                out, _ = p.communicate(timeout=120)
            except subprocess.TimeoutExpired:
                p.kill()
                out = ""
            with self.lock:
                if self.proc is p:
                    self.proc = None
        if p.returncode not in (0, None) and p.returncode < 0:
            return "stopped"
        return "played" if "played" in (out or "") else "failed"

    def stop(self) -> None:
        with self.lock:
            if self.proc and self.proc.poll() is None:
                self.proc.terminate()


PLAYER = Player()
MEET = MeetVoice()
HUB = Hub()
WATCHER = CallWatcher(HUB)
CLIENT = SignSpeak()
VOICE = Voice(CLIENT)


# =============================== 6. Web requests ===============================
class Handler(BaseHTTPRequestHandler):
    timeout = 30   # a stalled request can't hold a thread forever

    def log_message(self, *a):   # replaced by the one-line log in send()
        pass

    @property
    def route(self) -> str:
        return urlparse(self.path).path

    def send(self, code: int, body: bytes, ctype: str = "application/json", extra: dict | None = None) -> None:
        self.send_response(code)
        self.send_header("Content-Type", ctype)
        for k, v in (extra or {}).items():
            self.send_header(k, v)
        self.send_header("Content-Length", str(len(body)))
        self.send_header("Cache-Control", "no-store")
        self.send_header("X-Frame-Options", "DENY")   # no other site can frame the page
        self.send_header("X-Content-Type-Options", "nosniff")
        self.end_headers()
        self.wfile.write(body)
        ms = int((time.monotonic() - getattr(self, "t0", time.monotonic())) * 1000)
        note = f" voice={extra['X-Voice']}" if extra and "X-Voice" in extra else ""
        if not (code == 200 and self.route in ("/api/timing", "/api/status", "/api/setup", "/api/meet", "/api/meet-voice", "/api/meet-say")):   # routine; would flood the log
            log(f"{self.command} {self.route} {code} {ms} ms{note}")

    def allowed(self) -> bool:
        if self.headers.get("Host") not in HOSTS:
            return False
        origin = self.headers.get("Origin")
        if self.command == "POST":
            return origin in ALLOWED_ORIGINS or (self.route in ("/api/meet", "/api/meet-voice") and origin == MEET_ORIGIN)
        return origin is None or origin in ALLOWED_ORIGINS

    def read_json(self, limit: int = MAX_BODY) -> dict | None:
        """The request's JSON object, or None after sending an error."""
        try:
            n = int(self.headers.get("Content-Length") or 0)
        except ValueError:
            n = -1
        if n < 0:
            self.send(400, b'{"error":"bad_length"}')
            return None
        if n > limit:
            self.send(413, b'{"error":"too_large"}')
            return None
        try:
            data = json.loads(self.rfile.read(n) or b"{}")
        except ValueError:
            data = None
        if not isinstance(data, dict):
            self.send(400, b'{"error":"bad_json"}')
            return None
        return data

    # ---------- GET ----------
    def do_GET(self):
        self.t0 = time.monotonic()
        if not self.allowed():
            return self.send(403, b'{"error":"forbidden"}')
        if self.route in PAGES:
            return self.send(200, (ROOT / PAGES[self.route]).read_bytes(), "text/html; charset=utf-8")
        if self.route == "/manifest.webmanifest":
            return self.send(200, json.dumps(MANIFEST).encode(), "application/manifest+json")
        if self.route in ICONS and (ROOT / ICONS[self.route]).exists():
            return self.send(200, (ROOT / ICONS[self.route]).read_bytes(), "image/png")
        if self.route == "/api/status":
            return self.send(200, json.dumps({"key": bool(api_key()), "camera": saved_camera(),
                                              "call": WATCHER.current(), "build": BUILD, "pid": os.getpid(),
                                              "parent": PARENT}).encode())
        if self.route == "/api/setup":
            return self.send(200, json.dumps(setup_status()).encode())
        if self.route == "/events":
            return self.events()
        self.send(404, b'{"error":"not_found"}')

    def events(self) -> None:
        q: queue.Queue = queue.Queue()
        HUB.add(q)
        self.send_response(200)
        self.send_header("Content-Type", "text/event-stream")
        self.send_header("Cache-Control", "no-store")
        self.end_headers()
        log("page connected")
        try:
            # Current mute state first, so nothing is missed while the page was reconnecting.
            self.wfile.write(f"data: {json.dumps({'call': WATCHER.current()})}\n\n".encode())
            self.wfile.flush()
            while True:
                try:
                    self.wfile.write(f"data: {q.get(timeout=15)}\n\n".encode())
                except queue.Empty:
                    self.wfile.write(b": ping\n\n")
                self.wfile.flush()
        except OSError:
            pass
        finally:
            HUB.remove(q)
            log("page disconnected")

    # ---------- POST ----------
    def do_POST(self):
        self.t0 = time.monotonic()
        if not self.allowed():
            return self.send(403, b'{"error":"forbidden"}')
        data = self.read_json(MAX_SOUND if self.route == "/api/meet-say" else MAX_BODY)
        if data is None:
            return
        route = {"/api/session": self.session, "/api/speak": self.speak, "/api/hangup": self.hangup,
                 "/api/camera": self.camera, "/api/meet": self.meet, "/api/key": self.key,
                 "/api/meet-voice": self.meet_voice, "/api/meet-say": self.meet_say,
                 "/api/make-mic": self.make_mic, "/api/full-volume": self.full_volume,
                 "/api/play": self.play, "/api/hush": self.hush, "/api/timing": self.timing,
                 "/api/open": self.open_settings, "/api/get-blackhole": self.get_blackhole}.get(self.route)
        if not route:
            return self.send(404, b'{"error":"not_found"}')
        route(data)

    def session(self, data: dict) -> None:
        """A short-lived pass for one live Sign-Speak session. Only finished sentences are used."""
        model = data.get("model") if data.get("model") in MODELS else "iris.5.glance"
        slr = {"model": model, "sign_activity_detection": {"enabled": True, "autotrigger": True}}
        if data.get("fps") == 30:   # Sign-Speak reads 15 frames a second unless asked for 30
            slr["fps"] = 30
        beta = "sign-activity-detection"
        if data.get("continuous") is True:   # "Each sentence": text while signing (preview feature)
            slr["continuous"] = True
            beta += ",slr-continuous"
            if data.get("eager") is True:   # words are final sooner, but corrected less
                slr["eagerness"] = "eager"
        body = {"expires_after_seconds": 600, "session": {"modalities": ["slr"], "slr": slr}}
        self.send(*CLIENT.request("POST", "/realtime/client_secrets", body, beta=beta))

    def speak(self, data: dict) -> None:
        text = str(data.get("text", "")).strip()[:MAX_SPEAK]
        if not text:
            return self.send(400, b'{"error":"empty"}')
        voice = data.get("voice") if data.get("voice") in VOICES else "default-female"
        code, out, ctype, source, ms = VOICE.speak(text, voice)
        self.send(code, out, ctype, {"X-Voice": source, "Server-Timing": f"upstream;dur={ms}"})

    def play(self, data: dict) -> None:
        """In the Mac app: plays the voice into the Sign Voice microphone (or the speakers) and
        answers when it has finished. Apple's web engine won't let the page do this without a click."""
        text = str(data.get("text", "")).strip()[:MAX_SPEAK]
        if not text:
            return self.send(400, b'{"error":"empty"}')
        voice = data.get("voice") if data.get("voice") in VOICES else "default-female"
        target = "speakers" if data.get("target") == "speakers" else "sign-voice"
        code, out, ctype, source, _ = VOICE.speak(text, voice)
        if code != 200:
            return self.send(code, out, ctype)
        result = PLAYER.play(out, ".wav" if ctype == "audio/wav" else ".mp3", target)
        self.send(200 if result != "failed" else 500, json.dumps({"result": result, "voice": source}).encode())

    def timing(self, data: dict) -> None:
        """Logs how long one sentence took, so speed can be checked later: Sign-Speak's part (end of
        signing → text) and the voice's part (text → first sound)."""
        ms = lambda k: data.get(k) if isinstance(data.get(k), int) and 0 <= data.get(k) < 600000 else None
        model = data.get("model") if data.get("model") in MODELS else ""
        video = data.get("video") if isinstance(data.get("video"), str) and re.fullmatch(r"fps=\d+ picture=[\dx?]+( speak=(pause|sentence))?( lock=(balanced|eager))?", data.get("video")) else ""
        part = f"part={data['part']}" if data.get("part") in ("early", "end") else ""
        log(re.sub(r" +", " ", f"timing sign-speak={ms('translate_ms')} ms voice={ms('voice_ms')} ms {model} {video} {part}").rstrip())
        self.send(200, b'{"ok":true}')

    def hush(self, data: dict) -> None:
        PLAYER.stop()
        self.send(200, b'{"ok":true}')

    def hangup(self, data: dict) -> None:
        """Ends a live session with the secret key (Sign-Speak rejects the page's short pass here),
        so a session never keeps running, and billing, after Stop."""
        call_id = str(data.get("call", ""))
        if not re.fullmatch(r"call_[A-Za-z0-9]{8,64}", call_id):
            return self.send(400, b'{"error":"bad_call"}')
        code, out, _ = CLIENT.request("DELETE", f"/realtime/calls/{call_id}")
        if code == 503 and out == NO_KEY:
            return self.send(503, b'{"error":"no_key"}')
        if code >= 300 and code not in (404, 410):   # 404, 410: it had already ended
            log(f"hang-up failed: Sign-Speak answered {code}")
            return self.send(502, json.dumps({"error": "hangup_failed", "status": code}).encode())
        self.send(200, json.dumps({"status": code}).encode())

    def camera(self, data: dict) -> None:
        cam = data.get("camera")
        if not valid_camera(cam):
            return self.send(400, b'{"error":"bad_camera"}')
        save_camera(cam)
        self.send(200, json.dumps({"camera": cam}).encode())

    # ---------- setup checklist ----------
    def key(self, data: dict) -> None:
        """Checks a pasted Sign-Speak key with Sign-Speak (by asking for a pass, which starts
        nothing and uses no credit), then saves it."""
        key = str(data.get("key", "")).strip()
        if not re.fullmatch(r"s8k_sk_[A-Za-z0-9_-]{16,200}", key):
            return self.send(400, b'{"error":"That doesn\'t look like a Sign-Speak secret key. It starts with s8k_sk_"}')
        body = {"expires_after_seconds": 10, "session": {"modalities": ["slr"], "slr": {"model": "iris.5.glance"}}}
        code, out, _ = CLIENT.request("POST", "/realtime/client_secrets", body, key=key)
        if code == 401:
            return self.send(400, b'{"error":"Sign-Speak didn\'t accept that key. Check you copied all of it."}')
        if 400 <= code < 500 and not (code == 429 and b"rate_limited" in out):
            # A real key that can't be used (no credit left, live sessions turned off): say why, and keep the
            # key that was there.
            return self.send(400, json.dumps({"error": f"That key can't be used yet. Sign-Speak says: {error_message(out, code)}"}).encode())
        save_key(key)
        log(f"key saved (Sign-Speak check: {code})")
        checked = 200 <= code < 300
        self.send(200, json.dumps({"ok": True, "checked": checked}).encode())

    def make_mic(self, data: dict) -> None:
        if not AUDIO_TOOL.exists():
            return self.send(500, b'{"error":"The microphone tool is missing. Rebuild the app."}')
        try:
            r = subprocess.run([str(AUDIO_TOOL), "create-mic"], capture_output=True, text=True, timeout=20)
        except (OSError, subprocess.SubprocessError) as e:
            return self.send(500, json.dumps({"error": type(e).__name__}).encode())
        log(f"make-mic: {r.stdout.strip() or r.stderr.strip()}")
        if r.returncode != 0:
            msg = "Install BlackHole 2ch first." if "no_blackhole" in r.stdout else "Couldn't create the microphone."
            return self.send(500, json.dumps({"error": msg}).encode())
        self.send(200, b'{"ok":true}')

    def full_volume(self, data: dict) -> None:
        """BlackHole back to 100% (called on Start): call apps' "auto-adjust microphone volume" can
        turn it down, and on Dec 17 it sat at 71%, making the voice 19 dB too quiet for FaceTime."""
        if not AUDIO_TOOL.exists():
            return self.send(200, b'{"ok":false}')
        try:
            r = subprocess.run([str(AUDIO_TOOL), "full-volume"], capture_output=True, text=True, timeout=10)
        except (OSError, subprocess.SubprocessError):
            return self.send(200, b'{"ok":false}')
        self.send(200, json.dumps({"ok": r.returncode == 0}).encode())

    def open_settings(self, data: dict) -> None:
        what = data.get("what")
        if what not in OPEN_TARGETS:
            return self.send(400, b'{"error":"unknown"}')
        if what in ("accessibility", "automation"):
            WATCHER.want_ax()
        try:
            opened = subprocess.run(OPEN_TARGETS[what], capture_output=True, timeout=10).returncode == 0
            if opened and what == "extensions":
                # Finder shows the folder selected, ready to drag onto Chrome's page. (It's inside Library, which
                # is hidden, so Chrome's own "Load unpacked" window doesn't show it.)
                subprocess.run(["open", "-R", str(meet_extension_folder())], capture_output=True, timeout=10)
        except (OSError, shutil.Error, subprocess.SubprocessError) as e:
            log(f"open {what}: {type(e).__name__}")
            opened = False
        if not opened:
            return self.send(500, b'{"error":"That didn\'t open. The extension needs Google Chrome."}' if what == "extensions"
                             else b'{"error":"System Settings didn\'t open. Try again."}')
        self.send(200, b'{"ok":true}')

    def get_blackhole(self, data: dict) -> None:
        """Downloads BlackHole's installer from its makers, checks it, and opens it in the Mac's Installer."""
        try:
            pkg = fetch_blackhole()
        except (OSError, http.client.HTTPException, ValueError) as e:
            log(f"blackhole: {type(e).__name__} {e}")
            return self.send(502, b'{"error":"BlackHole didn\'t download. Check the internet connection and try again, or use its website."}')
        try:
            opened = subprocess.run(INSTALLER + [str(pkg)], capture_output=True, timeout=20).returncode == 0
        except (OSError, subprocess.SubprocessError) as e:
            log(f"blackhole: {type(e).__name__}")
            opened = False
        log(f"blackhole: installer {'opened' if opened else 'did not open'}")
        if not opened:
            return self.send(500, b'{"error":"The installer didn\'t open. Try again."}')
        self.send(200, b'{"ok":true}')

    def meet(self, data: dict) -> None:
        state, tab = data.get("state"), str(data.get("tab", "0"))[:20]
        if state not in ("muted", "unmuted", "none"):
            return self.send(400, b'{"error":"bad_state"}')
        if isinstance(data.get("mic"), bool):   # the extension before version 1.2 had no microphone
            MEET.report(tab, data["mic"])
        WATCHER.report_meet(tab, state)
        self.send(200, b'{"ok":true}')

    def meet_voice(self, data: dict) -> None:
        """From the Meet extension: waits (up to 20 s) for what the Sign Voice microphone should say."""
        say = MEET.wait(str(data.get("tab", "0"))[:20])
        try:
            self.send(200, json.dumps({"say": say}).encode())
        except OSError:
            pass   # the Meet tab was closed meanwhile

    def meet_say(self, data: dict) -> None:
        """From the app: a sentence for Google Meet, or stop = cut off everything up to that sentence."""
        number, wav, stop = data.get("n"), data.get("wav"), data.get("stop") is True
        if not isinstance(number, int) or not (stop or isinstance(wav, str) and wav):
            return self.send(400, b'{"error":"bad_sentence"}')
        if stop:
            MEET.hush(number)
        self.send(200, json.dumps({"heard": MEET.listeners() if stop else MEET.say(number, wav)}).encode())


def meet_extension_folder() -> Path:
    """Chrome loads the Meet extension straight from its folder every time Chrome starts, and drops
    it if the folder has gone. So it lives in Sign Voice's own storage folder (kept when the app is
    rebuilt, moved or deleted), refreshed from the app's copy."""
    src, dst = ROOT / "meet-extension", DATA / "meet-extension"
    if src.resolve() != dst.resolve():
        shutil.copytree(src, dst, dirs_exist_ok=True)
    return dst


def audio_devices() -> dict:
    """Which audio devices exist, asked of the app's own audio tool (no permission needed, unlike a
    web page, which only sees device names after the camera has been switched on)."""
    try:
        out = subprocess.run([str(AUDIO_TOOL), "list"], capture_output=True, text=True, timeout=3).stdout
    except (OSError, subprocess.TimeoutExpired):
        return {}
    uids = {line.rsplit(" | ", 1)[-1].strip() for line in out.splitlines()}
    return {"blackhole": "BlackHole2ch_UID" in uids, "mic": "com.signvoice.microphone" in uids}


def fetch_blackhole(get=None) -> Path:
    """BlackHole's installer, downloaded into a new private folder. Raises ValueError unless it's exactly
    the expected file (BLACKHOLE_SHA256). get(host, path) -> (status, body) is only replaced by the tests."""
    def https_get(host: str, path: str) -> tuple[int, bytes]:
        conn = http.client.HTTPSConnection(host, timeout=30)
        try:
            conn.request("GET", path, headers={"User-Agent": "SignVoice"})
            r = conn.getresponse()
            return r.status, r.read(BLACKHOLE_MAX + 1)
        finally:
            conn.close()
    status, body = (get or https_get)(BLACKHOLE_HOST, BLACKHOLE_PATH)
    if status != 200:
        raise ValueError(f"HTTP {status}")
    if hashlib.sha256(body).hexdigest() != BLACKHOLE_SHA256:
        raise ValueError(f"unexpected file ({len(body)} bytes)")
    pkg = Path(tempfile.mkdtemp(prefix="sign-voice-")) / Path(BLACKHOLE_PATH).name
    pkg.write_bytes(body)
    return pkg


def setup_status() -> dict:
    voices = installed_voices()
    female, male = pick_mac_voice("default-female", voices), pick_mac_voice("default-male", voices)
    good = lambda n: "(Premium)" in n or "(Enhanced)" in n
    return {"key": bool(api_key()), "ax": WATCHER.ax, "meet": MEET.seen, "watching": WATCHER.proc is not None,
            "voice": {"female": female, "male": male, "female_good": good(female), "male_good": good(male)},
            "mic_tool": AUDIO_TOOL.exists(), "app_installed": INSTALLED_APP.exists(),
            "icons": (ROOT / "icon-512.png").exists(),
            "devices": audio_devices() if AUDIO_TOOL.exists() else {}}


# =============================== 7. Built-in tests (python3 server.py --selftest) ===============================
def selftest() -> bool:
    import unittest

    class Logic(unittest.TestCase):
        def test_combine(self):
            none = {"zoom": "none", "facetime": "none"}
            self.assertEqual(combine(none, {}, 100), {"state": "nomeeting", "app": ""})
            self.assertEqual(combine(dict(none, zoom="muted"), {}, 100), {"state": "muted", "app": "Zoom"})
            self.assertEqual(combine(dict(none, zoom="unmuted"), {"1": ("muted", 99)}, 100)["app"], "Google Meet")
            self.assertEqual(combine(none, {"1": ("muted", 80)}, 100)["state"], "nomeeting")   # expired tab
            self.assertEqual(combine(none, {"1": ("muted", 99), "2": ("none", 99)}, 100)["state"], "muted")
            self.assertEqual(combine(dict(none, facetime="noperm"), {}, 100)["state"], "noperm")
            self.assertEqual(combine(dict(none, facetime="noperm", zoom="unmuted"), {}, 100)["state"], "unmuted")

        def test_pick_voice(self):
            names = ["Samantha (English (US))", "Ava (Enhanced)", "Ava (Premium)", "Reed (English (US))", "Evan (Enhanced)"]
            self.assertEqual(pick_mac_voice("default-female", names), "Ava (Premium)")
            self.assertEqual(pick_mac_voice("default-male", names), "Evan (Enhanced)")
            self.assertEqual(pick_mac_voice("default-male", ["Reed (English (US))"]), "Reed (English (US))")
            self.assertEqual(pick_mac_voice("default-female", []), "Samantha")

        def test_parse(self):
            self.assertEqual(parse_watch_line("zoom:muted facetime:none\n"), {"zoom": "muted", "facetime": "none"})
            self.assertEqual(parse_watch_line("garbage zoom:loud meet:muted"), {})
            self.assertEqual(parse_watch_line("zoom:none facetime:none ax:no"), {"zoom": "none", "facetime": "none", "ax": "no"})
            self.assertEqual(parse_watch_line("ax:noauto ax:maybe"), {"ax": "noauto"})
            self.assertEqual(parse_watch_line("zoom:none facetime:none ax:"), {"zoom": "none", "facetime": "none"})

        def test_blackhole(self):
            global BLACKHOLE_SHA256
            real = BLACKHOLE_SHA256
            try:
                BLACKHOLE_SHA256 = hashlib.sha256(b"pkg").hexdigest()
                for reply in ((200, b"other"), (404, b"pkg"), (200, b"")):
                    with self.assertRaises(ValueError):
                        fetch_blackhole(lambda host, path: reply)
                pkg = fetch_blackhole(lambda host, path: (200, b"pkg"))
                self.assertEqual((pkg.read_bytes(), pkg.name), (b"pkg", "BlackHole2ch-0.7.1.pkg"))
                shutil.rmtree(pkg.parent)
            finally:
                BLACKHOLE_SHA256 = real
            self.assertIn("__CHECK_AX__", CALL_WATCH)

    class FakeClient:
        def __init__(self, reply):
            self.reply, self.calls, self.last = reply, 0, None

        def request(self, *a, **k):
            self.calls, self.last = self.calls + 1, a
            return self.reply

    class Web(unittest.TestCase):
        @classmethod
        def setUpClass(cls):
            g = globals()
            cls.saved = {k: g[k] for k in ("api_key", "save_key", "CLIENT", "VOICE", "MEET")}
            cls.keys = []   # keys that would have been saved
            g["api_key"], g["save_key"] = (lambda: "s8k_sk_test"), cls.keys.append
            g["CLIENT"] = FakeClient((500, b"{}", "application/json"))
            cls.server = ThreadingHTTPServer(("127.0.0.1", 0), Handler)
            threading.Thread(target=cls.server.serve_forever, daemon=True).start()

        @classmethod
        def tearDownClass(cls):
            cls.server.shutdown()
            globals().update(cls.saved)

        def req(self, method, path, body=b"", host=f"127.0.0.1:{PORT}", origin=f"http://127.0.0.1:{PORT}",
                length=None):
            c = http.client.HTTPConnection("127.0.0.1", self.server.server_address[1], timeout=5)
            h = {"Host": host, "Content-Type": "application/json"}
            if origin:
                h["Origin"] = origin
            if length is not None:
                h["Content-Length"] = str(length)
            c.request(method, path, body=body if method == "POST" else None, headers=h)
            r = c.getresponse()
            return r.status, r.read(), r

        def test_guards(self):
            self.assertEqual(self.req("GET", "/", host="evil.example:8766", origin=None)[0], 403)
            code, _, r = self.req("GET", "/", origin=None)
            self.assertEqual((code, r.getheader("X-Frame-Options")), (200, "DENY"))
            self.assertEqual(self.req("GET", "/overlay", origin=None)[0], 404)
            self.assertEqual(self.req("POST", "/api/speak", b'{"text":"hi"}', origin=None)[0], 403)
            self.assertEqual(self.req("POST", "/api/speak", b'{"text":"hi"}', origin="https://evil.example")[0], 403)
            self.assertEqual(self.req("POST", "/api/meet", b'{"state":"muted"}', origin="chrome-extension://other")[0], 403)
            self.assertEqual(self.req("POST", "/api/camera", b'[1]')[0], 400)
            self.assertEqual(self.req("POST", "/api/camera", b'{"camera":"a\\nb"}')[0], 400)
            self.assertEqual(self.req("POST", "/api/camera", b'{"camera":7}')[0], 400)
            self.assertEqual(self.req("POST", "/api/camera", b"{}", length=-1)[0], 400)
            self.assertEqual(self.req("POST", "/api/camera", b"x" * (MAX_BODY + 1))[0], 413)
            self.assertEqual(self.req("POST", "/api/hangup", b'{"call":"../etc"}')[0], 400)
            self.assertEqual(self.req("POST", "/api/open", b'{"what":"https://evil.example"}')[0], 400)
            self.assertEqual(self.req("POST", "/api/key", b'{"key":"hello"}')[0], 400)
            self.assertEqual(self.req("GET", "/api/setup", origin=None)[0], 200)
            code, body, _ = self.req("GET", "/manifest.webmanifest", origin=None)
            self.assertEqual((code, json.loads(body)["name"]), (200, "Sign Voice"))

        def test_meet(self):
            ticked = lambda: json.loads(self.req("GET", "/api/setup", origin=None)[1])["meet"]
            self.assertEqual(self.req("POST", "/api/meet", b'{"state":"muted","tab":"7"}', origin=MEET_ORIGIN)[0], 200)
            self.assertEqual(WATCHER.current(), {"state": "muted", "app": "Google Meet", "heard": False})
            self.assertFalse(ticked())   # an old extension, without the microphone
            self.req("POST", "/api/meet", b'{"state":"none","mic":false,"tab":"7"}', origin=MEET_ORIGIN)
            self.assertEqual(WATCHER.current()["state"], "nomeeting")
            self.assertTrue(ticked())

        def test_meet_voice(self):
            """Sentences reach every Meet tab that uses the Sign Voice microphone, and only those."""
            meet = globals()["MEET"] = MeetVoice()
            say = lambda **m: json.loads(self.req("POST", "/api/meet-say", json.dumps(m).encode())[1])
            wait = lambda tab: json.loads(self.req("POST", "/api/meet-voice", json.dumps({"tab": tab}).encode(), origin=MEET_ORIGIN)[1])["say"]
            uses = lambda tab, mic: self.req("POST", "/api/meet", json.dumps({"state": "unmuted", "mic": mic, "tab": tab}).encode(), origin=MEET_ORIGIN)
            self.assertEqual(self.req("POST", "/api/meet-say", b'{"n":1,"wav":"x"}', origin=MEET_ORIGIN)[0], 403)   # only the app speaks
            self.assertEqual(self.req("POST", "/api/meet-voice", b'{"tab":"1"}', origin="https://evil.example")[0], 403)
            for bad in (b'{"wav":"x"}', b'{"n":1}', b'{"n":1,"wav":7}', b'{"n":1,"wav":""}'):
                self.assertEqual(self.req("POST", "/api/meet-say", bad)[0], 400)
            self.assertEqual(say(n=1, wav="nobody"), {"heard": 0})
            uses("3", False)
            self.assertFalse(WATCHER.current()["heard"])   # the page can say so
            uses("1", True), uses("2", True)
            self.assertTrue(WATCHER.current()["heard"])
            self.assertEqual(say(n=2, wav="A" * 50000), {"heard": 2})   # bigger than other requests may be
            self.assertEqual([wait("1"), wait("2")], [[{"n": 2, "wav": "A" * 50000}]] * 2)
            # a tab that's already waiting gets it at once; after a reload only the newer wait does
            got = []
            old, new = (threading.Thread(target=lambda: got.append(wait("1"))) for _ in range(2))
            old.start(), time.sleep(0.2), new.start(), old.join(2)
            self.assertEqual(got, [[]])
            say(n=3, wav="B")
            new.join(2)
            self.assertEqual(got, [[], [{"n": 3, "wav": "B"}]])
            # stop: what hasn't been fetched yet is dropped, also if it arrives late; the next sentence isn't
            say(n=4, wav="C"), say(n=6, wav="E"), say(n=5, stop=True), say(n=5, wav="D")
            self.assertEqual(wait("1"), [{"n": 6, "wav": "E"}, {"n": 5}])
            uses("1", False)
            meet.tabs["2"]["seen"] -= MEET_TTL + 1   # closed without saying so
            self.assertEqual(say(n=7, wav="F"), {"heard": 0})
            WATCHER.refresh()
            self.assertFalse(WATCHER.current()["heard"])
            for tab in "123":
                self.req("POST", "/api/meet", json.dumps({"state": "none", "mic": False, "tab": tab}).encode(), origin=MEET_ORIGIN)

        def test_hangup(self):
            for code, status in ((200, 200), (204, 200), (404, 200), (500, 502), (502, 502), (401, 502)):
                globals()["CLIENT"] = FakeClient((code, b"{}", "application/json"))
                self.assertEqual(self.req("POST", "/api/hangup", b'{"call":"call_abcdefgh"}')[0], status)

        def test_watcher_restart(self):
            """Muted stays muted while the watcher restarts, but not if it never comes back."""
            w = CallWatcher(Hub())
            w._set_apps({"zoom": "muted"})
            w.last_heard = time.monotonic()
            w._stop(), w.forget_old()
            self.assertEqual(w.current()["state"], "muted")
            w.last_heard -= 61
            w.forget_old()
            self.assertEqual(w.current()["state"], "nomeeting")

        def test_session(self):
            fake = globals()["CLIENT"] = FakeClient((201, b"{}", "application/json"))
            self.req("POST", "/api/session", b'{"model":"iris.5.glimpse","continuous":true}')   # chosen in an older version
            slr = fake.last[2]["session"]["slr"]
            self.assertEqual((slr["model"], slr["continuous"], "eagerness" in slr), ("iris.5.glance", True, False))
            for continuous in (True, False):   # only continuous mode has it
                self.req("POST", "/api/session", json.dumps({"continuous": continuous, "eager": True}).encode())
                self.assertEqual(fake.last[2]["session"]["slr"].get("eagerness"), "eager" if continuous else None)

        def test_key(self):
            """A key is saved only if Sign-Speak takes it, or can't be asked right now."""
            for code, reply, status, saved in (
                    (201, b"{}", 200, True), (502, NO_NETWORK, 200, True),
                    (429, b'{"error":{"code":"rate_limited"}}', 200, True), (401, b"{}", 400, False),
                    (402, b'{"error":{"code":"insufficient_credits","message":"Add credit."}}', 400, False),
                    (429, b'{"error":{"code":"quota_exceeded","message":"Add credit."}}', 400, False),
                    (403, b'{"error":{"code":"realtime_disabled","message":"No live sessions."}}', 400, False)):
                globals()["CLIENT"] = FakeClient((code, reply, "application/json"))
                self.keys.clear()
                got, body, _ = self.req("POST", "/api/key", b'{"key":"s8k_sk_' + b"a" * 20 + b'"}')
                self.assertEqual((got, bool(self.keys)), (status, saved), f"Sign-Speak answered {code}")
                for why in (b"Add credit.", b"No live sessions."):
                    self.assertEqual(why in body, why in reply)   # Sign-Speak's explanation is passed on

        def test_open(self):
            real = OPEN_TARGETS["voices"]
            try:
                for command, status in ((["true"], 200), (["false"], 500), (["/no/such/program"], 500)):
                    OPEN_TARGETS["voices"] = command
                    self.assertEqual(self.req("POST", "/api/open", b'{"what":"voices"}')[0], status)
            finally:
                OPEN_TARGETS["voices"] = real

        def test_voice(self):
            down = FakeClient((503, b"{}", "application/json"))
            globals()["VOICE"] = Voice(down, mac=lambda t, v: b"RIFFwav", use_signspeak=True)
            code, body, r = self.req("POST", "/api/speak", b'{"text":"hello"}')
            self.assertEqual((code, body, r.getheader("X-Voice")), (200, b"RIFFwav", "mac"))
            self.req("POST", "/api/speak", b'{"text":"again"}')
            self.assertEqual(down.calls, 1)   # breaker: Sign-Speak skipped after a failure
            up = FakeClient((200, b"MP3", "audio/mpeg"))
            globals()["VOICE"] = Voice(up, mac=lambda t, v: None, use_signspeak=True)
            self.assertEqual(self.req("POST", "/api/speak", b'{"text":"hello"}')[2].getheader("X-Voice"), "sign-speak")
            self.req("POST", "/api/speak", b'{"text":"hello"}')
            self.assertEqual(up.calls, 1)     # second time from the cache

    global log
    real_log, log = log, (lambda msg: None)
    try:
        suite = unittest.TestSuite()
        for case in (Logic, Web):
            suite.addTests(unittest.defaultTestLoader.loadTestsFromTestCase(case))
        return unittest.TextTestRunner(verbosity=2).run(suite).wasSuccessful()
    finally:
        log = real_log


# =============================== 8. Start ===============================
# Fingerprint of this file: the Mac app compares it with its own copy and replaces a helper left
# over from an older version (the page and the helper must always match).
BUILD = __import__("hashlib").sha1(Path(__file__).read_bytes()).hexdigest()[:12]
# The Mac app that started this helper (0 if started by hand). The app only uses a helper it started.
PARENT = int(os.environ.get("SIGN_VOICE_PARENT", "0")) if os.environ.get("SIGN_VOICE_PARENT", "0").isdigit() else 0


def watch_parent() -> None:
    """Started by the Mac app: quit when the app is gone (quit, crash or Force Quit), so no helper
    is left running on its own."""
    try:
        parent = int(os.environ.get("SIGN_VOICE_PARENT", "0"))
    except ValueError:
        return
    if parent <= 0:
        return
    while True:
        time.sleep(2)
        try:
            os.kill(parent, 0)
        except ProcessLookupError:
            log("the Sign Voice app is gone; stopping")
            os._exit(0)
        except PermissionError:
            pass
        if os.getppid() == 1:
            log("the Sign Voice app is gone; stopping")
            os._exit(0)


if __name__ == "__main__":
    if "--selftest" in sys.argv:
        sys.exit(0 if selftest() else 1)
    threading.Thread(target=WATCHER.supervise, daemon=True).start()
    threading.Thread(target=watch_parent, daemon=True).start()
    log(f"Sign Voice: open http://{HOST}:{PORT}/")
    ThreadingHTTPServer((HOST, PORT), Handler).serve_forever()
