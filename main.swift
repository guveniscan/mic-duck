// mic-duck: lowers system output volume while any app is using the microphone,
// and restores it shortly after the mic is released. Lives in the menu bar.

import AppKit
import AudioToolbox
import CoreAudio
import Foundation

let label = "com.github.guveniscan.mic-duck"
let defaults = UserDefaults(suiteName: label)!

let usage = """
usage: mic-duck [--level PERCENT] [--delay SECONDS] [--set]

  --level PERCENT   volume while the mic is on, 0-100 (default 0.5; 0 mutes)
  --delay SECONDS   wait after the mic turns off before restoring (default 1.0)
  --set             save the given settings and exit instead of running

Settings are remembered, and can also be changed from the menu bar icon.
"""

// MARK: - Settings

enum Settings {
    // Percent, 0-100.
    static var level: Double {
        get { defaults.object(forKey: "level") as? Double ?? 0.5 }
        set { defaults.set(newValue, forKey: "level") }
    }
    static var delay: TimeInterval {
        get { defaults.object(forKey: "delay") as? Double ?? 1.0 }
        set { defaults.set(newValue, forKey: "delay") }
    }
    // Bundle IDs of apps whose mic use doesn't count. By default, the input level meter in
    // System Settings > Sound, which keeps the mic open for as long as the pane is showing.
    static var ignoredApps: Set<String> {
        get { Set(defaults.stringArray(forKey: "ignoredApps") ?? ["com.apple.Sound-Settings.extension"]) }
        set { defaults.set(newValue.sorted(), forKey: "ignoredApps") }
    }
}

func fail(_ msg: String) -> Never {
    FileHandle.standardError.write("mic-duck: \(msg)\n\n\(usage)\n".data(using: .utf8)!)
    exit(2)
}

// Applies command-line settings; returns true if --set was given.
func applyArgs() -> Bool {
    var setOnly = false
    var args = CommandLine.arguments.dropFirst()
    while let arg = args.popFirst() {
        switch arg {
        case "--level":
            guard let v = args.popFirst().flatMap(Double.init), (0...100).contains(v) else { fail("--level needs a number from 0 to 100") }
            Settings.level = v
        case "--delay":
            guard let v = args.popFirst().flatMap(Double.init), v >= 0 else { fail("--delay needs a number of seconds >= 0") }
            Settings.delay = v
        case "--set":
            setOnly = true
        case "-h", "--help":
            print(usage); exit(0)
        default:
            fail("unknown argument: \(arg)")
        }
    }
    return setOnly
}

func log(_ msg: String) {
    let ts = ISO8601DateFormatter().string(from: Date())
    print("[\(ts)] \(msg)")
    fflush(stdout)
}

func pct(_ v: Float32) -> String { String(format: "%g%%", (Double(v) * 10000).rounded() / 100) }

// MARK: - Core Audio

func address(_ selector: AudioObjectPropertySelector,
             _ scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal) -> AudioObjectPropertyAddress {
    AudioObjectPropertyAddress(mSelector: selector, mScope: scope, mElement: kAudioObjectPropertyElementMain)
}

func defaultDevice(_ selector: AudioObjectPropertySelector) -> AudioDeviceID? {
    var addr = address(selector)
    var id = AudioDeviceID(kAudioObjectUnknown)
    var size = UInt32(MemoryLayout<AudioDeviceID>.size)
    let err = AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &addr, 0, nil, &size, &id)
    return err == noErr && id != kAudioObjectUnknown ? id : nil
}

func isRunningSomewhere(_ device: AudioDeviceID) -> Bool {
    var addr = address(kAudioDevicePropertyDeviceIsRunningSomewhere)
    var running: UInt32 = 0
    var size = UInt32(MemoryLayout<UInt32>.size)
    return AudioObjectGetPropertyData(device, &addr, 0, nil, &size, &running) == noErr && running != 0
}

func getVolume(_ device: AudioDeviceID) -> Float32? {
    var addr = address(kAudioHardwareServiceDeviceProperty_VirtualMainVolume, kAudioDevicePropertyScopeOutput)
    var vol: Float32 = 0
    var size = UInt32(MemoryLayout<Float32>.size)
    return AudioObjectGetPropertyData(device, &addr, 0, nil, &size, &vol) == noErr ? vol : nil
}

