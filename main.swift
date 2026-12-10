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

func setVolume(_ device: AudioDeviceID, _ vol: Float32) {
    var addr = address(kAudioHardwareServiceDeviceProperty_VirtualMainVolume, kAudioDevicePropertyScopeOutput)
    var v = vol
    let err = AudioObjectSetPropertyData(device, &addr, 0, nil, UInt32(MemoryLayout<Float32>.size), &v)
    if err != noErr { log("failed to set volume (err \(err))") }
}

// MARK: - Ducking

// Everything runs on the main queue so the menu can read state directly.
final class Ducker {
    var inputDevice: AudioDeviceID?
    var listener: AudioObjectPropertyListenerBlock?
    // Set while ducked: the output device we lowered, its original volume, and the level we set.
    var ducked: (device: AudioDeviceID, original: Float32, applied: Float32)?
    var pendingRestore: DispatchWorkItem?
    var pausedUntil: Date?  // .distantFuture means paused until resumed
    var pauseTimer: Timer?
    var onChange: () -> Void = {}

    var isPaused: Bool { pausedUntil.map { $0 > Date() } ?? false }
    var level: Float32 { Float32(Settings.level / 100) }

    func start() {
        var addr = address(kAudioHardwarePropertyDefaultInputDevice)
        AudioObjectAddPropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject), &addr, .main) { [weak self] _, _ in
            self?.attachToDefaultInput()
        }
        attachToDefaultInput()
    }

    func attachToDefaultInput() {
        if let old = inputDevice, let l = listener {
            var addr = address(kAudioDevicePropertyDeviceIsRunningSomewhere)
            AudioObjectRemovePropertyListenerBlock(old, &addr, .main, l)
        }
        inputDevice = defaultDevice(kAudioHardwarePropertyDefaultInputDevice)
        guard let dev = inputDevice else { log("no default input device"); return }
        let l: AudioObjectPropertyListenerBlock = { [weak self] _, _ in self?.update() }
        listener = l
        var addr = address(kAudioDevicePropertyDeviceIsRunningSomewhere)
        AudioObjectAddPropertyListenerBlock(dev, &addr, .main, l)
        log("watching input device \(dev)")
        update()
    }

    func update() {
        defer { onChange() }
        guard let dev = inputDevice, !isPaused else { return }
        if isRunningSomewhere(dev) {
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
            DispatchQueue.main.asyncAfter(deadline: .now() + Settings.delay, execute: work)
        }
    }

    func duck() {
        guard ducked == nil,
              let out = defaultDevice(kAudioHardwarePropertyDefaultOutputDevice),
              let current = getVolume(out) else { return }
        let target = min(current, level)
        ducked = (out, current, target)
        setVolume(out, target)
        log("mic on: volume \(pct(current)) -> \(pct(target))")
    }

    func restore() {
        pendingRestore?.cancel()
        pendingRestore = nil
        guard let d = ducked else { return }
        ducked = nil
        // If the user changed the volume while ducked, respect their choice.
        if let now = getVolume(d.device), abs(now - d.applied) > 0.01 {
            log("mic off: volume changed manually to \(pct(now)), leaving it")
            return
        }
        setVolume(d.device, d.original)
        log("mic off: volume restored to \(pct(d.original))")
    }

    // Re-applies a newly chosen level if we're currently ducked.
    func levelChanged() {
        guard let d = ducked, let now = getVolume(d.device), abs(now - d.applied) <= 0.01 else { return }
        let target = min(d.original, level)
        ducked = (d.device, d.original, target)
        setVolume(d.device, target)
        log("level changed: volume -> \(pct(target))")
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

    func updateIcon() {
        let (symbol, tip) = ducker.isPaused ? ("mic.slash", "mic-duck: paused")
            : ducker.ducked != nil ? ("mic.fill", "mic-duck: mic on, volume lowered")
            : ("mic", "mic-duck: watching the microphone")
        let image = NSImage(systemSymbolName: symbol, accessibilityDescription: tip)
        image?.isTemplate = true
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
