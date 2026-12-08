import AVFoundation
import AudioToolbox
import CoreAudio
import Foundation

/// Plays the chime. Everything runs on its own queue: right after wake, starting audio can block
/// for over a second while the speakers come back.
enum Chime {
    static let folder = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent("Library/Application Support/LidBreath", isDirectory: true)
    private static let extensions = ["mp3", "m4a", "wav", "aiff", "aif", "caf"]
    private static let systemFolder = URL(fileURLWithPath: "/System/Library/Sounds", isDirectory: true)
    /// The chime is a moment, not a song: longer files play their first this-many seconds, fading out.
    static let maxSeconds = 10.0

    /// The sounds that come with every Mac (Glass, Hero, Submarine, ...).
    static var systemSounds: [String] {
        ((try? FileManager.default.contentsOfDirectory(atPath: systemFolder.path)) ?? [])
            .filter { $0.hasSuffix(".aiff") }.map { String($0.dropLast(5)) }.sorted()
    }
    /// The built-in sound used when you haven't chosen a file of your own.
    static var systemSoundName: String {
        get { UserDefaults.standard.string(forKey: "systemSound") ?? "Glass" }
        set { UserDefaults.standard.set(newValue, forKey: "systemSound") }
    }
    /// The name of the file you chose, for the menu.
    static var customSoundName: String? {
        get { customSound == nil ? nil : (UserDefaults.standard.string(forKey: "customSoundName") ?? "your sound") }
        set { UserDefaults.standard.set(newValue, forKey: "customSoundName") }
    }
    /// How long the chosen sound plays (nil if it can't be read).
    static var soundSeconds: Double? {
        guard let url = soundURL, let p = try? AVAudioPlayer(contentsOf: url) else { return nil }
        return p.duration
    }

    private static let queue = DispatchQueue(label: "lidbreath.audio")
    private static var player: AVAudioPlayer?
    private static let engine = AVAudioEngine()
    private static var engineStop: DispatchWorkItem?

    /// The sound you chose (copied to ~/Library/Application Support/LidBreath/chime.<ext>).
    static var customSound: URL? {
        for ext in extensions {
            let url = folder.appendingPathComponent("chime.\(ext)")
            if FileManager.default.fileExists(atPath: url.path) { return url }
        }
        return nil
    }

    static var soundURL: URL? {
        if let customSound { return customSound }
        for name in [systemSoundName, "Glass"] {
            let url = systemFolder.appendingPathComponent("\(name).aiff")
            if FileManager.default.fileExists(atPath: url.path) { return url }
        }
        return nil
    }

    /// Switches to one of the Mac's built-in sounds.
    static func useSystemSound(_ name: String) {
        removeCustomSound()
        systemSoundName = name
    }

    /// Copies a sound file you picked into LidBreath's folder as its lid-open sound.
    static func useSound(from source: URL) throws {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        removeCustomSound()
        let ext = source.pathExtension.lowercased()
        try FileManager.default.copyItem(at: source, to: folder.appendingPathComponent("chime.\(ext)"))
        customSoundName = source.lastPathComponent
    }

    static func removeCustomSound() {
        for ext in extensions {
            try? FileManager.default.removeItem(at: folder.appendingPathComponent("chime.\(ext)"))
        }
    }

    /// Starts the speakers, then calls `ready` on the main thread. Calls it anyway after `timeout`,
    /// so a stuck audio system never keeps the logo dark.
    static func whenReady(timeout: TimeInterval = 3, _ ready: @escaping () -> Void) {
        var fired = false
        let fire = {
            DispatchQueue.main.async {
                guard !fired else { return }
                fired = true
                ready()
            }
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + timeout) {
            if !fired { log("speakers slow to start; going ahead") }
            fire()
        }
        queue.async {
            let began = Date()
            _ = engine.mainMixerNode
            // Always start fresh: an engine left "running" from before sleep says it is ready while
            // the speakers are still waking, and the chime then plays into nothing.
            if engine.isRunning { engine.stop() }
            engine.prepare()
            do { try engine.start() } catch { log("audio start failed: \(error)") }
            loadPlayer()
            log(String(format: "speakers ready after %.0f ms", Date().timeIntervalSince(began) * 1000))
            engineStop?.cancel()
            let stop = DispatchWorkItem { engine.stop() }
            engineStop = stop
            queue.asyncAfter(deadline: .now() + 15, execute: stop)
            fire()
        }
    }

    /// Stops the audio engine (called as the Mac goes to sleep; its 15 s stop timer pauses in sleep).
    static func stopEngine() {
        queue.async {
            engineStop?.cancel()
            engineStop = nil
            if engine.isRunning { engine.stop() }
        }
    }

    /// The chime's own loudness, 0...1, as a fraction of the speakers' full volume.
    /// It does not follow the Mac's volume: for the chime's length the output is set to this level
    /// (and unmuted), then your volume and mute come back.
    static var volume: Float {
        get { UserDefaults.standard.object(forKey: "chimeVolume") as? Float ?? 0.5 }
        set { UserDefaults.standard.set(min(1, max(0, newValue)), forKey: "chimeVolume") }
    }

