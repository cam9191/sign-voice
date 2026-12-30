// Sign Voice: the Mac app (built by `./start.sh --build-app` into "Sign Voice.app").
//
// Opening the app starts the local helper (server.py, with the Python inside the app) and shows the
// Sign Voice page in the app's own window. Quitting the app hangs up and stops the helper.
//
// The same program is also a small audio tool, which the helper calls as `svaudio`:
//   svaudio create-mic   → creates the "Sign Voice" microphone, a Mac audio device that wraps
//                          BlackHole 2ch; prints created | exists | no_blackhole
//   svaudio full-volume  → sets BlackHole 2ch to 100% on both sides (call apps sometimes turn it
//                          down, which makes the voice too quiet to hear); prints set | no_blackhole
//   svaudio list         → prints each audio device: name | uid
//   svaudio play FILE sign-voice|speakers
//                        → plays a voice file into the Sign Voice microphone (or the Mac's speakers)
//                          and returns when it has finished. (Apple's web engine only lets a page
//                          choose an audio output right after a click, so the app plays the voice.)
import AVFoundation
import Cocoa
import CryptoKit
import CoreAudio
import WebKit

// =============================== Audio tool ===============================
let micName = "Sign Voice"
let micUID = "com.signvoice.microphone"
let blackHoleUID = "BlackHole2ch_UID"

func deviceIDs() -> [AudioObjectID] {
    var addr = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyDevices,
                                          mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
    var size: UInt32 = 0
    AudioObjectGetPropertyDataSize(AudioObjectID(kAudioObjectSystemObject), &addr, 0, nil, &size)
    var ids = [AudioObjectID](repeating: 0, count: Int(size) / MemoryLayout<AudioObjectID>.size)
    AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &addr, 0, nil, &size, &ids)
    return ids
}

// The Mac's microphone (System Settings → Sound → Input), read or changed.
func defaultInput() -> AudioObjectID {
    var addr = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyDefaultInputDevice,
                                          mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
    var id = AudioObjectID(0)
    var size = UInt32(MemoryLayout<AudioObjectID>.size)
    AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &addr, 0, nil, &size, &id)
    return id
}
@discardableResult func setDefaultInput(_ id: AudioObjectID) -> Bool {
    var addr = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyDefaultInputDevice,
                                          mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
    var value = id
    return AudioObjectSetPropertyData(AudioObjectID(kAudioObjectSystemObject), &addr, 0, nil,
                                      UInt32(MemoryLayout<AudioObjectID>.size), &value) == noErr
}

func transport(_ id: AudioObjectID) -> UInt32 {   // built-in, USB, virtual…
    var addr = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyTransportType, mScope: kAudioObjectPropertyScopeGlobal,
                                          mElement: kAudioObjectPropertyElementMain)
    var type: UInt32 = 0, size = UInt32(MemoryLayout<UInt32>.size)
    AudioObjectGetPropertyData(id, &addr, 0, nil, &size, &type)
    return type
}
func hasInput(_ id: AudioObjectID) -> Bool {
    var addr = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyStreams, mScope: kAudioObjectPropertyScopeInput,
                                          mElement: kAudioObjectPropertyElementMain)
    var size: UInt32 = 0
    return AudioObjectGetPropertyDataSize(id, &addr, 0, nil, &size) == noErr && size > 0
}

func text(_ id: AudioObjectID, _ selector: AudioObjectPropertySelector) -> String {
    var addr = AudioObjectPropertyAddress(mSelector: selector, mScope: kAudioObjectPropertyScopeGlobal,
                                          mElement: kAudioObjectPropertyElementMain)
    var value: Unmanaged<CFString>?
    var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
    guard AudioObjectGetPropertyData(id, &addr, 0, nil, &size, &value) == noErr, let v = value else { return "" }
    return v.takeRetainedValue() as String
}

func setFullVolume(_ id: AudioObjectID) {
    for scope in [kAudioDevicePropertyScopeOutput, kAudioDevicePropertyScopeInput] {
        for channel: UInt32 in 0...2 {
            var addr = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyVolumeScalar, mScope: scope, mElement: channel)
            var settable: DarwinBoolean = false
            guard AudioObjectHasProperty(id, &addr), AudioObjectIsPropertySettable(id, &addr, &settable) == noErr, settable.boolValue else { continue }
            var full: Float32 = 1.0
            AudioObjectSetPropertyData(id, &addr, 0, nil, UInt32(MemoryLayout<Float32>.size), &full)
        }
    }
}

// Plays through an output-only Audio Queue. (AVAudioEngine also opens the device's input side,
// which makes macOS stop and wait for microphone permission.)
let playbackDone = DispatchSemaphore(value: 0)

func play(_ path: String, to deviceUID: String) -> Bool {
    guard let file = try? AVAudioFile(forReading: URL(fileURLWithPath: path), commonFormat: .pcmFormatInt16, interleaved: true),
          let pcm = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: AVAudioFrameCount(file.length)),
          (try? file.read(into: pcm)) != nil, pcm.frameLength > 0 else { return false }
    var format = file.processingFormat.streamDescription.pointee
    var queue: AudioQueueRef?
    guard AudioQueueNewOutput(&format, { _, _, _ in }, nil, nil, nil, 0, &queue) == noErr, let q = queue else { return false }
    defer { AudioQueueDispose(q, true) }
    if !deviceUID.isEmpty {
        var uid = deviceUID as CFString
        guard AudioQueueSetProperty(q, kAudioQueueProperty_CurrentDevice, &uid, UInt32(MemoryLayout<CFString>.size)) == noErr else { return false }
    }
    let bytes = UInt32(pcm.frameLength) * format.mBytesPerFrame
    var buffer: AudioQueueBufferRef?
    guard AudioQueueAllocateBuffer(q, bytes, &buffer) == noErr, let buf = buffer else { return false }
    memcpy(buf.pointee.mAudioData, pcm.audioBufferList.pointee.mBuffers.mData, Int(bytes))
    buf.pointee.mAudioDataByteSize = bytes
    AudioQueueEnqueueBuffer(q, buf, 0, nil)
    AudioQueueAddPropertyListener(q, kAudioQueueProperty_IsRunning, { _, q, _ in
        var running: UInt32 = 1
        var size = UInt32(MemoryLayout<UInt32>.size)
        AudioQueueGetProperty(q, kAudioQueueProperty_IsRunning, &running, &size)
        if running == 0 { playbackDone.signal() }
    }, nil)
    guard AudioQueueStart(q, nil) == noErr else { return false }
    AudioQueueStop(q, false)   // stops by itself once everything queued has been heard
    let seconds = Double(pcm.frameLength) / format.mSampleRate
    return playbackDone.wait(timeout: .now() + seconds + 5) == .success
}

