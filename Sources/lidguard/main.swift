import AppKit
import Foundation
import CoreLocation

/// Root-owned watchdog state (/var/run/lidguard). The GUI only reads it.
private let stateDir = Watchdog.stateDir
private let watchdogPidPath = "\(stateDir)/lidguard_watchdog.pid"
private let watchdogLogPath = "\(stateDir)/lidguard_watchdog.log"
private let heartbeatPath = "\(stateDir)/lidguard_heartbeat"
private let uiStatePath = "\(stateDir)/lidguard_ui"
private let lastRevertPath = "\(stateDir)/lidguard_last_revert"
/// User-owned requests (stop, new deadline) and the open-lid state, mode 700.
/// Other tools (for example a voice assistant) write requests here.
private let requestDir: String = testOverride("LIDGUARD_REQUEST_DIR")
    ?? (NSHomeDirectory() as NSString).appendingPathComponent("Library/Application Support/lidguard")
private let stopPath = "\(requestDir)/\(RequestFiles.stop)"
private let openRequestPath = "\(requestDir)/\(RequestFiles.openUntil)"
private let openStatePath = "\(requestDir)/\(RequestFiles.openState)"
/// 1.5.5 and older kept everything in /tmp. Used only to stop such a session.
private let legacyPidPath = "/tmp/lidguard_watchdog.pid"
private let legacyStopPath = "/tmp/lidguard_stop"
private let lastUpdateCheckKey = "lastUpdateCheck"
private let acOnlyKey = "acOnly"
// Just wide enough for the time buttons; no empty gap left of "끔".
private let windowWidth: CGFloat = 400
private let keepDisplayOnKey = "keepDisplayOn"  // lid-open mode
private let keepDisplayOnClosedKey = "keepDisplayOnClosed"  // lid-closed mode
private let updateCheckInterval: TimeInterval = 24 * 60 * 60

private let closedDurations: [Int] = [0, 15 * 60, 30 * 60, 60 * 60, 2 * 60 * 60, 4 * 60 * 60]
private let closedLabels = ["끔", "15분", "30분", "1시간", "2시간", "4시간"]
/// The 7th closed-lid segment: 무한 with 전원 연결 시만 (unplugging always ends it),
/// otherwise 6시간. The segment count never changes.
private let closedUnlimitedLabel = "무한"
private let closedLongLabel = "6시간"
private let closedLongSeconds = 6 * 60 * 60
private let openDurations: [Int] = [0, 15 * 60, 30 * 60, 60 * 60, 2 * 60 * 60, 4 * 60 * 60, -1]
private let openLabels = ["끔", "15분", "30분", "1시간", "2시간", "4시간", "무한"]


@discardableResult
private func adminShell(_ command: String) -> (Bool, String) {
    let result = runTool("/usr/bin/osascript", ["-e", "do shell script \(appleQuote(command)) with administrator privileges"])
    return (result.status == 0, result.output)
}

/// Closed-lid watchdog liveness: pid check (EPERM = alive root process) or a fresh heartbeat.
private func watchdogAlive() -> Bool {
    if let pid = readPidFile(watchdogPidPath), pidAlive(pid) { return true }
    guard let raw = try? String(contentsOfFile: heartbeatPath, encoding: .utf8),
          let ts = Int(raw.trimmingCharacters(in: .whitespacesAndNewlines)) else {
        return false
    }
    return nowEpoch() - ts < 8
}

private func watchdogPidAlive() -> Bool {
    guard let pid = readPidFile(watchdogPidPath) else { return false }
    return pidAlive(pid)
}

private func lidClosed() -> Bool { readLidState() == .closed }

private func fmtDuration(_ seconds: Int) -> String {
    let s = max(0, seconds)
    let h = s / 3600
    let m = (s % 3600) / 60
    let sec = s % 60
    if h > 0 { return String(format: "%d시간 %d분 %02d초", h, m, sec) }
    if m > 0 { return String(format: "%d분 %02d초", m, sec) }
    return String(format: "%d초", sec)
}

private func ensureRequestDir() {
    try? FileManager.default.createDirectory(atPath: requestDir, withIntermediateDirectories: true,
                                             attributes: [.posixPermissions: 0o700])
    chmod(requestDir, 0o700)
}

private func legacyWatchdogAlive() -> Bool {
    guard let pid = readPidFile(legacyPidPath) else { return false }
    return pidAlive(pid)
}


/// Watchdog writes `<epoch> <reason>` whenever it restores sleep.
private func readLastRevert() -> (epoch: Int, reason: String)? {
    guard let raw = try? String(contentsOfFile: lastRevertPath, encoding: .utf8) else { return nil }
    let parts = raw.trimmingCharacters(in: .whitespacesAndNewlines).split(separator: " ", maxSplits: 1)
    guard parts.count == 2, let epoch = Int(parts[0]) else { return nil }
    return (epoch, String(parts[1]))
}

/// closed_until from the running watchdog, so a relaunched app can show the countdown.
private func readWatchdogClosedUntil() -> Int? {
    guard let raw = try? String(contentsOfFile: uiStatePath, encoding: .utf8) else { return nil }
    for line in raw.split(separator: "\n") where line.hasPrefix("closed_until=") {
        return Int(line.dropFirst("closed_until=".count)).flatMap { $0 > 0 ? $0 : nil }
    }
    return nil
}

private func readWatchdogFlag(_ line: String) -> Bool {
    guard let raw = try? String(contentsOfFile: uiStatePath, encoding: .utf8) else { return false }
    return raw.split(separator: "\n").contains(Substring(line))
}

/// Status line for a watchdog revert reason.
private func revertMessage(_ reason: String, at epoch: Int) -> (String, NSColor) {
    if reason.hasPrefix("thermal") {
        return ("과열이 감지돼 자동으로 해제했습니다 · \(clockText(epoch))", .systemOrange)
    }
    if reason.hasPrefix("battery-low") {
        return ("배터리 \(lowBatteryPercent)% 이하라 자동으로 해제했습니다 · \(clockText(epoch))", .systemOrange)
    }
    return ("해제됨 · 시간이 끝나 잠자기로 돌아갔습니다 · \(clockText(epoch))", .secondaryLabelColor)
}

private let clockFormatter: DateFormatter = {
    let formatter = DateFormatter()
    formatter.locale = Locale(identifier: "ko_KR")
    formatter.dateFormat = "a h:mm"
    return formatter
}()

private func clockText(_ epoch: Int) -> String {
    clockFormatter.string(from: Date(timeIntervalSince1970: TimeInterval(epoch)))
}

/// A plain label that acts like a link: pointing-hand cursor, click handler.
final class LinkLabel: NSTextField {
    var onClick: (() -> Void)?

    override func mouseDown(with event: NSEvent) {
        onClick?()
    }