@discardableResult
func setVolume(_ device: AudioDeviceID, _ vol: Float32) -> Bool {
    var addr = address(kAudioHardwareServiceDeviceProperty_VirtualMainVolume, kAudioDevicePropertyScopeOutput)
    var v = vol
    let err = AudioObjectSetPropertyData(device, &addr, 0, nil, UInt32(MemoryLayout<Float32>.size), &v)
    if err != noErr { log("failed to set volume on output device \(device) (err \(err))") }
    return err == noErr
}

func objectList(_ object: AudioObjectID, _ selector: AudioObjectPropertySelector) -> [AudioObjectID]? {
    var addr = address(selector)
    var size: UInt32 = 0
    guard AudioObjectGetPropertyDataSize(object, &addr, 0, nil, &size) == noErr else { return nil }
    var ids = [AudioObjectID](repeating: 0, count: Int(size) / MemoryLayout<AudioObjectID>.size)
    guard AudioObjectGetPropertyData(object, &addr, 0, nil, &size, &ids) == noErr else { return nil }
    return Array(ids.prefix(Int(size) / MemoryLayout<AudioObjectID>.size))
}

func uint32Property(_ object: AudioObjectID, _ selector: AudioObjectPropertySelector) -> UInt32? {
    var addr = address(selector)
    var value: UInt32 = 0
    var size = UInt32(MemoryLayout<UInt32>.size)
    return AudioObjectGetPropertyData(object, &addr, 0, nil, &size, &value) == noErr ? value : nil
}

func stringProperty(_ object: AudioObjectID, _ selector: AudioObjectPropertySelector) -> String? {
    var addr = address(selector)
    var value: Unmanaged<CFString>?
    var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
    guard AudioObjectGetPropertyData(object, &addr, 0, nil, &size, &value) == noErr, let v = value else { return nil }
    return v.takeRetainedValue() as String
}

// An app that currently has a microphone open.
struct MicHolder {
    let pid: pid_t
    let bundleID: String?
    let name: String
    var ignored: Bool { bundleID.map(Settings.ignoredApps.contains) ?? false }
}

let friendlyNames = ["com.apple.Sound-Settings.extension": "System Settings (Sound)"]

// Apps with any input device open, from Core Audio's per-process objects (macOS 14.2+).
// Returns nil where that isn't available.
func micHolders() -> [MicHolder]? {
    guard let processes = objectList(AudioObjectID(kAudioObjectSystemObject), kAudioHardwarePropertyProcessObjectList) else { return nil }
    return processes.compactMap { p in
        guard uint32Property(p, kAudioProcessPropertyIsRunningInput) ?? 0 != 0,
              let pid = uint32Property(p, kAudioProcessPropertyPID).map({ pid_t(bitPattern: $0) }) else { return nil }
        let bundleID = stringProperty(p, kAudioProcessPropertyBundleID).flatMap { $0.isEmpty ? nil : $0 }
        let name = bundleID.flatMap { friendlyNames[$0] }
            ?? NSRunningApplication(processIdentifier: pid)?.localizedName
            ?? bundleID ?? "process \(pid)"
        return MicHolder(pid: pid, bundleID: bundleID, name: name)
    }
}

// MARK: - Ducking

// Everything runs on the main queue so the menu can read state directly.
final class Ducker {
    var inputDevice: AudioDeviceID?
    var inputListener: AudioObjectPropertyListenerBlock?
    var processListeners: [AudioObjectID: AudioObjectPropertyListenerBlock] = [:]
    // Apps with the mic open, including ignored ones; nil if this macOS can't tell.
    var holders: [MicHolder]?
    // Set while ducked: the output device we lowered, its original volume, and the level we set.
    var ducked: (device: AudioDeviceID, original: Float32, applied: Float32)?
    var pendingRestore: DispatchWorkItem?
    // Set while ducked once the user changes the volume themselves; it's then left as they set it.
    var userOverrode = false
    // Just after restoring: the volume to keep if the output switches mode right after.
    var restoring: (device: AudioDeviceID, volume: Float32, until: Date)?

