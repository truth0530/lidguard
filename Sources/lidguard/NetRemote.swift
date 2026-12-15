// Wi-Fi by voice: `lidguard --net list|connect|result`.
//
// A tool run from a terminal has no Location permission and sees no network
// names, so the command only leaves a request file; the app (or `--net watch`)
// does the work and writes the answer. Switching cuts the caller's own
// connection, so `connect` returns at once and the app carries on alone: if the
// target has no internet within 30 seconds it goes back to the previous Wi-Fi,
// then to the phone hotspot. Only saved or open networks; never a password.

import CoreWLAN
import Foundation

enum NetRemote {
    static var requestPath: String { NetGuard.dir + "/net_request" }
    static var replyPath: String { NetGuard.dir + "/net_reply" }
    static var listPath: String { NetGuard.dir + "/net_list" }
    static var resultPath: String { NetGuard.dir + "/net_result" }

    struct Network: Equatable {
        var ssid: String
        var rssi: Int
        var open: Bool
    }

    private static func now() -> Int { Int(Date().timeIntervalSince1970) }
    private static func write(_ text: String, to path: String) {
        try? text.write(toFile: path, atomically: true, encoding: .utf8)
    }
    private static func read(_ path: String) -> String? { try? String(contentsOfFile: path, encoding: .utf8) }

    // MARK: command side

    /// Leave a request for the app; false when another one is still waiting.
    private static func send(_ verb: String, _ arg: String) -> String {
        NetGuard.ensureDir()
        let id = "\(now())-\(getpid())"
        unlink(replyPath)
        write("\(id)\t\(verb)\t\(arg)\n", to: requestPath)
        return id
    }

    private static func waitReply(_ id: String, seconds: Int) -> String? {
        for _ in 0..<(seconds * 10) {
            if let r = read(replyPath), r.hasPrefix(id + "\n") { return String(r.dropFirst(id.count + 1)) }
            usleep(100_000)
        }
        unlink(requestPath)
        return nil
    }

    static func command(_ args: [String]) -> Int32 {
        let wait = NetGuard.intEnv("LIDGUARD_NET_REPLY_WAIT", 25)
        switch args.first {
        case "list":
            guard let reply = waitReply(send("list", ""), seconds: wait) else {
                print("list-failed: 앱이 응답하지 않습니다 (잠자기 방지 앱이 켜져 있어야 합니다)")
                return 1
            }
            print(reply, terminator: "")
            return reply.hasPrefix("list-failed") ? 1 : 0
        case "connect":
            guard args.count > 1 else { print("connect <번호|이름|hotspot>"); return 2 }
            var target = args.dropFirst().joined(separator: " ")
            if let n = Int(target) {
                guard let list = lastList() else {
                    print("connect-failed: 목록이 없거나 5분이 지났습니다. 먼저 --net list")
                    return 1
                }
                guard n >= 1 && n <= list.count else { print("connect-failed: \(n)번은 없습니다"); return 1 }
                target = list[n - 1]
            }
            guard let reply = waitReply(send("connect", target), seconds: wait) else {
                print("connect-failed: 앱이 응답하지 않습니다 (잠자기 방지 앱이 켜져 있어야 합니다)")
                return 1
            }
            print(reply, terminator: "")
            return reply.hasPrefix("connect-failed") ? 1 : 0
        default:
            print(read(resultPath) ?? "아직 전환 기록이 없습니다")
            return 0
        }
    }

    /// Names from the last `list`, in its order, while it is under 5 minutes old.
    private static func lastList() -> [String]? {
        guard let s = read(listPath) else { return nil }
        var lines = s.split(separator: "\n").map(String.init)
        guard let stamp = lines.first.flatMap({ Int($0) }),
              now() - stamp < NetGuard.intEnv("LIDGUARD_NET_LIST_TTL", 300) else { return nil }
        lines.removeFirst()
        return lines.isEmpty ? nil : lines
    }

    // MARK: app side

    private static let queue = DispatchQueue(label: "lidguard.net.remote", qos: .userInitiated)

    /// Called about once a second; costs one failed open() when idle.
    static func poll() {
        guard access(requestPath, F_OK) == 0 else { return }
        guard let raw = read(requestPath) else { return }
        unlink(requestPath)
        let p = raw.trimmingCharacters(in: .newlines).split(separator: "\t", omittingEmptySubsequences: false).map(String.init)
        // A request left while the app was off is not carried out later.
        guard p.count == 3, let sent = p[0].split(separator: "-").first.flatMap({ Int($0) }),
              now() - sent < 30 else { return }
        queue.async { handle(id: p[0], verb: p[1], arg: p[2]) }
    }