func runAudioCommand(_ command: String) -> Never {
    let devices = deviceIDs().map { (id: $0, name: text($0, kAudioObjectPropertyName), uid: text($0, kAudioDevicePropertyDeviceUID)) }
    switch command {
    case "list":
        devices.forEach { print("\($0.name) | \($0.uid)") }
        exit(0)
    case "create-mic":
        if devices.contains(where: { $0.uid == micUID }) { print("exists"); exit(0) }
        guard devices.contains(where: { $0.uid == blackHoleUID }) else { print("no_blackhole"); exit(2) }
        let description: [String: Any] = [
            kAudioAggregateDeviceNameKey: micName,
            kAudioAggregateDeviceUIDKey: micUID,
            kAudioAggregateDeviceSubDeviceListKey: [[kAudioSubDeviceUIDKey: blackHoleUID]],
            kAudioAggregateDeviceMainSubDeviceKey: blackHoleUID,
            kAudioAggregateDeviceIsPrivateKey: 0,   // visible to every app, and kept after this tool exits
            kAudioAggregateDeviceIsStackedKey: 0,
        ]
        var id: AudioObjectID = 0
        let err = AudioHardwareCreateAggregateDevice(description as CFDictionary, &id)
        print(err == noErr ? "created" : "failed \(err)")
        exit(err == noErr ? 0 : 1)
    case "full-volume":
        guard let blackHole = devices.first(where: { $0.uid == blackHoleUID }) else { print("no_blackhole"); exit(2) }
        setFullVolume(blackHole.id)
        print("set")
        exit(0)
    case "play":
        let args = Array(CommandLine.arguments.dropFirst(2))
        guard let path = args.first else { print("usage: svaudio play FILE sign-voice|speakers"); exit(64) }
        var device = ""   // "" = the Mac's speakers (current default output)
        if args.dropFirst().first != "speakers" {
            guard let mic = devices.first(where: { $0.uid == micUID }) ?? devices.first(where: { $0.uid == blackHoleUID })
            else { print("no_mic"); exit(2) }
            device = mic.uid
        }
        let ok = play(path, to: device)
        print(ok ? "played" : "failed")
        exit(ok ? 0 : 1)
    default:
        print("usage: svaudio create-mic | full-volume | list")
        exit(64)
    }
}

// =============================== The voice (inside the app) ===============================
// The Mac voice stays loaded for as long as the app is open, and each sentence starts playing as
// soon as its first piece of sound is ready. (Starting the Mac's `say` tool for every sentence
// cost about a second, just to load the voice.)
enum Output { case speakers, microphone(String), meetOnly }   // microphone: the device's uid; meetOnly: this Mac has none

final class Playback {
    let id: Int
    let number: Int         // goes up with every sentence, so a stop for one can't cut off the next in Google Meet
    let output: Output
    var queue: AudioQueueRef?
    var started = false
    var sound = Data()      // the sentence so far, for Google Meet (16-bit, one channel)
    var rate = 0.0
    var complete = false    // the whole sentence has been made
    init(id: Int, number: Int, output: Output) { self.id = id; self.number = number; self.output = output }
}

// A sentence as a sound file: the usual 44-byte WAV header, then the sound.
func wavFile(_ sound: Data, rate: Double) -> Data {
    var file = Data()
    func add(_ name: String) { file.append(Data(name.utf8)) }
    func add<T: FixedWidthInteger>(_ number: T) { withUnsafeBytes(of: number.littleEndian) { file.append(contentsOf: $0) } }
    add("RIFF"); add(UInt32(36 + sound.count)); add("WAVEfmt "); add(UInt32(16))
    add(UInt16(1)); add(UInt16(1)); add(UInt32(rate)); add(UInt32(rate) * 2); add(UInt16(2)); add(UInt16(16))
    add("data"); add(UInt32(sound.count))
    return file + sound
}

final class NativeVoice: NSObject, AVSpeechSynthesizerDelegate, @unchecked Sendable {   // used on the main thread only
    let synth = AVSpeechSynthesizer()
    var current: Playback?
    var utterance: AVSpeechUtterance?   // what `current` says
    var lastNumber = 0
    let report: (Int, String) -> Void   // (sentence id, "started" | "done" | "failed: why")
    // Google Meet in Chrome needs no audio device: the extension adds its own "Sign Voice" microphone. The app sets
    // this; it passes on a sentence, or a stop, and answers how many Meet tabs use that microphone.
    var tellMeet: ((_ message: [String: Any], _ answer: @escaping (Int) -> Void) -> Void)?

    init(report: @escaping (Int, String) -> Void) {
        self.report = report
        super.init()
        synth.delegate = self
    }

    // Same choice of voice as the helper: the best quality installed (Premium, then Enhanced), in this order of names.
    static let names = ["default-female": ["Ava", "Zoe", "Allison", "Susan", "Samantha"],
                        "default-male": ["Evan", "Nathan", "Tom", "Reed"]]
    // Installed names look like "Evan (Enhanced)" or "Ava (Premium)", so match on the first word.
    // The list is read once (it's slow), and again if a voice is downloaded while the app is open.
    var englishVoices: [AVSpeechSynthesisVoice] = []
    var voicesRead = Date.distantPast
    func pickVoice(_ choice: String) -> AVSpeechSynthesisVoice? {
        if englishVoices.isEmpty || Date().timeIntervalSince(voicesRead) > 60 {
            englishVoices = AVSpeechSynthesisVoice.speechVoices().filter { $0.language == "en-US" }
            voicesRead = Date()
        }
        let english = englishVoices
        var qualities: [AVSpeechSynthesisVoiceQuality] = [.enhanced, .default]
        if #available(macOS 13.0, *) { qualities.insert(.premium, at: 0) }   // Premium voices came with macOS 13
        for quality in qualities {
            for name in NativeVoice.names[choice] ?? NativeVoice.names["default-female"]! {
                if let v = english.first(where: { ($0.name == name || $0.name.hasPrefix(name + " (")) && $0.quality == quality }) { return v }
            }
        }
        return english.first(where: { $0.quality != .default }) ?? english.first   // any US English voice
    }