    // The default output, watched for volume and format changes. A Bluetooth headset switches
    // between a music mode and a headset mode when its mic opens or closes; the switch changes the
    // device's sample rate or channels, and each mode keeps its own volume, so the volume jumps.
    var output: AudioDeviceID?
    var outputListeners: [(selector: AudioObjectPropertySelector, block: AudioObjectPropertyListenerBlock)] = []
    var lastReconfig = Date.distantPast
    let reconfigWindow: TimeInterval = 3  // volume changes this soon after a switch are the system's
    // The volume the user last chose on the output, so a mode switch's volume isn't taken as theirs.
    var userVolume: (device: AudioDeviceID, volume: Float32)?
    var inReconfig: Bool { Date().timeIntervalSince(lastReconfig) < reconfigWindow }

    var pausedUntil: Date?  // .distantFuture means paused until resumed
    var pauseTimer: Timer?
    var onChange: () -> Void = {}

    var isPaused: Bool { pausedUntil.map { $0 > Date() } ?? false }
    var level: Float32 { Float32(Settings.level / 100) }

    // The mic counts as on when an app that isn't ignored has it open. Where per-app
    // information isn't available, fall back to "the default input device is running".
    var micInUse: Bool {
        if let holders { return holders.contains { !$0.ignored } }
        return inputDevice.map(isRunningSomewhere) ?? false
    }

    func start() {
        let system = AudioObjectID(kAudioObjectSystemObject)
        var inputAddr = address(kAudioHardwarePropertyDefaultInputDevice)
        AudioObjectAddPropertyListenerBlock(system, &inputAddr, .main) { [weak self] _, _ in
            self?.attachToDefaultInput()
        }
        var outputAddr = address(kAudioHardwarePropertyDefaultOutputDevice)
        AudioObjectAddPropertyListenerBlock(system, &outputAddr, .main) { [weak self] _, _ in
            self?.outputChanged()
        }
        watchOutput()
        var processesAddr = address(kAudioHardwarePropertyProcessObjectList)
        AudioObjectAddPropertyListenerBlock(system, &processesAddr, .main) { [weak self] _, _ in
            self?.watchProcesses()
            self?.update()
        }
        watchProcesses()
        attachToDefaultInput()
    }

    func attachToDefaultInput() {
        if let old = inputDevice, let l = inputListener {
            var addr = address(kAudioDevicePropertyDeviceIsRunningSomewhere)
            AudioObjectRemovePropertyListenerBlock(old, &addr, .main, l)
        }
        inputDevice = defaultDevice(kAudioHardwarePropertyDefaultInputDevice)
        guard let dev = inputDevice else { log("no default input device"); update(); return }
        let l: AudioObjectPropertyListenerBlock = { [weak self] _, _ in self?.update() }
        inputListener = l
        var addr = address(kAudioDevicePropertyDeviceIsRunningSomewhere)
        AudioObjectAddPropertyListenerBlock(dev, &addr, .main, l)
        log("watching input device \(dev)")
        update()
    }

    // Listens to every audio process for it starting or stopping input, so a second app opening
    // the mic is noticed even when another app already has it open.
    func watchProcesses() {
        guard let processes = objectList(AudioObjectID(kAudioObjectSystemObject), kAudioHardwarePropertyProcessObjectList) else { return }
        let current = Set(processes)
        // A listener for kAudioProcessPropertyIsRunningInput alone is never called when an app stops
        // input without exiting, so listen to every property of the process and re-check on any change.
        var addr = AudioObjectPropertyAddress(mSelector: kAudioObjectPropertySelectorWildcard,
                                              mScope: kAudioObjectPropertyScopeWildcard,
                                              mElement: kAudioObjectPropertyElementWildcard)
        for (p, l) in processListeners where !current.contains(p) {
            AudioObjectRemovePropertyListenerBlock(p, &addr, .main, l)  // fails harmlessly if the process is gone
            processListeners[p] = nil
        }
        for p in current where processListeners[p] == nil {
            let l: AudioObjectPropertyListenerBlock = { [weak self] _, _ in self?.update() }
            if AudioObjectAddPropertyListenerBlock(p, &addr, .main, l) == noErr { processListeners[p] = l }
        }
    }