    override func resetCursorRects() {
        addCursorRect(bounds, cursor: .pointingHand)
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    var window: DropPanel?
    private var statusItem: NSStatusItem?
    private var outsideClickMonitor: Any?
    private var lastIconState: StatusIconState?
    private var lastOutsideHide: TimeInterval = 0
    var closedCard: NSView?
    var openCard: NSView?
    var closedAccent: NSView?
    var openAccent: NSView?
    var closedHint: NSTextField?
    var closedLiveNote: NSTextField?
    var openHint: NSTextField?
    var closedBadge: NSTextField?
    var openBadge: NSTextField?
    var closedRemain: NSTextField?
    var openRemain: NSTextField?
    var closedSeg: NSSegmentedControl?
    var openSeg: NSSegmentedControl?
    var acOnlyCheck: NSButton?
    private var keepDisplayOnCheck: NSButton?  // lid-open mode
    private var keepDisplayOnClosedCheck: NSButton?  // lid-closed mode
    private var mirrorButton: NSButton?
    /// Network keeper (1.9.2): runs while the app is open.
    let netKeeper = NetKeeper()
    var netStatusLabel: NSTextField?
    var netAutoCheck: NSButton?
    var netSwitchPopup: NSPopUpButton?
    var netKeepCandidate: String?
    var netKeepMenuKey = ""
    var rankingController: NetRankingWindowController?
    var locationManager: CLLocationManager?
    var netDown = false
    var netWarningLabel: LinkLabel?
    private let launchBuild = KeeperHealth.fingerprint(Bundle.main.executableURL)
    private var installedImage = InstalledImage()
    var lastHealth: KeeperHealth?
    private var nextHealthPoll: TimeInterval = 0
    var batteryItem: NSTextField?
    var batteryDot: NSTextField?
    var thermalItem: NSTextField?
    var cpuItem: NSTextField?
    var memoryItem: NSTextField?
    private let monitor = SystemMonitor()
    // One button: "시작" when idle, "해제" while a session runs (or sleep is still blocked).
    var sessionBtn: NSButton?
    var errorLabel: NSTextField?
    var timer: Timer?
    /// Closed-lid timer: root watchdog owns `pmset disablesleep`.
    private var closedRunning = false
    /// Open-lid timer: an in-process IOPM assertion, no helper process.
    private let openAssertion = IdleSleepAssertion()
    private let displayAssertion = DisplaySleepAssertion()
    /// Open-lid timer is logically on; the assertion may be released while paused on battery.
    private var openRunning = false
    /// 전원 연결 중일 때만, fixed for the running session.
    private var sessionACOnly = false
    private var isStarting = false
    private var isStopping = false
    private var touchAdminBusy = false
    private var closedUntil: Int?
    private var closedUnlimited = false
    private var openUntil: Int?
    private var openUnlimited = false
    /// `SleepDisabled` left on with no watchdog (seen at launch or after a failed 해제).
    private var leftoverSleepDisabled = false
    private var lastError: String?
    private var lastLayoutKey = ""
    private var activity: NSObjectProtocol?
    private var infoMessage: String?
    private var infoColor: NSColor = .secondaryLabelColor
    private var sessionStartedAt = 0
    private var pendingRelease: ReleaseInfo?
    private var updatePrompting = false
    private var updateBusy = false
    private var updateChecking = false

    private var isSessionActive: Bool { closedRunning || openRunning }

    /// Unlimited closed mode is waiting for power ("전원 연결 시만" is a closed-lid option).
    /// A timed closed-lid session stays armed on battery so the hotspot survives.
    private var pausedForBattery: Bool {
        closedRunning && closedUnlimited && sessionACOnly && !onACPower()
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.accessory)  // menu bar only, no Dock icon
        buildUI()
        setUpStatusItem()
        monitor.onChange = { [weak self] in
            guard let self, self.windowVisible else { return }
            self.updateMonitorLine()
        }
        monitor.start()
        updateMonitorLine()
        restoreIfNeeded()
        // Explicit relaunch after an update. Keep the original absolute deadline
        // and use the ordinary admin prompt, watchdog and safety checks.
        if let deadline = resumeDeadline(Array(CommandLine.arguments.dropFirst()), now: nowEpoch()),
           !isSessionActive, !leftoverSleepDisabled, !watchdogAlive(), readLidState() == .open {
            openSeg?.selectedSegment = openDurations.count - 1
            closedSeg?.selectedSegment = closedDurations.firstIndex { $0 >= deadline - nowEpoch() } ?? closedDurations.count
            beginSession(closedSeconds: deadline - nowEpoch(), openSeconds: -1, deadline: deadline)
        }
        startNetKeeperIfEnabled()
        checkKeeperHealth()
        if InstantHotspot.enabled && !InstantHotspot.trusted &&
            !UserDefaults.standard.bool(forKey: "instantHotspotPrompted") {
            UserDefaults.standard.set(true, forKey: "instantHotspotPrompted")
            InstantHotspot.requestPermission()
        }
        checkForUpdatesIfDue()
        let timer = Timer(timeInterval: 1.0, repeats: true) { [weak self] _ in
            self?.tick()
            self?.checkKeeperHealth()
            self?.updateStatusIcon()
        }
        // Lets macOS coalesce wakeups with other timers.
        timer.tolerance = 0.3
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
        NotificationCenter.default.addObserver(
            self, selector: #selector(windowVisibilityChanged),
            name: NSWindow.didChangeOcclusionStateNotification, object: window)
        // Monitor plugged in or unplugged: re-check whether mirroring is available.
        NotificationCenter.default.addObserver(
            self, selector: #selector(screensChanged),
            name: NSApplication.didChangeScreenParametersNotification, object: nil)
        Mirroring.observeChanges { [weak self] in self?.updateMirrorButton() }
        // Show the panel once at launch so it is clear where the app went.
        // Wait a moment: the menu bar icon has no screen position right after it is created.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in self?.showPanel() }
    }