    // Loads the voice ahead of the first sentence, which otherwise waits ~0.9 s while macOS loads it
    // (measured with speak-test). Nothing is played: the sound it makes is thrown away.
    func warmUp(choice: String) {
        guard current == nil, let voice = pickVoice(choice) else { return }
        let utterance = AVSpeechUtterance(string: "Ready.")
        utterance.voice = voice
        synth.write(utterance) { _ in }
    }

    func speak(id: Int, text: String, choice: String, to output: Output) {
        stop()
        guard let voice = pickVoice(choice) else { return report(id, "failed: no English voice found") }
        let utterance = AVSpeechUtterance(string: text)
        utterance.voice = voice
        lastNumber = max(lastNumber + 1, Int(Date().timeIntervalSince1970 * 1000))   // the time: it also goes up when the app is opened again
        let playback = Playback(id: id, number: lastNumber, output: output)
        current = playback
        self.utterance = utterance
        synth.write(utterance) { [weak self] buffer in
            if !Thread.isMainThread {   // keep every change to `current` on one thread (in order)
                DispatchQueue.main.async { self?.handle(buffer, playback) }
                return
            }
            self?.handle(buffer, playback)
        }
    }

    func handle(_ buffer: AVAudioBuffer, _ playback: Playback) {
        guard current === playback, let pcm = buffer as? AVAudioPCMBuffer else { return }
        if pcm.frameLength == 0 { return complete(playback) }
        keep(pcm, for: playback)
        if case .meetOnly = playback.output { return }
        if playback.queue == nil, !open(playback, format: pcm.format) {
            return finish(playback, "failed: couldn't open the Sign Voice microphone")
        }
        enqueue(pcm, on: playback)
    }

    // The whole sentence has been made. macOS says so twice, with an empty last buffer and with didFinish; one is
    // enough, in case a macOS version leaves one out.
    func complete(_ playback: Playback) {
        guard current === playback, !playback.complete else { return }
        playback.complete = true
        let waiting = sendToMeet(playback)
        if let q = playback.queue { AudioQueueStop(q, false) } else if !waiting { finish(playback, "done") }
    }
    func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didFinish utterance: AVSpeechUtterance) {
        DispatchQueue.main.async {   // after the buffers that are still on their way
            if let playback = self.current, self.utterance === utterance { self.complete(playback) }
        }
    }

    // ---------- for Google Meet ----------
    func keep(_ pcm: AVAudioPCMBuffer, for playback: Playback) {
        guard tellMeet != nil else { return }
        playback.rate = pcm.format.sampleRate
        var samples = [Int16](repeating: 0, count: Int(pcm.frameLength))
        if let sound = pcm.floatChannelData?[0] {   // the Mac's voices make one kind of samples or the other
            for i in samples.indices { samples[i] = Int16(max(-1, min(1, sound[i])) * 32767) }
        } else if let sound = pcm.int16ChannelData?[0] {
            for i in samples.indices { samples[i] = sound[i] }
        }
        samples.withUnsafeBytes { playback.sound.append(contentsOf: $0) }
    }

    // Meet gets the sentence in one piece, which is ready 0.03 to 0.09 s after its first sound (measured Dec 21).
    // Returns whether Meet's answer decides when this sentence is done: only if this Mac has no Sign Voice microphone.
    func sendToMeet(_ playback: Playback) -> Bool {
        guard let tellMeet = tellMeet, !playback.sound.isEmpty else { return false }
        if case .speakers = playback.output { return false }
        let seconds = Double(playback.sound.count / 2) / playback.rate
        let wav = wavFile(playback.sound, rate: playback.rate)
        playback.sound = Data()
        tellMeet(["n": playback.number, "wav": wav.base64EncodedString()]) { tabs in
            guard case .meetOnly = playback.output, self.current === playback else { return }
            guard tabs > 0 else {
                return self.finish(playback, "failed: no call hears Sign Voice yet. In Google Meet, choose the microphone Sign Voice. If it's already chosen, click once in the Meet page, or reload it. For other call apps, open Setup.")
            }
            self.report(playback.id, "started")
            DispatchQueue.main.asyncAfter(deadline: .now() + seconds) { self.finish(playback, "done") }
        }
        if case .meetOnly = playback.output { return true }
        return false
    }

    func open(_ playback: Playback, format: AVAudioFormat) -> Bool {
        var asbd = format.streamDescription.pointee
        var q: AudioQueueRef?
        guard AudioQueueNewOutput(&asbd, { _, q, buf in AudioQueueFreeBuffer(q, buf) }, nil, nil, nil, 0, &q) == noErr,
              let queue = q else { return false }
        if case .microphone(let uid) = playback.output {
            var cf = uid as CFString
            guard AudioQueueSetProperty(queue, kAudioQueueProperty_CurrentDevice, &cf, UInt32(MemoryLayout<CFString>.size)) == noErr else {
                AudioQueueDispose(queue, true); return false
            }
        }
        let context = Unmanaged.passUnretained(self).toOpaque()
        AudioQueueAddPropertyListener(queue, kAudioQueueProperty_IsRunning, { context, q, _ in
            var running: UInt32 = 0
            var size = UInt32(MemoryLayout<UInt32>.size)
            AudioQueueGetProperty(q, kAudioQueueProperty_IsRunning, &running, &size)
            guard running == 0, let context = context else { return }
            let voice = Unmanaged<NativeVoice>.fromOpaque(context).takeUnretainedValue()
            DispatchQueue.main.async {
                if let p = voice.current, p.queue == q { voice.finish(p, "done") }
            }
        }, context)
        playback.queue = queue
        return true
    }

    func enqueue(_ pcm: AVAudioPCMBuffer, on playback: Playback) {
        guard let q = playback.queue else { return }
        let source = pcm.audioBufferList.pointee.mBuffers
        var buf: AudioQueueBufferRef?
        guard AudioQueueAllocateBuffer(q, source.mDataByteSize, &buf) == noErr, let b = buf else { return }
        memcpy(b.pointee.mAudioData, source.mData, Int(source.mDataByteSize))
        b.pointee.mAudioDataByteSize = source.mDataByteSize
        AudioQueueEnqueueBuffer(q, b, 0, nil)
        if !playback.started {
            playback.started = true
            guard AudioQueueStart(q, nil) == noErr else { return finish(playback, "failed: the voice couldn't start playing") }
            DispatchQueue.main.async { self.report(playback.id, "started") }
        }
    }

    func finish(_ playback: Playback, _ outcome: String) {
        guard current === playback else { return }
        current = nil
        if let q = playback.queue { AudioQueueDispose(q, true) }
        DispatchQueue.main.async { self.report(playback.id, outcome) }
    }

    // everywhere: you pressed Stop, or muted. Meet is a moment behind, so it may still be saying the end of a
    // sentence that's already done here.
    func stop(everywhere: Bool = false) {
        synth.stopSpeaking(at: .immediate)
        if everywhere || current != nil { tellMeet?(["n": lastNumber, "stop": true]) { _ in } }
        if let p = current {
            current = nil
            if let q = p.queue { AudioQueueStop(q, true); AudioQueueDispose(q, true) }
            report(p.id, "stopped")
        }
    }
}

