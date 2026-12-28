// MicPause — menu bar app for the music laptop.
//
// Listens on the local network for "mic on" / "mic off" from the other laptop
// and pauses / resumes Spotify. A switch in the menu bar turns it on and off.
// It also hands the mic watcher and its installer to the other laptop.

import AppKit
import CoreAudio
import IOKit.pwr_mgt
import Network

// MARK: - Config

struct Config: Codable {
    var token: String
    var port: UInt16
    var host: String
}

let supportDir = FileManager.default.homeDirectoryForCurrentUser
    .appendingPathComponent("Library/Application Support/MicPause")
let configURL = supportDir.appendingPathComponent("config.json")

func loadConfig() -> Config {
    if let data = try? Data(contentsOf: configURL), let c = try? JSONDecoder().decode(Config.self, from: data) {
        return c
    }
    let letters = Array("abcdefghijklmnopqrstuvwxyz0123456789")
    let token = String((0..<20).map { _ in letters.randomElement()! })
    var host = ProcessInfo.processInfo.hostName
    if !host.hasSuffix(".local") { host += ".local" }
    let c = Config(token: token, port: 47800, host: host)
    try? FileManager.default.createDirectory(at: supportDir, withIntermediateDirectories: true)
    try? JSONEncoder().encode(c).write(to: configURL)
    return c
}

let config = loadConfig()
let baseURL = "http://\(config.host):\(config.port)/\(config.token)"

// MARK: - Event log

let logURL = supportDir.appendingPathComponent("app.log")
let logFormatter: DateFormatter = {
    let f = DateFormatter()
    f.dateFormat = "yyyy-MM-dd HH:mm:ss.SSS"
    return f
}()

/// Appends a line to app.log, so timing problems can be read back afterwards.
func logEvent(_ text: String) {
    let line = "\(logFormatter.string(from: Date())) \(text)\n"
    if let size = (try? FileManager.default.attributesOfItem(atPath: logURL.path))?[.size] as? Int, size > 1_000_000 {
        try? FileManager.default.removeItem(at: logURL)
    }
    if let h = try? FileHandle(forWritingTo: logURL) {
        h.seekToEndOfFile()
        h.write(line.data(using: .utf8)!)
        try? h.close()
    } else {
        try? line.data(using: .utf8)!.write(to: logURL)
    }
}

// MARK: - Spotify

// Spotify fades out before pausing and fades back in after resuming. The
// volume is put back right after the pause, so it is never left turned down.
let pauseScript = """
if application "Spotify" is running then
    tell application "Spotify"
        if player state is playing then
            set v to sound volume
            repeat with i from 1 to 14
                set sound volume to (v * (14 - i)) div 14
                delay 0.035
            end repeat
            pause
            repeat 20 times
                if player state is not playing then exit repeat
                delay 0.05
            end repeat
            delay 0.25
            set sound volume to v
            if sound volume < v then set sound volume to v + 1
            return "paused"
        end if
    end tell
end if
return "nothing"
"""

let resumeScript = """
if application "Spotify" is running then
    tell application "Spotify"
        if player state is paused then
            set v to sound volume
            set sound volume to 0
            play
            repeat with i from 1 to 16
                set sound volume to (v * i) div 16
                delay 0.04
            end repeat
            set sound volume to v
            if sound volume < v then set sound volume to v + 1
            return "resumed"
        end if
    end tell
end if
return "nothing"
"""

var lastScriptError = ""

func runAppleScript(_ source: String) -> String {
    var error: NSDictionary?
    let result = NSAppleScript(source: source)?.executeAndReturnError(&error)
    if let error = error {
        NSLog("MicPause AppleScript error: \(error)")
        lastScriptError = (error[NSAppleScript.errorMessage] as? String) ?? "unknown error"
        return "error"
    }
    return result?.stringValue ?? "nothing"
}


