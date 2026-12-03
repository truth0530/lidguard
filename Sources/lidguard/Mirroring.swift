import CoreGraphics

/// Display mirroring on/off for the "미러링 켜기/끄기" button.
/// Uses the online display list, not NSScreen: while mirrored, two monitors
/// show up as one NSScreen, which would grey the button out and leave no way back.
enum Mirroring {
    static func onlineDisplays() -> [CGDirectDisplayID] {
        var ids = [CGDirectDisplayID](repeating: 0, count: 16)
        var count: UInt32 = 0
        guard CGGetOnlineDisplayList(16, &ids, &count) == .success else { return [] }
        return Array(ids.prefix(Int(count)))
    }

    /// The button is usable only with two or more monitors connected.
    static func available() -> Bool { onlineDisplays().count >= 2 }

    static func isMirroring() -> Bool {
        onlineDisplays().contains { CGDisplayIsInMirrorSet($0) != 0 }
    }

    private static var onChange: (() -> Void)?

    /// Calls `handler` on the main thread whenever displays are reconfigured,
    /// including mirroring switched from System Settings or another app.
    static func observeChanges(_ handler: @escaping () -> Void) {
        onChange = handler
        CGDisplayRegisterReconfigurationCallback({ _, flags, _ in
            if flags.contains(.beginConfigurationFlag) { return }
            DispatchQueue.main.async { Mirroring.onChange?() }
        }, nil)
    }

    /// Mirroring on: every other display mirrors the main display.
    /// Mirroring off: all displays go back to extended.
    @discardableResult
    static func toggle() -> Bool {
        let displays = onlineDisplays()
        guard displays.count >= 2 else { return false }
        let main = CGMainDisplayID()
        let turnOff = isMirroring()
        var config: CGDisplayConfigRef?
        guard CGBeginDisplayConfiguration(&config) == .success else { return false }
        for display in displays where display != main {
            _ = CGConfigureDisplayMirrorOfDisplay(config, display, turnOff ? kCGNullDirectDisplay : main)
        }
        return CGCompleteDisplayConfiguration(config, .permanently) == .success
    }
}