// =============================== The app ===============================
let helperURL = URL(string: "http://127.0.0.1:8766/")!
let background = NSColor(srgbRed: 0xF6 / 255, green: 0xF5 / 255, blue: 0xF2 / 255, alpha: 1)

// The window catches double-clicks on its title strip itself: macOS's own "fill the screen" action
// skips windows that float above other apps, which the compact and video-only sizes do.
final class SignVoiceWindow: NSWindow {
    var onTitleBarDoubleClick: (() -> Void)?
    override func sendEvent(_ event: NSEvent) {
        if event.type == .leftMouseDown, event.clickCount == 2, event.locationInWindow.y > contentLayoutRect.maxY,
           let handler = onTitleBarDoubleClick {
            return handler()
        }
        super.sendEvent(event)
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate, NSWindowDelegate, WKUIDelegate, WKNavigationDelegate, WKScriptMessageHandler {
    var window: NSWindow!
    var web: WKWebView!
    var helper: Process?   // only set if this app started the helper (then it also stops it)
    let dataDir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("Sign Voice")

    func applicationDidFinishLaunching(_ notification: Notification) {
        buildMenu()
        useSignVoiceMic(false)   // after a crash while Live: give the Mac its own microphone back
        watchMicrophones()
        let config = WKWebViewConfiguration()
        // Tell the page whether macOS already allows the camera: the web engine hides camera names
        // until the camera is switched on, so the page can't tell by itself.
        let camera: String
        switch AVCaptureDevice.authorizationStatus(for: .video) {
        case .authorized: camera = "allowed"
        case .denied, .restricted: camera = "denied"
        default: camera = "unasked"
        }
        config.userContentController.add(self, name: "window")   // the page's Compact button
        config.userContentController.add(self, name: "voice")    // speak a sentence / stop
        config.userContentController.addUserScript(WKUserScript(
            source: "window.SV_CAMERA = '\(camera)';", injectionTime: .atDocumentStart, forMainFrameOnly: true))
        config.mediaTypesRequiringUserActionForPlayback = []   // the voice plays as soon as a sentence is ready
        web = WKWebView(frame: NSRect(x: 0, y: 0, width: 1280, height: 820), configuration: config)
        web.uiDelegate = self
        web.navigationDelegate = self
        web.setValue(false, forKey: "drawsBackground")

        window = SignVoiceWindow(contentRect: web.frame, styleMask: [.titled, .closable, .miniaturizable, .resizable],
                          backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false   // closing it quits the app, which still reads its frame
        window.delegate = self                 // the title bar's double-click goes through toggleZoom()
        (window as? SignVoiceWindow)?.onTitleBarDoubleClick = { [weak self] in self?.titleBarDoubleClick() }
        window.title = "Sign Voice"
        window.titlebarAppearsTransparent = true
        window.appearance = NSAppearance(named: .aqua)   // the page is always light: in Dark Mode the name would be white on cream
        window.backgroundColor = background
        window.minSize = NSSize(width: 900, height: 600)
        window.contentView = web
        window.center()
        if let saved = defaults.string(forKey: "fullFrame"), let ok = fitted(NSRectFromString(saved), "full") { window.setFrame(ok, display: false) }
        window.makeKeyAndOrderFront(nil)
        web.loadHTMLString(placeholder("Starting Sign Voice…"), baseURL: nil)

        DispatchQueue.global().async { self.startHelper() }
        logTrust()
    }

    // Written to server.log so a "mute permission" problem can be told apart from a watcher problem.
    func appLog(_ text: String) {
        let line = "\(Date()) app: \(text)\n"
        let fd = open(dataDir.appendingPathComponent("server.log").path, O_WRONLY | O_APPEND | O_CREAT, 0o644)
        if fd >= 0 { _ = line.withCString { write(fd, $0, strlen($0)) }; close(fd) }
    }

    func logTrust() { appLog("Accessibility trusted = \(AXIsProcessTrusted())") }

    // ---------- the helper (server.py) ----------
    var quitting = false

    // What's answering on the helper's port: nil if nothing, else its build and process id.
    func helperStatus() -> (build: String, pid: Int32, parent: Int32)? {
        var request = URLRequest(url: helperURL.appendingPathComponent("api/status"))
        request.timeoutInterval = 0.5
        let done = DispatchSemaphore(value: 0)
        var result: (String, Int32, Int32)?
        URLSession.shared.dataTask(with: request) { data, response, _ in
            if (response as? HTTPURLResponse)?.statusCode == 200 {
                let json = (try? JSONSerialization.jsonObject(with: data ?? Data())) as? [String: Any] ?? [:]
                result = (json["build"] as? String ?? "", Int32(json["pid"] as? Int ?? 0), Int32(json["parent"] as? Int ?? 0))
            }
            done.signal()
        }.resume()
        _ = done.wait(timeout: .now() + 1)
        return result
    }
    func helperIsUp() -> Bool { helperStatus() != nil }

    // This app's own helper code, fingerprinted the same way server.py does it.
    lazy var expectedBuild: String = {
        let file = Bundle.main.resourceURL!.appendingPathComponent("sign-voice/server.py")
        let digest = Insecure.SHA1.hash(data: (try? Data(contentsOf: file)) ?? Data())
        return String(digest.map { String(format: "%02x", $0) }.joined().prefix(12))
    }()

    // A helper this app didn't start is stopped: one from an older version (the page must match its
    // helper), or one left from a crash or Force Quit (it quits within 2 s by itself, so using it would
    // break Start), or one from `./start.sh` (other code). Only a Sign Voice helper (server.py) is ever stopped.
    func stopStaleHelper() {
        guard let status = helperStatus(), status.build != expectedBuild || status.parent != getpid() else { return }
        var pid = status.pid
        if pid <= 0 {   // helpers from before Dec 18 don't report their id: ask who listens on the port
            pid = Int32(run("/usr/sbin/lsof", ["-nP", "-t", "-iTCP:\(helperURL.port!)", "-sTCP:LISTEN"]).split(separator: "\n").first ?? "") ?? 0
        }
        guard pid > 0, run("/bin/ps", ["-o", "command=", "-p", String(pid)]).contains("server.py") else { return }
        kill(pid, SIGTERM)
        for _ in 0..<30 where helperIsUp() { Thread.sleep(forTimeInterval: 0.1) }
    }

    // The Python for this Mac's chip, inside the app. A downloaded app's files carry macOS's "downloaded" mark;
    // once the person has opened Sign Voice (Open Anyway), the app clears it from its own Python, which it signs.
    func bundledPython() -> URL? {
        #if arch(arm64)
        let dir = Bundle.main.resourceURL!.appendingPathComponent("python-aarch64")
        #else
        let dir = Bundle.main.resourceURL!.appendingPathComponent("python-x86_64")
        #endif
        let exe = dir.appendingPathComponent("bin/python3.12")
        guard FileManager.default.isExecutableFile(atPath: exe.path) else { return nil }
        removexattr(dir.path, "com.apple.quarantine", XATTR_NOFOLLOW)
        if let files = FileManager.default.enumerator(at: dir, includingPropertiesForKeys: nil) {
            for case let url as URL in files { removexattr(url.path, "com.apple.quarantine", XATTR_NOFOLLOW) }
        }
        return exe
    }

    // True if this Python starts and is 3.9 or newer.
    func pythonWorks(_ python: URL) -> Bool {
        let check = Process()
        check.executableURL = python
        check.arguments = ["-I", "-B", "-c", "import sys, ssl, http.server; sys.exit(sys.version_info < (3, 9))"]   // -B: never write cache files into the app (that breaks its signature)
        check.standardOutput = FileHandle.nullDevice
        check.standardError = FileHandle.nullDevice
        guard (try? check.run()) != nil else { return false }
        check.waitUntilExit()
        return check.terminationReason == .exit && check.terminationStatus == 0
    }

    func run(_ tool: String, _ args: [String]) -> String {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: tool)
        p.arguments = args
        let out = Pipe()
        p.standardOutput = out
        p.standardError = FileHandle.nullDevice
        guard (try? p.run()) != nil else { return "" }
        let data = out.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        return String(decoding: data, as: UTF8.self)
    }

    var restarts: [Date] = []
    let restartQueue = DispatchQueue(label: "helper-restart")

    // The helper stopped while the app is open: start it again (one restart at a time, waiting a bit
    // longer each time), and give up after 3 restarts within a minute instead of looping forever.
    func restartHelper() {
        restartQueue.async {
            guard !self.quitting, !self.helperIsUp() else { return }
            self.restarts = self.restarts.filter { $0.timeIntervalSinceNow > -60 } + [Date()]
            if self.restarts.count > 3 {
                self.appLog("helper keeps stopping; not restarting it again")
                return self.fail("Sign Voice's helper keeps stopping. Quit Sign Voice and open it again. The details are in Library/Application Support/Sign Voice/server.log in your home folder.")
            }
            Thread.sleep(forTimeInterval: Double(self.restarts.count))   // 1 s, then 2 s, then 3 s
            if !self.quitting { self.startHelper(reloadPage: false) }    // the page reconnects to it by itself
        }
    }

    func startHelper(reloadPage: Bool = true) {
        stopStaleHelper()
        if !helperIsUp() {
            // The Python inside the app (see start.sh 2b); Apple's (needs the command line tools) only if that can't run.
            guard let python = [bundledPython(), URL(fileURLWithPath: "/usr/bin/python3")].compactMap({ $0 }).first(where: pythonWorks) else {
                return fail("Sign Voice needs Apple's free command line tools. If a window asks to install them, click Install, then open Sign Voice again.")
            }
            appLog("helper runs on \(python.path)")
            try? FileManager.default.createDirectory(at: dataDir, withIntermediateDirectories: true)
            let logURL = dataDir.appendingPathComponent("server.log")
            if !FileManager.default.fileExists(atPath: logURL.path) { FileManager.default.createFile(atPath: logURL.path, contents: nil) }
            let p = Process()
            p.executableURL = python
            p.arguments = ["-I", "-B", Bundle.main.resourceURL!.appendingPathComponent("sign-voice/server.py").path]   // -I: ignore PYTHON* settings
            var env = ProcessInfo.processInfo.environment
            env["SIGN_VOICE_DATA"] = dataDir.path
            env["SIGN_VOICE_PARENT"] = String(getpid())   // the helper quits by itself if this app goes away
            // Already allowed in Accessibility (asking macOS this never shows a prompt): the helper may check
            // the mute button from the start. Otherwise it waits for Zoom or Setup's mute step, so Meet users never get asked.
            env["SIGN_VOICE_AX"] = AXIsProcessTrusted() ? "1" : "0"
            p.environment = env
            let fd = open(logURL.path, O_WRONLY | O_APPEND | O_CREAT, 0o644)   // append: the app writes to it too
            if fd >= 0 { let log = FileHandle(fileDescriptor: fd, closeOnDealloc: true); p.standardOutput = log; p.standardError = log }
            // If the helper stops while the app is open, start it again.
            p.terminationHandler = { [weak self] _ in
                guard let self = self, !self.quitting else { return }
                self.restartHelper()
            }
            do { try p.run() } catch { return fail("Sign Voice couldn't start its helper.") }
            helper = p
            for _ in 0..<40 where !helperIsUp() { Thread.sleep(forTimeInterval: 0.2) }
            if !helperIsUp() {
                return fail("Sign Voice couldn't start. The details are in Library/Application Support/Sign Voice/server.log in your home folder.")
            }
        }
        guard reloadPage else { return }
        DispatchQueue.main.async {
            self.web.load(URLRequest(url: URL(string: "?native=1", relativeTo: helperURL)!))
        }
    }

    func fail(_ message: String) {
        DispatchQueue.main.async {
            self.web.loadHTMLString(self.placeholder(message), baseURL: nil)
        }
    }

    func placeholder(_ message: String) -> String {
        let safe = message.replacingOccurrences(of: "&", with: "&amp;").replacingOccurrences(of: "<", with: "&lt;")
        return "<html><body style='margin:0;height:100vh;display:grid;place-items:center;background:#F6F5F2;color:#5E5A52;font:15px -apple-system;text-align:center;padding:0 60px'>\(safe)</body></html>"
    }

    // ---------- Window sizes: full, compact and video only (the small ones stay on top of the call) ----------
    var mode = "full"
    let defaults = UserDefaults.standard

    lazy var voice: NativeVoice = {
        let voice = NativeVoice { [weak self] id, outcome in
            let safe = outcome.replacingOccurrences(of: "\\", with: "").replacingOccurrences(of: "'", with: "\\'")
            self?.web.evaluateJavaScript("window.svVoiceEvent && svVoiceEvent(\(id), '\(safe)')")
        }
        voice.tellMeet = { [weak self] message, answer in self?.tellMeet(message, answer) }
        return voice
    }()

    // Through the helper to the Chrome extension.
    func tellMeet(_ message: [String: Any], _ answer: @escaping (Int) -> Void) {
        var request = URLRequest(url: helperURL.appendingPathComponent("api/meet-say"))
        request.httpMethod = "POST"
        request.timeoutInterval = 5
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue(String(helperURL.absoluteString.dropLast()), forHTTPHeaderField: "Origin")   // the helper takes orders only from Sign Voice
        request.httpBody = try? JSONSerialization.data(withJSONObject: message)
        URLSession.shared.dataTask(with: request) { data, _, _ in
            let reply = (try? JSONSerialization.jsonObject(with: data ?? Data())) as? [String: Any]
            DispatchQueue.main.async { answer(reply?["heard"] as? Int ?? 0) }
        }.resume()
    }

    func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) {
        guard let body = message.body as? [String: Any] else { return }
        if message.name == "voice" {
            if body["stop"] as? Bool == true { return voice.stop(everywhere: true) }
            if body["warm"] as? Bool == true { return voice.warmUp(choice: body["voice"] as? String ?? "default-female") }
            guard let id = body["id"] as? Int, let sentence = body["text"] as? String else { return }
            let devices = deviceIDs().map { text($0, kAudioDevicePropertyDeviceUID) }
            let mic = [micUID, blackHoleUID].first(where: devices.contains)
            let output: Output = body["target"] as? String == "speakers" ? .speakers : mic.map { .microphone($0) } ?? .meetOnly
            return voice.speak(id: id, text: String(sentence.prefix(1000)), choice: body["voice"] as? String ?? "default-female", to: output)
        }
        if body["titlebarDoubleClick"] as? Bool == true { return titleBarDoubleClick() }
        if let on = body["micSwitch"] as? Bool {   // the page says so if it stops by itself and the microphone stays on Sign Voice
            return web.evaluateJavaScript("window.svMicSwitched = \(useSignVoiceMic(on))")
        }
        guard let next = body["mode"] as? String, ["full", "compact", "video"].contains(next), next != mode else { return }
        if window.styleMask.contains(.fullScreen) {   // in macOS full screen (green button): leave it first
            pendingMode = next
            return window.toggleFullScreen(nil)
        }
        applyMode(next)
    }

    var pendingMode: String?
    func windowDidExitFullScreen(_ notification: Notification) {
        if let next = pendingMode { pendingMode = nil; applyMode(next) }
    }

    func applyMode(_ next: String) {
        defaults.set(NSStringFromRect(normalFrame), forKey: mode + "Frame")   // remember where it was in this size
        zoomedFrom = nil
        mode = next
        let small = next != "full"
        window.level = small ? .floating : .normal
        window.collectionBehavior = small ? [.canJoinAllSpaces, .fullScreenAuxiliary] : []
        window.titleVisibility = next == "video" ? .hidden : .visible
        window.contentResizeIncrements = NSSize(width: 1, height: 1)        // clears the video's fixed shape
        if next == "video" { window.contentAspectRatio = NSSize(width: 16, height: 9) }
        window.contentMinSize = minSize(next)
        // No size limit on the window itself: macOS's title-bar double-click ("Fill") must be able to enlarge
        // it. maxSize() is only used to ignore a remembered size that's too big for this window size.
        var frame: NSRect
        if let saved = defaults.string(forKey: next + "Frame"), let ok = fitted(NSRectFromString(saved), next) {
            frame = ok
        } else if small, let screen = window.screen ?? NSScreen.main {
            let area = screen.visibleFrame                 // first time: top right of the screen
            let size = defaultSize(next, on: area)
            frame = NSRect(x: area.maxX - size.width - 20, y: area.maxY - size.height - 20, width: size.width, height: size.height)
        } else {
            frame = NSRect(x: window.frame.minX, y: window.frame.maxY - 820, width: 1280, height: 820)
        }
        window.setFrame(frame, display: true, animate: true)
    }

    // ---------- the Mac's microphone follows Sign Voice ----------
    // From Start on, the Mac's microphone is set to Sign Voice, so call apps set to "Use System Setting"
    // can't drift to a real microphone (e.g. a camera's, when it's plugged in). When you press Stop or quit,
    // the previous one comes back, unless it was changed by hand meanwhile. (Not when a session stops by
    // itself: the call would suddenly hear the room.) The previous one is kept in UserDefaults so it's
    // restored even after a crash. Returns whether the microphone is on Sign Voice now because of this.
    @discardableResult
    func useSignVoiceMic(_ on: Bool) -> Bool {
        let devices = deviceIDs()
        let uid = { (id: AudioObjectID) in text(id, kAudioDevicePropertyDeviceUID) }
        guard let signVoice = devices.first(where: { uid($0) == micUID }) ?? devices.first(where: { uid($0) == blackHoleUID }) else { return false }
        let current = defaultInput()
        if on {
            guard current != signVoice else { return defaults.string(forKey: "previousInput") != nil }
            defaults.set(uid(current), forKey: "previousInput")
            guard setDefaultInput(signVoice) else { return false }
            appLog("Mac microphone set to Sign Voice (was \(text(current, kAudioObjectPropertyName)))")
            return true
        }
        guard let previous = defaults.string(forKey: "previousInput") else { return false }
        defaults.removeObject(forKey: "previousInput")
        guard current == signVoice else { return false }
        // The previous one may be unplugged by now: then the Mac's own, or any other real microphone.
        let real = devices.filter { hasInput($0) && ![kAudioDeviceTransportTypeVirtual, kAudioDeviceTransportTypeAggregate].contains(transport($0)) }
        guard let back = devices.first(where: { uid($0) == previous })
                ?? real.first(where: { transport($0) == kAudioDeviceTransportTypeBuiltIn }) ?? real.first else { return false }
        if setDefaultInput(back) { appLog("Mac microphone set back to \(text(back, kAudioObjectPropertyName))") }
        return false
    }

    // macOS switches to a microphone that has just been connected (AirPods, a USB camera). While ours is on, switch
    // back. One you choose by hand was already there, so that choice stays.
    var knownMics: Set<String> = [], connectedAt: [String: Date] = [:]
    func watchMicrophones() {
        let uids = { Set(deviceIDs().map { text($0, kAudioDevicePropertyDeviceUID) }) }
        knownMics = uids()
        for selector in [kAudioHardwarePropertyDevices, kAudioHardwarePropertyDefaultInputDevice] {
            var addr = AudioObjectPropertyAddress(mSelector: selector, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
            AudioObjectAddPropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject), &addr, .main) { [weak self] _, _ in
                guard let self = self else { return }
                let now = uids()
                for uid in now.subtracting(self.knownMics) { self.connectedAt[uid] = Date() }
                self.knownMics = now
                let current = defaultInput(), uid = text(current, kAudioDevicePropertyDeviceUID)
                guard self.defaults.string(forKey: "previousInput") != nil, uid != micUID, uid != blackHoleUID,
                      let since = self.connectedAt[uid], Date().timeIntervalSince(since) < 10,
                      let ours = deviceIDs().first(where: { text($0, kAudioDevicePropertyDeviceUID) == micUID })
                        ?? deviceIDs().first(where: { text($0, kAudioDevicePropertyDeviceUID) == blackHoleUID }) else { return }
                if setDefaultInput(ours) { self.appLog("Mac microphone kept on Sign Voice (\(text(current, kAudioObjectPropertyName)) was connected)") }
            }
        }
    }