    // Hiding the panel never quits: the app lives in the menu bar.
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        false
    }

    // Opening the app again from Finder or Spotlight shows the panel.
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        showPanel()
        return false
    }

    // MARK: Menu bar icon and panel

    private func setUpStatusItem() {
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        item.button?.target = self
        item.button?.action = #selector(statusItemClicked)
        item.button?.sendAction(on: [.leftMouseUp, .rightMouseUp])
        statusItem = item
        updateStatusIcon()
        // A click anywhere outside the app closes the panel. Mouse-only global monitors
        // need no Accessibility permission.
        outsideClickMonitor = NSEvent.addGlobalMonitorForEvents(
            matching: [.leftMouseDown, .rightMouseDown, .otherMouseDown]
        ) { [weak self] _ in
            self?.closePanelOnOutsideClick()
        }
    }

    @objc private func statusItemClicked() {
        let event = NSApp.currentEvent
        if event?.type == .rightMouseUp || event?.modifierFlags.contains(.control) == true {
            showStatusMenu()
            return
        }
        // The press on the icon itself reaches the outside-click monitor first and hides the
        // panel; the release then lands here. Treat that pair as "close", not "close and reopen".
        if ProcessInfo.processInfo.systemUptime - lastOutsideHide < 0.5 { return }
        if window?.isVisible == true { hidePanel() } else { showPanel(underIcon: true) }
    }

    private func showStatusMenu() {
        guard let button = statusItem?.button else { return }
        let menu = NSMenu()
        let open = NSMenuItem(title: "열기", action: #selector(showPanelFromMenu), keyEquivalent: "")
        open.target = self
        menu.addItem(open)
        let update = NSMenuItem(title: "업데이트 확인…", action: #selector(checkUpdatesMenu), keyEquivalent: "")
        update.target = self
        menu.addItem(update)
        let touch = NSMenuItem(title: "지문으로 켜기 (Touch ID 또는 암호)", action: #selector(toggleTouchAdmin), keyEquivalent: "")
        touch.target = self
        touch.state = TouchAuth.enabled ? .on : .off
        touch.isEnabled = !touchAdminBusy && !isStarting && !isStopping
        touch.toolTip = "켜면 관리자 암호를 한 번만 넣고, 그다음부터는 Touch ID나 로그인 암호로 '뚜껑을 닫아도 켜 두기'를 시작합니다."
        menu.addItem(touch)
        if lastHealth?.needsAccessibility == true {
            let grant = NSMenuItem(title: "⚠︎ 핫스팟 손쉬운 사용 권한 설정…", action: #selector(openAccessibilityFromMenu), keyEquivalent: "")
            grant.target = self
            menu.insertItem(grant, at: 0)
        }
        menu.addItem(.separator())
        let quit = NSMenuItem(title: isSessionActive ? "종료 (켜 둔 것도 해제)" : "종료",
                              action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        menu.addItem(quit)
        menu.popUp(positioning: nil, at: NSPoint(x: 0, y: button.bounds.height + 4), in: button)
    }

    @objc private func showPanelFromMenu() { showPanel() }

    /// Ask macOS for the permission and open the exact pane, so one click
    /// from the warning gets the user to the switch.
    func openAccessibilitySettings() {
        InstantHotspot.requestPermission()
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility") {
            NSWorkspace.shared.open(url)
        }
        checkKeeperHealth(force: true)
    }

    func warningClicked() {
        if lastHealth?.needsAccessibility == true { openAccessibilitySettings() }
    }

    @objc private func openAccessibilityFromMenu() { openAccessibilitySettings() }

    /// 지문으로 켜기: install the root helper (admin password once) or remove it.
    @objc private func toggleTouchAdmin() {
        guard !touchAdminBusy else { return }
        let turnOn = !TouchAuth.enabled
        guard let exe = Bundle.main.executablePath else { return }
        let user = NSUserName()
        if turnOn && !AdminHelper.validUserName(user) {
            simpleAlert("지문으로 켜기를 쓸 수 없습니다", "사용자 이름(\(user))을 sudoers 규칙에 쓸 수 없습니다.")
            return
        }
        touchAdminBusy = true
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            var ok: Bool
            var out = ""
            if turnOn {
                (ok, out) = adminShell("/bin/bash -c \(shellQuote(AdminHelper.installScript(exe: exe, user: user) + "\nexit 0"))")
                ok = ok && TouchAuth.ready(exe: exe)
            } else {
                // Removing privileges needs no password; fall back to it if the rule is already gone.
                ok = TouchAuth.runHelper(["-n", AdminHelper.helperPath, "uninstall"]).0
                if !ok { (ok, out) = adminShell(AdminHelper.uninstallScript()) }
            }
            DispatchQueue.main.async {
                guard let self else { return }
                self.touchAdminBusy = false
                if ok {
                    TouchAuth.enabled = turnOn
                    self.infoMessage = turnOn
                        ? "지문으로 켜기를 켰습니다 · 다음부터 Touch ID나 로그인 암호로 시작합니다"
                        : "지문으로 켜기를 껐습니다 · 다시 관리자 암호로 시작합니다"
                    self.infoColor = .secondaryLabelColor
                } else {
                    let trimmed = out.trimmingCharacters(in: .whitespacesAndNewlines)
                    let canceled = trimmed.localizedCaseInsensitiveContains("User canceled") || trimmed.contains("-128")
                    if !canceled {
                        self.simpleAlert(turnOn ? "지문으로 켜기를 설정하지 못했습니다" : "지문으로 켜기를 해제하지 못했습니다",
                                         trimmed.isEmpty ? "다시 시도해 주세요." : trimmed)
                    }
                }
                self.updateButtons()
                self.updateStatusVisuals()
            }
        }
    }

    /// underIcon: opened by clicking the menu bar icon, so drop down right under it.
    /// Otherwise (launch, reopen from Finder/Spotlight, menu) open at the top right of the
    /// screen with the mouse: the icon may sit on another display or behind the notch.
    func showPanel(underIcon: Bool = false) {
        guard let window else { return }
        sizeWindow(animate: false)
        if underIcon, let button = statusItem?.button, let barWindow = button.window,
           let screen = barWindow.screen ?? NSScreen.screens.first(where: { $0.frame.intersects(barWindow.frame) }),
           barWindow.frame.maxY >= screen.frame.maxY - 40 {  // icon really sits in the menu bar
            let icon = barWindow.convertToScreen(button.convert(button.bounds, to: nil))
            let visible = screen.visibleFrame
            let size = window.frame.size
            var x = icon.midX - size.width / 2
            x = min(max(x, visible.minX + 8), visible.maxX - size.width - 8)
            window.setFrameOrigin(NSPoint(x: x, y: icon.minY - size.height - 4))
        } else if let screen = NSScreen.screens.first(where: { $0.frame.contains(NSEvent.mouseLocation) }) ?? NSScreen.main {
            let visible = screen.visibleFrame
            let size = window.frame.size
            window.setFrameOrigin(NSPoint(x: visible.maxX - size.width - 8, y: visible.maxY - size.height - 4))
        } else {
            window.center()
        }
        NSApp.activate(ignoringOtherApps: true)
        window.makeKeyAndOrderFront(nil)
        statusItem?.button?.highlight(true)
        // Someone is at the Mac: the one moment a permission prompt is fine.
        requestLocationIfNeeded()
        rebuildSwitchMenu()
        netKeeper.poke()
    }

    func hidePanel() {
        window?.orderOut(nil)
        statusItem?.button?.highlight(false)
    }

    /// Outside click closes the panel, except while the administrator password window
    /// (start/stop) or an update dialog is up: clicking into that dialog must not close it.
    private func closePanelOnOutsideClick() {
        guard window?.isVisible == true else { return }
        if isStarting || isStopping || updateBusy || updatePrompting { return }
        hidePanel()
        lastOutsideHide = ProcessInfo.processInfo.systemUptime
    }

    private func currentIconState() -> StatusIconState {
        if netDown { return .netDown }
        if pausedForBattery { return .waiting }
        if closedRunning { return .closedLid }
        if openRunning { return .openOnly }
        if infoColor == .systemOrange, infoMessage?.isEmpty == false { return .autoStopped }
        return .idle
    }

    func checkKeeperHealth(force: Bool = false) {
        let now = ProcessInfo.processInfo.systemUptime
        guard force || now >= nextHealthPoll else { return }
        nextHealthPoll = now + 10
        let health = KeeperHealth(running: launchBuild, installedBuild: installedImage.fingerprint(at: KeeperHealth.installed),
                                  enabled: InstantHotspot.enabled, trusted: InstantHotspot.trusted)
        guard health != lastHealth else { return }
        let previous = lastHealth
        lastHealth = health
        NetGuard.log(health.diagnostic)
        netWarningLabel?.stringValue = health.warning
        netWarningLabel?.isHidden = health.warning.isEmpty
        lastIconState = nil
        updateStatusIcon()
        sizeWindow(animate: false)
        if previous != nil {
            rebuildSwitchMenu()
            if health.enabled && health.trusted { netKeeper.poke() }
        }
    }

    func updateStatusIcon() {
        guard let button = statusItem?.button else { return }
        let state = currentIconState()
        if state == lastIconState { return }
        lastIconState = state
        if let warning = lastHealth?.warning, !warning.isEmpty {
            button.image = NSImage(systemSymbolName: "exclamationmark.triangle.fill", accessibilityDescription: warning)
            button.toolTip = state.tip + " · " + warning
        } else {
            button.image = state.image()
            button.toolTip = state.tip
        }
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        syncDisplayAssertion(endingSession: true)
        openRunning = false
        openAssertion.release()
        if closedRunning || leftoverSleepDisabled || watchdogPidAlive() {
            stopClosedSession()
            closedRunning = false
        }
        endActivity()
        return .terminateNow
    }

    func applicationWillTerminate(_ notification: Notification) {
        netKeeper.stop()
        syncDisplayAssertion(endingSession: true)
        openAssertion.release()
        endActivity()
        timer?.invalidate()
    }

    private var windowVisible: Bool {
        window?.occlusionState.contains(.visible) == true
    }

    @objc private func windowVisibilityChanged() {
        if windowVisible {
            monitor.rebaseCPU()
            updateMonitorLine()
            updateStatusVisuals()
            updateButtons()
        }
    }

    func buildUI() {
        // Menu bar panel: drops down under the status icon, no title bar, no Dock icon.
        let window = DropPanel(
            contentRect: NSRect(x: 0, y: 0, width: windowWidth, height: 300),
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        window.title = "lidguard 잠자기 방지"
        window.isOpaque = false
        window.backgroundColor = .clear
        window.hasShadow = true
        window.level = .statusBar
        window.hidesOnDeactivate = false
        window.isReleasedWhenClosed = false
        window.collectionBehavior = [.moveToActiveSpace, .fullScreenAuxiliary]
        window.onEscape = { [weak self] in self?.hidePanel() }
        self.window = window

        func label(_ text: String, size: CGFloat, weight: NSFont.Weight) -> NSTextField {
            let field = NSTextField(labelWithString: text)
            field.font = NSFont.systemFont(ofSize: size, weight: weight)
            field.translatesAutoresizingMaskIntoConstraints = false
            field.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
            return field
        }
        func accentMark() -> NSView {
            let mark = NSView()
            mark.wantsLayer = true
            mark.layer?.backgroundColor = NSColor.controlAccentColor.cgColor
            mark.layer?.cornerRadius = 1.5
            mark.translatesAutoresizingMaskIntoConstraints = false
            mark.widthAnchor.constraint(equalToConstant: 3).isActive = true
            mark.heightAnchor.constraint(equalToConstant: 14).isActive = true
            mark.isHidden = true
            return mark
        }
        func headerRow(accent: NSView, title: NSTextField, badge: NSTextField, trailing: [NSView]) -> NSStackView {
            // Title pinned left; an explicit spacer absorbs the free width so the
            // title never drifts when the badge or font size changes.
            let fill = NSView()
            fill.setContentHuggingPriority(.defaultLow, for: .horizontal)
            fill.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
            // The mode's own option (checkbox) sits at the far right of its header.
            let row = NSStackView(views: [accent, title, fill, badge] + trailing)
            row.orientation = .horizontal
            row.alignment = .centerY
            row.spacing = 8
            title.alignment = .left
            title.setContentHuggingPriority(.required, for: .horizontal)
            badge.setContentHuggingPriority(.required, for: .horizontal)
            badge.alignment = .right
            badge.font = NSFont.monospacedDigitSystemFont(ofSize: 12, weight: .regular)
            return row
        }
        func section(title: NSTextField, badge: NSTextField, remain: NSTextField,
                     seg: NSSegmentedControl, accent: NSView, trailing: [NSView]) -> NSStackView {
            let stack = NSStackView(views: [headerRow(accent: accent, title: title, badge: badge, trailing: trailing), remain, seg])
            stack.orientation = .vertical
            stack.alignment = .width
            stack.spacing = 8
            stack.translatesAutoresizingMaskIntoConstraints = false
            return stack
        }

        let startsACOnly = true   // 1.9.7: the last closed-lid choice is always 무한, no 전원 연결 시만 box
        // Each mode's own option, at the right end of that mode's header.
        // "전원 연결 시만" belongs to the closed-lid mode; locked (disabled) during a session.
        let acOnly = NSButton(checkboxWithTitle: "전원 연결 시만", target: self, action: #selector(acOnlyChanged))
        acOnly.controlSize = .small
        acOnly.font = NSFont.systemFont(ofSize: 11)
        acOnly.state = startsACOnly ? .on : .off
        acOnly.toolTip = "뚜껑을 닫아도 켜 두기에만 적용됩니다. 시간을 정한 닫힘 유지는 배터리에서도 유지되고, 무한만 전원이 빠지면 멈춥니다. 켜면 6시간 대신 무한을 고를 수 있습니다."
        acOnly.setContentHuggingPriority(.required, for: .horizontal)
        acOnly.setContentCompressionResistancePriority(.required, for: .horizontal)
        self.acOnlyCheck = acOnly
        // "화면도 켜 두기" belongs to the lid-open mode.
        let keepDisplayOn = NSButton(checkboxWithTitle: "화면도 켜 두기", target: self,
                                     action: #selector(keepDisplayOnChanged))
        keepDisplayOn.controlSize = .small
        keepDisplayOn.font = NSFont.systemFont(ofSize: 11)
        keepDisplayOn.state = UserDefaults.standard.bool(forKey: keepDisplayOnKey) ? .on : .off
        keepDisplayOn.toolTip = "뚜껑이 열렸을 때만 켜 두기에 적용됩니다. 화면이 저절로 꺼지지 않게 합니다. 배터리가 빨리 닳습니다."
        keepDisplayOn.setContentHuggingPriority(.required, for: .horizontal)
        keepDisplayOn.setContentCompressionResistancePriority(.required, for: .horizontal)
        self.keepDisplayOnCheck = keepDisplayOn
        // Lid-closed copy: keeps the screen on with the lid shut (Mac in a bag, an agent
        // still driving KakaoTalk on screen). Starts from the old shared setting.
        let closedDisplayDefault = UserDefaults.standard.object(forKey: keepDisplayOnClosedKey) as? Bool
            ?? UserDefaults.standard.bool(forKey: keepDisplayOnKey)
        let keepDisplayOnClosed = NSButton(checkboxWithTitle: "화면도 켜 두기", target: self,
                                           action: #selector(keepDisplayOnChanged))
        keepDisplayOnClosed.controlSize = .small
        keepDisplayOnClosed.font = NSFont.systemFont(ofSize: 11)
        keepDisplayOnClosed.state = closedDisplayDefault ? .on : .off
        keepDisplayOnClosed.toolTip = "뚜껑을 닫아도 켜 두기에 적용됩니다. 뚜껑을 닫아도 화면이 저절로 꺼지지 않게 합니다. 배터리가 빨리 닳습니다."
        keepDisplayOnClosed.setContentHuggingPriority(.required, for: .horizontal)
        keepDisplayOnClosed.setContentCompressionResistancePriority(.required, for: .horizontal)
        self.keepDisplayOnClosedCheck = keepDisplayOnClosed
        let closedAccent = accentMark()
        self.closedAccent = closedAccent
        let closedHint = label("뚜껑을 닫아도 켜 두기", size: 13, weight: .medium)
        closedHint.textColor = .labelColor
        self.closedHint = closedHint
        let closedBadge = label("", size: 12, weight: .regular)
        closedBadge.textColor = .tertiaryLabelColor
        self.closedBadge = closedBadge
        let closedRemain = label("", size: 26, weight: .regular)
        closedRemain.font = NSFont.monospacedDigitSystemFont(ofSize: 26, weight: .regular)
        closedRemain.textColor = .labelColor
        closedRemain.isHidden = true
        self.closedRemain = closedRemain
        let closedSeg = NSSegmentedControl(labels: closedLabels + [startsACOnly ? closedUnlimitedLabel : closedLongLabel],
                                           trackingMode: .selectOne, target: nil, action: nil)
        closedSeg.segmentStyle = .capsule
        closedSeg.controlSize = .regular
        closedSeg.selectedSegment = 3
        closedSeg.setContentHuggingPriority(.defaultLow, for: .horizontal)
        self.closedSeg = closedSeg
        let closedLiveNote = label("타이머가 끝나거나 과열되면 잠자기로 돌아갑니다.", size: 11, weight: .regular)
        closedLiveNote.textColor = .secondaryLabelColor
        closedLiveNote.lineBreakMode = .byWordWrapping
        closedLiveNote.maximumNumberOfLines = 2
        closedLiveNote.isHidden = true
        self.closedLiveNote = closedLiveNote
        let closedCard = section(title: closedHint, badge: closedBadge, remain: closedRemain,
                                 seg: closedSeg, accent: closedAccent, trailing: [keepDisplayOnClosed])
        closedCard.addArrangedSubview(closedLiveNote)
        self.closedCard = closedCard

        let openAccent = accentMark()
        self.openAccent = openAccent
        let openHint = label("뚜껑이 열렸을 때만 켜 두기", size: 13, weight: .medium)
        openHint.textColor = .labelColor
        self.openHint = openHint
        let openBadge = label("", size: 12, weight: .regular)
        openBadge.textColor = .tertiaryLabelColor
        self.openBadge = openBadge
        let openRemain = label("", size: 26, weight: .regular)
        openRemain.font = NSFont.monospacedDigitSystemFont(ofSize: 26, weight: .regular)
        openRemain.textColor = .labelColor
        openRemain.isHidden = true
        self.openRemain = openRemain
        let openSeg = NSSegmentedControl(labels: openLabels, trackingMode: .selectOne, target: nil, action: nil)
        openSeg.segmentStyle = .capsule
        openSeg.controlSize = .regular
        openSeg.selectedSegment = 0
        self.openSeg = openSeg
        let openCard = section(title: openHint, badge: openBadge, remain: openRemain,
                               seg: openSeg, accent: openAccent, trailing: [keepDisplayOn])
        self.openCard = openCard

        // Mirroring toggle, left of the start button. Usable during a session; greyed out with one monitor.
        let mirror = NSButton(title: "미러링 켜기", target: self, action: #selector(mirrorPressed))
        mirror.bezelStyle = .rounded
        mirror.controlSize = .small
        mirror.font = NSFont.systemFont(ofSize: 11)
        mirror.focusRingType = .none
        mirror.refusesFirstResponder = true
        mirror.setContentHuggingPriority(.required, for: .horizontal)
        mirror.widthAnchor.constraint(equalToConstant: 84).isActive = true
        mirror.setContentCompressionResistancePriority(.required, for: .horizontal)
        self.mirrorButton = mirror
        updateMirrorButton()
        // Status line on the left of the same row. Each item opens the macOS tool
        // that has the details, so this app keeps no lists, graphs or history.
        func statusItem(_ tip: String, _ action: @escaping () -> Void) -> LinkLabel {
            let item = LinkLabel(labelWithString: "")
            item.font = NSFont.monospacedDigitSystemFont(ofSize: 11, weight: .regular)
            item.textColor = .secondaryLabelColor
            item.lineBreakMode = .byClipping
            item.toolTip = tip
            item.onClick = action
            return item
        }
        func dot() -> NSTextField {
            let sep = NSTextField(labelWithString: "·")
            sep.font = NSFont.systemFont(ofSize: 11)
            sep.textColor = .tertiaryLabelColor
            return sep
        }
        let batteryItem = statusItem("클릭하면 배터리 설정 열기") { [weak self] in self?.openBatterySettings() }
        let thermalItem = statusItem("macOS 발열 단계 · 클릭하면 활성 상태 보기 열기") { [weak self] in self?.openActivityMonitor() }
        let cpuItem = statusItem("전체 CPU 사용률 · 클릭하면 활성 상태 보기 열기") { [weak self] in self?.openActivityMonitor() }
        let memoryItem = statusItem("지금 바로 쓸 수 있는 메모리 · 색은 macOS 메모리 압력 · 클릭하면 활성 상태 보기 열기") { [weak self] in self?.openActivityMonitor() }
        let batteryDot = dot()
        self.batteryItem = batteryItem
        self.batteryDot = batteryDot
        self.thermalItem = thermalItem
        self.cpuItem = cpuItem
        self.memoryItem = memoryItem
        let status = NSStackView(views: [batteryItem, batteryDot, thermalItem, dot(), cpuItem, dot(), memoryItem])
        status.orientation = .horizontal
        status.alignment = .centerY
        status.spacing = 4
        status.setClippingResistancePriority(.defaultLow, for: .horizontal)
        status.setHuggingPriority(.defaultLow, for: .horizontal)

        let session = NSButton(title: "시작", target: self, action: #selector(sessionPressed))
        session.bezelStyle = .rounded
        session.setButtonType(.momentaryPushIn)
        session.keyEquivalent = "\r"
        session.widthAnchor.constraint(equalToConstant: 64).isActive = true
        session.setContentCompressionResistancePriority(.required, for: .horizontal)
        self.sessionBtn = session

        let topFill = NSView()
        topFill.setContentHuggingPriority(.defaultLow, for: .horizontal)
        topFill.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        let topBar = NSStackView(views: [topFill, mirror, session])
        topBar.orientation = .horizontal
        topBar.alignment = .centerY
        topBar.spacing = 12

        let rule = NSBox()
        rule.boxType = .separator
        rule.translatesAutoresizingMaskIntoConstraints = false

        let errorLabel = label("", size: 11, weight: .regular)
        errorLabel.textColor = .systemRed
        errorLabel.lineBreakMode = .byWordWrapping
        errorLabel.maximumNumberOfLines = 2
        errorLabel.isHidden = true
        self.errorLabel = errorLabel

        // Heading (was the title bar): name on the left, version thin at the right end.
        let titleLabel = label("lidguard 잠자기 방지", size: 13, weight: .semibold)
        titleLabel.setContentHuggingPriority(.required, for: .horizontal)
        let versionLabel = label("v\(currentAppVersion())", size: 12, weight: .light)
        versionLabel.font = NSFont.monospacedDigitSystemFont(ofSize: 12, weight: .light)
        versionLabel.textColor = .secondaryLabelColor
        versionLabel.setContentHuggingPriority(.required, for: .horizontal)
        let headFill = NSView()
        headFill.setContentHuggingPriority(.defaultLow, for: .horizontal)
        let heading = NSStackView(views: [titleLabel, headFill, versionLabel])
        heading.orientation = .horizontal
        heading.alignment = .firstBaseline

        // Status line sits at the very bottom, under the status message.
        let netRule = NSBox()
        netRule.boxType = .separator
        netRule.translatesAutoresizingMaskIntoConstraints = false
        let netCard = buildNetworkCard()
        let root = NSStackView(views: [heading, topBar, closedCard, rule, openCard, netRule, netCard, errorLabel, status])
        root.orientation = .vertical
        root.alignment = .leading
        root.spacing = 16
        root.setCustomSpacing(10, after: heading)
        root.setCustomSpacing(6, after: topBar)
        root.setCustomSpacing(20, after: netCard)
        root.setCustomSpacing(8, after: errorLabel)
        root.edgeInsets = NSEdgeInsets(top: 14, left: 22, bottom: 14, right: 22)
        root.translatesAutoresizingMaskIntoConstraints = false
        closedCard.widthAnchor.constraint(equalTo: root.widthAnchor, constant: -44).isActive = true
        openCard.widthAnchor.constraint(equalTo: closedCard.widthAnchor).isActive = true
        rule.widthAnchor.constraint(equalTo: closedCard.widthAnchor).isActive = true
        netRule.widthAnchor.constraint(equalTo: closedCard.widthAnchor).isActive = true
        netCard.widthAnchor.constraint(equalTo: closedCard.widthAnchor).isActive = true
        errorLabel.widthAnchor.constraint(equalTo: closedCard.widthAnchor).isActive = true
        topBar.widthAnchor.constraint(equalTo: closedCard.widthAnchor).isActive = true
        heading.widthAnchor.constraint(equalTo: closedCard.widthAnchor).isActive = true

        // Rounded, translucent background like a system menu bar panel.
        let content = NSVisualEffectView()
        content.material = .popover
        content.blendingMode = .behindWindow
        content.state = .active
        content.wantsLayer = true
        content.layer?.cornerRadius = 10
        content.layer?.masksToBounds = true
        content.translatesAutoresizingMaskIntoConstraints = false
        window.contentView = content
        content.addSubview(root)
        NSLayoutConstraint.activate([
            root.topAnchor.constraint(equalTo: content.topAnchor),
            root.leadingAnchor.constraint(equalTo: content.leadingAnchor),
            root.trailingAnchor.constraint(equalTo: content.trailingAnchor),
            root.bottomAnchor.constraint(equalTo: content.bottomAnchor)
        ])

        updateButtons()
        updateStatusVisuals()
        sizeWindow(animate: false)
    }

    func sizeWindow(animate: Bool) {
        guard let window, let content = window.contentView else { return }
        content.layoutSubtreeIfNeeded()
        var size = content.fittingSize
        size.width = windowWidth
        size.height = max(size.height, 168)
        let frame = window.frameRect(forContentRect: NSRect(origin: .zero, size: size))
        var win = window.frame
        win.origin.y += win.size.height - frame.size.height
        win.size = frame.size
        window.setFrame(win, display: true, animate: animate)
    }


    func restoreIfNeeded() {
        if watchdogAlive() {
            closedRunning = true
            closedUntil = readWatchdogClosedUntil()
            closedUnlimited = readWatchdogFlag("closed_unlimited=1")
            sessionACOnly = readWatchdogFlag("ac_only=1")
            // Show the running session's setting on the (disabled) checkbox.
            acOnlyCheck?.state = sessionACOnly ? .on : .off
            acOnlyChanged()
            sessionStartedAt = nowEpoch()
            beginActivity()
        } else if pmsetSleepDisabled() {
            leftoverSleepDisabled = true
            lastError = "이전 잠자기 방지 설정이 남아 있습니다 · 해제를 눌러 되돌리세요"
        }
        syncDisplayAssertion()
        writeOpenState()
        updateButtons()
        updateStatusVisuals()
    }

    /// Everything here is native (IOKit, kill(2), file reads): no process is spawned per second.
    func tick() {
        let now = nowEpoch()
        NetRemote.poll()  // `lidguard --net list|connect` from the voice relay
        // 해제 requested from outside the window (same effect as the button).
        if isSessionActive, !isStopping, !isStarting, access(stopPath, F_OK) == 0 {
            stopPressed()
            return
        }
        if openRunning, !isStopping, !openUnlimited, let until = openUntil,
           let raw = readUserRequest(openRequestPath, uid: getuid(), dir: requestDir) {
            unlink(openRequestPath)
            if let requested = Int(raw), requested > 0 {
                let clamped = min(max(requested, now + Watchdog.minRequestSeconds), now + Watchdog.maxRequestSeconds)
                if clamped != until {
                    openUntil = clamped
                    writeOpenState()
                }
            }
        }
        // The watchdog may move the deadline on request; follow it.
        if closedRunning, !isStopping, !closedUnlimited, let current = readWatchdogClosedUntil(), current != closedUntil {
            closedUntil = current
        }
        if openRunning, !isStopping {
            let safetyReason: String? = thermalSerious() ? "thermal" : (batteryLow() ? "battery-low" : nil)
            if let safetyReason {
                openRunning = false
                openAssertion.release()
                openUntil = nil
                openUnlimited = false
                writeOpenState()
                if !closedRunning {
                    let (message, color) = revertMessage(safetyReason, at: now)
                    infoMessage = message
                    infoColor = color
                }
            } else if !openUnlimited, let until = openUntil, now >= until {
                openRunning = false
                openAssertion.release()
                openUntil = nil
                writeOpenState()
                if !closedRunning {
                    infoMessage = "해제됨 · 시간이 끝나 잠자기로 돌아갔습니다 · \(clockText(now))"
                    infoColor = .secondaryLabelColor
                }
            } else {
                if !openAssertion.isHeld {
                    openAssertion.hold(reason: "잠자기 방지: 뚜껑이 열렸을 때만 켜 두기")
                }
            }
        }
        if closedRunning, !isStopping, !watchdogAlive() {
            closedRunning = false
            let revert = readLastRevert().flatMap { $0.epoch >= sessionStartedAt ? $0 : nil }
            let wasUnlimited = closedUnlimited
            closedUnlimited = false
            if let revert, revert.reason.hasPrefix("thermal") || revert.reason.hasPrefix("battery-low")
                || revert.reason == "stop-file" {
                // Safety reverts and 해제 end the whole session, open-lid timer included.
                openRunning = false
                openAssertion.release()
                openUntil = nil
                openUnlimited = false
                writeOpenState()
                unlink(stopPath)
                closedUntil = nil
                lastError = nil
                let (message, color) = revertMessage(revert.reason, at: revert.epoch)
                infoMessage = message
                infoColor = color
            } else if revert != nil || (!wasUnlimited && (closedUntil.map { now >= $0 } ?? true)) {
                closedUntil = nil
                lastError = nil
                if !openRunning {
                    let (message, color) = revertMessage(revert?.reason ?? "deadline", at: revert?.epoch ?? now)
                    infoMessage = message
                    infoColor = color
                }
            } else {
                closedUntil = nil
                leftoverSleepDisabled = true
                lastError = "워치독이 응답하지 않습니다 · 해제를 눌러 잠자기 설정을 되돌리세요"
            }
        }
        syncDisplayAssertion()
        if !isSessionActive {
            endActivity()
        }
        if pendingRelease != nil {
            maybePromptUpdate()
        } else if Date().timeIntervalSince1970 - UserDefaults.standard.double(forKey: lastUpdateCheckKey) > updateCheckInterval {
            checkForUpdatesIfDue()
        }
        // Hidden or covered window: skip drawing and layout entirely.
        guard windowVisible else { return }
        monitor.sample()
        updateMonitorLine()
        updateStatusVisuals()
        updateButtons()
    }

    func updateButtons() {
        let busy = isStarting || isStopping || updateBusy
        let showStop = isSessionActive || leftoverSleepDisabled
        sessionBtn?.title = showStop ? "해제" : "시작"
        // Enter only starts; it never stops a running session.
        sessionBtn?.keyEquivalent = showStop ? "" : "\r"
        sessionBtn?.isEnabled = !busy
        closedSeg?.isEnabled = !isSessionActive && !busy
        openSeg?.isEnabled = !isSessionActive && !busy
        acOnlyCheck?.isEnabled = !isSessionActive && !busy
    }

    func closedArmed() -> Bool {
        guard closedRunning else { return false }
        if closedUnlimited { return true }
        guard let until = closedUntil else { return true }
        return until > nowEpoch()
    }

    /// 전원 연결 시만 relabels the last closed-lid segment: 무한 ↔ 6시간. Same count, same selection.
    @objc func acOnlyChanged() {
        let on = acOnlyCheck?.state == .on
        UserDefaults.standard.set(on, forKey: acOnlyKey)
        _ = on
        closedSeg?.setLabel(closedUnlimitedLabel, forSegment: closedLabels.count)
    }

    @objc private func mirrorPressed() {
        if !Mirroring.toggle() { NSSound.beep() }
        updateMirrorButton()
        // The switch can settle a moment later; read the real state again.
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { [weak self] in self?.updateMirrorButton() }
    }

    @objc private func screensChanged() {
        updateMirrorButton()
    }

    private func updateMirrorButton() {
        let ok = Mirroring.available()
        let on = ok && Mirroring.isMirroring()
        // Label follows the real state, even when mirroring is changed outside the app.
        let title = on ? "미러링 끄기" : "미러링 켜기"
        if mirrorButton?.title != title { mirrorButton?.title = title }
        mirrorButton?.isEnabled = ok
        mirrorButton?.toolTip = ok ? (on ? "외부 모니터 미러링을 끕니다." : "외부 모니터를 미러링합니다.")
                                   : "모니터가 2대 이상일 때 쓸 수 있습니다."
    }

    @objc private func keepDisplayOnChanged() {
        UserDefaults.standard.set(keepDisplayOnCheck?.state == .on, forKey: keepDisplayOnKey)
        UserDefaults.standard.set(keepDisplayOnClosedCheck?.state == .on, forKey: keepDisplayOnClosedKey)
        syncDisplayAssertion()
    }

    private func syncDisplayAssertion(endingSession: Bool = false) {
        // Each mode has its own "화면도 켜 두기". Closed: the Mac sits in a bag with the lid
        // shut and an agent still drives the screen, usually on battery. Open: only while the lid is open.
        let closedWants = keepDisplayOnClosedCheck?.state == .on && closedArmed() && !pausedForBattery
        let openWants = keepDisplayOnCheck?.state == .on && openArmed() && !lidClosed()
        if !endingSession, !isStopping, closedWants || openWants, !thermalSerious(), !batteryLow() {
            displayAssertion.hold(reason: "잠자기 방지: 화면 꺼짐 방지")
        } else {
            displayAssertion.release()
        }
    }

    func openArmed() -> Bool {
        guard openRunning else { return false }
        if openUnlimited { return true }
        guard let until = openUntil else { return false }
        return until > nowEpoch()
    }

    func paintModeCards() {
        let session = isSessionActive || isStarting || isStopping
        let lidIsClosed = lidClosed()
        let closedPaused = session && closedUnlimited && sessionACOnly && !onACPower()
        let openPaused = false  // "전원 연결 시만" no longer applies to the open mode
        let closedLive = session && closedArmed() && !closedPaused
        let openLive = session && !lidIsClosed && openArmed() && !openPaused
        let closedRemainText = closedUnlimited ? "무한" : (closedUntil.map { fmtDuration($0 - nowEpoch()) } ?? "")
        let openRemainText: String = {
            if openUnlimited { return "무한" }
            if let until = openUntil { return fmtDuration(until - nowEpoch()) }
            return ""
        }()

        func apply(live: Bool, armed: Bool, remain: String,
                   hint: NSTextField?, badge: NSTextField?, remainLabel: NSTextField?,
                   seg: NSSegmentedControl?, accent: NSView?,
                   liveTitle: String, idleTitle: String) {
            hint?.stringValue = live ? liveTitle : idleTitle
            hint?.font = NSFont.systemFont(ofSize: live ? 15 : 13, weight: live ? .semibold : .regular)
            hint?.textColor = live ? .labelColor : (session ? .secondaryLabelColor : .labelColor)
            remainLabel?.stringValue = remain
            remainLabel?.isHidden = !live
            seg?.isHidden = session
            accent?.isHidden = !live
            if hint === closedHint {
                closedLiveNote?.isHidden = !(session && armed)
            }
            if live {
                badge?.stringValue = ""
            } else if armed {
                badge?.stringValue = remain
                badge?.textColor = .secondaryLabelColor
            } else if session {
                badge?.stringValue = "끔"
                badge?.textColor = .tertiaryLabelColor
            } else {
                badge?.stringValue = ""
            }
        }

        if !session {
            apply(live: false, armed: false, remain: "",
                  hint: closedHint, badge: closedBadge, remainLabel: closedRemain,
                  seg: closedSeg, accent: closedAccent,
                  liveTitle: "뚜껑을 닫아도 켜져 있음", idleTitle: "뚜껑을 닫아도 켜 두기")
            apply(live: false, armed: false, remain: "",
                  hint: openHint, badge: openBadge, remainLabel: openRemain,
                  seg: openSeg, accent: openAccent,
                  liveTitle: "뚜껑이 열렸을 때만 켜져 있음", idleTitle: "뚜껑이 열렸을 때만 켜 두기")
            closedSeg?.isHidden = false
            openSeg?.isHidden = false
            return
        }

        apply(live: closedLive, armed: closedArmed(), remain: closedRemainText,
              hint: closedHint, badge: closedBadge, remainLabel: closedRemain,
              seg: closedSeg, accent: closedAccent,
              liveTitle: "뚜껑을 닫아도 켜져 있음", idleTitle: "뚜껑을 닫아도 켜 두기")
        apply(live: openLive, armed: openArmed(), remain: openRemainText,
              hint: openHint, badge: openBadge, remainLabel: openRemain,
              seg: openSeg, accent: openAccent,
              liveTitle: "뚜껑이 열렸을 때만 켜져 있음", idleTitle: "뚜껑이 열렸을 때만 켜 두기")
    }

    func updateStatusVisuals() {
        paintModeCards()
        if isStarting {
            errorLabel?.stringValue = lastError ?? "권한 확인 또는 워치독 시작…"
            errorLabel?.textColor = .secondaryLabelColor
            errorLabel?.isHidden = false
        } else if isStopping {
            errorLabel?.stringValue = "잠자기 설정을 되돌리는 중"
            errorLabel?.textColor = .secondaryLabelColor
            errorLabel?.isHidden = false
        } else if let lastError {
            errorLabel?.stringValue = lastError
            errorLabel?.textColor = .systemRed
            errorLabel?.isHidden = false
        } else if pausedForBattery {
            errorLabel?.stringValue = "배터리 사용 중 · 전원을 연결하면 다시 켜집니다"
            errorLabel?.textColor = .systemOrange
            errorLabel?.isHidden = false
        } else if let infoMessage {
            errorLabel?.stringValue = infoMessage
            errorLabel?.textColor = infoColor
            errorLabel?.isHidden = false
        } else {
            // Keep one empty line reserved so the window does not jump when a status appears.
            errorLabel?.stringValue = " "
            errorLabel?.isHidden = false
        }
        let key = "\(pausedForBattery)-\(isSessionActive)-\(isStarting)-\(isStopping)-\(lidClosed())-\(closedArmed())-\(openArmed())-\(errorLabel?.isHidden == true)-\(errorLabel?.stringValue.count ?? 0 > 40)"
        if key != lastLayoutKey {
            lastLayoutKey = key
            sizeWindow(animate: true)
        }
    }

    @objc func sessionPressed() {
        if isSessionActive || leftoverSleepDisabled { stopPressed() } else { startPressed() }
    }

    @objc func startPressed() {
        guard !isStarting, !isSessionActive, !updateBusy else { return }
        let closedIdx = max(0, closedSeg?.selectedSegment ?? 3)
        let openIdx = max(0, openSeg?.selectedSegment ?? 0)
        // The last segment is 무한 (-1) with 전원 연결 시만, otherwise 6시간.
        let acOnlyNow = true
        let closedSeconds = closedIdx < closedDurations.count ? closedDurations[closedIdx] : (acOnlyNow ? -1 : closedLongSeconds)
        let openSeconds = openDurations[min(openIdx, openDurations.count - 1)]
        beginSession(closedSeconds: closedSeconds, openSeconds: openSeconds)
    }

    private func beginSession(closedSeconds: Int, openSeconds: Int, deadline: Int? = nil) {
        if closedSeconds == 0, openSeconds == 0 {
            errorLabel?.stringValue = "닫힘·열림이 모두 끔입니다 · 하나를 고르세요"
            errorLabel?.textColor = .systemRed
            errorLabel?.isHidden = false
            return
        }
        lastError = nil
        infoMessage = nil
        // A stale 해제 request must not end the session being started.
        unlink(stopPath)
        sessionStartedAt = nowEpoch()
        sessionACOnly = false   // 1.9.7: unlimited keeps running on battery

        guard closedSeconds != 0 else {
            startOpen(openSeconds)
            syncDisplayAssertion()
            updateButtons()
            updateStatusVisuals()
            return
        }

        isStarting = true
        updateButtons()
        updateStatusVisuals()
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let result = self?.startClosedSession(closedSeconds: closedSeconds, deadline: deadline) ?? (false, "내부 오류")
            DispatchQueue.main.async {
                guard let self else { return }
                self.isStarting = false
                if result.0 {
                    self.closedRunning = true
                    self.leftoverSleepDisabled = false
                    self.closedUnlimited = closedSeconds < 0
                    self.closedUntil = deadline ?? (closedSeconds > 0 ? nowEpoch() + closedSeconds : nil)
                    self.startOpen(openSeconds)
                    self.syncDisplayAssertion()
                    self.beginActivity()
                } else {
                    self.lastError = result.1
                }
                self.updateButtons()
                self.updateStatusVisuals()
            }
        }
    }

    private func startOpen(_ openSeconds: Int) {
        guard openSeconds != 0 else {
            openUntil = nil
            openUnlimited = false
            return
        }
        guard openAssertion.hold(reason: "잠자기 방지: 뚜껑이 열렸을 때만 켜 두기") else {
            lastError = "잠자기 방지 요청을 만들지 못했습니다"
            return
        }
        openRunning = true
        openUnlimited = openSeconds < 0
        openUntil = openSeconds > 0 ? nowEpoch() + openSeconds : nil
        unlink(openRequestPath)
        writeOpenState()
        beginActivity()
    }

    /// Open-lid timer state for other tools. Written on change only.
    func writeOpenState() {
        ensureRequestDir()
        let text = """
        gui_pid=\(getpid())
        updated=\(nowEpoch())
        open_running=\(openRunning ? 1 : 0)
        open_until=\(openUntil ?? 0)
        open_unlimited=\(openUnlimited ? 1 : 0)
        ac_only=\(sessionACOnly ? 1 : 0)

        """
        writeText(openStatePath, text)
        chmod(openStatePath, 0o600)
    }

    @objc func stopPressed() {
        guard !isStopping else { return }
        isStopping = true
        syncDisplayAssertion()
        lastError = nil
        openRunning = false
        openAssertion.release()
        openUntil = nil
        openUnlimited = false
        writeOpenState()
        let needsClosedStop = closedRunning || leftoverSleepDisabled || watchdogPidAlive() || legacyWatchdogAlive()
        updateButtons()
        updateStatusVisuals()
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            var stillDisabled = false
            if needsClosedStop {
                self?.stopClosedSession()
                stillDisabled = pmsetSleepDisabled()
            }
            DispatchQueue.main.async {
                guard let self else { return }
                self.isStopping = false
                self.closedRunning = false
                self.closedUntil = nil
                self.closedUnlimited = false
                self.endActivity()
                unlink(stopPath)
                if stillDisabled {
                    self.leftoverSleepDisabled = true
                    self.lastError = "아직 잠자기 방지가 남아 있습니다 · 해제를 다시 눌러 주세요"
                } else {
                    self.leftoverSleepDisabled = false
                    self.infoMessage = "해제됨 · 잠자기 설정을 원래대로 되돌렸습니다 · \(clockText(nowEpoch()))"
                    self.infoColor = .secondaryLabelColor
                }
                self.updateButtons()
                self.updateStatusVisuals()
            }
        }
    }

    private func startClosedSession(closedSeconds: Int, deadline: Int?) -> (Bool, String) {
        guard let exe = Bundle.main.executablePath else { return (false, "앱 실행 파일 경로를 찾지 못했습니다") }
        ensureRequestDir()
        unlink(stopPath)
        unlink("\(requestDir)/\(RequestFiles.closedUntil)")
        // closedSeconds < 0 is 무한: no deadline, only 전원 연결·과열·배터리·해제 end it.
        let unlimited = closedSeconds < 0
        let until = deadline ?? (unlimited ? 0 : nowEpoch() + closedSeconds)
        // pmset first: Clamshell Sleep is synchronous, so disablesleep must be on
        // before the watchdog's first poll. Roll back if the watchdog never starts.
        // A timed close stays armed on battery so the hotspot is not dropped by
        // clamshell sleep. 무한 waits for AC power.
        // 지문으로 켜기: Touch ID or the login password, then the root helper.
        // A missing or outdated helper falls through to the admin password
        // once, which also refreshes the helper in the same admin shell.
        var refreshHelper = false
        if TouchAuth.enabled {
            if TouchAuth.ready(exe: exe) {
                switch TouchAuth.authenticate(reason: "뚜껑을 닫아도 잠들지 않게 하려고 합니다") {
                case .ok:
                    let (ok, out) = TouchAuth.runHelper(AdminHelper.startArgs(
                        closedUntil: until, guiPid: getpid(), acOnly: sessionACOnly,
                        unlimited: unlimited, armNow: true))
                    if ok { return (true, "") }
                    let trimmed = out.trimmingCharacters(in: .whitespacesAndNewlines)
                    return (false, trimmed.isEmpty ? "지문 도우미로 워치독을 시작하지 못했습니다" : trimmed)
                case .canceled:
                    return (false, "인증이 취소되었습니다")
                case .failed(let message):
                    return (false, message)
                }
            }
            refreshHelper = AdminHelper.validUserName(NSUserName())
        }
        let start = buildStartScript(
            exe: exe, closedUntil: until, guiPid: getpid(), acOnly: sessionACOnly,
            unlimited: unlimited, armNow: true,
            requestDir: requestDir, requestUid: getuid())
        let script = refreshHelper
            ? AdminHelper.installScript(exe: exe, user: NSUserName()) + "\n" + start
            : start
        let (ok, out) = adminShell("/bin/bash -c \(shellQuote(script))")
        if !ok {
            let trimmed = out.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.localizedCaseInsensitiveContains("User canceled") || trimmed.contains("-128") {
                return (false, "관리자 암호가 취소되었습니다")
            }
            return (false, trimmed.isEmpty ? "관리자 권한으로 워치독을 시작하지 못했습니다" : trimmed)
        }
        return (true, "")
    }

    /// The watchdog polls every 2 s, so the stop file normally lands within that window.
    private func stopClosedSession() {
        ensureRequestDir()
        writeText(stopPath, "1\n")
        let legacy = legacyWatchdogAlive()
        if legacy { writeText(legacyStopPath, "1\n") }
        for _ in 0..<40 {
            if !watchdogPidAlive(), !legacyWatchdogAlive() { break }
            Thread.sleep(forTimeInterval: 0.1)
        }
        // Still alive: end it as root. A stale watchdog must never be left
        // holding disablesleep, so this replaces the old generation bump.
        let stuck = [readPidFile(watchdogPidPath), readPidFile(legacyPidPath)]
            .compactMap { $0 }.filter { pidAlive($0) }
        if !stuck.isEmpty || pmsetSleepDisabled() {
            // Restoring sleep needs no Touch ID: the helper only stops lidguard.
            var done = false
            if TouchAuth.enabled {
                done = TouchAuth.runHelper(AdminHelper.stopArgs(pids: stuck)).0 && !pmsetSleepDisabled()
            }
            if !done {
                let kills = stuck.map { "/bin/kill \($0) 2>/dev/null;" }.joined(separator: " ")
                _ = adminShell("\(kills) /usr/bin/pmset -a disablesleep 0; exit 0")
            }
        }
        unlink(stopPath)
        if legacy { unlink(legacyStopPath) }
    }

    // MARK: - Update

    private func checkForUpdatesIfDue() {
        let last = UserDefaults.standard.double(forKey: lastUpdateCheckKey)
        guard Date().timeIntervalSince1970 - last > updateCheckInterval else { return }
        checkForUpdates(manual: false)
    }

    @objc func checkUpdatesMenu() {
        checkForUpdates(manual: true)
    }

    private func checkForUpdates(manual: Bool) {
        guard !updateChecking, !updateBusy else { return }
        updateChecking = true
        UserDefaults.standard.set(Date().timeIntervalSince1970, forKey: lastUpdateCheckKey)
        DispatchQueue.global(qos: .utility).async { [weak self] in
            let result = fetchLatestRelease()
            DispatchQueue.main.async {
                guard let self else { return }
                self.updateChecking = false
                switch result {
                case .success(let release):
                    if isVersion(release.version, newerThan: currentAppVersion()) {
                        self.pendingRelease = release
                        self.maybePromptUpdate()
                    } else if manual {
                        self.simpleAlert("최신 버전입니다", "지금 쓰는 버전은 \(currentAppVersion())입니다.")
                    }
                case .failure(let error):
                    if manual {
                        self.simpleAlert("업데이트를 확인하지 못했습니다", error.localizedDescription)
                    }
                }
            }
        }
    }

    /// Never swap the app while sleep prevention is on; wait until the session ends.
    private func maybePromptUpdate() {
        guard let release = pendingRelease, !updatePrompting, !updateBusy,
              !isSessionActive, !isStarting, !isStopping else { return }
        if UserDefaults.standard.bool(forKey: "autoInstallUpdates") {
            pendingRelease = nil
            performUpdate(release)
            return
        }
        updatePrompting = true
        let alert = NSAlert()
        alert.messageText = "새 버전 \(release.version)이 있습니다"
        alert.informativeText = "지금 버전은 \(currentAppVersion())입니다. 업데이트하면 앱이 잠깐 닫혔다가 다시 열립니다."
        alert.addButton(withTitle: "업데이트")
        alert.addButton(withTitle: "나중에")
        alert.addButton(withTitle: "변경 내용 보기")
        let response = alert.runModal()
        updatePrompting = false
        pendingRelease = nil
        switch response {
        case .alertFirstButtonReturn:
            performUpdate(release)
        case .alertThirdButtonReturn:
            NSWorkspace.shared.open(release.pageURL)
        default:
            break
        }
    }

    private func performUpdate(_ release: ReleaseInfo) {
        updateBusy = true
        lastError = nil
        infoMessage = "\(release.version) 내려받는 중…"
        infoColor = .secondaryLabelColor
        updateButtons()
        updateStatusVisuals()
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let prepared = prepareUpdate(release)
            DispatchQueue.main.async {
                guard let self else { return }
                switch prepared {
                case .success(let newApp):
                    if let error = launchInstaller(newApp: newApp) {
                        self.updateFailed(error, release: release)
                    } else {
                        self.infoMessage = "\(release.version) 설치 중 · 곧 다시 열립니다"
                        self.updateStatusVisuals()
                        NSApp.terminate(nil)
                    }
                case .failure(let error):
                    self.updateFailed(error, release: release)
                }
            }
        }
    }

    private func updateFailed(_ error: Error, release: ReleaseInfo) {
        updateBusy = false
        infoMessage = nil
        updateButtons()
        updateStatusVisuals()
        let alert = NSAlert()
        alert.messageText = "업데이트하지 못했습니다"
        alert.informativeText = error.localizedDescription
        alert.addButton(withTitle: "확인")
        alert.addButton(withTitle: "릴리스 페이지 열기")
        if alert.runModal() == .alertSecondButtonReturn {
            NSWorkspace.shared.open(release.pageURL)
        }
    }

    private func simpleAlert(_ title: String, _ text: String) {
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = text
        alert.addButton(withTitle: "확인")
        alert.runModal()
    }

    // MARK: - Status line

    func updateMonitorLine() {
        let battery = monitor.battery
        if let percent = battery.percent {
            // The word says where power comes from: 전원 (adapter) or 배터리.
            batteryItem?.stringValue = (battery.onAC ? "전원 " : "배터리 ") + "\(percent)%"
            batteryItem?.textColor = battery.onAC ? .secondaryLabelColor
                : percent <= lowBatteryPercent ? .systemRed
                : percent < 20 ? .systemOrange : .secondaryLabelColor
            batteryItem?.isHidden = false
            batteryDot?.isHidden = false
        } else {
            batteryItem?.isHidden = true
            batteryDot?.isHidden = true
        }

        switch monitor.thermal {
        case .serious:
            thermalItem?.stringValue = "발열 높음"
            thermalItem?.textColor = .systemOrange
        case .critical:
            thermalItem?.stringValue = "발열 심각"
            thermalItem?.textColor = .systemRed
        case .fair:
            thermalItem?.stringValue = "발열 보통"
            thermalItem?.textColor = .secondaryLabelColor
        default:
            thermalItem?.stringValue = "발열 정상"
            thermalItem?.textColor = .secondaryLabelColor
        }

        if let cpu = monitor.cpu {
            cpuItem?.stringValue = "CPU \(cpu)%"
            cpuItem?.textColor = cpu >= 90 ? .systemOrange : .secondaryLabelColor
        } else {
            cpuItem?.stringValue = "CPU –"
            cpuItem?.textColor = .secondaryLabelColor
        }

        // Number: free %. Color: macOS memory pressure level, same as Activity Monitor.
        let pressureWord: String
        switch monitor.memory {
        case .critical:
            pressureWord = "부족"
            memoryItem?.textColor = .systemRed
        case .warning:
            pressureWord = "주의"
            memoryItem?.textColor = .systemOrange
        case .normal:
            pressureWord = "여유"
            memoryItem?.textColor = .secondaryLabelColor
        }
        if let free = monitor.memoryFree {
            memoryItem?.stringValue = "메모리 여유 \(free)%"
        } else {
            memoryItem?.stringValue = "메모리 \(pressureWord)"
        }
    }

    private func openActivityMonitor() {
        guard let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.apple.ActivityMonitor") else {
            return
        }
        NSWorkspace.shared.openApplication(at: url, configuration: NSWorkspace.OpenConfiguration(), completionHandler: nil)
    }

    private func openBatterySettings() {
        let pane: String
        if #available(macOS 13, *) {
            pane = "x-apple.systempreferences:com.apple.Battery-Settings.extension"
        } else {
            pane = "x-apple.systempreferences:com.apple.preference.battery"
        }
        if let url = URL(string: pane), NSWorkspace.shared.open(url) { return }
        if let app = NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.apple.systempreferences") {
            NSWorkspace.shared.openApplication(at: app, configuration: NSWorkspace.OpenConfiguration(), completionHandler: nil)
        }
    }

    private func beginActivity() {
        guard activity == nil else { return }
        activity = ProcessInfo.processInfo.beginActivity(
            options: [.userInitiatedAllowingIdleSystemSleep, .suddenTerminationDisabled],
            reason: "lidguard session"
        )
    }

    private func endActivity() {
        if let activity {
            ProcessInfo.processInfo.endActivity(activity)
            self.activity = nil
        }
    }
}

@main
enum LidguardApp {
    static let delegate = AppDelegate()

    static func main() {
        let args = Array(CommandLine.arguments.dropFirst())
        if args.first == "--watchdog" {
            exit(Watchdog.main(args))
        }
        if args.first == "--net" {
            exit(NetGuard.main(args))
        }
        let app = NSApplication.shared
        app.delegate = delegate
        let menu = NSMenu()
        let appMenuItem = NSMenuItem()
        menu.addItem(appMenuItem)
        let appMenu = NSMenu()
        let updateItem = NSMenuItem(title: "업데이트 확인…", action: #selector(AppDelegate.checkUpdatesMenu), keyEquivalent: "")
        updateItem.target = delegate
        appMenu.addItem(updateItem)
        appMenu.addItem(NSMenuItem.separator())
        appMenu.addItem(withTitle: "잠자기 방지 종료", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        appMenuItem.submenu = appMenu
        app.mainMenu = menu
        app.setActivationPolicy(.accessory)
        app.run()
    }
}
