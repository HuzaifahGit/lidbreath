import AppKit
import IOKit
import IOKit.pwr_mgt
import UniformTypeIdentifiers

// LidBreath: breathes the MacBook Pro's back logo. When you open the lid it keeps the logo dark until
// the speakers are ready, then lights it at full brightness with the chime, holds it, and eases into
// breathing.
// Quitting gives the logo back to macOS.

let lowNits = 15.0
let highNits = 1000.0
let inhaleShare = 0.3  // share of each breath spent brightening: a quick inhale, a long exhale
let fullHoldSeconds = 2.0  // on lid open: full brightness this long, then breathing takes over

// Two ways to breathe:
// - macOS fades (~1.6% of a core): the logo controller fades its own dimming factor toward 0 when
//   sent display power event 3 and back to 1 on event 1, over the fade length we set.
//   We send one message per half breath and turn before it reaches dark. No screen nudges.
// - Level steps (~6% of a core): we set the level 5 times a second and nudge the screen each time.
//   Every nudge makes macOS re-apply screen brightness (corebrightnessd + WindowServer); 20 a second
//   cost ~18% of a core, and 2 a second looked jittery.
let updateInterval = 0.2      // level steps: seconds between updates (4 a second looked jittery)
let minimumChange = 0.01       // level steps: skip changes under 1% (invisible)

/// How far up a breath is (0 dimmest, 1 brightest) at `phase` (0...1): an eased rise over the first
/// `inhaleShare` of the breath, then an eased fall over the rest.
func breathRise(_ phase: Double) -> Double {
    if phase < inhaleShare { return 0.5 - 0.5 * cos(Double.pi * phase / inhaleShare) }
    return 0.5 + 0.5 * cos(Double.pi * (phase - inhaleShare) / (1 - inhaleShare))
}

/// Average level of one breath from `low` to `peak` (LED power is roughly proportional to nits).
func breathAverage(low: Double, peak: Double) -> Double {
    let samples = 200
    var sum = 0.0
    for i in 0..<samples {
        let rise = breathRise(Double(i) / Double(samples))
        sum += low * pow(peak / low, rise)
    }
    return sum / Double(samples)
}