// MARK: - Browser audio (YouTube and anything else playing in a browser)
//
// Browsers are paused with the Mac's own pause command, the one the keyboard's
// play/pause key sends, with the Mac's output volume faded around it.

let browserPrefixes = [
    "company.thebrowser.", "com.google.Chrome", "com.apple.Safari", "com.apple.WebKit",
    "org.mozilla.firefox", "com.brave.Browser", "com.microsoft.edgemac",
]

func audioAddress(_ selector: AudioObjectPropertySelector,
                  _ scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal) -> AudioObjectPropertyAddress {
    AudioObjectPropertyAddress(mSelector: selector, mScope: scope, mElement: kAudioObjectPropertyElementMain)
}

func audioUInt32(_ id: AudioObjectID, _ selector: AudioObjectPropertySelector) -> UInt32 {
    var a = audioAddress(selector)
    var v: UInt32 = 0
    var size = UInt32(MemoryLayout<UInt32>.size)
    AudioObjectGetPropertyData(id, &a, 0, nil, &size, &v)
    return v
}

let browserPathWords = ["WebKit.GPU", "Safari", "Chrome", "Dia.app", "Arc.app", "Firefox", "Brave", "Edge"]

func isBrowser(pid: pid_t) -> Bool {
    if let bundle = NSRunningApplication(processIdentifier: pid)?.bundleIdentifier,
       browserPrefixes.contains(where: { bundle.lowercased().hasPrefix($0.lowercased()) }) { return true }
    var buf = [CChar](repeating: 0, count: 4096)
    guard proc_pidpath(pid, &buf, UInt32(buf.count)) > 0 else { return false }
    let path = String(cString: buf)
    return browserPathWords.contains(where: { path.contains($0) })
}

/// True while a browser is playing sound. Browsers hold a "playing audio"
/// power assertion exactly while media plays, and drop it the moment it pauses.
func browserIsPlaying() -> Bool {
    var out: Unmanaged<CFDictionary>?
    guard IOPMCopyAssertionsByProcess(&out) == kIOReturnSuccess,
          let all = out?.takeRetainedValue() as? [NSNumber: [[String: Any]]] else { return false }
    for (pid, assertions) in all {
        let playing = assertions.contains { a in
            let name = ((a["AssertName"] as? String) ?? "").lowercased()
            return name.contains("audio") || name.contains("media playback")
        }
        if playing && isBrowser(pid: pid.int32Value) { return true }
    }
    return false
}

let volumeSelector: AudioObjectPropertySelector = 0x766d_7663  // 'vmvc', the output device's main volume

func outputDevice() -> AudioObjectID {
    audioUInt32(AudioObjectID(kAudioObjectSystemObject), kAudioHardwarePropertyDefaultOutputDevice)
}

func systemVolume() -> Float32? {
    var a = audioAddress(volumeSelector, kAudioDevicePropertyScopeOutput)
    let dev = outputDevice()
    guard dev != 0, AudioObjectHasProperty(dev, &a) else { return nil }
    var v: Float32 = 0
    var size = UInt32(MemoryLayout<Float32>.size)
    guard AudioObjectGetPropertyData(dev, &a, 0, nil, &size, &v) == noErr else { return nil }
    return v
}

func setSystemVolume(_ v: Float32) {
    var a = audioAddress(volumeSelector, kAudioDevicePropertyScopeOutput)
    var value = max(0, min(1, v))
    AudioObjectSetPropertyData(outputDevice(), &a, 0, nil, UInt32(MemoryLayout<Float32>.size), &value)
}

/// 0 = play, 1 = pause; goes to whichever app macOS treats as "now playing".
func sendMediaCommand(_ command: UInt32) {
    typealias Send = @convention(c) (UInt32, CFDictionary?) -> Bool
    guard let handle = dlopen("/System/Library/PrivateFrameworks/MediaRemote.framework/MediaRemote", RTLD_NOW),
          let symbol = dlsym(handle, "MRMediaRemoteSendCommand") else { return }
    _ = unsafeBitCast(symbol, to: Send.self)(command, nil)
}

