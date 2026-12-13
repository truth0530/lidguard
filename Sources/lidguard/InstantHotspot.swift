import AppKit
import ApplicationServices

/// The Wi-Fi pane exposes a custom Connect action on the name, with a
/// separate sibling identifying it as a Personal Hotspot. Never press an
/// arbitrary Wi-Fi row, the radio switch, or an on-screen coordinate.
enum InstantHotspot {
    static var flag: String { NetGuard.dir + "/net_instant_hotspot" }
    static var enabled: Bool { FileManager.default.fileExists(atPath: flag) }
    static var trusted: Bool { !NetGuard.fakeWifi && getuid() != 0 && AXIsProcessTrusted() }
    static var available: Bool {
        enabled && (NetGuard.fakeWifi ? NetGuard.env["LIDGUARD_FAKE_AX"] != nil : trusted)
    }

    static func configure(_ on: Bool) throws {
        NetGuard.ensureDir()
        if on {
            try Data("enabled\n".utf8).write(to: URL(fileURLWithPath: flag), options: .atomic)
        } else if enabled {
            try FileManager.default.removeItem(atPath: flag)
        }
    }

    /// Only on explicit setup, never from the poll loop or root watchdog.
    static func requestPermission() {
        guard enabled, !NetGuard.fakeWifi, getuid() != 0, !trusted else { return }
        let key = kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String
        _ = AXIsProcessTrustedWithOptions([key: true] as CFDictionary)
    }

    enum Result: String { case ready, pressed, unavailable, missing, cancelled, uncertain }
    private static let settingsID = "com.apple.systempreferences"
    private static let wifiURL = URL(string: "x-apple.systempreferences:com.apple.wifi-settings-extension")!
    private static let actionLabels: Set<String> = ["연결", "Connect", "Join"]
    struct Row {
        let name: String
        let marker: String
        let actions: [String]
    }
    /// Fail closed on a duplicate, a disabled control or a different action.
    static func match(_ rows: [Row], phone: String) -> (row: Int, action: Int)? {
        let exact = rows.indices.filter { rows[$0].name == phone && rows[$0].marker == "wifi-network-\(phone)-hotspot" }
        guard exact.count == 1, let i = exact.first else { return nil }
        let options = rows[i].actions.indices.filter { actionLabels.contains(rows[i].actions[$0]) }
        guard options.count == 1, let j = options.first else { return nil }
        return (i, j)
    }

    private static func value(_ e: AXUIElement, _ key: String) -> CFTypeRef? {
        var v: CFTypeRef?
        guard AXUIElementCopyAttributeValue(e, key as CFString, &v) == .success else { return nil }
        return v
    }
    private static func children(_ e: AXUIElement) -> [AXUIElement] {
        value(e, kAXChildrenAttribute) as? [AXUIElement] ?? []
    }
    private static func identifier(_ e: AXUIElement) -> String {
        value(e, kAXIdentifierAttribute) as? String ?? ""
    }
    private static func text(_ e: AXUIElement) -> String? {
        guard value(e, kAXRoleAttribute) as? String == kAXStaticTextRole else { return nil }
        return value(e, kAXValueAttribute) as? String
    }
    private struct Target {
        let element: AXUIElement
        let action: String
    }
    private static func find(in app: AXUIElement, phone: String, deadline: TimeInterval, issue: inout String) -> Target? {
        issue = "settings-window-unavailable"
        guard let windows = value(app, kAXWindowsAttribute) as? [AXUIElement],
              let window = windows.first(where: { identifier($0) == "Main" }) else { return nil }
        if children(window).contains(where: { value($0, kAXRoleAttribute) as? String == "AXSheet" }) {
            issue = "settings-dialog-open"
            return nil
        }
        issue = "settings-tree-timeout"
        var markers = 0
        var queue = [window]
        var index = 0
        var rows: [Row] = []
        var targets: [(AXUIElement, [String])] = []
        var hasWiFi = false
        while index < queue.count && index < 90 {
            guard ProcessInfo.processInfo.systemUptime < deadline else { return nil }
            let parent = queue[index]
            index += 1
            let items = children(parent)
            if items.contains(where: { identifier($0) == "wifi-power" }) { hasWiFi = true }
            if items.contains(where: { identifier($0) == "wifi-current-network-name" && text($0) == phone }) {
                issue = "settings-already-on-phone"
                return nil
            }
            // Only inspect the Personal Hotspot group. SwiftUI exposes its
            // rows as flat siblings: name, optional security icon, hotspot icon.
            for i in items.indices where identifier(items[i]) == "wifi-network-\(phone)-hotspot" {
                markers += 1
                guard i > 0 else { continue }
                var j = i - 1
                if j > 0 && identifier(items[j]) == "wifi-network-\(phone)-secure" { j -= 1 }
                let e = items[j]
                guard text(e) == phone, value(e, kAXEnabledAttribute) as? Bool != false else { continue }
                var raw: CFArray?
                guard AXUIElementCopyActionNames(e, &raw) == .success, let names = raw as? [String] else { continue }
                let labels: [String] = names.map { name in
                    var label: CFString?
                    _ = AXUIElementCopyActionDescription(e, name as CFString, &label)
                    return (label as String?) ?? name
                }
                rows.append(Row(name: phone, marker: identifier(items[i]), actions: labels))
                targets.append((e, names))
            }
            // Do not descend into the sidebar, menus, sheets, or controls.
            for item in items {
                let role = value(item, kAXRoleAttribute) as? String ?? ""
                if ["AXSplitGroup", "AXScrollArea", "AXGroup", "AXUnknown"].contains(role) {
                    queue.append(item)
                }
            }
        }
        guard index == queue.count else { issue = "settings-tree-limit"; return nil }
        guard hasWiFi else { issue = "wifi-pane-unavailable"; return nil }
        guard markers == 1 else {
            issue = markers == 0 ? "phone-not-listed" : "ambiguous-phone"
            return nil
        }
        guard let choice = match(rows, phone: phone) else {
            issue = rows.isEmpty ? "phone-row-not-actionable" : "connect-action-not-unique"
            return nil
        }
        let target = targets[choice.row]
        return Target(element: target.0, action: target.1[choice.action])
    }