    // ---------- double-click on the title bar: fill the screen, and again to go back ----------
    var zoomedFrom: NSRect?   // the size before enlarging; this, not the enlarged size, is what's remembered
    var normalFrame: NSRect { zoomedFrom ?? window.frame }

    // Follows System Settings → Desktop & Dock → "Double-click a window's title bar to"
    func titleBarDoubleClick() {
        let action = UserDefaults.standard.persistentDomain(forName: UserDefaults.globalDomain)?["AppleActionOnDoubleClick"] as? String ?? "Maximize"
        if action == "Minimize" { window.miniaturize(nil) } else if action != "None" { toggleZoom() }
    }

    func toggleZoom() {
        if let before = zoomedFrom {
            zoomedFrom = nil
            window.setFrame(before, display: true, animate: true)
            return
        }
        guard let area = (window.screen ?? NSScreen.main)?.visibleFrame else { return }
        var target = area
        if mode == "video" {   // the biggest 16:9 picture that fits, centered
            let bar = window.frame.height - window.contentLayoutRect.height
            var w = area.width, h = w * 9 / 16 + bar
            if h > area.height { h = area.height; w = (h - bar) * 16 / 9 }
            target = NSRect(x: area.midX - w / 2, y: area.midY - h / 2, width: w, height: h)
        }
        if abs(target.width - window.frame.width) <= 4 && abs(target.height - window.frame.height) <= 4 {
            // Already fills the screen with nothing to go back to: shrink to the usual size, centered.
            let size = defaultSize(mode, on: area)
            return window.setFrame(NSRect(x: area.midX - size.width / 2, y: area.midY - size.height / 2,
                                          width: size.width, height: size.height), display: true, animate: true)
        }
        zoomedFrom = window.frame
        window.setFrame(target, display: true, animate: true)
    }