    func watchOutput() {
        let out = defaultDevice(kAudioHardwarePropertyDefaultOutputDevice)
        guard out != output else { return }
        var addr = AudioObjectPropertyAddress(mSelector: 0, mScope: kAudioObjectPropertyScopeWildcard,
                                              mElement: kAudioObjectPropertyElementWildcard)
        if let old = output {
            for l in outputListeners {
                addr.mSelector = l.selector
                AudioObjectRemovePropertyListenerBlock(old, &addr, .main, l.block)
            }
        }
        outputListeners = []
        output = out
        userVolume = nil
        guard let out else { return }
        userVolume = getVolume(out).map { (out, $0) }
        let watch: [(AudioObjectPropertySelector, () -> Void)] = [
            (kAudioHardwareServiceDeviceProperty_VirtualMainVolume, { [weak self] in self?.volumeChanged() }),
            (kAudioDevicePropertyNominalSampleRate, { [weak self] in self?.formatChanged() }),
            (kAudioDevicePropertyStreamConfiguration, { [weak self] in self?.formatChanged() }),
        ]
        for (selector, handler) in watch {
            addr.mSelector = selector
            let block: AudioObjectPropertyListenerBlock = { _, _ in handler() }
            if AudioObjectAddPropertyListenerBlock(out, &addr, .main, block) == noErr {
                outputListeners.append((selector, block))
            }
        }
    }

    func formatChanged() {
        lastReconfig = Date()
        if let out = output {
            var addr = address(kAudioDevicePropertyNominalSampleRate)
            var rate: Float64 = 0
            var size = UInt32(MemoryLayout<Float64>.size)
            AudioObjectGetPropertyData(out, &addr, 0, nil, &size, &rate)
            log("output format changed (\(Int(rate)) Hz), volume now \(getVolume(out).map(pct) ?? "?")")
        }
        // The new mode's volume lands just after the switch, sometimes a second or two later;
        // then set the one we want.
        for t in [0.3, 1.0, 2.0, 2.9] {
            DispatchQueue.main.asyncAfter(deadline: .now() + t) { [weak self] in self?.enforce() }
        }
    }

    // After a mode switch, sets the volume we want: lowered while ducked, or the restored
    // volume just after a restore. Leaves it alone once the user has changed it.
    func enforce() {
        guard let out = output, let now = getVolume(out) else { return }
        // The mic was released and the headset went back to music mode: restore now rather
        // than lowering the volume again until the restore delay runs out.
        if ducked != nil, pendingRestore != nil, !micInUse {
            restore()
            onChange()
            return
        }
        let want: Float32
        if let d = ducked, d.device == out, !userOverrode {
            want = d.applied
        } else if let r = restoring, r.device == out, r.until > Date() {
            want = r.volume
        } else {
            return
        }
        guard abs(now - want) > 0.001 else { return }
        if setVolume(out, want) { log("output switched mode: volume \(pct(now)) -> \(pct(want))") }
    }

    // Tells the user's own volume changes apart from ours and from mode switches.
    func volumeChanged() {
        guard let out = output, let now = getVolume(out) else { return }
        guard !inReconfig else { log("volume changed to \(pct(now)) by output mode switch"); return }
        if let d = ducked, d.device == out {
            if !userOverrode, abs(now - d.applied) > 0.01 {
                userOverrode = true
                log("volume changed manually to \(pct(now)) while lowered, leaving it")
            }
        } else {
            if let u = userVolume, abs(now - u.volume) > 0.01 { log("volume changed to \(pct(now))") }
            userVolume = (out, now)
            if let r = restoring, abs(now - r.volume) > 0.01 { restoring = nil }
        }
    }

    func update() {
        defer { onChange() }
        let before = Set((holders ?? []).map(\.pid))
        holders = micHolders()
        if let holders, Set(holders.map(\.pid)) != before {
            log("mic in use by: \(holders.isEmpty ? "nobody" : describe(holders))")
        }
        guard !isPaused else { return }
        if micInUse {
            pendingRestore?.cancel()
            pendingRestore = nil
            duck()
        } else if ducked != nil, pendingRestore == nil {
            let work = DispatchWorkItem { [weak self] in
                self?.pendingRestore = nil
                self?.restore()
                self?.onChange()
            }
            pendingRestore = work
            // A mode switch can briefly stop the mic; give it time to come back.
            let delay = Settings.delay + (inReconfig ? reconfigWindow : 0)
            DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
        }
    }

    func describe(_ hs: [MicHolder]) -> String {
        hs.map { $0.ignored ? "\($0.name) (ignored)" : $0.name }.joined(separator: ", ")
    }