/// Fades the Mac out, pauses, and puts the volume back.
func pauseBrowserAudio() {
    let volume = systemVolume()
    if let v = volume {
        for i in 1...14 {
            setSystemVolume(v * Float32(14 - i) / 14)
            usleep(35_000)
        }
    }
    sendMediaCommand(1)
    usleep(900_000)
    if let v = volume { setSystemVolume(v) }
}

func resumeBrowserAudio() {
    let volume = systemVolume()
    if volume != nil { setSystemVolume(0) }
    sendMediaCommand(0)
    if let v = volume {
        usleep(150_000)
        for i in 1...16 {
            setSystemVolume(v * Float32(i) / 16)
            usleep(40_000)
        }
        setSystemVolume(v)
    }
}

// MARK: - This Mac's own microphone

let micWords = ["anthropic", "claude"]

/// Apps that people take calls in: Slack, Zoom, Teams, FaceTime, Webex and the browsers
/// (Google Meet). Discord is left out on purpose.
let callWords = ["slack", "tinyspeck", "zoom.us", "us.zoom", "microsoft.teams", "teams.app", "facetime",
                 "webex", "safari", "webkit.gpu", "chrome", "thebrowser", "dia.app", "arc.app",
                 "firefox", "brave", "edgemac", "microsoft edge", "opera", "vivaldi"]
let neverCallWords = ["discord"]

func isClaudeApp(_ name: String) -> Bool { micWords.contains(where: { name.contains($0) }) }
func isCallApp(_ name: String) -> Bool {
    !isClaudeApp(name) && !neverCallWords.contains(where: { name.contains($0) })
        && callWords.contains(where: { name.contains($0) })
}

/// Lowercased "bundle id + path" of every app on this Mac with the microphone open (macOS 14.2+).
func micUsersHere() -> [String] {
    guard #available(macOS 14.2, *) else { return [] }
    let system = AudioObjectID(kAudioObjectSystemObject)
    var a = audioAddress(kAudioHardwarePropertyProcessObjectList)
    var size: UInt32 = 0
    guard AudioObjectGetPropertyDataSize(system, &a, 0, nil, &size) == noErr, size > 0 else { return [] }
    var ids = [AudioObjectID](repeating: 0, count: Int(size) / MemoryLayout<AudioObjectID>.size)
    guard AudioObjectGetPropertyData(system, &a, 0, nil, &size, &ids) == noErr else { return [] }
    var names: [String] = []
    for id in ids where audioUInt32(id, kAudioProcessPropertyIsRunningInput) != 0 {
        var name = ""
        var b = audioAddress(kAudioProcessPropertyBundleID)
        var value: Unmanaged<CFString>?
        var s = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        if AudioObjectGetPropertyData(id, &b, 0, nil, &s, &value) == noErr, let v = value {
            name = v.takeRetainedValue() as String
        }
        var buf = [CChar](repeating: 0, count: 4096)
        if proc_pidpath(pid_t(bitPattern: audioUInt32(id, kAudioProcessPropertyPID)), &buf, UInt32(buf.count)) > 0 {
            name += " " + String(cString: buf)
        }
        names.append(name.lowercased())
    }
    return names
}

// MARK: - Installer handed to the other laptop

let installer = #"""
#!/bin/bash
# MicPause watcher installer — run this on the laptop you talk to Claude on.
set -euo pipefail
BASE="__BASE__"
DIR="$HOME/Library/Application Support/MicPause"
PLIST="$HOME/Library/LaunchAgents/com.micpause.watcher.plist"
LABEL="com.micpause.watcher"

mkdir -p "$DIR" "$HOME/Library/LaunchAgents"
launchctl bootout "gui/$UID/$LABEL" 2>/dev/null || true
curl -fsSL "$BASE/micwatch" -o "$DIR/micwatch"
chmod +x "$DIR/micwatch"

