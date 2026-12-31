# Sign Voice

A Mac app that gives people who sign a spoken voice in video calls. You sign to your camera.
[Sign-Speak](https://sign-speak.com)'s IRIS 5 translates it into English live, and the Mac speaks it into a
microphone called **Sign Voice**. Google Meet or Zoom hears a voice, so it highlights you as the speaker,
just like anyone else. Nobody else in the call installs anything.

Built for the Sign-Speak IRIS 5 Hackathon (December 2026).

**Demo video:** [Sign Voice in a real Google Meet call (YouTube, 2:42, no sound: Meet's captions show what the call heard)](https://youtu.be/bfGnNAdwr3Q)

## Why

Video calls decide who is talking by listening. A Deaf person who signs makes no sound, so the call never
highlights them, and hearing people often don't notice they've started.

## What it does

- **Notices when you start signing** (Sign-Speak sign activity detection) and puts a yellow frame around your
  video in the Sign Voice window, so you know it's listening.
- **Translates each sentence to English** (IRIS 5, live) and **speaks it** into the Sign Voice microphone.
  Sentences are spoken while you're still signing; about 1.2 s after a sentence ends, the English is back.
- **Shows each sentence** on screen, can **check a sentence before it's spoken**, and lets you **type**
  something to be said.
- **Pauses when you mute** in Google Meet or Zoom.

## Install

Needs a Mac: Apple silicon with macOS 12 or later (kept up to date), or Intel with macOS 14 or later.
Nothing else to install for Google Meet: Sign Voice brings its own Python for its helper.
Works best in **Google Meet** in Chrome. In Zoom, the speaker highlight needs 3 or more people in the meeting.

1. Download [**Sign Voice.dmg** (Google Drive)](https://drive.google.com/file/d/1rXB0VrVAFidQhCZm6r-R9SjEQO0sPt7n/view?usp=sharing). Open it and drag **Sign Voice** into Applications, then open it.
   The first time, macOS says **"Sign Voice" Not Opened** ("Apple could not verify…"), because
   the app isn't notarized by Apple. Click **Done**, not Move to Trash (the highlighted button, so
   don't press Return). Then go to System Settings → Privacy & Security, scroll down, click
   **Open Anyway** next to Sign Voice, and enter your Mac password. Open Sign Voice again and click
   **Open**. You only do this once.
2. **Setup** opens by itself (later, click **Setup**). Each step gets a green tick when it's done.
   - **Allow the camera.** Click Allow when your Mac asks.
   - **Add your Sign-Speak key.** Create a secret key at client.sign-speak.com (it starts with `s8k_sk_`)
     and paste it in. Setup checks it with Sign-Speak before saving it, and it stays on your Mac.
     To use a different key later, paste it into the same box in Setup.
     Without a key, Sign Voice opens in Practice mode.
3. **Google Meet in Chrome** (nothing to install on the Mac): in Setup, click **Show the extension**. On the
   Extensions page, turn on **Developer mode**, then drag the **meet-extension** folder onto the page. Open
   Google Meet, or reload it (the step ticks once Meet is open). If Chrome asks about the microphone, click
   Allow, then choose the microphone **Sign Voice**. (The extension is loaded unpacked, so if it's gone after
   Chrome restarts, do this step again.)
4. **Zoom and other call apps:** in Setup, click **Install BlackHole**. Sign Voice downloads BlackHole 2ch (a free,
   open-source audio driver) from its makers and opens its installer, which needs your Mac password and
   **ends by restarting your Mac, so save your work first**. Then open Sign Voice again, create the Sign Voice
   microphone, and let Sign Voice see when you mute (Accessibility). Then choose the microphone **Sign Voice**
   in the call app. If it doesn't connect there, choose **BlackHole 2ch**: it carries the same voice.
5. In Sign Voice's Settings, choose the same **camera** as in the call app. Press **Start** and sign.

If you clicked **Don't Allow** somewhere, that Setup step has an **Open settings** button that goes to the
right page.

## How it uses Sign-Speak

```
Mac camera ──► your call app (your normal camera)
Mac camera ──► Sign Voice ── live video (WebRTC) ──► Sign-Speak IRIS 5
                   │  English ──► Mac voice ─┬► Chrome extension ──► "Sign Voice" microphone in Google Meet
                   │                         └► "Sign Voice" microphone on the Mac (BlackHole) ──► Zoom, others
                   └► yellow frame while you sign
Call app mute ──► local helper ──► Sign Voice pauses while you're muted
```

- A local helper (`server.py`) keeps the secret key on the Mac. For each session it calls
  `POST /realtime/client_secrets` (beta `sign-activity-detection` and `slr-continuous`) for a short-lived
  client secret, so the key never reaches the page.
- The app opens the live session with `POST /realtime/calls` (an SDP offer; VP8 video, 640×480 at 15 fps)
  and hangs up with `DELETE /realtime/calls/{id}` on Stop or quit.
- Model `iris.5.glance` in continuous mode. Sign activity events drive the yellow frame. Locked transcript
  segments that end a sentence are spoken right away; `slr.transcript.done` says the rest.
- The model, frame rate and picture size were chosen by measuring: a median of 1.2 s from the end of a
  sentence to the English, with the voice starting 0.1–0.2 s later.

## Files

| File | What it is |
|---|---|
| `audio.swift` | The Mac app (AppKit + WKWebView): window, native voice played into the Sign Voice microphone, helper start/stop. Also a small command line tool (`list`, `create-mic`, `full-volume`, `speak-test`). |
| `app.html` | The whole interface and the WebRTC client for Sign-Speak. |
| `server.py` | Local helper on 127.0.0.1:8766 (Python standard library only): client secrets, hang-up, mute detection, timing log. |
| `meet-extension/` | Chrome extension for Google Meet: adds the Sign Voice microphone and reports the mute button. |
| `start.sh` | Build script. |
| `overlay.html`, `video.swift` | Left over from earlier versions; not used. |

## Build from source

Needs Xcode or Apple's command line tools (for `swiftc`). The first build downloads the Python that ships
inside the app (python-build-standalone, checked against pinned SHA-256 fingerprints).

```sh
./start.sh --make-cert    # once: a local signing identity, so macOS keeps the app's permissions across rebuilds
./start.sh --build-app    # builds /Applications/Sign Voice.app
./start.sh --build-dmg    # the app plus dist/Sign Voice.dmg

python3 -B server.py --selftest    # helper tests (no Sign-Speak calls)
```

## Privacy

Your key and settings live in `~/Library/Application Support/Sign Voice/`. The helper only answers the Sign
Voice app and extension on your own Mac. Its log has one line per request, with no keys and no words said.
Your camera's video goes to Sign-Speak only while a session is live, from Start to Stop. Sign Voice never
listens to or records your microphone.