    func duck() {
        guard ducked == nil,
              let out = defaultDevice(kAudioHardwarePropertyDefaultOutputDevice),
              let current = getVolume(out) else { return }
        // If the output already switched mode for the mic, `current` is that mode's volume,
        // not the one the user was listening at.
        let original = userVolume.flatMap { $0.device == out ? $0.volume : nil } ?? current
        let target = min(original, level)
        ducked = (out, original, target)
        userOverrode = false
        restoring = nil
        setVolume(out, target)
        log("mic on: volume \(pct(current)) -> \(pct(target)) on output device \(out)")
    }

    func restore() {
        pendingRestore?.cancel()
        pendingRestore = nil
        guard let d = ducked else { return }
        ducked = nil
        putBack(d, "mic off")
    }

    // Restores a device's volume, unless the user changed it while it was lowered.
    // (Volume jumps from an output mode switch don't count as the user changing it.)
    func putBack(_ d: (device: AudioDeviceID, original: Float32, applied: Float32), _ why: String) {
        if userOverrode {
            userOverrode = false
            log("\(why): volume was changed manually, leaving it")
            return
        }
        if d.device == output { userVolume = (d.device, d.original) }
        if setVolume(d.device, d.original) {
            log("\(why): volume restored to \(pct(d.original))")
            // A headset switching back to music mode right after would bring back that mode's volume.
            restoring = (d.device, d.original, Date().addingTimeInterval(5))
        }
    }

    // Sound moved to another output (headphones plugged in, speakers switched) while ducked:
    // give the old device its volume back and lower the new one.
    func outputChanged() {
        defer { onChange() }
        watchOutput()
        guard let d = ducked,
              let out = defaultDevice(kAudioHardwarePropertyDefaultOutputDevice), out != d.device else { return }
        pendingRestore?.cancel()
        pendingRestore = nil
        ducked = nil
        putBack(d, "output device changed to \(out)")
        if !isPaused, micInUse { duck() }
    }

    // Re-applies a newly chosen level if we're currently ducked.
    func levelChanged() {
        guard let d = ducked, !userOverrode else { return }
        let target = min(d.original, level)
        ducked = (d.device, d.original, target)
        setVolume(d.device, target)
        log("level changed: volume -> \(pct(target))")
    }

    func toggleIgnored(_ bundleID: String) {
        var ignored = Settings.ignoredApps
        if ignored.remove(bundleID) == nil { ignored.insert(bundleID) }
        Settings.ignoredApps = ignored
        log("\(ignored.contains(bundleID) ? "ignoring" : "no longer ignoring") \(bundleID)")
        update()
    }

    func pause(for duration: TimeInterval?) {
        pausedUntil = duration.map { Date().addingTimeInterval($0) } ?? .distantFuture
        pauseTimer?.invalidate()
        if let duration {
            pauseTimer = Timer.scheduledTimer(withTimeInterval: duration, repeats: false) { [weak self] _ in self?.resume() }
        }
        restore()
        log(duration.map { "paused for \(Int($0 / 60)) min" } ?? "paused")
        onChange()
    }

    func resume() {
        pausedUntil = nil
        pauseTimer?.invalidate()
        pauseTimer = nil
        log("resumed")
        update()
    }
}

// MARK: - Start at login