    /// Keep AX work off the main thread. A failed or ambiguous press may
    /// already be in flight, so the caller checks the actual route next.
    static func select(inspectOnly: Bool = false, stillNeeded: () -> Bool) -> Result {
        guard trusted, inspectOnly || enabled else { return .unavailable }
        let workspace = NSWorkspace.shared
        let previous = workspace.frontmostApplication
        let wasOpen = NSRunningApplication.runningApplications(withBundleIdentifier: settingsID).first
        let previousWindows = wasOpen.flatMap {
            value(AXUIElementCreateApplication($0.processIdentifier), kAXWindowsAttribute) as? [AXUIElement]
        }
        let createdWindow = wasOpen == nil || previousWindows?.isEmpty == true
        let phone = NetGuard.hotspotSSID
        let deadline = ProcessInfo.processInfo.systemUptime + 15
        var settings: NSRunningApplication?
        defer {
            // Never close an existing window or take focus from a third app.
            if !inspectOnly, let settings, settings.isActive, previous?.bundleIdentifier != settingsID {
                if createdWindow { _ = settings.hide() }
                if let previous, !previous.isTerminated { _ = previous.activate(options: []) }
            }
        }
        guard workspace.open(wifiURL) else {
            NetGuard.log("instant hotspot cause=settings-open-failed")
            return .unavailable
        }
        var issue = "settings-not-running"
        var lastIssue = issue
        repeat {
            if let running = NSRunningApplication.runningApplications(withBundleIdentifier: settingsID).first {
                settings = running
                let app = AXUIElementCreateApplication(running.processIdentifier)
                AXUIElementSetMessagingTimeout(app, 0.6)
                if let target = find(in: app, phone: phone, deadline: deadline, issue: &issue) {
                    if inspectOnly { return .ready }
                    guard enabled, stillNeeded(), trusted else { return .cancelled }
                    guard let fresh = find(in: app, phone: phone, deadline: deadline, issue: &issue),
                          CFEqual(fresh.element, target.element), fresh.action == target.action,
                          text(fresh.element) == phone else { return .cancelled }
                    guard enabled, trusted, stillNeeded() else { return .cancelled }
                    let result = AXUIElementPerformAction(fresh.element, fresh.action as CFString)
                    if result != .success { NetGuard.log("instant hotspot cause=action-uncertain ax=\(result.rawValue)") }
                    return result == .success ? .pressed : .uncertain
                }
            }
            if issue != "settings-tree-timeout" { lastIssue = issue }
            if !inspectOnly && (!enabled || !trusted || !stillNeeded()) { return .cancelled }
            Thread.sleep(forTimeInterval: 0.45)
        } while ProcessInfo.processInfo.systemUptime < deadline
        NetGuard.log("instant hotspot cause=\(lastIssue) final=\(issue)")
        return .missing
    }
}