/// The peak whose breath averages `target` nits, so breathing uses the LED power of a steady glow.
func peakMatching(average target: Double, low: Double, cap: Double) -> Double {
    if breathAverage(low: low, peak: cap) <= target { return cap }
    var lo = low, hi = cap
    for _ in 0..<40 {
        let mid = (lo + hi) / 2
        if breathAverage(low: low, peak: mid) < target { lo = mid } else { hi = mid }
    }
    return max(lo, low * 2)
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    private let defaults = UserDefaults.standard
    private var statusItem: NSStatusItem!
    private var speedLabel: NSTextField!
    private var volumeLabel: NSTextField!

    private var breathTimer: Timer?
    private var phase = 0.0          // 0 = dimmest, inhaleShare = brightest
    private var lastFrame = Date()
    private var lastSentLevel = 0.0
    private var fadingDown = false   // macOS fades: last direction sent
    private var screenAsleep = false
    private var macAsleep = false
    private var lidWasClosed = false
    private var lastSequence = Date.distantPast
    private var startingUp = false   // logo held dark while the speakers start
    private var sequenceID = 0       // the latest lid opening; an older one that is still waiting gives up
    private var macOSCurve = Logo.appleCurve

    private var enabled: Bool {
        get { defaults.object(forKey: "enabled") as? Bool ?? true }
        set { defaults.set(newValue, forKey: "enabled") }
    }
    private var secondsPerBreath: Double {
        get { defaults.object(forKey: "secondsPerBreath") as? Double ?? 15 }
        set { defaults.set(newValue, forKey: "secondsPerBreath") }
    }
    private var efficientBreathing: Bool {
        get { defaults.object(forKey: "efficientBreathing") as? Bool ?? true }
        set { defaults.set(newValue, forKey: "efficientBreathing") }
    }
    private var chimeOnLidOpen: Bool {
        get { defaults.object(forKey: "chimeOnLidOpen") as? Bool ?? true }
        set { defaults.set(newValue, forKey: "chimeOnLidOpen") }
    }
    /// Lid opening: glow + chime once the screen lights (false), or once you have logged in (true).
    private var startAfterLogin: Bool {
        get { defaults.object(forKey: "startAfterLogin") as? Bool ?? false }
        set { defaults.set(newValue, forKey: "startAfterLogin") }
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.accessory)
        guard Logo.isAvailable else {
            log("this Mac's logo can't be reached; quitting")
            NSApp.terminate(nil)
            return
        }
        // Remember macOS's own curve to hand back on quit (a flat curve means another app left its override).
        if let curve = Logo.currentCurve(), curve.count > 2 { macOSCurve = curve }

        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        statusItem.button?.image = NSImage(systemSymbolName: "sun.max", accessibilityDescription: "LidBreath")
        rebuildMenu()

        lidWasClosed = lidIsClosed()
        watchPowerAndScreen()
        Timer.scheduledTimer(withTimeInterval: 0.2, repeats: true) { [weak self] _ in self?.checkLid() }

        if enabled { startBreathing(fromDark: false) }
        log("ready; \(enabled ? "breathing" : "off"), \(Int(secondsPerBreath)) s per breath")
    }

    func applicationWillTerminate(_ notification: Notification) {
        handBack()
    }

    func handBack() {
        stopBreathing()
        Logo.handBack(curve: macOSCurve)
        log("logo handed back to macOS")
    }

    // MARK: Breathing

    private var backglowRunning: Bool {
        !NSRunningApplication.runningApplications(withBundleIdentifier: "co.supershort.backglow").isEmpty
    }

    /// `atFull`: start at full brightness and hold it, then breathe down from the top.
    private var lowPower: Bool { ProcessInfo.processInfo.isLowPowerModeEnabled }

    /// "Same power as steady glow": the peak is set so a breath averages the level macOS would
    /// hold steady at the current screen brightness. Otherwise the peak is full (1000 nits).
    private var matchSteadyPower: Bool {
        get { defaults.object(forKey: "matchSteadyPower") as? Bool ?? true }
        set { defaults.set(newValue, forKey: "matchSteadyPower") }
    }
    /// The peak in use. Saved, because right after wake the screen is still ramping up and its
    /// reading would give too low a peak; it is re-worked out at the bottom of every breath.
    private var matchedPeak: Double {
        get { defaults.object(forKey: "matchedPeak") as? Double ?? highNits }
        set { defaults.set(newValue, forKey: "matchedPeak") }
    }
    /// The brightest a breath may get, from the menu slider.
    private var maxNits: Double {
        get { defaults.object(forKey: "maxNits") as? Double ?? highNits }
        set { defaults.set(newValue, forKey: "maxNits") }
    }
    private var peakNits: Double { matchSteadyPower ? min(matchedPeak, maxNits) : maxNits }
    private var steadyNits = 0.0  // last steady level worked out, for the menu
    private var exhaleFrom: Double?  // after the full-brightness start: the first exhale falls from this

    private func updatePeak() {
        guard matchSteadyPower, let screen = Logo.displayNits, screen > 1 else { return }
        steadyNits = Logo.level(on: macOSCurve, atScreen: screen)
        let peak = peakMatching(average: steadyNits, low: lowNits, cap: highNits)
        if abs(peak - matchedPeak) / matchedPeak > 0.02 {
            log(String(format: "peak %.0f nits (steady glow %.0f at screen %.0f nits)", peak, steadyNits, screen))
        }
        matchedPeak = peak
    }

    private func startBreathing(fromDark: Bool = false, atFull: Bool = false) {
        guard enabled, !screenAsleep, !macAsleep else { return }
        if lowPower && !atFull {
            // Low Power Mode: no animation; macOS keeps a steady glow.
            stopBreathing()
            Logo.handBack(curve: macOSCurve)
            return
        }
        // Already holding full brightness or breathing (e.g. an unlock right after the lid opens):
        // carry on, so the full-brightness start always eases down instead of jumping.
        if !atFull && (breathTimer != nil || fadesActive) { return }
        if backglowRunning {
            log("Backglow is running; not breathing so the two apps don't fight")
            rebuildMenu()
            return
        }
        if fromDark { phase = 0 }
        if !atFull { exhaleFrom = nil }
        if !atFull { updatePeak() }
        Logo.set(NSNumber(value: Float(0)), "LEPWMFactorFadeDuration")
        breathTimer?.invalidate()
        if atFull {
            // Set the level before switching on, so it lights straight to full.
            phase = inhaleShare  // the brightest point of a breath, so breathing continues smoothly from here
            // Always full, whatever the brightness settings; the first exhale falls from here.
            Logo.setLevel(highNits)
            lastSentLevel = highNits
            exhaleFrom = highNits
            Logo.setOn(true)
        litNow()
            breathTimer = Timer.scheduledTimer(withTimeInterval: fullHoldSeconds, repeats: false) { [weak self] _ in
                guard let self else { return }
            if self.lowPower { self.holdSteadyGlow() } else { self.beginFrames() }
            }
            return
        }
        Logo.setOn(true)
        litNow()
        beginFrames()
    }

    private func beginFrames() {
        if efficientBreathing { beginMacOSFades(); return }
        lastFrame = Date()
        breathTimer?.invalidate()
        lastSentLevel = 0
        let timer = Timer(timeInterval: updateInterval, repeats: true) { [weak self] _ in self?.frame() }
        timer.tolerance = updateInterval * 0.2  // lets macOS group wake-ups to save power
        RunLoop.main.add(timer, forMode: .common)
        breathTimer = timer
        frame()
    }

    private func holdSteadyGlow() {
        stopBreathing()
        Logo.handBack(curve: macOSCurve)
    }

    private func stopBreathing() {
        breathTimer?.invalidate()
        breathTimer = nil
        endMacOSFades()
    }

    // MARK: macOS fades

    /// Lid closing or sleep: switch the logo off at once. Left to macOS it fades out using the
    /// breath's own fade length (up to ~10 s), and a "fade out" event is ignored mid-exhale.
    /// macOS sets the same off mode itself as the Mac sleeps; lidOpened() switches it back on.
    private func darkNow() {
        Logo.setOn(false)
        setSpring(Self.macOSSpring)
        Logo.set(NSNumber(value: Float(0)), "LEPWMFactorFadeDuration")
    }

    /// Puts the factor straight back to 1 after darkNow() (only sent while the screen is on).
    private func litNow() {
        guard !screenAsleep, !macAsleep, !lidIsClosed() else { return }
        setSpring(Self.macOSSpring)
        Logo.set(NSNumber(value: Float(0.01)), "LEPWMFactorFadeDuration")
        Logo.set(NSNumber(value: 2), "DisplayPowerStateEvent")
        Logo.set(NSNumber(value: Float(0)), "LEPWMFactorFadeDuration")
    }

    // Display power events 4 ("did sleep") and 2 ("did wake") make corebrightnessd fade the logo's
    // factor 1 -> 0 and 0 -> 1 over LEPWMFactorFadeDuration. The screen and the keyboard ignore
    // these two (approach from github.com/HiroakiWest/logoglow, MIT). Never send 3 (blacks out the
    // screen) or use DisplayLogicalState / ClamshellUpdate (they switch the keyboard backlight).
    // The RampSpringProfile* values shape each fade: x'' = k(1 - x) - c x', x(0) = 0, x'(0) = v,
    // over the fade, scaled to end exactly on time.
    private struct Spring { let k, c, v: Double }
    // Shapes picked so the logo is fully dark for only ~1.6 s of a 15 s breath.
    private static let inhaleSpring = Spring(k: 3, c: 1, v: 0.5)     // gentle start, out of the dark quickly
    private static let exhaleSpring = Spring(k: 4, c: 2, v: 1.5)     // eases out of the top, then down to dark
    /// Exhale fade length / exhale time. Above 1 the inhale starts before the logo is fully dark.
    private static let exhaleStretch = 1.0
    private static let macOSSpring = Spring(k: 10, c: 6.33, v: 0)    // macOS's own (put back when we stop)

    private var fadesActive = false
    private var inhaleSeconds: Double { secondsPerBreath * inhaleShare }
    private var exhaleSeconds: Double { secondsPerBreath * (1 - inhaleShare) }

    private func setSpring(_ s: Spring) {
        Logo.set(NSNumber(value: 1.0), "RampSpringProfileMass")
        Logo.set(NSNumber(value: s.k), "RampSpringProfileStiffness")
        Logo.set(NSNumber(value: s.c), "RampSpringProfileDamping")
        Logo.set(NSNumber(value: s.v), "RampSpringProfileVelocity")
    }

    /// A spring fade from 0 to 1 (same model as corebrightnessd), sampled over 0...1.
    private static func springCurve(_ s: Spring) -> [Double] {
        let steps = 2000, dt = 1.0 / Double(steps)
        let c = min(s.c, 2 * sqrt(s.k))
        var x = 0.0, v = s.v, xs: [Double] = []
        for _ in 0...steps { xs.append(x); v += (s.k * (1 - x) - c * v) * dt; x += v * dt }
        return xs.map { $0 / xs.last! }
    }
    /// Share of the top level a whole breath averages (the factor's mean over one breath), for
    /// "Same power as steady glow".
    private static let breathFactor: Double = {
        let down = springCurve(exhaleSpring), up = springCurve(inhaleSpring)
        let turnAt = Int(Double(down.count - 1) / exhaleStretch)
        let exhale = down.prefix(turnAt + 1).map { 1 - $0 }
        let floor = exhale.last ?? 0
        let inhale = up.map { floor + (1 - floor) * $0 }
        return inhaleShare * inhale.reduce(0, +) / Double(inhale.count)
            + (1 - inhaleShare) * exhale.reduce(0, +) / Double(exhale.count)
    }()

    private func beginMacOSFades() {
        breathTimer?.invalidate()
        // After the full-brightness start the first exhale falls from 1000; the level changes at the bottom.
        if exhaleFrom == nil { setFadeLevel() }
        exhaleFrom = nil
        log(String(format: "macOS fades on (top %.0f nits)", lastSentLevel))
        fadesActive = true
        fadingDown = false
        nextFade()
    }

    /// The level the fades run between. With "Same power as steady glow", a breath averages the
    /// steady level: top = steady / breathFactor (capped by the max brightness slider).
    private func setFadeLevel() {
        updatePeak()
        var level = maxNits
        if matchSteadyPower && steadyNits > 0 { level = min(maxNits, steadyNits / Self.breathFactor) }
        guard abs(level - lastSentLevel) / max(lastSentLevel, 1) > 0.02 else { return }
        Logo.setLevel(level)  // one level change (and one nudge) per breath at most, at the dark end
        lastSentLevel = level
    }

    /// Sends the next half of a breath and schedules the turn after it.
    private func nextFade() {
        guard fadesActive else { return }
        if lidIsClosed() || screenAsleep || macAsleep || screenLocked() { stopBreathing(); return }
        fadingDown.toggle()
        if !fadingDown { setFadeLevel() }  // at the dark end, where a new level can't be seen
        let seconds = fadingDown ? exhaleSeconds : inhaleSeconds
        setSpring(fadingDown ? Self.exhaleSpring : Self.inhaleSpring)
        let fade = fadingDown ? seconds * Self.exhaleStretch : seconds
        Logo.set(NSNumber(value: Float(fade)), "LEPWMFactorFadeDuration")
        Logo.set(NSNumber(value: fadingDown ? 4 : 2), "DisplayPowerStateEvent")
        let timer = Timer(timeInterval: seconds, repeats: false) { [weak self] _ in self?.nextFade() }
        timer.tolerance = 0.02
        RunLoop.main.add(timer, forMode: .common)
        breathTimer = timer
    }

    /// Fades the logo back up and leaves macOS's own fade length and shape.
    private func endMacOSFades() {
        guard fadesActive else { return }
        fadesActive = false
        log("macOS fades off")
        if !screenAsleep && !macAsleep && !lidIsClosed() && !screenLocked() {
            setSpring(Self.macOSSpring)
            Logo.set(NSNumber(value: Float(0.5)), "LEPWMFactorFadeDuration")
            Logo.set(NSNumber(value: 2), "DisplayPowerStateEvent")
        }
        setSpring(Self.macOSSpring)
        Logo.set(NSNumber(value: Float(0)), "LEPWMFactorFadeDuration")
        fadingDown = false
        lastSentLevel = 0
    }

    private func frame() {
        let now = Date()
        // Advance by elapsed time, so changing the speed mid-breath stays smooth.
        let next = phase + now.timeIntervalSince(lastFrame) / secondsPerBreath
        lastFrame = now
        if next >= 1 { updatePeak(); exhaleFrom = nil }  // new peak only at the dimmest point, where a change can't be seen
        phase = next.truncatingRemainder(dividingBy: 1)
        // Even-looking steps to the eye: move along a ratio, not a straight line.
        let rise = breathRise(phase)
        let top = (exhaleFrom != nil && phase >= inhaleShare) ? exhaleFrom! : peakNits
        let level = lowNits * pow(top / lowNits, rise)
        guard lastSentLevel == 0 || abs(level - lastSentLevel) / lastSentLevel >= minimumChange else { return }
        lastSentLevel = level
        Logo.setLevel(level)
    }

    // MARK: Lid opening: dark, then glow + chime together

    private func lidOpened(_ why: String) {
        guard Date().timeIntervalSince(lastSequence) > 5 else { return }
        lastSequence = Date()
        sequenceID += 1
        let id = sequenceID
        log("lid open (\(why))")
        let breathe = enabled && !backglowRunning
        if breathe {
            stopBreathing()
            startingUp = true
            Logo.setOn(false)  // hold it dark until the chime can start
            // macOS slides between levels even while the logo is off, so setting full now means it
            // lights straight at full when switched on (tested: 1000 nits at once after a 1.5 s wait).
            Logo.setLevel(highNits)
        }
        // Glow + chime together once both the screen has lit up and the speakers are ready
        // (and, with "After you log in", once the Mac is unlocked).
        let opened = Date()
        var speakersReady = false, screenOn = false, started = false
        var go: () -> Void = {}
        go = { [weak self] in
            guard let self, speakersReady, screenOn, !started, id == self.sequenceID else { return }
            if self.startAfterLogin && screenLocked() {
                log("waiting for login")
                self.whenUnlocked(id) {
                    // The speakers were warmed when the lid opened and stay ready about 15 s.
                    if Date().timeIntervalSince(opened) > 12 {
                        speakersReady = false
                        Chime.whenReady { speakersReady = true; go() }
                    } else {
                        go()
                    }
                }
                return
            }
            started = true
            go = {}  // lets go of the closure, which holds itself
            self.startingUp = false
            if breathe { self.startBreathing(atFull: true) }
            if self.chimeOnLidOpen { Chime.play() }
            log(String(format: "glow + chime (%.2f s after the lid opened)", Date().timeIntervalSince(opened)))
        }
        Chime.whenReady { speakersReady = true; go() }
        whenScreenLit { screenOn = true; go() }
    }

    /// Calls `unlocked` once you have logged in after the lid opened. Gives up if the lid opens again.
    private func whenUnlocked(_ id: Int, _ unlocked: @escaping () -> Void) {
        Timer.scheduledTimer(withTimeInterval: 0.1, repeats: true) { [weak self] timer in
            guard let self, id == self.sequenceID else { timer.invalidate(); return }
            if !screenLocked() {
                timer.invalidate()
                log("logged in")
                unlocked()
            }
        }
    }

    /// Calls `lit` once the built-in screen is on (it lights a moment after the lid opens), or after
    /// 10 s whatever happens, so the logo is never kept dark.
    private func whenScreenLit(_ lit: @escaping () -> Void) {
        let began = Date()
        Timer.scheduledTimer(withTimeInterval: 0.05, repeats: true) { timer in
            let waited = Date().timeIntervalSince(began)
            if builtInScreenIsOn() || waited > 10 {
                timer.invalidate()
                log(String(format: waited > 10 ? "screen still off after %.1f s; going ahead" : "screen lit after %.2f s", waited))
                lit()
            }
        }
    }

    private func checkLid() {
        guard !macAsleep else { return }
        let closed = lidIsClosed()
        guard closed != lidWasClosed else { return }
        lidWasClosed = closed
        if closed {
            log("lid closed")
            darkNow()
            stopBreathing()
        } else {
            lidOpened("lid sensor")
        }
    }

    private func watchPowerAndScreen() {
        let center = NSWorkspace.shared.notificationCenter
        center.addObserver(forName: NSWorkspace.screensDidSleepNotification, object: nil, queue: .main) { [weak self] _ in
            // Stop while the screen is off: nudging its brightness could wake it.
            self?.screenAsleep = true
            self?.stopBreathing()
        }
        center.addObserver(forName: NSWorkspace.screensDidWakeNotification, object: nil, queue: .main) { [weak self] _ in
            guard let self else { return }
            self.screenAsleep = false
            if !self.startingUp && !self.lidWasClosed && Date().timeIntervalSince(self.lastSequence) > 5 {
                self.startBreathing(fromDark: false)
            }
        }
        center.addObserver(forName: NSWorkspace.willSleepNotification, object: nil, queue: .main) { [weak self] _ in
            self?.noteSleep()
        }
        center.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) { [weak self] _ in
            self?.notePowerOn("wake")
        }
        DistributedNotificationCenter.default().addObserver(forName: .init("com.apple.screenIsUnlocked"), object: nil, queue: .main) { [weak self] _ in
            guard let self, self.efficientBreathing, !self.fadesActive, !self.startingUp else { return }
            self.startBreathing()
        }
        NotificationCenter.default.addObserver(forName: .NSProcessInfoPowerStateDidChange, object: nil, queue: .main) { [weak self] _ in
            guard let self else { return }
            log("Low Power Mode \(self.lowPower ? "on: steady glow" : "off: breathing")")
            self.startBreathing()
            self.rebuildMenu()
        }
        PowerEvents.onClamshellChange = { [weak self] in self?.checkLid() }
        PowerEvents.start(
            willSleep: { [weak self] in self?.noteSleep() },
            poweringOn: { [weak self] in self?.notePowerOn("powering on") }
        )
    }

    private func noteSleep() {
        guard !macAsleep else { return }
        macAsleep = true
        Chime.stopEngine()
        darkNow()
        stopBreathing()
        if lidIsClosed() { lidWasClosed = true }
        log("Mac going to sleep")
    }

    private func notePowerOn(_ why: String) {
        guard macAsleep else { return }
        macAsleep = false
        log("Mac \(why)")
        if !lidIsClosed() {
            lidWasClosed = false
            lidOpened(why)
        }
    }

    // MARK: Menu

    /// Refills the one status menu in place. Replacing it with a new menu while it is open left the
    /// sliders updating labels in a menu nobody could see.
    private func rebuildMenu() {
        let menu = statusItem.menu ?? NSMenu()
        menu.removeAllItems()

        if backglowRunning {
            let warning = NSMenuItem(title: "Backglow is running. Quit it to use LidBreath.", action: nil, keyEquivalent: "")
            warning.isEnabled = false
            menu.addItem(warning)
            menu.addItem(.separator())
        }

        menu.addItem(checkbox(lowPower ? "Breathe (paused in Low Power Mode)" : "Breathe", enabled, #selector(toggleBreathing)))

        let sliderItem = NSMenuItem()
        sliderItem.view = makeSpeedSlider()
        menu.addItem(sliderItem)
        let brightnessItem = NSMenuItem()
        brightnessItem.view = makeBrightnessSlider()
        menu.addItem(brightnessItem)
        menu.addItem(checkbox("Low-CPU breathing (macOS fades)", efficientBreathing, #selector(toggleEfficient)))
        menu.addItem(checkbox(matchSteadyPower
            ? String(format: "Same power as steady glow (peak %.0f nits)", peakNits)
            : "Same power as steady glow", matchSteadyPower, #selector(toggleMatch)))
        menu.addItem(.separator())

        menu.addItem(checkbox("Chime when the lid opens", chimeOnLidOpen, #selector(toggleChime)))
        menu.addItem(startMenu())
        let test = NSMenuItem(title: "Play chime", action: #selector(playChime), keyEquivalent: "")
        test.target = self
        let volumeItem = NSMenuItem()
        volumeItem.view = makeVolumeSlider()
        menu.addItem(volumeItem)
        menu.addItem(test)
        menu.addItem(soundMenu())
        menu.addItem(.separator())

        let quit = NSMenuItem(title: "Quit (logo back to macOS)", action: #selector(quit), keyEquivalent: "q")
        quit.target = self
        menu.addItem(quit)

        menu.delegate = self
        if statusItem.menu !== menu { statusItem.menu = menu }
    }

    /// A menu row with a real checkbox (a box with a tick) rather than a bare checkmark.
    private func checkbox(_ title: String, _ on: Bool, _ action: Selector) -> NSMenuItem {
        let view = NSView(frame: NSRect(x: 0, y: 0, width: 300, height: 24))
        let box = NSButton(checkboxWithTitle: title, target: self, action: action)
        box.state = on ? .on : .off
        box.font = .menuFont(ofSize: 0)
        box.sizeToFit()
        box.frame.origin = NSPoint(x: 18, y: (24 - box.frame.height) / 2)
        view.frame.size.width = max(240, box.frame.maxX + 16)
        view.addSubview(box)
        let item = NSMenuItem()
        item.view = view
        return item
    }

    private func makeVolumeSlider() -> NSView {
        let view = NSView(frame: NSRect(x: 0, y: 0, width: 240, height: 52))
        volumeLabel = NSTextField(labelWithString: "")
        volumeLabel.frame = NSRect(x: 20, y: 28, width: 280, height: 18)
        volumeLabel.font = .menuFont(ofSize: 0)
        let slider = NSSlider(value: Double(Chime.volume), minValue: 0.05, maxValue: 1, target: self, action: #selector(volumeChanged(_:)))
        slider.frame = NSRect(x: 18, y: 4, width: 206, height: 22)
        slider.isContinuous = true
        view.addSubview(volumeLabel)
        view.addSubview(slider)
        updateVolumeLabel()
        return view
    }

    private func updateVolumeLabel() {
        volumeLabel?.stringValue = "Chime volume: \(Int((Chime.volume * 100).rounded()))% (ignores Mac volume)"
    }

    @objc private func volumeChanged(_ sender: NSSlider) {
        Chime.volume = Float(sender.doubleValue)
        updateVolumeLabel()
        // Preview when you let go of the slider.
        if NSApp.currentEvent?.type == .leftMouseUp { Chime.whenReady { Chime.play() } }
    }

    private var brightnessLabel: NSTextField!

    private func makeBrightnessSlider() -> NSView {
        let view = NSView(frame: NSRect(x: 0, y: 0, width: 240, height: 52))
        brightnessLabel = NSTextField(labelWithString: "")
        brightnessLabel.frame = NSRect(x: 20, y: 28, width: 280, height: 18)
        brightnessLabel.font = .menuFont(ofSize: 0)
        let slider = NSSlider(value: maxNits, minValue: 50, maxValue: highNits, target: self, action: #selector(brightnessChanged(_:)))
        slider.frame = NSRect(x: 18, y: 4, width: 206, height: 22)
        slider.isContinuous = true
        view.addSubview(brightnessLabel)
        view.addSubview(slider)
        updateBrightnessLabel()
        return view
    }

    private func updateBrightnessLabel() {
        var text = "Max brightness: \(Int(maxNits)) nits"
        if matchSteadyPower && matchedPeak < maxNits { text += " (using \(Int(matchedPeak)))" }
        brightnessLabel?.stringValue = text
    }

    @objc private func brightnessChanged(_ sender: NSSlider) {
        maxNits = (sender.doubleValue / 10).rounded() * 10
        updateBrightnessLabel()
    }

    private func makeSpeedSlider() -> NSView {
        let view = NSView(frame: NSRect(x: 0, y: 0, width: 240, height: 52))
        speedLabel = NSTextField(labelWithString: "")
        speedLabel.frame = NSRect(x: 20, y: 28, width: 210, height: 18)
        speedLabel.font = .menuFont(ofSize: 0)
        let slider = NSSlider(value: secondsPerBreath, minValue: 3, maxValue: 30, target: self, action: #selector(speedChanged(_:)))
        slider.frame = NSRect(x: 18, y: 4, width: 206, height: 22)
        slider.isContinuous = true
        view.addSubview(speedLabel)
        view.addSubview(slider)
        updateSpeedLabel()
        return view
    }

    private func updateSpeedLabel() {
        speedLabel?.stringValue = "Speed: \(Int(secondsPerBreath.rounded())) s per breath"
    }

    @objc private func speedChanged(_ sender: NSSlider) {
        secondsPerBreath = sender.doubleValue.rounded()
        updateSpeedLabel()
    }

    @objc private func toggleBreathing() {
        enabled.toggle()
        if enabled {
            startBreathing(fromDark: false)
        } else {
            stopBreathing()
            Logo.handBack(curve: macOSCurve)
        }
        // After the click finishes: the clicked checkbox lives in the menu being refilled.
        DispatchQueue.main.async { self.rebuildMenu() }
    }

    @objc private func toggleEfficient() {
        stopBreathing()
        efficientBreathing.toggle()
        if enabled && !lidWasClosed { startBreathing() }
        // After the click finishes: the clicked checkbox lives in the menu being refilled.
        DispatchQueue.main.async { self.rebuildMenu() }
    }

    @objc private func toggleMatch() {
        matchSteadyPower.toggle()
        updatePeak()
        log(matchSteadyPower ? "peak matched to steady glow" : "peak at full")
        // After the click finishes: the clicked checkbox lives in the menu being refilled.
        DispatchQueue.main.async { self.rebuildMenu() }
    }

    /// When the lid-open glow and chime begin.
    private func startMenu() -> NSMenuItem {
        let item = NSMenuItem(title: "Lid opens: start " + (startAfterLogin ? "after login" : "when the screen lights"),
                              action: nil, keyEquivalent: "")
        let sub = NSMenu()
        for (title, afterLogin) in [("When the screen lights", false), ("After you log in", true)] {
            let choice = NSMenuItem(title: title, action: #selector(pickStart(_:)), keyEquivalent: "")
            choice.target = self
            choice.representedObject = afterLogin
            choice.state = afterLogin == startAfterLogin ? .on : .off
            sub.addItem(choice)
        }
        item.submenu = sub
        return item
    }

    @objc private func pickStart(_ sender: NSMenuItem) {
        startAfterLogin = sender.representedObject as? Bool ?? false
        log("lid opens: start \(startAfterLogin ? "after login" : "when the screen lights")")
        rebuildMenu()
    }

    @objc private func toggleChime() {
        chimeOnLidOpen.toggle()
        // After the click finishes: the clicked checkbox lives in the menu being refilled.
        DispatchQueue.main.async { self.rebuildMenu() }
    }

    @objc private func chooseSound() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.audio]
        panel.message = "Choose a sound for when the lid opens. Short sounds work best: longer files play their first \(Int(Chime.maxSeconds)) seconds."
        NSApp.activate(ignoringOtherApps: true)
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            try Chime.useSound(from: url)
            log("lid-open sound set to \(url.lastPathComponent)")
            Chime.whenReady { Chime.play() }
        } catch {
            log("couldn't use that sound: \(error.localizedDescription)")
        }
        rebuildMenu()
    }

    /// "Sound: <name>" with the Mac's built-in sounds and "Choose a file…".
    private func soundMenu() -> NSMenuItem {
        let current = Chime.customSoundName ?? Chime.systemSoundName
        let item = NSMenuItem(title: "Sound: \(current)", action: nil, keyEquivalent: "")
        let sub = NSMenu()
        if let custom = Chime.customSoundName {
            let mine = NSMenuItem(title: custom, action: nil, keyEquivalent: "")
            mine.state = .on
            if let secs = Chime.soundSeconds, secs > Chime.maxSeconds {
                mine.title += " (plays the first \(Int(Chime.maxSeconds)) s)"
            }
            sub.addItem(mine)
            sub.addItem(.separator())
        }
        for name in Chime.systemSounds {
            let s = NSMenuItem(title: name, action: #selector(pickSystemSound(_:)), keyEquivalent: "")
            s.target = self
            s.representedObject = name
            s.state = (Chime.customSoundName == nil && name == Chime.systemSoundName) ? .on : .off
            sub.addItem(s)
        }
        sub.addItem(.separator())
        let file = NSMenuItem(title: "Choose a file… (short sounds work best)", action: #selector(chooseSound), keyEquivalent: "")
        file.target = self
        sub.addItem(file)
        item.submenu = sub
        return item
    }

    @objc private func pickSystemSound(_ sender: NSMenuItem) {
        guard let name = sender.representedObject as? String else { return }
        Chime.useSystemSound(name)
        Chime.whenReady { Chime.play() }
        rebuildMenu()
    }

    @objc private func playChime() {
        Chime.whenReady { Chime.play() }
    }

    @objc private func quit() {
        NSApp.terminate(nil)
    }
}

extension AppDelegate: NSMenuDelegate {
    func menuWillOpen(_ menu: NSMenu) {
        // Picks up Backglow being quit or opened since the menu was last built.
        rebuildMenu()
        if enabled && breathTimer == nil && !backglowRunning && !lidWasClosed { startBreathing(fromDark: false) }
    }
}

// MARK: - Lid and power

let rootDomain = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("IOPMrootDomain"))

/// Whether the Mac's own screen is lit (awake and showing an image).
func builtInScreenIsOn() -> Bool {
    var ids = [CGDirectDisplayID](repeating: 0, count: 16)
    var count: UInt32 = 0
    guard CGGetOnlineDisplayList(16, &ids, &count) == .success else { return false }
    return ids.prefix(Int(count)).contains { CGDisplayIsBuiltin($0) != 0 && CGDisplayIsAsleep($0) == 0 && CGDisplayIsActive($0) != 0 }
}

/// Whether the login window or lock screen is showing (macOS fades are not sent then).
func screenLocked() -> Bool {
    guard let d = CGSessionCopyCurrentDictionary() as? [String: Any] else { return true }
    return (d["CGSSessionScreenIsLocked"] as? Bool) ?? false
}

func lidIsClosed() -> Bool {
    let value = IORegistryEntryCreateCFProperty(rootDomain, "AppleClamshellState" as CFString, kCFAllocatorDefault, 0)?
        .takeRetainedValue()
    return (value as? Bool) ?? false
}

/// IOKit power messages arrive earlier than NSWorkspace's wake notification. Sleep messages must be
/// acknowledged with IOAllowPowerChange or the Mac waits up to 30 s before sleeping.
enum PowerEvents {
    private static var port: io_connect_t = 0
    private static var onWillSleep: () -> Void = {}
    private static var onPoweringOn: () -> Void = {}

    static var onClamshellChange: () -> Void = {}
    private static var clamshellNotifier: io_object_t = 0
    private static var clamshellPort: IONotificationPortRef?

    static func start(willSleep: @escaping () -> Void, poweringOn: @escaping () -> Void) {
        onWillSleep = willSleep
        onPoweringOn = poweringOn
        // The lid sensor's message (kIOPMMessageClamshellStateChange) arrives the moment the lid
        // closes, well before the sleep messages; the 0.2 s poll stays as a backup.
        clamshellPort = IONotificationPortCreate(kIOMainPortDefault)
        if let clamshellPort {
            IONotificationPortSetDispatchQueue(clamshellPort, .main)
            IOServiceAddInterestNotification(clamshellPort, rootDomain, kIOGeneralInterest, { _, _, messageType, _ in
                if messageType == 0xE003_4100 { PowerEvents.onClamshellChange() }
            }, nil, &clamshellNotifier)
        }
        var notifyPort: IONotificationPortRef?
        var notifier: io_object_t = 0
        port = IORegisterForSystemPower(nil, &notifyPort, { _, _, messageType, argument in
            switch messageType {
            case 0xE000_0270:  // kIOMessageCanSystemSleep
                IOAllowPowerChange(PowerEvents.port, Int(bitPattern: argument))
            case 0xE000_0280:  // kIOMessageSystemWillSleep
                PowerEvents.onWillSleep()
                IOAllowPowerChange(PowerEvents.port, Int(bitPattern: argument))
            case 0xE000_0320:  // kIOMessageSystemWillPowerOn
                PowerEvents.onPoweringOn()
            default:
                break
            }
        }, &notifier)
        if port != 0, let notifyPort {
            IONotificationPortSetDispatchQueue(notifyPort, .main)
        } else {
            log("early power events unavailable; using wake notifications")
        }
    }
}

// MARK: - Main

// LidBreath --play-chime: play the chime once at the saved volume and exit (for testing).
if CommandLine.arguments.contains("--play-chime") {
    Chime.whenReady { Chime.play() }
    let wait = min(Chime.soundSeconds ?? 3, Chime.maxSeconds) + 2
    DispatchQueue.main.asyncAfter(deadline: .now() + wait) { exit(0) }
    RunLoop.main.run()
}

let app = NSApplication.shared
let delegate = AppDelegate()
app.delegate = delegate

// Hand the logo back even when stopped from Terminal or by a logout.
var signalSources: [DispatchSourceSignal] = []
for sig in [SIGTERM, SIGINT, SIGHUP] {
    signal(sig, SIG_IGN)
    let source = DispatchSource.makeSignalSource(signal: sig, queue: .main)
    source.setEventHandler {
        delegate.handBack()
        exit(0)
    }
    source.resume()
    signalSources.append(source)
}

app.run()
