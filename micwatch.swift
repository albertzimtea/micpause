// MicPause watcher — runs on the laptop you talk to Claude on.
//
// Watches which apps are using the microphone. When a matching app starts
// using it, tells the music laptop to pause; when it stops, to resume.
//
//   micwatch --url http://Music-Mac.local:47800/<token> [--match anthropic,claude]
//   micwatch --list        show every app CoreAudio knows about and mic use
//
// --match is a comma-separated list of words looked for in the app's bundle
// id or path. Use "any" to react to every app that uses the microphone.

import CoreAudio
import Darwin
import Foundation

setvbuf(stdout, nil, _IOLBF, 0)

let args = CommandLine.arguments
func arg(_ name: String) -> String? {
    guard let i = args.firstIndex(of: name), i + 1 < args.count else { return nil }
    return args[i + 1]
}

let baseURL = arg("--url")
let words = (arg("--match") ?? "anthropic,claude")
    .lowercased().split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }
let matchAny = words.contains("any")
let listMode = args.contains("--list")

func log(_ s: String) {
    let f = DateFormatter()
    f.dateFormat = "yyyy-MM-dd HH:mm:ss"
    print("\(f.string(from: Date())) \(s)")
}

func address(_ selector: AudioObjectPropertySelector,
             _ scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal) -> AudioObjectPropertyAddress {
    AudioObjectPropertyAddress(mSelector: selector, mScope: scope, mElement: kAudioObjectPropertyElementMain)
}

func readUInt32(_ id: AudioObjectID, _ selector: AudioObjectPropertySelector) -> UInt32? {
    var addr = address(selector)
    var value: UInt32 = 0
    var size = UInt32(MemoryLayout<UInt32>.size)
    guard AudioObjectGetPropertyData(id, &addr, 0, nil, &size, &value) == noErr else { return nil }
    return value
}

func readString(_ id: AudioObjectID, _ selector: AudioObjectPropertySelector) -> String? {
    var addr = address(selector)
    var value: Unmanaged<CFString>?
    var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
    guard AudioObjectGetPropertyData(id, &addr, 0, nil, &size, &value) == noErr, let v = value else { return nil }
    return v.takeRetainedValue() as String
}

func readIDs(_ id: AudioObjectID, _ selector: AudioObjectPropertySelector) -> [AudioObjectID] {
    var addr = address(selector)
    var size: UInt32 = 0
    guard AudioObjectGetPropertyDataSize(id, &addr, 0, nil, &size) == noErr, size > 0 else { return [] }
    var ids = [AudioObjectID](repeating: 0, count: Int(size) / MemoryLayout<AudioObjectID>.size)
    guard AudioObjectGetPropertyData(id, &addr, 0, nil, &size, &ids) == noErr else { return [] }
    return Array(ids.prefix(Int(size) / MemoryLayout<AudioObjectID>.size))
}

func path(ofPID pid: pid_t) -> String {
    var buf = [CChar](repeating: 0, count: 4096)
    let n = proc_pidpath(pid, &buf, UInt32(buf.count))
    return n > 0 ? String(cString: buf) : ""
}

struct MicUser { let name: String; let usingMic: Bool }

/// Every process CoreAudio knows about, and whether it is recording (macOS 14.2+).
func processes() -> [MicUser]? {
    guard #available(macOS 14.2, *) else { return nil }
    let ids = readIDs(AudioObjectID(kAudioObjectSystemObject), kAudioHardwarePropertyProcessObjectList)
    return ids.map { id in
        let bundle = readString(id, kAudioProcessPropertyBundleID) ?? ""
        let pid = pid_t(bitPattern: readUInt32(id, kAudioProcessPropertyPID) ?? 0)
        let name = bundle.isEmpty ? path(ofPID: pid) : "\(bundle) (\(path(ofPID: pid)))"
        let on = (readUInt32(id, kAudioProcessPropertyIsRunningInput) ?? 0) != 0
        return MicUser(name: name, usingMic: on)
    }
}

/// Older macOS: only "is anything using the default microphone".
func defaultMicBusy() -> Bool {
    guard let dev = readUInt32(AudioObjectID(kAudioObjectSystemObject), kAudioHardwarePropertyDefaultInputDevice),
          dev != 0 else { return false }
    return (readUInt32(dev, kAudioDevicePropertyDeviceIsRunningSomewhere) ?? 0) != 0
}

func matches(_ name: String) -> Bool {
    if matchAny { return true }
    let lower = name.lowercased()
    return words.contains { !$0.isEmpty && lower.contains($0) }
}

