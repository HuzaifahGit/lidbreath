import AppKit
import CoreGraphics
import ObjectiveC

/// Controls the glowing Apple logo on the back of the MacBook Pro lid.
///
/// Uses macOS's private brightness service (BrightnessSystemClient in CoreBrightness), which any app
/// can talk to without a password. Found by testing on a 2026 MacBook Pro (macOS 27.2):
/// - `LEBacklightMode`: 0 = off, 2 = on. macOS saves it across restarts.
/// - `LEPWMBrightnessNitsMapping`: screen brightness -> logo nits curve. A flat curve sets one level.
///   A new curve only takes effect on the next screen-brightness update, so after setting it we
///   re-set the screen to its own current brightness (a "nudge" you can't see). macOS then slides
///   the logo to the new level over about a second.
/// - `LEPWMFactorFadeDuration`: fade override; 0 hands fades back to macOS.
enum Logo {
    private static let client: NSObject? = {
        _ = dlopen("/System/Library/PrivateFrameworks/CoreBrightness.framework/CoreBrightness", RTLD_NOW)
        return (NSClassFromString("BrightnessSystemClient") as? NSObject.Type)?.init()
    }()
    private static let getSelector = NSSelectorFromString("copyPropertyForKey:")
    private static let setSelector = NSSelectorFromString("setProperty:forKey:")

    private typealias GetScreen = @convention(c) (UInt32, UnsafeMutablePointer<Float>) -> Int32
    private typealias SetScreen = @convention(c) (UInt32, Float) -> Int32
    private static let displayServices = dlopen("/System/Library/PrivateFrameworks/DisplayServices.framework/DisplayServices", RTLD_NOW)
    private static let getScreen: GetScreen? = dlsym(displayServices, "DisplayServicesGetBrightness").map { unsafeBitCast($0, to: GetScreen.self) }
    private static let setScreen: SetScreen? = dlsym(displayServices, "DisplayServicesSetBrightness").map { unsafeBitCast($0, to: SetScreen.self) }

    static var isAvailable: Bool { client != nil && getScreen != nil && setScreen != nil && copy("LEPWMState") != nil }

    /// macOS's default screen-to-logo curve (as read from macOS). Used if the curve found at launch
    /// looks like another app's flat override rather than macOS's own.
    static let appleCurve: [[Double]] = [
        [0, 0], [0.1000000014901161, 12.5], [16.84000015258789, 12.5], [34.11999893188477, 28.6200008392334],
        [50, 45.36999893188477], [69.11000061035156, 65.51999664306641], [140, 150], [300, 300],
        [600, 1000], [3.402823466385289e+38, 1000],
    ]

    static func copy(_ key: String) -> Any? {
        client?.perform(getSelector, with: key as NSString)?.takeRetainedValue()
    }

    @discardableResult
    static func set(_ value: Any, _ key: String) -> Bool {
        guard let client, let imp = class_getMethodImplementation(type(of: client), setSelector) else { return false }
        // setProperty:forKey: returns a BOOL, so call it with its real signature.
        typealias SetFn = @convention(c) (AnyObject, Selector, AnyObject, AnyObject) -> Bool
        return unsafeBitCast(imp, to: SetFn.self)(client, setSelector, value as AnyObject, key as NSString)
    }

    static func currentCurve() -> [[Double]]? {
        guard let rows = copy("LEPWMBrightnessNitsMapping") as? [[NSNumber]] else { return nil }
        return rows.map { $0.map(\.doubleValue) }
    }

    static func setCurve(_ curve: [[Double]]) {
        let rows = curve.map { $0.map { NSNumber(value: Float($0)) } as NSArray } as NSArray
        set(rows, "LEPWMBrightnessNitsMapping")
        nudgeScreen()
    }

    /// Holds the logo at one level (nits), whatever the screen brightness.
    static func setLevel(_ nits: Double) {
        setCurve([[0, nits], [3.402823466385289e+38, nits]])
    }

    static func setOn(_ on: Bool) {
        set(NSNumber(value: on ? 2 : 0), "LEBacklightMode")
    }

    static var isOn: Bool { (copy("LEBacklightMode") as? NSNumber)?.intValue != 0 }

    /// The screen's brightness in nits, as the logo controller sees it.
    static var displayNits: Double? {
        ((copy("LEPWMState") as? [String: Any])?["DisplayNits"] as? NSNumber)?.doubleValue
    }

    /// The level a curve gives the logo at a screen brightness (straight lines between points).
    static func level(on curve: [[Double]], atScreen x: Double) -> Double {
        guard let first = curve.first, x > first[0] else { return curve.first?[1] ?? 0 }
        for (a, b) in zip(curve, curve.dropFirst()) where x <= b[0] {
            return a[1] + (b[1] - a[1]) * (x - a[0]) / (b[0] - a[0])
        }
        return curve.last?[1] ?? 0
    }

    static var nits: Double? {
        ((copy("LEPWMState") as? [String: Any])?["FinalNits"] as? NSNumber)?.doubleValue
    }

    /// Re-sets the screen to its current brightness so macOS applies a new logo curve.
    /// Reads it fresh every time, so it never undoes a change you just made to the screen.
    static func nudgeScreen() {
        guard let getScreen, let setScreen else { return }
        let display = CGMainDisplayID()
        var level: Float = 0
        if getScreen(display, &level) == 0 { _ = setScreen(display, level) }
    }

    /// Gives the logo back to macOS: on, Apple's curve, macOS's own fades.
    static func handBack(curve: [[Double]]) {
        setCurve(curve)
        setOn(true)
        set(NSNumber(value: Float(0)), "LEPWMFactorFadeDuration")
        nudgeScreen()
    }
}
