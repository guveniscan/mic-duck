// mic-duck: lowers system output volume while any app is using the microphone,
// and restores it shortly after the mic is released.

import CoreAudio
import AudioToolbox
import Foundation

let usage = """
usage: mic-duck [--level PERCENT] [--delay SECONDS]

  --level PERCENT   volume while the mic is on, 0-100 (default 0.5; 0 mutes)
  --delay SECONDS   wait after the mic turns off before restoring (default 1.0)
"""

func parseArgs() -> (level: Float32, delay: TimeInterval) {
    var level = 0.5, delay = 1.0
    var args = CommandLine.arguments.dropFirst()
    while let arg = args.popFirst() {
        switch arg {
        case "--level":
            guard let v = args.popFirst().flatMap(Double.init), (0...100).contains(v) else { fail("--level needs a number from 0 to 100") }
            level = v
        case "--delay":
            guard let v = args.popFirst().flatMap(Double.init), v >= 0 else { fail("--delay needs a number of seconds >= 0") }
            delay = v
        case "-h", "--help":
            print(usage); exit(0)
        default:
            fail("unknown argument: \(arg)")
        }
    }
    return (Float32(level / 100), delay)
}

func fail(_ msg: String) -> Never {
    FileHandle.standardError.write("mic-duck: \(msg)\n\n\(usage)\n".data(using: .utf8)!)
    exit(2)
}

let (duckLevel, restoreDelay) = parseArgs()

func log(_ msg: String) {
    let ts = ISO8601DateFormatter().string(from: Date())
    print("[\(ts)] \(msg)")
    fflush(stdout)
}

func pct(_ v: Float32) -> String { String(format: "%g%%", (Double(v) * 1000).rounded() / 10) }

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

final class Ducker {
    let queue = DispatchQueue(label: "mic-duck")
    var inputDevice: AudioDeviceID?
    var listener: AudioObjectPropertyListenerBlock?
    // Set while ducked: the output device we lowered, its original volume, and the level we set.
    var ducked: (device: AudioDeviceID, original: Float32, applied: Float32)?
    var pendingRestore: DispatchWorkItem?

    func start() {
        var addr = address(kAudioHardwarePropertyDefaultInputDevice)
        AudioObjectAddPropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject), &addr, queue) { [weak self] _, _ in
            self?.attachToDefaultInput()
        }
        queue.async { self.attachToDefaultInput() }
    }

    func attachToDefaultInput() {
        if let old = inputDevice, let l = listener {
            var addr = address(kAudioDevicePropertyDeviceIsRunningSomewhere)
            AudioObjectRemovePropertyListenerBlock(old, &addr, queue, l)
        }
        inputDevice = defaultDevice(kAudioHardwarePropertyDefaultInputDevice)
        guard let dev = inputDevice else { log("no default input device"); return }
        let l: AudioObjectPropertyListenerBlock = { [weak self] _, _ in self?.update() }
        listener = l
        var addr = address(kAudioDevicePropertyDeviceIsRunningSomewhere)
        AudioObjectAddPropertyListenerBlock(dev, &addr, queue, l)
        log("watching input device \(dev)")
        update()
    }

    func update() {
        guard let dev = inputDevice else { return }
        if isRunningSomewhere(dev) {
            pendingRestore?.cancel()
            pendingRestore = nil
            duck()
        } else if ducked != nil, pendingRestore == nil {
            let work = DispatchWorkItem { [weak self] in
                self?.pendingRestore = nil
                self?.restore()
            }
            pendingRestore = work
            queue.asyncAfter(deadline: .now() + restoreDelay, execute: work)
        }
    }

    func duck() {
        guard ducked == nil,
              let out = defaultDevice(kAudioHardwarePropertyDefaultOutputDevice),
              let current = getVolume(out) else { return }
        let target = min(current, duckLevel)
        ducked = (out, current, target)
        setVolume(out, target)
        log("mic on: volume \(pct(current)) -> \(pct(target))")
    }

    func restore() {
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
}

let ducker = Ducker()
ducker.start()
log("mic-duck running (level \(pct(duckLevel)), restore delay \(restoreDelay)s)")

// Restore volume if we're stopped while ducked.
let signalSources = [SIGINT, SIGTERM].map { sig -> DispatchSourceSignal in
    signal(sig, SIG_IGN)
    let src = DispatchSource.makeSignalSource(signal: sig, queue: ducker.queue)
    src.setEventHandler { ducker.restore(); exit(0) }
    src.resume()
    return src
}

dispatchMain()