extension NetGuard {
    private static var nextSettingsAttempt = Date.distantPast
    private static var discoveryMisses = 0
    static var settingsReady: Bool { Date() >= nextSettingsAttempt }
    static func discoveryDelay(misses: Int) -> Int {
        switch misses {
        case ...1: return 15
        case 2: return 30
        default: return 90
        }
    }

    /// nil means no press was issued. Once we request a connection, do
    /// not race the system with a second SSID join while DHCP settles.
    static func activatePhone(reason: String, recovery: Recovery? = nil,
                              expected: Snapshot? = nil, cancelled: () -> Bool = { false }) -> Bool? {
        let manual = reason == "manual-hotspot"
        guard InstantHotspot.available, manual || settingsReady else { return nil }
        let before = expected ?? snapshot()
        // The OS may have finished a join after the recovery probe.
        if recovery != nil && before.online && !before.isHotspot { return false }
        if before.isHotspot { return before.online ? true : nil }
        let linkWasUp = recovery.map { linkActive($0.dev) == true } ?? false
        if !manual {
            guard ranking().contains(hotspotSSID) else { return nil }
            if before.online && (!before.onWifi || before.ssid == nil || before.ssid == activePin()) {
                return false
            }
        }
        let stillNeeded = {
            guard InstantHotspot.enabled, manual || ranking().contains(hotspotSSID) else { return false }
            if !manual, !fakeWifi, UserDefaults.standard.object(forKey: netAutoSwitchKey) as? Bool == false { return false }
            let (iface, router) = primaryRoute()
            guard iface == (before.onWifi ? before.wifiDevice : nil), router == before.router else { return false }
            if let recovery, !linkWasUp, linkActive(recovery.dev) == true { return false }
            if let actual = currentSSID(), actual == hotspotSSID || (before.onWifi && actual != before.ssid) { return false }
            if !manual, let name = before.ssid, activePin() == name, before.online { return false }
            return true
        }
        // When offline the existing recovery check has already waited for
        // changes in link/route. Recheck after opening the pane, too.
        guard !cancelled(), stillNeeded() else { return false }
        let started = ProcessInfo.processInfo.systemUptime
        let result: InstantHotspot.Result
        if fakeWifi {
            guard let fake = env["LIDGUARD_FAKE_AX"] else { return nil }
            result = InstantHotspot.Result(rawValue: fake) ?? .missing
        } else {
            result = InstantHotspot.select { !cancelled() && stillNeeded() }
        }
        log("instant hotspot settings reason=\(reason) result=\(result.rawValue)")
        switch result {
        case .cancelled:
            log("instant hotspot cause=state-or-control-changed")
            nextSettingsAttempt = Date().addingTimeInterval(15)
            return false
        case .pressed, .uncertain:
            discoveryMisses = 0
            nextSettingsAttempt = Date().addingTimeInterval(90)
        default:
            discoveryMisses += 1
            let delay = discoveryDelay(misses: discoveryMisses)
            nextSettingsAttempt = Date().addingTimeInterval(Double(delay))
            log("instant hotspot no action sent, discovery retry in \(delay)s")
            return nil
        }
        // With the lid closed, Settings can spend 20s enabling the phone
        // before a route appears. Allow time for DHCP and the internet check.
        let until = ProcessInfo.processInfo.systemUptime + Double(intEnv("LIDGUARD_NET_INSTANT_WAIT", 35))
        repeat {
            let now = snapshot()
            if now.isHotspot && now.online {
                lastKeeperJoin = (hotspotSSID, Date())
                failedUntil[hotspotSSID] = nil
                log("instant hotspot verified: phone and internet elapsed=\(Int(ProcessInfo.processInfo.systemUptime - started))s")
                return true
            }
            if cancelled() || ProcessInfo.processInfo.systemUptime >= until {
                let cause = cancelled() ? "cancelled" : (now.isHotspot ? "phone-no-internet" : "phone-route-missing")
                log("instant hotspot unconfirmed: no second join cause=\(cause) online=\(now.online)")
                return false
            }
            Thread.sleep(forTimeInterval: 1)
        } while true
    }
}