cat > "$PLIST" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>Label</key><string>$LABEL</string>
    <key>ProgramArguments</key>
    <array>
        <string>$DIR/micwatch</string>
        <string>--url</string><string>$BASE</string>
        <string>--match</string><string>${MICPAUSE_MATCH:-anthropic,claude}</string>
    </array>
    <key>RunAtLoad</key><true/>
    <key>KeepAlive</key><true/>
    <key>StandardOutPath</key><string>$DIR/watcher.log</string>
    <key>StandardErrorPath</key><string>$DIR/watcher.log</string>
</dict>
</plist>
EOF

cat > "$DIR/uninstall.sh" <<EOF
#!/bin/bash
launchctl bootout "gui/\$UID/$LABEL" 2>/dev/null || true
rm -f "$PLIST"
rm -rf "$DIR"
echo "MicPause watcher removed."
EOF
chmod +x "$DIR/uninstall.sh"

launchctl bootstrap "gui/$UID" "$PLIST"
sleep 1
if curl -fsS -m 3 "$BASE/ping" >/dev/null; then
    echo "MicPause watcher installed and the music laptop is reachable."
else
    echo "MicPause watcher installed, but the music laptop did not answer."
fi
echo "Log: $DIR/watcher.log"
"""#

// MARK: - App

final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate {
    let statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
    let toggleItem = NSMenuItem(title: "Pause music while I talk to Claude", action: #selector(toggle), keyEquivalent: "")
    let infoItem = NSMenuItem(title: "Waiting for a microphone", action: nil, keyEquivalent: "")
    var listener: NWListener?
    let remoteItem = NSMenuItem(title: "Second laptop: not heard from", action: nil, keyEquivalent: "")
    var lastContact: Date?
    var lastContactFrom = ""

    var enabled: Bool {
        get { UserDefaults.standard.object(forKey: "enabled") as? Bool ?? true }
        set { UserDefaults.standard.set(newValue, forKey: "enabled") }
    }
    var pausedThings: [String] = []
    var pausedByUs: Bool { !pausedThings.isEmpty }
    var problem: String?
    var remoteMicOn = false   // the other laptop says Claude has its microphone
    var localMicOn = false    // Claude has this Mac's microphone
    var localTimer: Timer?
    var engaged = false               // a pause is in effect for the current stretch of talking
    var pendingResume: DispatchWorkItem?
    // Video: Spotify steps aside while a browser plays sound, and comes back when it stops.
    let videoItem = NSMenuItem(title: "Pause Spotify while a video plays", action: #selector(toggleVideo), keyEquivalent: "")
    let callsItem = NSMenuItem(title: "Pause Spotify when a call starts", action: #selector(toggleCalls), keyEquivalent: "")
    var watchCalls: Bool {
        get { UserDefaults.standard.object(forKey: "watchCalls") as? Bool ?? true }
        set { UserDefaults.standard.set(newValue, forKey: "watchCalls") }
    }
    var localCallSince: Date?
    var localCallOn = false
    var watchVideo: Bool {
        get { UserDefaults.standard.object(forKey: "watchVideo") as? Bool ?? true }
        set { UserDefaults.standard.set(newValue, forKey: "watchVideo") }
    }
    var browserWasPlaying = false
    var pausedForVideo = false
    var videoTick = 0
    var videoStoppedAt: Date?
    var videoQuietUntil = Date.distantPast   // ignore the browser briefly after a microphone pause ends
    let localItem = NSMenuItem(title: "Also watch this Mac's microphone", action: #selector(toggleLocal), keyEquivalent: "")
    var watchLocal: Bool {
        get { UserDefaults.standard.object(forKey: "watchLocal") as? Bool ?? true }
        set { UserDefaults.standard.set(newValue, forKey: "watchLocal") }
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        let menu = NSMenu()
        toggleItem.target = self
        menu.addItem(toggleItem)
        localItem.target = self
        menu.addItem(localItem)
        videoItem.target = self
        menu.addItem(videoItem)
        callsItem.target = self
        menu.addItem(callsItem)
        menu.addItem(infoItem)
        menu.addItem(remoteItem)
        menu.delegate = self
        menu.addItem(.separator())
        let copy = NSMenuItem(title: "Copy setup command for the other laptop", action: #selector(copyInstall), keyEquivalent: "")
        copy.target = self
        menu.addItem(copy)
        menu.addItem(.separator())
        menu.addItem(NSMenuItem(title: "Quit MicPause", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q"))
        statusItem.menu = menu
        refresh()
        startListener()
        localTimer = Timer.scheduledTimer(withTimeInterval: 0.15, repeats: true) { [weak self] _ in
            self?.checkLocalMic()
            self?.checkVideo()
        }
    }

    func menuWillOpen(_ menu: NSMenu) {
        guard let t = lastContact else {
            remoteItem.title = "Second laptop: not heard from"
            return
        }
        if Date().timeIntervalSince(t) < 20 {
            remoteItem.title = "Second laptop: connected"
        } else {
            let f = DateFormatter()
            f.dateFormat = "HH:mm"
            remoteItem.title = "Second laptop: last heard from at \(f.string(from: t))"
        }
    }

    /// Pauses Spotify when a browser starts playing sound and resumes it when the browser
    /// goes quiet. Stays out of the way while a microphone pause is in effect, because
    /// that pause may itself be what silenced the browser.
    func checkVideo() {
        videoTick += 1
        guard videoTick % 2 == 0 else { return }
        guard enabled, watchVideo else {
            browserWasPlaying = false
            return
        }
        if engaged || pendingResume != nil {
            videoQuietUntil = Date().addingTimeInterval(2.5)
            return
        }
        guard Date() > videoQuietUntil else { return }
        let playing = browserIsPlaying()
        if playing {
            videoStoppedAt = nil
            guard !browserWasPlaying else { return }
            browserWasPlaying = true
            if !pausedForVideo, runAppleScript(pauseScript) == "paused" {
                pausedForVideo = true
                setInfo("Paused Spotify for a video")
                logEvent("video started -> paused Spotify")
                refresh()
            }
            return
        }
        if browserWasPlaying {
            browserWasPlaying = false
            videoStoppedAt = Date()
        }
        // The music stays paused after the video ends; the user starts it again themselves.
        if pausedForVideo, videoStoppedAt != nil {
            pausedForVideo = false
            videoStoppedAt = nil
            logEvent("video stopped -> left Spotify paused")
        }
    }

    @objc func toggleVideo() {
        watchVideo.toggle()
        if !watchVideo { pausedForVideo = false }
        refresh()
    }

    func checkLocalMic() {
        let users = (watchLocal || watchCalls) ? micUsersHere() : []
        checkLocalCall(users.first(where: isCallApp))
        let on = watchLocal && users.contains(where: isClaudeApp)
        guard on != localMicOn else { return }
        localMicOn = on
        logEvent("this Mac's microphone \(on ? "on" : "off")")
        _ = micStateChanged()
    }

    /// A call counts once a call app has held the microphone for a second, so a quick
    /// permission check or a sound test does not stop the music.
    func checkLocalCall(_ app: String?) {
        guard let app = app, watchCalls else {
            localCallSince = nil
            localCallOn = false
            return
        }
        if localCallSince == nil { localCallSince = Date() }
        guard !localCallOn, Date().timeIntervalSince(localCallSince!) >= 1 else { return }
        localCallOn = true
        _ = callStarted("this Mac (\(app.split(separator: " ").first ?? ""))")
    }

    /// Fades Spotify out for a call and leaves it paused; the user starts it again themselves.
    func callStarted(_ source: String) -> String {
        guard enabled, watchCalls else { return "off" }
        // If a Claude prompt had already paused Spotify, do not bring it back mid-call.
        if pausedThings.contains("Spotify") {
            pausedThings.removeAll { $0 == "Spotify" }
            logEvent("call started on \(source) -> keeping Spotify paused")
            refresh()
            return "kept paused"
        }
        let result = runAppleScript(pauseScript)
        if result == "paused" {
            pausedForVideo = false
            setInfo("Paused Spotify for a call")
            refresh()
        }
        logEvent("call started on \(source) -> \(result)")
        return result
    }

    @objc func toggleCalls() {
        watchCalls.toggle()
        refresh()
    }

    /// Pausing is immediate. Resuming waits until the microphone has stayed off for a
    /// moment, because apps often open it, drop it and reopen it within a split second.
    func micStateChanged() -> String {
        if localMicOn || remoteMicOn {
            pendingResume?.cancel()
            pendingResume = nil
            if engaged { return "already paused" }
            engaged = true
            let result = micOn()
            logEvent("pause -> \(result)")
            return result
        }
        guard engaged, pendingResume == nil else { return "nothing" }
        let work = DispatchWorkItem { [weak self] in
            guard let self = self else { return }
            self.pendingResume = nil
            self.engaged = false
            logEvent("resume -> \(self.micOff())")
        }
        pendingResume = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.6, execute: work)
        return "resuming"
    }

    @objc func toggleLocal() {
        watchLocal.toggle()
        refresh()
    }

    func remoteMic(_ on: Bool) -> String {
        remoteMicOn = on
        logEvent("second laptop's microphone \(on ? "on" : "off")")
        return micStateChanged()
    }

    func refresh() {
        toggleItem.state = enabled ? .on : .off
        localItem.state = watchLocal ? .on : .off
        videoItem.state = watchVideo ? .on : .off
        callsItem.state = watchCalls ? .on : .off
        let symbol = !enabled ? "speaker.slash" : (pausedByUs ? "pause.circle.fill" : "music.mic")
        let image = NSImage(systemSymbolName: symbol, accessibilityDescription: "MicPause")
        image?.isTemplate = true
        statusItem.button?.image = image
        statusItem.button?.appearsDisabled = !enabled
    }

    func setInfo(_ text: String) {
        let f = DateFormatter()
        f.dateFormat = "HH:mm:ss"
        infoItem.title = "\(text) at \(f.string(from: Date()))"
    }

    @objc func toggle() {
        enabled.toggle()
        if !enabled && pausedByUs { resumeEverything() }
        refresh()
    }

    @objc func copyInstall() {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString("curl -fsSL \(baseURL)/install | bash", forType: .string)
    }

    // MARK: mic events

    func pauseEverything() -> [String] {
        let spotify = runAppleScript(pauseScript)
        if spotify == "paused" { return ["Spotify"] }
        if spotify == "error" { problem = "Spotify: \(lastScriptError)" }
        if browserIsPlaying() {
            pauseBrowserAudio()
            // The browser's "playing" signal takes a few seconds to clear, so check afterwards.
            // If it is still playing, forget it, so that mic-off does not send a stray "play".
            DispatchQueue.main.asyncAfter(deadline: .now() + 5) { [weak self] in
                guard let self = self, self.pausedThings.contains("browser"), browserIsPlaying() else { return }
                self.pausedThings.removeAll { $0 == "browser" }
                self.infoItem.title = "The browser did not pause"
                self.refresh()
            }
            return ["browser"]
        }
        return []
    }

    func resumeEverything() {
        if pausedThings.contains("Spotify") { _ = runAppleScript(resumeScript) }
        if pausedThings.contains("browser") { resumeBrowserAudio() }
        pausedThings = []
    }

    func micOn() -> String {
        guard enabled else { return "off" }
        problem = nil
        // A repeated "on" must not forget what an earlier one paused.
        pausedThings = Array(Set(pausedThings + pauseEverything())).sorted()
        if let p = problem {
            infoItem.title = p
        } else {
            setInfo(pausedByUs ? "Paused \(pausedThings.joined(separator: " and "))" : "Mic on, nothing playing")
        }
        refresh()
        return pausedByUs ? "paused \(pausedThings.joined(separator: "+"))" : (problem.map { "nothing (\($0))" } ?? "nothing")
    }

    func micOff() -> String {
        guard enabled, pausedByUs else { return "nothing" }
        let what = pausedThings.joined(separator: " and ")
        resumeEverything()
        setInfo("Resumed \(what)")
        refresh()
        return "resumed"
    }

    // MARK: tiny HTTP server

    func startListener() {
        do {
            let l = try NWListener(using: .tcp, on: NWEndpoint.Port(rawValue: config.port)!)
            l.newConnectionHandler = { [weak self] conn in self?.handle(conn) }
            l.stateUpdateHandler = { [weak self] state in
                if case .failed(let err) = state {
                    NSLog("MicPause listener failed: \(err)")
                    self?.infoItem.title = "Could not listen on port \(config.port)"
                }
            }
            l.start(queue: .main)
            listener = l
        } catch {
            NSLog("MicPause could not start listener: \(error)")
            infoItem.title = "Could not listen on port \(config.port)"
        }
    }

    func handle(_ conn: NWConnection) {
        conn.start(queue: .main)
        serve(conn)
    }

    /// Answers requests on a connection for as long as the other side keeps it open,
    /// so the watcher does not have to reconnect for every signal.
    func serve(_ conn: NWConnection) {
        conn.receive(minimumIncompleteLength: 1, maximumLength: 8192) { [weak self] data, _, isComplete, error in
            guard let self = self, error == nil, let data = data, !data.isEmpty,
                  let text = String(data: data, encoding: .utf8),
                  let line = text.components(separatedBy: "\r\n").first else {
                conn.cancel()
                return
            }
            let fields = line.split(separator: " ")
            let path = fields.count >= 2 ? String(fields[1]).components(separatedBy: "?")[0] : ""
            if !path.hasSuffix("/status") {
                self.lastContact = Date()
                if case .hostPort(let host, _) = conn.endpoint { self.lastContactFrom = "\(host)" }
            }
            let (status, type, body) = self.route(path)
            var out = "HTTP/1.1 \(status)\r\nContent-Type: \(type)\r\nContent-Length: \(body.count)\r\nConnection: keep-alive\r\n\r\n".data(using: .utf8)!
            out.append(body)
            conn.send(content: out, completion: .contentProcessed { err in
                if err != nil || isComplete { conn.cancel() } else { self.serve(conn) }
            })
        }
    }

    func route(_ path: String) -> (String, String, Data) {
        let parts = path.split(separator: "/").map(String.init)
        let notFound = ("404 Not Found", "text/plain", "not found\n".data(using: .utf8)!)
        guard parts.count == 2, parts[0] == config.token else { return notFound }
        func text(_ s: String) -> (String, String, Data) { ("200 OK", "text/plain; charset=utf-8", (s + "\n").data(using: .utf8)!) }
        switch parts[1] {
        case "on": return text(remoteMic(true))
        case "off": return text(remoteMic(false))
        case "call-on": return text(callStarted("the second laptop"))
        case "call-off":
            logEvent("call ended on the second laptop")
            return text("ok")
        case "ping": return text("ok")
        case "status":
            guard let t = lastContact else { return text("no contact yet") }
            return text("last contact \(Int(Date().timeIntervalSince(t))) s ago from \(lastContactFrom)")
        case "install": return text(installer.replacingOccurrences(of: "__BASE__", with: baseURL))
        case "micwatch":
            guard let url = Bundle.main.url(forResource: "micwatch", withExtension: nil),
                  let data = try? Data(contentsOf: url) else { return notFound }
            return ("200 OK", "application/octet-stream", data)
        default: return notFound
        }
    }
}

let app = NSApplication.shared
let delegate = AppDelegate()
app.delegate = delegate
app.setActivationPolicy(.accessory)
app.run()
