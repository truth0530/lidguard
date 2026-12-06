import AppKit

/// Borderless panel that drops down under the menu bar icon.
/// It can take keyboard focus (segmented controls, checkboxes) even though it has no title bar.
final class DropPanel: NSPanel {
    var onEscape: (() -> Void)?
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { true }
    override func cancelOperation(_ sender: Any?) { onEscape?() }
}

/// What the menu bar icon shows.
enum StatusIconState: Equatable {
    case idle          // sleep is normal
    case closedLid     // lid-closed mode is holding the Mac awake
    case openOnly      // only the lid-open mode is running
    case waiting       // waiting for power (unlimited closed mode on battery)
    case autoStopped   // stopped by heat or low battery
    case netDown       // no internet; the network keeper is reconnecting

    var symbol: String {
        switch self {
        case .idle: return "moon"
        case .closedLid: return "moon.fill"
        case .openOnly: return "sun.max.fill"
        case .waiting: return "powerplug"
        case .autoStopped: return "exclamationmark.triangle.fill"
        case .netDown: return "wifi.exclamationmark"
        }
    }

    var tip: String {
        switch self {
        case .idle: return "lidguard · 꺼짐"
        case .closedLid: return "lidguard · 뚜껑을 닫아도 켜져 있음"
        case .openOnly: return "lidguard · 뚜껑이 열렸을 때만 켜져 있음"
        case .waiting: return "lidguard · 전원을 기다리는 중"
        case .autoStopped: return "lidguard · 과열이나 배터리 부족으로 자동 해제됨"
        case .netDown: return "lidguard · 인터넷 끊김, 다시 잇는 중"
        }
    }

    func image() -> NSImage? {
        let image = NSImage(systemSymbolName: symbol, accessibilityDescription: tip)
        image?.isTemplate = true  // follows light/dark menu bar
        return image
    }
}
