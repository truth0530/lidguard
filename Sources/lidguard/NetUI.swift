import AppKit
import CoreLocation

let netAutoSwitchKey = "netAutoSwitch"

/// Panel row for the network keeper, the ranking window and Location access.
extension AppDelegate {
    func buildNetworkCard() -> NSView {
        let title = NSTextField(labelWithString: "네트워크")
        title.font = NSFont.systemFont(ofSize: 13, weight: .semibold)
        title.setContentHuggingPriority(.required, for: .horizontal)

        let auto = NSButton(checkboxWithTitle: "자동 전환", target: self, action: #selector(netAutoChanged))
        auto.controlSize = .small
        auto.font = NSFont.systemFont(ofSize: 11)
        auto.state = UserDefaults.standard.object(forKey: netAutoSwitchKey) as? Bool ?? true ? .on : .off
        auto.toolTip = "앱이 켜져 있는 동안, 잡히는 네트워크 중 가장 높은 순위에 붙고 끊기면 스스로 다시 잇습니다"
        netAutoCheck = auto

        let rank = NSButton(title: "순위…", target: self, action: #selector(openRankingWindow))
        rank.bezelStyle = .rounded
        rank.controlSize = .small
        rank.font = NSFont.systemFont(ofSize: 11)

        let switcher = NSPopUpButton(frame: .zero, pullsDown: true)
        switcher.controlSize = .small
        switcher.font = NSFont.systemFont(ofSize: 11)
        switcher.target = self
        switcher.action = #selector(netSwitchChosen(_:))
        netSwitchPopup = switcher
        rebuildSwitchMenu()

        let fill = NSView()
        fill.setContentHuggingPriority(.defaultLow, for: .horizontal)
        let header = NSStackView(views: [title, fill, auto, switcher, rank])
        header.orientation = .horizontal
        header.alignment = .centerY
        header.spacing = 8

        let status = NSTextField(labelWithString: "확인 중…")
        status.font = NSFont.systemFont(ofSize: 11)
        status.textColor = .secondaryLabelColor
        status.lineBreakMode = .byTruncatingTail
        status.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        netStatusLabel = status

        let card = NSStackView(views: [header, status])
        card.orientation = .vertical
        card.alignment = .leading
        card.spacing = 4
        header.widthAnchor.constraint(equalTo: card.widthAnchor).isActive = true
        status.widthAnchor.constraint(equalTo: card.widthAnchor).isActive = true
        return card
    }

    func startNetKeeperIfEnabled() {
        netKeeper.onUpdate = { [weak self] s, busy in self?.netUpdated(s, busy: busy) }
        if netAutoCheck?.state == .on {
            if !netKeeper.start() {
                netStatusLabel?.stringValue = "다른 곳에서 감시가 이미 돌고 있습니다"
            }
        } else {
            netStatusLabel?.stringValue = "자동 전환 꺼짐"
            refreshNetStatusOnce()
        }
    }

    @objc func netAutoChanged() {
        let on = netAutoCheck?.state == .on
        UserDefaults.standard.set(on, forKey: netAutoSwitchKey)
        if on {
            netKeeper.start()
        } else {
            netKeeper.stop()
            netDown = false
            updateStatusIcon()
            refreshNetStatusOnce()
        }
    }

    /// One reading without the keeper (auto switching off).
    func refreshNetStatusOnce() {
        DispatchQueue.global(qos: .utility).async { [weak self] in
            let s = NetGuard.snapshot()
            DispatchQueue.main.async { self?.netUpdated(s, busy: false, keeperOn: false) }
        }
    }

    func netUpdated(_ s: NetGuard.Snapshot, busy: Bool, keeperOn: Bool = true) {
        var text = s.korean
        if busy { text += " · 바꾸는 중…" }
        if let pin = NetGuard.activePin() { text += " · 수동 \(pin) 유지 중" }
        if !keeperOn { text += " · 자동 전환 꺼짐" }
        netStatusLabel?.stringValue = text
        netStatusLabel?.textColor = s.online ? .secondaryLabelColor : .systemOrange
        let down = keeperOn && !s.online
        if down != netDown {
            netDown = down
            updateStatusIcon()
        }
    }

    // MARK: manual switch

    func rebuildSwitchMenu() {
        guard let popup = netSwitchPopup else { return }
        popup.removeAllItems()
        popup.addItem(withTitle: "전환")  // pull-down title
        let menu = popup.menu!
        let auto = NSMenuItem(title: "자동 (순위대로)", action: nil, keyEquivalent: "")
        auto.representedObject = "auto"
        menu.addItem(auto)
        menu.addItem(.separator())
        for (i, name) in NetGuard.ranking().enumerated() {
            let item = NSMenuItem(title: "\(i + 1). \(name)", action: nil, keyEquivalent: "")
            item.representedObject = "ssid:" + name
            menu.addItem(item)
        }
    }

    @objc func netSwitchChosen(_ sender: NSPopUpButton) {
        guard let what = sender.selectedItem?.representedObject as? String else { return }
        netStatusLabel?.stringValue = "바꾸는 중…"
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            if what == "auto" {
                NetGuard.clearPin()
                _ = NetGuard.switchCommand(.auto, ssid: nil)
            } else {
                let name = String(what.dropFirst(5))
                _ = name == NetGuard.hotspotSSID
                    ? NetGuard.switchCommand(.hotspot, ssid: nil)
                    : NetGuard.switchCommand(.wifi, ssid: name)
            }
            DispatchQueue.main.async {
                self?.netKeeper.poke()
                self?.refreshNetStatusOnce()
            }
        }
    }

    // MARK: ranking window

    @objc func openRankingWindow() {
        if rankingController == nil {
            rankingController = NetRankingWindowController { [weak self] in
                self?.rebuildSwitchMenu()
                self?.netKeeper.poke()
            }
        }
        rankingController?.reload()
        rankingController?.showWindow(nil)
        rankingController?.window?.center()
        rankingController?.window?.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    // MARK: Location (only to read the current SSID)

    func requestLocationIfNeeded() {
        let m = locationManager ?? CLLocationManager()
        locationManager = m
        let status: CLAuthorizationStatus
        if #available(macOS 11.0, *) { status = m.authorizationStatus } else { status = CLLocationManager.authorizationStatus() }
        if status == .notDetermined {
            if #available(macOS 11.0, *) { m.requestWhenInUseAuthorization() } else { m.startUpdatingLocation(); m.stopUpdatingLocation() }
        }
    }
}

/// Ranked list of saved networks: add from saved, move up/down, remove.
final class NetRankingWindowController: NSWindowController, NSTableViewDataSource, NSTableViewDelegate {
    private var list: [String] = []
    private var saved: [String] = []
    private let table = NSTableView()
    private let addPopup = NSPopUpButton(frame: .zero, pullsDown: true)
    private let onChange: () -> Void

    init(onChange: @escaping () -> Void) {
        self.onChange = onChange
        let w = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 360, height: 320),
                        styleMask: [.titled, .closable, .utilityWindow], backing: .buffered, defer: false)
        w.title = "네트워크 우선순위"
        w.level = .statusBar
        w.isReleasedWhenClosed = false
        super.init(window: w)
        build()
    }