// The LaunchAgent installed by install.sh. "Start at login" toggles whether launchd loads it.
enum LoginItem {
    static var plist: URL { FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/LaunchAgents/\(label).plist") }
    static var isInstalled: Bool { FileManager.default.fileExists(atPath: plist.path) }

    static var isEnabled: Bool {
        // print-disabled lists `"label" => disabled` for services turned off with `launchctl disable`.
        !launchctl(["print-disabled", "gui/\(getuid())"]).contains("\"\(label)\" => disabled")
    }

    static func setEnabled(_ on: Bool) {
        _ = launchctl([on ? "enable" : "disable", "gui/\(getuid())/\(label)"])
    }

    @discardableResult
    static func launchctl(_ args: [String]) -> String {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/bin/launchctl")
        p.arguments = args
        let pipe = Pipe()
        p.standardOutput = pipe
        p.standardError = pipe
        do { try p.run() } catch { return "" }
        let out = pipe.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        return String(decoding: out, as: UTF8.self)
    }
}

// MARK: - Icon

// A rubber duck, drawn in a 100x100 box (y up, facing right): an outline while watching,
// filled while the volume is lowered, and slashed while paused.
func duckIcon(filled: Bool, slashed: Bool, size: CGFloat = 18) -> NSImage {
    let body = CGMutablePath()
    body.move(to: CGPoint(x: 8, y: 60))  // tail tip
    body.addCurve(to: CGPoint(x: 30, y: 14), control1: CGPoint(x: 4, y: 38), control2: CGPoint(x: 12, y: 16))
    body.addLine(to: CGPoint(x: 68, y: 14))
    body.addCurve(to: CGPoint(x: 90, y: 40), control1: CGPoint(x: 84, y: 14), control2: CGPoint(x: 92, y: 26))
    body.addCurve(to: CGPoint(x: 62, y: 52), control1: CGPoint(x: 88, y: 50), control2: CGPoint(x: 74, y: 53))
    body.addLine(to: CGPoint(x: 32, y: 48))
    body.addCurve(to: CGPoint(x: 8, y: 60), control1: CGPoint(x: 22, y: 47), control2: CGPoint(x: 14, y: 54))
    body.closeSubpath()
    let head = CGPath(ellipseIn: CGRect(x: 46, y: 48, width: 36, height: 36), transform: nil)
    let beak = CGMutablePath()
    beak.move(to: CGPoint(x: 76, y: 72))
    beak.addCurve(to: CGPoint(x: 97, y: 63), control1: CGPoint(x: 88, y: 74), control2: CGPoint(x: 97, y: 69))
    beak.addCurve(to: CGPoint(x: 76, y: 58), control1: CGPoint(x: 97, y: 58), control2: CGPoint(x: 88, y: 56))
    beak.closeSubpath()
    let duck = body.union(head).union(beak)
    let eye = CGRect(x: 63, y: 67, width: 8, height: 8)
    let wing = CGMutablePath()
    wing.move(to: CGPoint(x: 34, y: 36))
    wing.addQuadCurve(to: CGPoint(x: 62, y: 34), control: CGPoint(x: 50, y: 22))

    let image = NSImage(size: NSSize(width: size, height: size), flipped: false) { _ in
        guard let c = NSGraphicsContext.current?.cgContext else { return false }
        c.scaleBy(x: size / 100, y: size / 100)
        c.setFillColor(.black)
        c.setStrokeColor(.black)
        c.setLineCap(.round)
        c.setLineJoin(.round)
        if filled {
            c.addPath(duck)
            c.fillPath()
            c.setBlendMode(.clear)  // eye and wing cut out of the fill
            c.fillEllipse(in: eye)
        } else {
            c.setLineWidth(8)
            c.addPath(duck)
            c.strokePath()
            c.fillEllipse(in: eye)
        }
        c.setLineWidth(7)
        c.addPath(wing)
        c.strokePath()
        c.setBlendMode(.normal)
        if slashed {  // with a gap around the slash, like Apple's slashed symbols
            let from = CGPoint(x: 6, y: 94), to = CGPoint(x: 94, y: 6)
            c.setBlendMode(.clear)
            c.setLineWidth(20)
            c.move(to: from); c.addLine(to: to); c.strokePath()
            c.setBlendMode(.normal)
            c.setLineWidth(8)
            c.move(to: from); c.addLine(to: to); c.strokePath()
        }
        return true
    }
    image.isTemplate = true
    return image
}

// MARK: - Menu bar

final class MenuBar: NSObject, NSMenuDelegate {
    let ducker: Ducker
    let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
    let levels: [(title: String, percent: Double)] = [
        ("Mute", 0), ("0.1%", 0.1), ("0.5%", 0.5), ("1%", 1), ("2%", 2), ("5%", 5), ("10%", 10), ("20%", 20),
    ]

    init(ducker: Ducker) {
        self.ducker = ducker
        super.init()
        item.menu = NSMenu()
        item.menu!.delegate = self
        ducker.onChange = { [weak self] in self?.updateIcon() }
        updateIcon()
    }

    // A duck rather than a mic, so it isn't mistaken for macOS's own microphone indicator.
    func updateIcon() {
        let tip = ducker.isPaused ? "mic-duck: paused"
            : ducker.ducked != nil ? "mic-duck: mic on, volume lowered"
            : "mic-duck: watching the microphone"
        let image = duckIcon(filled: ducker.ducked != nil && !ducker.isPaused, slashed: ducker.isPaused)
        image.accessibilityDescription = tip
        item.button?.image = image
        item.button?.toolTip = tip
    }

    // Rebuilt every time it opens so it always reflects the current state.
    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()