    private static var restoreWork: DispatchWorkItem?
    private static var stopWork: DispatchWorkItem?
    private static var savedOutput: (device: AudioDeviceID, volume: Float32, muted: Bool, ours: Float32)?

    static func play() {
        queue.async {
            loadPlayer()
            guard let player else { log("no chime file in \(folder.path)"); return }
            let wanted = Float32(volume)
            if let device = Output.defaultDevice(), let current = Output.volume(device) {
                // Keep the original settings if a chime is already playing (don't save our own level).
                if savedOutput == nil { savedOutput = (device, current, Output.isMuted(device), wanted) }
                savedOutput?.ours = wanted
                Output.setMuted(device, false)
                Output.setVolume(device, wanted)
            }
            player.volume = 1
            player.currentTime = 0
            player.play()
            log(String(format: "chime at %.0f%%", wanted * 100))

            // A long file plays its first maxSeconds, fading out over the last 0.8 s.
            let length = min(player.duration, maxSeconds)
            stopWork?.cancel()
            if player.duration > maxSeconds {
                let stop = DispatchWorkItem {
                    player.setVolume(0, fadeDuration: 0.8)
                    queue.asyncAfter(deadline: .now() + 0.85) { player.stop(); log("chime stopped at \(Int(maxSeconds)) s") }
                }
                stopWork = stop
                queue.asyncAfter(deadline: .now() + maxSeconds - 0.8, execute: stop)
            }

            restoreWork?.cancel()
            let restore = DispatchWorkItem { restoreOutput() }
            restoreWork = restore
            queue.asyncAfter(deadline: .now() + length + 0.3, execute: restore)
        }
    }

    /// Puts the Mac's volume and mute back, unless you changed the volume while the chime played.
    private static func restoreOutput() {
        guard let saved = savedOutput else { return }
        savedOutput = nil
        if let now = Output.volume(saved.device), abs(now - saved.ours) > 0.01 { return }
        Output.setVolume(saved.device, saved.volume)
        Output.setMuted(saved.device, saved.muted)
    }

    private static var loadedStamp: Date?

    /// Loads the sound, again whenever the file changes (a new file can reuse the same name).
    private static func loadPlayer() {
        guard let url = soundURL else { player = nil; return }
        let stamp = (try? FileManager.default.attributesOfItem(atPath: url.path))?[.modificationDate] as? Date
        if player?.url == url && stamp == loadedStamp { return }
        player = try? AVAudioPlayer(contentsOf: url)
        player?.prepareToPlay()
        loadedStamp = stamp
    }
}

let logClock: DateFormatter = {
    let f = DateFormatter()
    f.dateFormat = "yyyy-MM-dd HH:mm:ss.SSS"
    return f
}()
let logLock = NSLock()

func log(_ message: String) {
    logLock.lock()
    defer { logLock.unlock() }
    print("[\(logClock.string(from: Date()))] \(message)")
    fflush(stdout)
}

/// The Mac's default sound output (Core Audio).
enum Output {
    private static func address(_ selector: AudioObjectPropertySelector, _ scope: AudioObjectPropertyScope) -> AudioObjectPropertyAddress {
        AudioObjectPropertyAddress(mSelector: selector, mScope: scope, mElement: kAudioObjectPropertyElementMain)
    }

    static func defaultDevice() -> AudioDeviceID? {
        var device = AudioDeviceID(0)
        var size = UInt32(MemoryLayout<AudioDeviceID>.size)
        var addr = address(kAudioHardwarePropertyDefaultOutputDevice, kAudioObjectPropertyScopeGlobal)
        let status = AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &addr, 0, nil, &size, &device)
        return status == noErr && device != 0 ? device : nil
    }

    static func volume(_ device: AudioDeviceID) -> Float32? {
        var value = Float32(0)
        var size = UInt32(MemoryLayout<Float32>.size)
        var addr = address(kAudioHardwareServiceDeviceProperty_VirtualMainVolume, kAudioDevicePropertyScopeOutput)
        return AudioObjectGetPropertyData(device, &addr, 0, nil, &size, &value) == noErr ? value : nil
    }

    static func setVolume(_ device: AudioDeviceID, _ value: Float32) {
        var v = value
        var addr = address(kAudioHardwareServiceDeviceProperty_VirtualMainVolume, kAudioDevicePropertyScopeOutput)
        _ = AudioObjectSetPropertyData(device, &addr, 0, nil, UInt32(MemoryLayout<Float32>.size), &v)
    }

    static func isMuted(_ device: AudioDeviceID) -> Bool {
        var value = UInt32(0)
        var size = UInt32(MemoryLayout<UInt32>.size)
        var addr = address(kAudioDevicePropertyMute, kAudioDevicePropertyScopeOutput)
        return AudioObjectGetPropertyData(device, &addr, 0, nil, &size, &value) == noErr && value != 0
    }

    static func setMuted(_ device: AudioDeviceID, _ muted: Bool) {
        var value = UInt32(muted ? 1 : 0)
        var addr = address(kAudioDevicePropertyMute, kAudioDevicePropertyScopeOutput)
        _ = AudioObjectSetPropertyData(device, &addr, 0, nil, UInt32(MemoryLayout<UInt32>.size), &value)
    }
}