    // macOS's own title-bar double-click (and the green button with Option) comes here too.
    func windowShouldZoom(_ window: NSWindow, toFrame newFrame: NSRect) -> Bool {
        toggleZoom()
        return false
    }

    // Size limits for each window size, and a check that a remembered size still makes sense
    // (within the limits and on a screen that's still connected).
    func minSize(_ m: String) -> NSSize {
        m == "video" ? NSSize(width: 240, height: 135) : m == "compact" ? NSSize(width: 340, height: 500) : NSSize(width: 900, height: 570)
    }
    func maxSize(_ m: String) -> NSSize {
        m == "video" ? NSSize(width: 960, height: 540) : m == "compact" ? NSSize(width: 560, height: 1400)
            : NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
    }
    // A remembered size, shrunk if it's bigger than this window size allows (keeping its top-left
    // corner); nil if it's too small or not on a screen that's still connected.
    func fitted(_ frame: NSRect, _ m: String) -> NSRect? {
        let content = window.contentRect(forFrameRect: frame).size
        let lo = minSize(m), hi = maxSize(m)
        guard content.width >= lo.width - 1, content.height >= lo.height - 1,
              NSScreen.screens.contains(where: { $0.visibleFrame.intersects(frame) }) else { return nil }
        var w = min(content.width, hi.width), h = min(content.height, hi.height)
        if m == "video" { h = min(h, w * 9 / 16); w = h * 16 / 9 }   // keep the 16:9 shape
        let size = window.frameRect(forContentRect: NSRect(x: 0, y: 0, width: w, height: h)).size
        return NSRect(x: frame.minX, y: frame.maxY - size.height, width: size.width, height: size.height)
    }