        let status: String
        if let until = ducker.pausedUntil, ducker.isPaused {
            status = until == .distantFuture ? "Paused"
                : "Paused until \(DateFormatter.localizedString(from: until, dateStyle: .none, timeStyle: .short))"
        } else if ducker.ducked != nil {
            status = "Mic on: volume lowered"
        } else {
            status = "Watching the microphone"
        }
        menu.addItem(NSMenuItem(title: status, action: nil, keyEquivalent: ""))

        // Which apps have the mic open. Clicking one toggles whether it's ignored.
        if let holders = ducker.holders, !holders.isEmpty {
            menu.addItem(NSMenuItem(title: "Mic in Use By", action: nil, keyEquivalent: ""))
            for h in holders {
                let mi = NSMenuItem(title: h.ignored ? "\(h.name) (ignored)" : h.name, action: nil, keyEquivalent: "")
                mi.indentationLevel = 1
                if let id = h.bundleID {
                    mi.action = #selector(toggleIgnored(_:))
                    mi.target = self
                    mi.representedObject = id
                    mi.toolTip = h.ignored ? "Click to stop ignoring this app: its mic use will lower the volume"
                                           : "Click to ignore this app: its mic use won't lower the volume"
                }
                menu.addItem(mi)
            }
        }
        menu.addItem(.separator())

        if ducker.isPaused {
            menu.addItem(action("Resume", #selector(resume)))
        } else {
            menu.addItem(action("Pause for 1 Hour", #selector(pauseHour)))
            menu.addItem(action("Pause", #selector(pauseIndefinitely)))
        }
        menu.addItem(.separator())

        menu.addItem(NSMenuItem(title: "Volume While Talking", action: nil, keyEquivalent: ""))
        let current = Settings.level
        var matched = false
        for (i, l) in levels.enumerated() {
            let mi = action(l.title, #selector(chooseLevel(_:)))
            mi.tag = i
            mi.indentationLevel = 1
            if abs(l.percent - current) < 0.001 { mi.state = .on; matched = true }
            menu.addItem(mi)
        }
        if !matched {
            let mi = NSMenuItem(title: "Custom (\(pct(Float32(current / 100))))", action: nil, keyEquivalent: "")
            mi.indentationLevel = 1
            mi.state = .on
            menu.addItem(mi)
        }
        menu.addItem(.separator())

        if LoginItem.isInstalled {
            let login = action("Start at Login", #selector(toggleLogin))
            login.state = LoginItem.isEnabled ? .on : .off
            menu.addItem(login)
        }
        menu.addItem(action("Quit mic-duck", #selector(quit), key: "q"))
    }

    func action(_ title: String, _ sel: Selector, key: String = "") -> NSMenuItem {
        let mi = NSMenuItem(title: title, action: sel, keyEquivalent: key)
        mi.target = self
        return mi
    }

    @objc func resume() { ducker.resume() }
    @objc func pauseHour() { ducker.pause(for: 3600) }
    @objc func pauseIndefinitely() { ducker.pause(for: nil) }

    @objc func chooseLevel(_ sender: NSMenuItem) {
        Settings.level = levels[sender.tag].percent
        log("level set to \(levels[sender.tag].title)")
        ducker.levelChanged()
    }

    @objc func toggleIgnored(_ sender: NSMenuItem) {
        if let id = sender.representedObject as? String { ducker.toggleIgnored(id) }
    }

    @objc func toggleLogin() { LoginItem.setEnabled(!LoginItem.isEnabled) }

    @objc func quit() {
        ducker.restore()
        log("quit")
        NSApp.terminate(nil)
    }
}

// MARK: - Main

if applyArgs() { exit(0) }

let app = NSApplication.shared
app.setActivationPolicy(.accessory)  // menu bar only, no Dock icon

let ducker = Ducker()
let menuBar = MenuBar(ducker: ducker)
ducker.start()
log("mic-duck running (level \(pct(ducker.level)), restore delay \(Settings.delay)s)")

// Restore volume if we're stopped while ducked.
let signalSources = [SIGINT, SIGTERM].map { sig -> DispatchSourceSignal in
    signal(sig, SIG_IGN)
    let src = DispatchSource.makeSignalSource(signal: sig, queue: .main)
    src.setEventHandler { ducker.restore(); exit(0) }
    src.resume()
    return src
}

app.run()