// Apps that people take calls in (Slack, Zoom, Teams, FaceTime, Webex, the browsers for
// Google Meet). Discord is left out on purpose. A call only fades the music out; the
// music laptop does not start it again afterwards.
let callWords = ["slack", "tinyspeck", "zoom.us", "us.zoom", "microsoft.teams", "teams.app", "facetime",
                 "webex", "safari", "webkit.gpu", "chrome", "thebrowser", "dia.app", "arc.app",
                 "firefox", "brave", "edgemac", "microsoft edge", "opera", "vivaldi"]
func isCall(_ name: String) -> Bool {
    let lower = name.lowercased()
    if lower.contains("discord") || lower.contains("anthropic") || lower.contains("claude") { return false }
    if !matchAny && matches(name) { return false }
    return callWords.contains { lower.contains($0) }
}

// One session, so the connection to the music laptop stays open between
// signals and a pause is a single round trip instead of lookup + connect.
let session: URLSession = {
    let c = URLSessionConfiguration.ephemeral
    c.timeoutIntervalForRequest = 2
    c.httpMaximumConnectionsPerHost = 1
    c.requestCachePolicy = .reloadIgnoringLocalCacheData
    return URLSession(configuration: c)
}()

func send(_ action: String) {
    guard let base = baseURL, let url = URL(string: "\(base)/\(action)") else { return }
    for attempt in 1...3 {
        let done = DispatchSemaphore(value: 0)
        var ok = false
        var answer = ""
        let start = Date()
        session.dataTask(with: url) { data, resp, _ in
            ok = (resp as? HTTPURLResponse)?.statusCode == 200
            answer = String(data: data ?? Data(), encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            done.signal()
        }.resume()
        done.wait()
        if ok {
            log("  sent \(action) -> \(answer) (\(Int(Date().timeIntervalSince(start) * 1000)) ms)")
            return
        }
        log("  could not reach the music laptop (try \(attempt))")
        usleep(150_000)
    }
}

/// Keeps the connection, name lookup and Wi-Fi path warm. Never blocks the watch loop.
func keepWarm() {
    guard let base = baseURL, let url = URL(string: "\(base)/ping") else { return }
    session.dataTask(with: url) { _, _, _ in }.resume()
}

if listMode {
    if let procs = processes() {
        for p in procs.sorted(by: { $0.name < $1.name }) {
            print("\(p.usingMic ? "MIC " : "    ") \(matches(p.name) ? "match " : "      ") \(p.name)")
        }
    } else {
        print("Per-app detection needs macOS 14.2+. Microphone busy: \(defaultMicBusy())")
    }
    exit(0)
}

guard baseURL != nil else {
    FileHandle.standardError.write("usage: micwatch --url http://host:port/token [--match words]\n".data(using: .utf8)!)
    exit(2)
}

let perApp = processes() != nil
log("watching the microphone (\(perApp ? "apps matching: \(words.joined(separator: ", "))" : "any app — older macOS"))")

/// Names of the apps recording right now. Cheap enough to call many times a second:
/// names are only looked up for apps that actually have the microphone open.
func appsUsingMic() -> Set<String>? {
    guard #available(macOS 14.2, *) else { return nil }
    var names = Set<String>()
    for id in readIDs(AudioObjectID(kAudioObjectSystemObject), kAudioHardwarePropertyProcessObjectList)
    where (readUInt32(id, kAudioProcessPropertyIsRunningInput) ?? 0) != 0 {
        let bundle = readString(id, kAudioProcessPropertyBundleID) ?? ""
        let pid = pid_t(bitPattern: readUInt32(id, kAudioProcessPropertyPID) ?? 0)
        names.insert(bundle.isEmpty ? path(ofPID: pid) : "\(bundle) (\(path(ofPID: pid)))")
    }
    return names
}

var wasOn = false
var callSince: Date?
var callSent = false
var lastSeen = Set<String>()
var lastWarm = Date.distantPast
keepWarm()
while true {
    var on = false
    if let using = appsUsingMic() {
        for name in using.subtracting(lastSeen) {
            log("mic started: \(name)\(matches(name) ? "" : (isCall(name) ? "  [call app]" : "  [ignored, does not match]"))")
        }
        for name in lastSeen.subtracting(using) {
            log("mic stopped: \(name)")
        }
        lastSeen = using
        on = using.contains(where: matches)
        // A call counts once a call app has held the microphone for a second.
        if using.contains(where: isCall) {
            if callSince == nil { callSince = Date() }
            if !callSent, Date().timeIntervalSince(callSince!) >= 1 {
                callSent = true
                send("call-on")
            }
        } else {
            if callSent { send("call-off") }
            callSince = nil
            callSent = false
        }
    } else {
        on = defaultMicBusy()
    }
    if on != wasOn {
        wasOn = on
        send(on ? "on" : "off")
        lastWarm = Date()
    } else if Date().timeIntervalSince(lastWarm) > 8 {
        lastWarm = Date()
        keepWarm()
    }
    usleep(40_000)
}