    private static func reply(_ id: String, _ text: String) {
        write("\(id)\n\(text)\n", to: replyPath)
    }

    private static func handle(id: String, verb: String, arg: String) {
        switch verb {
        case "list": reply(id, list())
        case "connect": connect(id: id, target: arg)
        default: break
        }
    }

    /// Strongest first, one line per name. Test file: "SSID<TAB>RSSI[<TAB>open]".
    static func scan() -> [Network]? {
        var found: [String: Network] = [:]
        func add(_ n: Network) {
            if let old = found[n.ssid], old.rssi >= n.rssi { return }
            found[n.ssid] = n
        }
        if let file = NetGuard.env["LIDGUARD_FAKE_SCAN_FILE"] {
            guard let s = read(file) else { return nil }
            for line in s.split(separator: "\n") {
                let p = line.split(separator: "\t").map(String.init)
                add(Network(ssid: p[0], rssi: p.count > 1 ? Int(p[1]) ?? -60 : -60,
                            open: p.count > 2 && p[2] == "open"))
            }
        } else {
            let pulse = NetGuard.ActivityPulse()
            if readLidState() == .closed { pulse.begin() }
            defer { pulse.end() }
            var scanned = false
            // Two passes: one scan often leaves out a network that is right there.
            for _ in 0..<2 {
                autoreleasepool {
                    guard let iface = CWWiFiClient.shared().interface(),
                          let nets = try? iface.scanForNetworks(withSSID: nil) else { return }
                    scanned = true
                    for n in nets {
                        guard let s = n.ssid, !s.isEmpty else { continue }
                        add(Network(ssid: s, rssi: n.rssiValue, open: n.supportsSecurity(.none)))
                    }
                }
            }
            if !scanned { return nil }
        }
        return found.values.sorted { $0.rssi != $1.rssi ? $0.rssi > $1.rssi : $0.ssid < $1.ssid }
    }

    private static func list() -> String {
        guard let dev = NetGuard.wifiDevice(), let nets = scan() else { return "list-failed: 와이파이 검색에 실패했습니다" }
        if nets.isEmpty { return "list-failed: 이름이 보이는 와이파이가 없습니다 (위치 권한 확인)" }
        let saved = Set(NetGuard.savedNetworks(dev))
        let current = NetGuard.snapshot().ssid
        let shown = Array(nets.prefix(12))
        write(([String(now())] + shown.map { $0.ssid }).joined(separator: "\n") + "\n", to: listPath)
        return shown.enumerated().map { i, n in
            var tags = [n.rssi >= -60 ? "강함" : (n.rssi >= -72 ? "보통" : "약함")]
            if saved.contains(n.ssid) { tags.append("저장됨") }
            else if n.open { tags.append("열림") }
            else { tags.append("암호 필요(연결 불가)") }
            if n.ssid == current { tags.append("지금 연결") }
            return "\(i + 1). \(n.ssid) · \(tags.joined(separator: " · "))"
        }.joined(separator: "\n")
    }

    private static func result(_ text: String) {
        NetGuard.log("remote: " + text)
        let f = DateFormatter()
        f.dateFormat = "HH:mm:ss"
        write("\(f.string(from: Date())) \(text)\n", to: resultPath)
    }