    required init?(coder: NSCoder) { fatalError() }

    private func build() {
        let col = NSTableColumn(identifier: .init("name"))
        col.title = "순위 · 네트워크"
        table.addTableColumn(col)
        table.headerView = nil
        table.dataSource = self
        table.delegate = self
        table.rowHeight = 22
        let scroll = NSScrollView()
        scroll.documentView = table
        scroll.hasVerticalScroller = true
        scroll.borderType = .bezelBorder

        let note = NSTextField(wrappingLabelWithString:
            "잡히는 것 중 가장 높은 순위에 붙습니다. 하나도 안 잡히면 저장된 다른 와이파이로 버티다가, 순위에 있는 네트워크가 보이면 그쪽으로 옮깁니다.")
        note.font = NSFont.systemFont(ofSize: 11)
        note.textColor = .secondaryLabelColor

        addPopup.target = self
        addPopup.action = #selector(addChosen)
        let up = NSButton(title: "↑", target: self, action: #selector(rankUp))
        let down = NSButton(title: "↓", target: self, action: #selector(rankDown))
        let remove = NSButton(title: "빼기", target: self, action: #selector(removeRow))
        let buttons = NSStackView(views: [addPopup, NSView(), up, down, remove])
        buttons.orientation = .horizontal
        buttons.spacing = 6

        let root = NSStackView(views: [note, scroll, buttons])
        root.orientation = .vertical
        root.alignment = .leading
        root.spacing = 10
        root.edgeInsets = NSEdgeInsets(top: 12, left: 14, bottom: 12, right: 14)
        root.translatesAutoresizingMaskIntoConstraints = false
        window!.contentView = NSView()
        window!.contentView!.addSubview(root)
        NSLayoutConstraint.activate([
            root.topAnchor.constraint(equalTo: window!.contentView!.topAnchor),
            root.leadingAnchor.constraint(equalTo: window!.contentView!.leadingAnchor),
            root.trailingAnchor.constraint(equalTo: window!.contentView!.trailingAnchor),
            root.bottomAnchor.constraint(equalTo: window!.contentView!.bottomAnchor),
            scroll.widthAnchor.constraint(equalTo: root.widthAnchor, constant: -28),
            note.widthAnchor.constraint(equalTo: scroll.widthAnchor),
            buttons.widthAnchor.constraint(equalTo: scroll.widthAnchor),
            scroll.heightAnchor.constraint(greaterThanOrEqualToConstant: 170)
        ])
    }

    func reload() {
        list = NetGuard.ranking()
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let saved = NetGuard.wifiDevice().map { NetGuard.savedNetworks($0) } ?? []
            DispatchQueue.main.async {
                self?.saved = saved
                self?.rebuildAddMenu()
            }
        }
        table.reloadData()
    }

    private func rebuildAddMenu() {
        addPopup.removeAllItems()
        addPopup.addItem(withTitle: "저장된 네트워크 추가")
        for name in saved where !list.contains(name) {
            addPopup.addItem(withTitle: name)
        }
    }

    private func commit(select row: Int?) {
        NetGuard.saveRanking(list)
        NetGuard.log("ranking set (panel): " + list.joined(separator: " > "))
        table.reloadData()
        if let row, row >= 0, row < list.count { table.selectRowIndexes([row], byExtendingSelection: false) }
        rebuildAddMenu()
        onChange()
    }

    @objc private func addChosen() {
        guard let name = addPopup.titleOfSelectedItem, addPopup.indexOfSelectedItem > 0 else { return }
        list.append(name)
        commit(select: list.count - 1)
    }

    @objc private func rankUp() {
        let r = table.selectedRow
        guard r > 0 else { return }
        list.swapAt(r, r - 1)
        commit(select: r - 1)
    }

    @objc private func rankDown() {
        let r = table.selectedRow
        guard r >= 0, r < list.count - 1 else { return }
        list.swapAt(r, r + 1)
        commit(select: r + 1)
    }

    @objc private func removeRow() {
        let r = table.selectedRow
        guard r >= 0 else { return }
        list.remove(at: r)
        commit(select: min(r, list.count - 1))
    }

    func numberOfRows(in tableView: NSTableView) -> Int { list.count }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        let name = list[row]
        let mark = name == NetGuard.hotspotSSID ? "  (내 아이폰 핫스팟)" : ""
        let field = NSTextField(labelWithString: "\(row + 1).  \(name)\(mark)")
        field.font = NSFont.systemFont(ofSize: 12)
        return field
    }
}