    // The usual size of each window size (the first-time size), as a window frame.
    func defaultSize(_ m: String, on area: NSRect) -> NSSize {
        let content = m == "video" ? NSSize(width: 384, height: 216) : m == "compact" ? NSSize(width: 400, height: 672)
            : NSSize(width: min(1280, area.width - 80), height: min(820, area.height - 60))
        return window.frameRect(forContentRect: NSRect(origin: .zero, size: content)).size
    }

    // ---------- quitting: hang up, then stop the helper ----------
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        if !window.styleMask.contains(.fullScreen) { defaults.set(NSStringFromRect(normalFrame), forKey: mode + "Frame") }
        quitting = true
        useSignVoiceMic(false)
        var replied = false
        let finish = {
            guard !replied else { return }
            replied = true
            self.helper?.terminate()
            sender.reply(toApplicationShouldTerminate: true)
        }
        // Wait until the page's hang-up has actually reached Sign-Speak through the helper.
        web.callAsyncJavaScript("if (window.svQuit) await svQuit(); else if (typeof stop === 'function') stop();",
                                arguments: [:], in: nil, in: .page) { _ in finish() }
        DispatchQueue.main.asyncAfter(deadline: .now() + 3, execute: finish)       // never hang if the page doesn't answer
        return .terminateLater
    }

    // ---------- the page ----------
    // Camera and microphone: only for the Sign Voice page itself. (macOS also asks you once.)
    func webView(_ webView: WKWebView, requestMediaCapturePermissionFor origin: WKSecurityOrigin,
                 initiatedByFrame frame: WKFrameInfo, type: WKMediaCaptureType,
                 decisionHandler: @escaping (WKPermissionDecision) -> Void) {
        decisionHandler(origin.host == helperURL.host && origin.port == helperURL.port ? .grant : .deny)
    }

    // Links to other sites (e.g. BlackHole's page) open in your normal browser.
    func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction,
                 decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
        guard let url = action.request.url else { return decisionHandler(.cancel) }
        if url.scheme == "about" || (url.host == helperURL.host && url.port == helperURL.port) { return decisionHandler(.allow) }
        NSWorkspace.shared.open(url)
        decisionHandler(.cancel)
    }

    func webView(_ webView: WKWebView, createWebViewWith configuration: WKWebViewConfiguration,
                 for action: WKNavigationAction, windowFeatures: WKWindowFeatures) -> WKWebView? {
        if let url = action.request.url { NSWorkspace.shared.open(url) }
        return nil
    }

    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        appLog("the page crashed; loading it again")   // the page says so too, if it was live
        webView.reload()
    }

    // ---------- menus (Edit is needed for copy and paste, e.g. pasting the Sign-Speak key) ----------
    @objc func reloadPage() { web.reload() }

    func buildMenu() {
        let main = NSMenu()
        func submenu(_ title: String, _ items: [NSMenuItem]) {
            let holder = NSMenuItem(title: title, action: nil, keyEquivalent: "")
            let menu = NSMenu(title: title)
            items.forEach(menu.addItem)
            holder.submenu = menu
            main.addItem(holder)
        }
        func item(_ title: String, _ action: Selector?, _ key: String) -> NSMenuItem {
            NSMenuItem(title: title, action: action, keyEquivalent: key)
        }
        submenu("Sign Voice", [
            item("About Sign Voice", #selector(NSApplication.orderFrontStandardAboutPanel(_:)), ""),
            .separator(),
            item("Hide Sign Voice", #selector(NSApplication.hide(_:)), "h"),
            item("Quit Sign Voice", #selector(NSApplication.terminate(_:)), "q"),
        ])
        submenu("Edit", [
            item("Undo", Selector(("undo:")), "z"), item("Redo", Selector(("redo:")), "Z"), .separator(),
            item("Cut", #selector(NSText.cut(_:)), "x"), item("Copy", #selector(NSText.copy(_:)), "c"),
            item("Paste", #selector(NSText.paste(_:)), "v"), item("Select All", #selector(NSText.selectAll(_:)), "a"),
        ])
        let reload = item("Reload", #selector(reloadPage), "r")
        reload.target = self
        submenu("View", [reload])
        submenu("Window", [
            item("Minimize", #selector(NSWindow.performMiniaturize(_:)), "m"),
            item("Close", #selector(NSWindow.performClose(_:)), "w"),
        ])
        NSApp.mainMenu = main
    }
}

// =============================== Start ===============================
if let command = CommandLine.arguments.dropFirst().first, ["create-mic", "full-volume", "list", "play"].contains(command) {
    runAudioCommand(command)
}
// Speed check for the in-app voice:  "Sign Voice" speak-test ["a sentence"] [--warm]
// Speaks it twice into the Sign Voice microphone (first with the voice not yet loaded, then
// loaded, as in the running app) and prints how long each took to start sounding.
// --warm: does the app's warm-up (as on Start) and waits 1.5 s before the first sentence.
if CommandLine.arguments.dropFirst().first == "speak-test" {
    let rest = CommandLine.arguments.dropFirst(2)
    let warm = rest.contains("--warm")
    let sentence = rest.first(where: { $0 != "--warm" }) ?? "Did you get my message about Sunday dinner?"
    let devices = deviceIDs().map { text($0, kAudioDevicePropertyDeviceUID) }
    let uid = devices.contains(micUID) ? micUID : blackHoleUID
    var asked = Date()
    var round = 0
    var voice: NativeVoice!
    voice = NativeVoice { _, outcome in
        if outcome == "started" { print(String(format: "%@: first sound queued %.0f ms after asking", round == 1 ? (warm ? "After warm-up" : "Voice not loaded yet") : "Voice already loaded", Date().timeIntervalSince(asked) * 1000)) }
        else if round == 1 { round = 2; asked = Date(); voice.speak(id: 2, text: sentence, choice: "default-male", to: .microphone(uid)) }
        else { exit(outcome == "done" ? 0 : 1) }
    }
    round = 1
    for choice in ["default-female", "default-male"] {
        print("\(choice == "default-male" ? "Male" : "Female") voice: \(voice.pickVoice(choice).map { "\($0.name), \($0.quality == .enhanced ? "Enhanced" : $0.quality == .default ? "basic" : "Premium")" } ?? "none")")
    }
    if warm {
        voice.warmUp(choice: "default-male")
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { asked = Date(); voice.speak(id: 1, text: sentence, choice: "default-male", to: .microphone(uid)) }
    } else {
        voice.speak(id: 1, text: sentence, choice: "default-male", to: .microphone(uid))
    }
    RunLoop.main.run()
}

let app = NSApplication.shared
let delegate = AppDelegate()
app.delegate = delegate
app.setActivationPolicy(.regular)
app.run()