    /// Online on `ssid` within `seconds`. A login page counts as no internet.
    private static func tryJoin(_ ssid: String, dev: String, seconds: Int) -> Bool {
        let deadline = Date().addingTimeInterval(TimeInterval(seconds))
        let (rc, out) = NetGuard.run(NetGuard.networksetup, ["-setairportnetwork", dev, ssid],
                                     timeout: TimeInterval(seconds))
        NetGuard.log("remote join ssid=\(ssid) rc=\(rc)\(out.isEmpty ? "" : " out=\(out)")")
        let failed = rc != 0 || out.range(of: #"(?i)could not|failed|error|not find"#, options: .regularExpression) != nil
        repeat {
            if NetGuard.internetOK() {
                let s = NetGuard.snapshot()
                // A clean join is trusted when the name is hidden; a failed one is not.
                if s.onWifi && (s.ssid == ssid || (!failed && s.ssid == nil)) {
                    if let r = s.router { NetGuard.remember(router: r, ssid: ssid) }
                    return true
                }
            }
            sleep(2)
        } while Date() < deadline
        return false
    }

    private static func connect(id: String, target raw: String) {
        let hot = NetGuard.hotspotSSID
        let target = ["hotspot", "핫스팟"].contains(raw.lowercased()) ? hot : raw
        guard let dev = NetGuard.wifiDevice() else { return reply(id, "connect-failed: Wi-Fi 장치가 없습니다") }
        let saved = Set(NetGuard.savedNetworks(dev))
        if target != hot && !saved.contains(target) && scan()?.contains(where: { $0.ssid == target && $0.open }) != true {
            return reply(id, "connect-failed: \(target)은(는) 저장된 망도 열린 망도 아닙니다. 암호는 맥에서 직접 입력하세요")
        }
        // Another switch (or a manual hold on the lock) may be running.
        let fd = open(NetGuard.opLockPath, O_RDWR | O_CREAT, 0o600)
        defer { if fd >= 0 { close(fd) } }
        var locked = false
        for _ in 0..<50 where !locked {
            locked = fd >= 0 && flock(fd, LOCK_EX | LOCK_NB) == 0
            if !locked { usleep(200_000) }
        }
        guard locked else { return reply(id, "connect-failed: 다른 전환이나 고정이 진행 중입니다") }
        defer { flock(fd, LOCK_UN) }

        let before = NetGuard.snapshot()
        let previous = before.onWifi && before.online ? before.ssid : nil
        let keptBefore = NetGuard.keptNetwork()
        if before.online && before.ssid == target { return reply(id, "이미 \(target)에 연결돼 있고 인터넷이 됩니다") }
        let delay = NetGuard.intEnv("LIDGUARD_NET_CONNECT_DELAY", 4)
        let limit = NetGuard.intEnv("LIDGUARD_NET_CONNECT_TIMEOUT", 30)
        result("\(target) 연결 시도 중")
        reply(id, "\(delay)초 뒤 \(target)(으)로 옮깁니다. 통화가 잠깐 끊길 수 있습니다. 안 되면 자동으로 돌아옵니다. 잠시 뒤 --net result 로 확인하세요")
        sleep(UInt32(delay))

        if target == hot {
            NetGuard.dropKeep("hotspot requested")
            if NetGuard.switchTo(.hotspot, ssid: nil, reason: "remote") == .online, NetGuard.snapshot().isHotspot {
                NetGuard.setPin(hot)
                return result("성공: 핫스팟(\(hot))에 연결됐고 인터넷이 됩니다")
            }
        } else if tryJoin(target, dev: dev, seconds: limit) {
            NetGuard.setPin(target)
            if !NetGuard.ranking().contains(target) { NetGuard.keep(target, why: "asked by voice") }
            return result("성공: \(target)에 연결됐고 인터넷이 됩니다")
        }

        // Back to where we were, then the phone, then whatever works.
        NetGuard.log("remote: \(target) failed; going back")
        if target != hot && !saved.contains(target) {
            let (rc, _) = NetGuard.run(NetGuard.networksetup, ["-removepreferredwirelessnetwork", dev, target], timeout: 10)
            NetGuard.log("remote: forget open network \(target) rc=\(rc)")
        }
        var back: String?
        if let p = previous, p != target, p != hot, saved.contains(p), tryJoin(p, dev: dev, seconds: limit) {
            back = p
            if keptBefore == p { NetGuard.keep(p, why: "restored") }
        }
        if back == nil {
            _ = NetGuard.switchTo(.hotspot, ssid: nil, reason: "remote-fallback")
            var s = NetGuard.snapshot()
            if !s.online {
                _ = NetGuard.switchTo(.auto, ssid: nil, reason: "remote-fallback")
                s = NetGuard.snapshot()
            }
            if s.online { back = s.ssid ?? "다른 연결" }
        }
        if let back {
            result("실패: \(target)은(는) 인터넷이 안 됩니다(로그인 페이지 포함). \(back)(으)로 돌아왔습니다")
        } else {
            result("실패: \(target) 연결이 안 됐고 아직 인터넷이 없습니다. 앱이 계속 복구를 시도합니다")
        }
    }
}
