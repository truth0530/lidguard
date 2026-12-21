// Network keeper (1.9.2). Runs inside the menu bar app while it is open and
// stops with it. `lidguard --net …` is the one-shot command for agents
// (voice Claude via herdr): status, auto, hotspot, wifi [SSID], rank.
//
// Why: the MacBook rides in a bag with the lid closed and is driven by voice
// over herdr. When the connection drops (elevator, flaky hotspot) nobody can
// reach the Mac to reconnect it, and when the user arrives at home or the
// office the phone hotspot should be let go. So, with no human and no prompts:
//   1. The user ranks saved networks (net_ranking, one SSID per line, best
//      first; default: empty; register your phone with `--net phone <name>`).
//   2. Always sit on the highest-ranked network on the air. While online on a
//      lower one, move up when a higher one has been seen in two scans in a
//      row, the current network has been held for a while, and that target
//      has not failed recently. If the target has no internet, go straight
//      back (the radio cannot test a network without joining it).
//   3. Internet gone: try usable ranked networks and the phone first. At
//      most one strong saved fallback per pass, never a weak unranked one.
//   4. A manual `hotspot` / `wifi` switch is held for 30 minutes (net_pin)
//      before ranking takes over again; `auto` clears it.
// Only saved networks are joined. Their order and auto-join settings in macOS
// are never edited. No admin rights: everything runs as the user.
//
// The current SSID is visible only with Location permission (asked once from
// the panel). Without it the network is recognised by its router hardware
// address (`NetworkSignature`), recorded with the SSID after each join.
//
// Test hooks (environment): LIDGUARD_NETWORKSETUP, LIDGUARD_CURL,
// LIDGUARD_NET_DIR, LIDGUARD_NET_POLL, LIDGUARD_NET_OFFLINE_POLL,
// LIDGUARD_NET_RECHECK, LIDGUARD_NET_BACKOFF, LIDGUARD_NET_COOLDOWN,
// LIDGUARD_NET_JOIN_WAIT, LIDGUARD_NET_AUTOJOIN_WAIT, LIDGUARD_NET_SCAN_EVERY,
// LIDGUARD_NET_MIN_DWELL, LIDGUARD_NET_UPGRADE_BACKOFF, LIDGUARD_NET_PIN,
// LIDGUARD_FAKE_NET_SIG_FILE, LIDGUARD_FAKE_SCAN_FILE, LIDGUARD_FAKE_SSID_FILE.

import Foundation
import SystemConfiguration
import CoreWLAN
import Network
import IOKit.pwr_mgt

enum NetGuard {
    /// Keep the personal device name out of the app and its source.
    static let hotspotSSID: String = {
        if let file = try? String(contentsOfFile: dir + "/net_hotspot_ssid", encoding: .utf8) {
            let name = file.trimmingCharacters(in: .newlines)
            if !name.isEmpty && !name.contains(where: { $0.isNewline }) { return name }
        }
        // Older installs recorded hotspot-only router addresses. Recover a
        // name only when the learned router table gives a unique match.
        if let old = try? String(contentsOfFile: legacyKnownPath, encoding: .utf8) {
            let learned = learnedRouterMap()
            let names = Set(old.split(separator: "\n").compactMap { learned[$0.lowercased()] })
            if names.count == 1, let name = names.first { return name }
        }
        // No personal default: each user registers their own phone.
        return ""
    }()
    /// Weaker than this, a higher-ranked network is not worth leaving a
    /// working connection for.
    static var upgradeMinRSSI: Int { -intEnv("LIDGUARD_NET_UPGRADE_DBM", 72) }
    /// From this signal up, one sighting of a higher-ranked network is enough.
    static var upgradeStrongRSSI: Int { -intEnv("LIDGUARD_NET_STRONG_DBM", 65) }

    static let env = ProcessInfo.processInfo.environment

    static var dir: String {
        if let d = env["LIDGUARD_NET_DIR"], !d.isEmpty { return d }
        return NSHomeDirectory() + "/Library/Application Support/lidguard"
    }
    static var logPath: String { dir + "/net.log" }
    static var keeperLockPath: String { dir + "/net.keeper.lock" }
    static var opLockPath: String { dir + "/net.op.lock" }
    static var rankingPath: String { dir + "/net_ranking" }
    static var routersPath: String { dir + "/net_routers" }
    static var mobilePath: String { dir + "/net_mobile" }
    static var legacyKnownPath: String { dir + "/net_known_routers" }
    static var pinPath: String { dir + "/net_pin" }
    static var keepPath: String { dir + "/net_keep" }

    // MARK: kept Wi-Fi
    // An unranked Wi-Fi the user has actually used (or asked to keep). While it
    // stays online it is not abandoned for the phone; losing it forgets it.

    static func keptNetwork() -> String? {
        guard let s = try? String(contentsOfFile: keepPath, encoding: .utf8) else { return nil }
        let p = s.trimmingCharacters(in: .newlines).split(separator: "\t").map(String.init)
        guard p.count == 2, let until = TimeInterval(p[1]), Date().timeIntervalSince1970 < until else { return nil }
        return p[0]
    }

    static func keep(_ ssid: String, why: String) {
        let until = Int(Date().timeIntervalSince1970) + intEnv("LIDGUARD_NET_KEEP", 43200)
        if keptNetwork() != ssid { log("keeping \(ssid) (\(why)): not leaving it for the hotspot while it works") }
        try? "\(ssid)\t\(until)\n".write(toFile: keepPath, atomically: true, encoding: .utf8)
    }

    static func dropKeep(_ why: String) {
        if let k = keptNetwork() { log("no longer keeping \(k): \(why)") }
        unlink(keepPath)
    }
    static var networksetup: String { env["LIDGUARD_NETWORKSETUP"] ?? "/usr/sbin/networksetup" }

    static func intEnv(_ key: String, _ def: Int) -> Int {
        if let v = env[key], let n = Int(v), n >= 0 { return n }
        return def
    }
    static func listEnv(_ key: String, _ def: [Int]) -> [Int] {
        guard let v = env[key] else { return def }
        let l = v.split(separator: ",").compactMap { Int($0) }
        return l.isEmpty ? def : l
    }

    static func ensureDir() {
        try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true,
                                                 attributes: [.posixPermissions: 0o700])
    }

    // MARK: command line

    static func main(_ rawArgs: [String]) -> Int32 {
        let args = Array(rawArgs.dropFirst())  // drop "--net"
        ensureDir()
        switch args.first ?? "status" {
        case "instant":
            switch args.dropFirst().first ?? "status" {
            case "on", "off":
                do { try InstantHotspot.configure(args[1] == "on") }
                catch { print("instant 설정 저장 실패"); return 1 }
            case "request":
                guard InstantHotspot.enabled, !fakeWifi, getuid() != 0 else { return 1 }
                InstantHotspot.requestPermission()
            case "inspect":
                let result = InstantHotspot.select(inspectOnly: true) { false }
                print("instant inspect=\(result.rawValue) (no click)")
                return result == .ready ? 0 : 1
            case "status": break
            default: print("instant [on|off|status|inspect|request]"); return 2
            }
            print("instant enabled=\(InstantHotspot.enabled) accessibility=\(InstantHotspot.trusted)")
            return 0
        case "status":
            let s = snapshot()
            var extra = " keeper=" + (keeperRunning() ? "running" : "stopped")
            if let p = activePin() { extra += " pin=\(p)" }
            if let k = keptNetwork() { extra += " keep=\(k)" }
            print(s.line + extra + " · " + s.korean)
            return s.online ? 0 : 1
        case "list", "result":
            return NetRemote.command(args)
        case "keep":
            // keep [SSID|off]: hold on to this Wi-Fi instead of going to the phone.
            if args.count > 1 && args[1] == "off" {
                dropKeep("asked")
                print("keep off")
                return 0
            }
            let s = snapshot()
            guard let name = args.count > 1 ? args[1] : (s.onWifi ? s.ssid : nil), name != hotspotSSID else {
                print("keep-failed: 유지할 Wi-Fi가 없습니다")
                return 1
            }
            keep(name, why: "asked")
            print("keep \(name)")
            return 0
        case "connect" where args.count > 1:
            return NetRemote.command(args)
        case "auto", "connect":
            clearPin()
            dropKeep("auto requested")
            return switchCommand(.auto, ssid: nil)
        case "hotspot":
            return switchCommand(.hotspot, ssid: nil)
        case "wifi":
            return switchCommand(.wifi, ssid: args.count > 1 ? args[1] : nil)
        case "rank":
            if args.count > 1 && args[1] == "set" {
                let list = Array(args.dropFirst(2))
                let saved = wifiDevice().map { savedNetworks($0) } ?? []
                let unsaved = list.filter { !saved.contains($0) }
                if !unsaved.isEmpty {
                    print("rank-failed: 저장되지 않은 네트워크 \(unsaved.joined(separator: ", "))")
                    return 1
                }
                let before = ranking()
                saveRanking(list)
                syncFallbackExclusion(old: before, new: list)
                log("ranking set: " + list.joined(separator: " > "))
            }
            for (i, n) in ranking().enumerated() { print("\(i + 1). \(n)") }
            return 0
        case "phone":
            // Register this Mac's own phone hotspot name (no default is shipped).
            if args.count > 1 {
                let name = args[1].trimmingCharacters(in: .whitespacesAndNewlines)
                guard !name.isEmpty, !name.contains(where: { $0.isNewline }) else { print("phone-failed: 이름이 올바르지 않습니다"); return 1 }
                ensureDir()
                try? (name + "\n").write(toFile: dir + "/net_hotspot_ssid", atomically: true, encoding: .utf8)
                log("phone hotspot name registered (restart the app to apply)")
            }
            print(hotspotSSID.isEmpty ? "(등록 안 됨)" : hotspotSSID)
            return 0
        case "mobile":
            // Networks that travel with you (train Wi-Fi): leave fast, return slow.
            if args.count > 1 && args[1] == "set" {
                let list = Array(args.dropFirst(2))
                try? (list.joined(separator: "\n") + "\n").write(toFile: mobilePath, atomically: true, encoding: .utf8)
                log("mobile set: " + list.joined(separator: ", "))
            }
            for n in mobileNetworks() { print(n) }
            return 0
        case "learn":
            // Record the current router as this SSID (default: the hotspot).
            let s = snapshot()
            let name = args.count > 1 ? args[1] : hotspotSSID
            guard !name.isEmpty else { print("learn-failed: 핫스팟 이름이 아직 등록되지 않았습니다 (--net phone <이름>)"); return 1 }
            guard s.onWifi, let r = s.router else {
                print("learn-failed: Wi-Fi가 기본 경로가 아니거나 라우터 주소가 없습니다")
                return 1
            }
            remember(router: r, ssid: name)
            log("learn router=\(r) ssid=\(name)")
            print("learned router=\(r) ssid=\(name)")
            return 0
        case "watch":
            // Headless keeper, for tests. The app runs the same keeper.
            // Block SIGTERM/SIGINT before any thread starts, then wait for one.
            var set = sigset_t()
            sigemptyset(&set)
            sigaddset(&set, SIGTERM)
            sigaddset(&set, SIGINT)
            pthread_sigmask(SIG_BLOCK, &set, nil)
            let k = NetKeeper()
            guard k.start() else { print("already-running"); return 0 }
            Thread { while true { NetRemote.poll(); usleep(200_000) } }.start()
            var sig: Int32 = 0
            sigwait(&set, &sig)
            k.stop()
            return 0
        case "start", "stop":
            print("감시는 잠자기 방지 앱 안에서 돕니다. 앱을 켜면 시작하고 끄면 멈춥니다 (패널의 자동 전환 체크).")
            return 0
        default:
            FileHandle.standardError.write(
                "usage: lidguard --net status|auto|hotspot|instant [on|off|status|inspect|request]|wifi [SSID]|keep [SSID|off]|list|connect <번호|이름|hotspot>|result|rank [set SSID…]|mobile [set SSID…]|learn [SSID]\n".data(using: .utf8)!)
            return 2
        }
    }

    // MARK: ranking, routers, pin

    static func ranking() -> [String] {
        guard let s = try? String(contentsOfFile: rankingPath, encoding: .utf8) else { return hotspotSSID.isEmpty ? [] : [hotspotSSID] }
        return s.split(separator: "\n").map(String.init).filter { !$0.isEmpty }
    }

    /// Wi-Fi that was taken off the ranking must not come back as a fallback.
    static var noFallbackPath: String { dir + "/net_no_fallback" }
    static func noFallbackList() -> [String] {
        guard let s = try? String(contentsOfFile: noFallbackPath, encoding: .utf8) else { return [] }
        return s.split(separator: "\n").map(String.init).filter { !$0.isEmpty }
    }
    /// Keep the exclusion file in step with a ranking change: names that left
    /// the ranking are excluded, names that joined it are allowed again.
    static func syncFallbackExclusion(old: [String], new: [String]) {
        let removed = old.filter { !new.contains($0) && $0 != hotspotSSID }
        let added = new.filter { !old.contains($0) }
        guard !removed.isEmpty || !added.isEmpty else { return }
        var list = noFallbackList()
        for n in removed where !list.contains(n) {
            list.append(n)
            log("fallback excluded (left the ranking): \(n)")
        }
        list.removeAll { added.contains($0) }
        ensureDir()
        try? (list.joined(separator: "\n") + (list.isEmpty ? "" : "\n"))
            .write(toFile: noFallbackPath, atomically: true, encoding: .utf8)
    }

    static func saveRanking(_ list: [String]) {
        var seen = Set<String>()
        let clean = list.filter { !$0.isEmpty && seen.insert($0).inserted }
        try? (clean.joined(separator: "\n") + "\n").write(toFile: rankingPath, atomically: true, encoding: .utf8)
    }

    // MARK: networks that move (train Wi-Fi)

    /// Leave at the first failed internet check, come back only after a long
    /// steady signal and a speed check, stop trying once gone from the scans,
    /// and wait longer after each failure.
    static func mobileNetworks() -> [String] {
        guard let s = try? String(contentsOfFile: mobilePath, encoding: .utf8) else { return [] }
        return s.split(separator: "\n").map(String.init).filter { !$0.isEmpty }
    }
    static func isMobile(_ ssid: String?) -> Bool { ssid.map { mobileNetworks().contains($0) } ?? false }
    static var mobileAbsent: [String: Int] = [:]
    static var departed: Set<String> = []
    static var mobileFails: [String: Int] = [:]
    static var mobileBlockedUntil: [String: Date] = [:]

    /// A full scan with nothing of a moving network: after a few such scans
    /// we have left it (got off the train). Seen strong again: allowed again.
    static func observeScan(_ air: [String: Int]) {
        let mobile = mobileNetworks()
        guard !mobile.isEmpty, air.count >= intEnv("LIDGUARD_NET_GONE_MIN_SEEN", 5) else { return }
        for m in mobile {
            if let r = air[m] {
                mobileAbsent[m] = 0
                if departed.contains(m) && r >= upgradeMinRSSI {
                    departed.remove(m)
                    log("\(m) seen strong again (\(r)dBm): may be tried again")
                }
            } else {
                let n = (mobileAbsent[m] ?? 0) + 1
                mobileAbsent[m] = n
                if n >= intEnv("LIDGUARD_NET_GONE_SCANS", 2) && departed.insert(m).inserted {
                    log("\(m) not in \(n) scans: left behind, not tried until seen strong again")
                }
            }
        }
    }

    static func mobileAllowed(_ ssid: String) -> Bool {
        guard isMobile(ssid) else { return true }
        return !departed.contains(ssid) && (mobileBlockedUntil[ssid] ?? .distantPast) <= Date()
    }

    /// Online, and not on a moving network that just failed its checks.
    static func goodNow(_ s: Snapshot) -> Bool {
        s.online && (s.ssid.map { mobileAllowed($0) } ?? true)
    }

    static func mobileFailed(_ ssid: String, why: String) {
        guard isMobile(ssid) else { return }
        let n = (mobileFails[ssid] ?? 0) + 1
        mobileFails[ssid] = n
        let steps = listEnv("LIDGUARD_NET_MOBILE_BACKOFF", [60, 120, 240, 480, 900])
        let w = steps[min(n - 1, steps.count - 1)]
        mobileBlockedUntil[ssid] = Date().addingTimeInterval(TimeInterval(w))
        log("\(ssid) failed (\(why)), \(n) in a row: not tried for \(w)s")
    }

    /// Download speed in kbit/s (a 1 MB test file), nil when it failed.
    static func downloadKbps() -> Double? {
        let curl = env["LIDGUARD_CURL"] ?? "/usr/bin/curl"
        let url = env["LIDGUARD_NET_SPEED_URL"] ?? "https://speed.cloudflare.com/__down?bytes=1000000"
        let (rc, out) = run(curl, ["-s", "-o", "/dev/null", "-m", "8", "-w", "%{speed_download}", url], timeout: 12)
        guard let bps = Double(out.trimmingCharacters(in: .whitespacesAndNewlines)), rc == 0 || bps > 0 else { return nil }
        return bps * 8 / 1000
    }

    static func rank(of ssid: String?) -> Int? {
        guard let ssid else { return nil }
        return ranking().firstIndex(of: ssid)
    }

    /// router hardware address → SSID, learned at each successful join.
    private static func learnedRouterMap() -> [String: String] {
        var map: [String: String] = [:]
        if let s = try? String(contentsOfFile: routersPath, encoding: .utf8) {
            for line in s.split(separator: "\n") {
                let p = line.split(separator: "\t", maxSplits: 1).map(String.init)
                if p.count == 2 { map[p[0].lowercased()] = p[1] }
            }
        }
        return map
    }

    static func routerMap() -> [String: String] {
        var map = learnedRouterMap()
        // 1.9.0/1.9.1 recorded only the hotspot's routers.
        if let s = try? String(contentsOfFile: legacyKnownPath, encoding: .utf8) {
            for r in s.split(separator: "\n") where !hotspotSSID.isEmpty && map[String(r).lowercased()] == nil {
                map[String(r).lowercased()] = hotspotSSID
            }
        }
        return map
    }

    static func remember(router: String, ssid: String) {
        var map = routerMap()
        guard map[router] != ssid else { return }
        map[router] = ssid
        let body = map.keys.sorted().map { "\($0)\t\(map[$0]!)" }.joined(separator: "\n") + "\n"
        try? body.write(toFile: routersPath, atomically: true, encoding: .utf8)
    }

    static func setPin(_ ssid: String) {
        let until = Int(Date().timeIntervalSince1970) + intEnv("LIDGUARD_NET_PIN", 1800)
        try? "\(ssid)\t\(until)\n".write(toFile: pinPath, atomically: true, encoding: .utf8)
    }
    static func clearPin() { unlink(pinPath) }
    static func activePin() -> String? {
        guard let s = try? String(contentsOfFile: pinPath, encoding: .utf8) else { return nil }
        let p = s.trimmingCharacters(in: .newlines).split(separator: "\t").map(String.init)
        guard p.count == 2, let until = Int(p[1]), until > Int(Date().timeIntervalSince1970) else { return nil }
        return p[0]
    }

    // MARK: observation

    struct Snapshot {
        var wifiDevice: String?
        var wifiPower: Bool
        var onWifi: Bool       // the Wi-Fi device carries the default route
        var router: String?    // router hardware address on that route
        var ssid: String?      // Location permission, or learned router → SSID
        var rank: Int?         // index in the ranking, nil = unranked/unknown
        var online: Bool

        var isHotspot: Bool { ssid == NetGuard.hotspotSSID }
        var kind: String {
            if !wifiPower { return "wifi-off" }
            if !onWifi { return "not-on-wifi" }
            return isHotspot ? "hotspot" : "wifi"
        }
        var line: String {
            "online=\(online ? "yes" : "no") network=\(kind)\(ssid.map { " ssid=\($0)" } ?? "") rank=\(rank.map { "\($0 + 1)" } ?? "-") router=\(router ?? "-") wifi=\(wifiDevice ?? "-")"
        }
        /// One line for people (voice).
        var korean: String {
            let net: String
            switch kind {
            case "wifi-off": net = "와이파이 꺼짐"
            case "not-on-wifi": net = "와이파이가 아닌 연결"
            case "hotspot": net = "핫스팟(\(NetGuard.hotspotSSID))"
            default: net = "와이파이" + (ssid.map { "(\($0))" } ?? "")
            }
            let r = rank.map { " · \($0 + 1)순위" } ?? (onWifi ? " · 순위 밖" : "")
            return "\(net)\(r), 인터넷 \(online ? "됨" : "안 됨")"
        }
    }

    static func snapshot() -> Snapshot {
        let dev = wifiDevice()
        let power = dev.map { wifiPower($0) } ?? false
        let (primaryIf, router) = primaryRoute()
        let onWifi = dev != nil && primaryIf == dev
        let r = onWifi ? router : nil
        var ssid = onWifi ? currentSSID() : nil
        if let ssid, let r { remember(router: r, ssid: ssid) }
        if ssid == nil, let r { ssid = routerMap()[r] }
        return Snapshot(wifiDevice: dev, wifiPower: power, onWifi: onWifi, router: r, ssid: ssid,
                        rank: rank(of: ssid), online: internetOK())
    }

    /// Runs a tool and returns (status, trimmed output). The output is drained on its own
    /// thread so a chatty child can never fill the pipe and stall; the wait is a semaphore
    /// signalled at exit, not a poll. 124 = timed out (terminated, then killed if it ignores that).
    static func run(_ exe: String, _ args: [String], timeout: TimeInterval = 40) -> (Int32, String) {
        final class Box { var data = Data() }
        let p = Process()
        p.executableURL = URL(fileURLWithPath: exe)
        p.arguments = args
        let pipe = Pipe()
        p.standardOutput = pipe
        p.standardError = pipe
        let exited = DispatchSemaphore(value: 0)
        p.terminationHandler = { _ in exited.signal() }
        do { try p.run() } catch { return (127, "\(error)") }
        let box = Box()
        let drained = DispatchSemaphore(value: 0)
        let reader = pipe.fileHandleForReading
        DispatchQueue.global(qos: .utility).async {
            box.data = reader.readDataToEndOfFile()
            drained.signal()
        }
        var timedOut = false
        if exited.wait(timeout: .now() + timeout) == .timedOut {
            timedOut = true
            p.terminate()
            if exited.wait(timeout: .now() + 3) == .timedOut {
                kill(p.processIdentifier, SIGKILL)
                _ = exited.wait(timeout: .now() + 3)
            }
        }
        // A grandchild can keep the pipe open after the child is gone; do not wait for it.
        if drained.wait(timeout: .now() + 2) == .timedOut { try? reader.close() }
        if timedOut { return (124, "timeout") }
        let out = String(data: box.data, encoding: .utf8) ?? ""
        return (p.terminationStatus, out.trimmingCharacters(in: .whitespacesAndNewlines))
    }

    /// Tests swap networksetup; then every Wi-Fi read goes through it too.
    static var fakeWifi: Bool { env["LIDGUARD_NETWORKSETUP"] != nil }

    private static var cachedDevice: String??
    static func wifiDevice() -> String? {
        if let c = cachedDevice { return c }
        var found: String?
        // The keeper thread never returns to a run loop, so CoreWLAN's autoreleased
        // objects must be drained by hand (see the pools below).
        if !fakeWifi, let name = autoreleasepool(invoking: { CWWiFiClient.shared().interface()?.interfaceName }) {
            found = name
        } else {
            let (_, out) = run(networksetup, ["-listallhardwareports"], timeout: 10)
            var sawWifi = false
            for line in out.split(separator: "\n") {
                if line.hasPrefix("Hardware Port:") { sawWifi = line.contains("Wi-Fi") || line.contains("AirPort") }
                else if sawWifi, line.hasPrefix("Device:") {
                    found = line.replacingOccurrences(of: "Device:", with: "").trimmingCharacters(in: .whitespaces)
                    break
                }
            }
        }
        cachedDevice = .some(found)
        return found
    }

    static func wifiPower(_ dev: String) -> Bool {
        if !fakeWifi, let on = autoreleasepool(invoking: { CWWiFiClient.shared().interface(withName: dev)?.powerOn() }) { return on }
        let (_, out) = run(networksetup, ["-getairportpower", dev], timeout: 10)
        return out.hasSuffix(": On") || out.hasSuffix(" On")
    }

    static func currentSSID() -> String? {
        if let f = env["LIDGUARD_FAKE_SSID_FILE"] {
            let s = (try? String(contentsOfFile: f, encoding: .utf8))?.trimmingCharacters(in: .whitespacesAndNewlines)
            return s?.isEmpty == false ? s : nil
        }
        if fakeWifi { return nil }
        return autoreleasepool { CWWiFiClient.shared().interface()?.ssid() }  // nil without Location permission
    }

    /// (primary interface, router hardware address) from SystemConfiguration.
    static func primaryRoute() -> (String?, String?) {
        if let f = env["LIDGUARD_FAKE_NET_SIG_FILE"] {
            // "en0 02:00:00:00:00:01" or empty for no route.
            let s = (try? String(contentsOfFile: f, encoding: .utf8))?
                .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let parts = s.split(separator: " ").map(String.init)
            return (parts.first, parts.count > 1 ? parts[1] : nil)
        }
        guard let store = SCDynamicStoreCreate(nil, "lidguard-net" as CFString, nil, nil) else { return (nil, nil) }
        func dict(_ key: String) -> [String: Any]? {
            SCDynamicStoreCopyValue(store, key as CFString) as? [String: Any]
        }
        var iface: String?
        var service: String?
        for fam in ["IPv4", "IPv6"] {
            if let g = dict("State:/Network/Global/\(fam)") {
                iface = iface ?? g["PrimaryInterface"] as? String
                service = service ?? g["PrimaryService"] as? String
            }
        }
        guard let svc = service else { return (iface, nil) }
        for fam in ["IPv6", "IPv4"] {
            if let sig = dict("State:/Network/Service/\(svc)/\(fam)")?["NetworkSignature"] as? String,
               let r = routerHW(fromSignature: sig) {
                return (iface, r)
            }
        }
        return (iface, nil)
    }

    static func routerHW(fromSignature sig: String) -> String? {
        for part in sig.split(separator: ";") {
            let kv = part.split(separator: "=", maxSplits: 1).map(String.init)
            if kv.count == 2, kv[0].hasSuffix("RouterHardwareAddress") { return kv[1].lowercased() }
        }
        return nil
    }

    private static let probeSession: URLSession = {
        let c = URLSessionConfiguration.ephemeral
        c.timeoutIntervalForRequest = 5
        c.timeoutIntervalForResource = 6
        c.requestCachePolicy = .reloadIgnoringLocalAndRemoteCacheData
        c.waitsForConnectivity = false
        return URLSession(configuration: c)
    }()

    /// A DNS failure for captive.apple.com alone is not a loss of internet.
    /// Only try the independent HTTPS endpoint if the primary check failed.
    static func internetOK() -> Bool {
        let apple = URL(string: "https://captive.apple.com/hotspot-detect.html")!
        let fallback = URL(string: "https://cp.cloudflare.com/generate_204")!
        if let curl = env["LIDGUARD_CURL"] {
            let (rc, out) = run(curl, ["-sS", "-m", "5", apple.absoluteString], timeout: 8)
            if rc == 0 && out.contains("Success") { return true }
            let (code, status) = run(curl, ["-sS", "-m", "3", "-o", "/dev/null", "-w", "%{http_code}",
                                            fallback.absoluteString], timeout: 5)
            return code == 0 && status == "204"
        }
        func probe(_ url: URL, status: Int, timeout: TimeInterval) -> Bool {
            let sem = DispatchSemaphore(value: 0)
            var ok = false
            let task = probeSession.dataTask(with: URLRequest(url: url, timeoutInterval: timeout)) { data, resp, error in
                if error == nil, let http = resp as? HTTPURLResponse, http.url == url, http.statusCode == status {
                    ok = status == 204 || String(decoding: data ?? Data(), as: UTF8.self).contains("Success")
                }
                sem.signal()
            }
            task.resume()
            if sem.wait(timeout: .now() + timeout + 1) == .timedOut { task.cancel(); return false }
            return ok
        }
        return probe(apple, status: 200, timeout: 5) || probe(fallback, status: 204, timeout: 3)
    }

    /// Saved networks in macOS's preferred order.
    static func savedNetworks(_ dev: String) -> [String] {
        if !fakeWifi, let names: [String] = autoreleasepool(invoking: {
            (CWWiFiClient.shared().interface(withName: dev)?
                .configuration()?.networkProfiles.array as? [CWNetworkProfile])?.compactMap { $0.ssid }
        }) {
            return names
        }
        let (_, out) = run(networksetup, ["-listpreferredwirelessnetworks", dev], timeout: 10)
        return out.split(separator: "\n").filter { $0.hasPrefix("\t") }
            .map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
    }

    /// SSID → strongest RSSI on the air now, or nil when the scan failed.
    static func visibleNetworks() -> [String: Int]? {
        if let f = env["LIDGUARD_FAKE_SCAN_FILE"] {
            // "SSID" or "SSID<TAB>RSSI" per line.
            guard let s = try? String(contentsOfFile: f, encoding: .utf8) else { return nil }
            var out: [String: Int] = [:]
            for line in s.split(separator: "\n") where !line.isEmpty {
                let p = line.split(separator: "\t").map(String.init)
                out[p[0]] = p.count > 1 ? Int(p[1]) ?? -60 : -60
            }
            observeScan(out)
            return out
        }
        let scanned: (names: [String: Int], seen: Int)? = autoreleasepool {
            guard let iface = CWWiFiClient.shared().interface(),
                  let nets = try? iface.scanForNetworks(withSSID: nil) else { return nil }
            var found: [String: Int] = [:]
            for n in nets {
                guard let s = n.ssid else { continue }
                found[s] = max(found[s] ?? Int.min, n.rssiValue)
            }
            return (found, nets.count)
        }
        guard let scanned else { return nil }
        let out = scanned.names
        // Names hidden (no Location access) is not "nothing on the air".
        if out.isEmpty && scanned.seen > 0 { return nil }
        observeScan(out)
        return out
    }

    // MARK: actions

    private static let logStamp: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "yyyy-MM-dd'T'HH:mm:ss"
        return f
    }()

    private static let logLock = NSLock()
    static func log(_ msg: String) {
        logLock.lock()
        defer { logLock.unlock() }
        let line = "\(logStamp.string(from: Date())) \(msg)\n"
        if let attrs = try? FileManager.default.attributesOfItem(atPath: logPath),
           let size = attrs[.size] as? Int, size > 1_000_000 {
            unlink(logPath + ".1")
            rename(logPath, logPath + ".1")
        }
        if let h = FileHandle(forWritingAtPath: logPath) {
            h.seekToEndOfFile(); h.write(line.data(using: .utf8)!); try? h.close()
        } else {
            FileManager.default.createFile(atPath: logPath, contents: line.data(using: .utf8),
                                           attributes: [.posixPermissions: 0o600])
        }
    }

    enum Mode: String { case auto, hotspot, wifi }

    /// Recently failed networks go to the back of the line (in-process memory).
    static var failedUntil: [String: Date] = [:]
    // One earlier retry for a transient association error on the Wi-Fi
    // that was actually carrying traffic just before the outage.
    static var lastWorkingFallback: (name: String, at: Date)?
    private static func recordJoinFailure(_ ssid: String, output: String, recovering: Bool) {
        let now = Date()
        var delay = 600
        if recovering, output.contains("Error: -3900"), let previous = lastWorkingFallback,
           previous.name == ssid, now.timeIntervalSince(previous.at) < 300,
           !isMobile(ssid), !ranking().contains(ssid), ssid != hotspotSSID {
            lastWorkingFallback = nil
            delay = fakeWifi ? intEnv("LIDGUARD_NET_TRANSIENT_RETRY", 30) : 30
            log("transient -3900 on previous working Wi-Fi: fallback eligible in \(delay)s ssid=\(ssid)")
        } else if recovering && !ranking().contains(ssid) && ssid != hotspotSSID {
            log("fallback join failed ssid=\(ssid) retry-after=\(delay)s")
        }
        failedUntil[ssid] = now.addingTimeInterval(Double(delay))
    }

    /// Signal at or above this is "usable" when choosing where to go.
    static var usableRSSI: Int { -intEnv("LIDGUARD_NET_USABLE_DBM", 75) }

    /// A directed Wi-Fi scan can find a missed SSID. It cannot guarantee
    /// that Continuity will wake a phone that is not broadcasting.
    static func probeByName(_ ssid: String) -> Bool {
        if let f = env["LIDGUARD_FAKE_INSTANT_FILE"] {
            let s = (try? String(contentsOfFile: f, encoding: .utf8)) ?? ""
            return s.split(separator: "\n").contains { String($0) == ssid }
        }
        if fakeWifi { return false }
        return autoreleasepool {
            guard let iface = CWWiFiClient.shared().interface(),
                  let nets = try? iface.scanForNetworks(withName: ssid) else { return false }
            return !nets.isEmpty
        }
    }

    /// Strongest signal of a network asked for by name, nil when it does not answer.
    /// General scans often leave out a network that is right there.
    static func signalByName(_ ssid: String) -> Int? {
        if env["LIDGUARD_FAKE_SCAN_FILE"] != nil {
            // Test file "SSID<TAB>RSSI": answers by name only.
            guard let path = env["LIDGUARD_FAKE_NAMED_FILE"],
                  let s = try? String(contentsOfFile: path, encoding: .utf8) else { return nil }
            for line in s.split(separator: "\n") {
                let p = line.split(separator: "\t").map(String.init)
                if p.count > 1 && p[0] == ssid { return Int(p[1]) }
            }
            return nil
        }
        if fakeWifi { return nil }
        return autoreleasepool {
            guard let iface = CWWiFiClient.shared().interface(),
                  let nets = try? iface.scanForNetworks(withName: ssid) else { return nil }
            return nets.map { $0.rssiValue }.max()
        }
    }

    struct Candidates {
        let names: [String]
        let hotspotSeen: Bool
        let signals: [String: Int]?
    }

    /// Networks to try, best first. Only saved networks.
    ///   1. ranked networks with a usable signal, or found by name, in rank order;
    ///   2. in automatic mode, just one strong saved fallback per pass;
    ///   3. weak ranked networks last. Manual Wi-Fi selection stays unrestricted.
    static func candidates(_ mode: Mode, ssid: String?, dev: String,
                           diagnostic: String? = nil) -> Candidates {
        let saved = savedNetworks(dev)
        let ranked = ranking().filter { saved.contains($0) || $0 == hotspotSSID }
        let air = visibleNetworks()
        var list: [String] = []
        var hotspotSeen = air?[hotspotSSID] != nil
        defer {
            if let diagnostic {
                let hot = air?[hotspotSSID].map { "scan(\($0))" } ?? (hotspotSeen ? "by-name" : "no")
                log("\(diagnostic) lid=\(readLidState().rawValue) scan=\(air.map { "\($0.count)" } ?? "failed") hotspot=\(hot) candidates=\(list.count)")
            }
        }
        func rssi(_ n: String) -> Int { air?[n] ?? Int.min }
        var probes = 0
        func reachable(_ n: String, ranked isRanked: Bool) -> Bool {
            if air?[n] != nil { return true }
            // The hotspot is asked for every time and does not use up the others' turns.
            if n == hotspotSSID {
                let found = probeByName(n)
                if found {
                    hotspotSeen = true
                    log("found \(n) by name (not in the general scan)")
                }
                return found
            }
            // Not in the general scan: ask by name, ranked ones only, at most 3.
            guard isRanked, probes < 3, !isMobile(n) else { return false }
            probes += 1
            if mode == .auto {
                // A hidden/failed general scan is not evidence of good signal.
                guard let r = signalByName(n) else { return false }
                return r >= usableRSSI
            }
            return air == nil || probeByName(n)
        }
        switch mode {
        case .hotspot:
            // Asked for by name: try it even if no scan sees it.
            list = hotspotSSID.isEmpty ? [] : [hotspotSSID]
            if !hotspotSSID.isEmpty { _ = reachable(hotspotSSID, ranked: true) }
        case .wifi:
            if let want = ssid {
                list = saved.contains(want) && reachable(want, ranked: true) ? [want] : []
            } else {
                let pool = (ranked + saved).filter { $0 != hotspotSSID && saved.contains($0) }
                list = order(pool, ranked: ranked, rssi: rssi, reachable: reachable)
            }
        case .auto:
            // Do not spend minutes going through saved public Wi-Fi while
            // the phone becomes available. Exclusions affect only fallbacks.
            let skip = Set(noFallbackList())
            let now = Date()
            let fallback = saved.filter {
                !ranked.contains($0) && $0 != hotspotSSID && !skip.contains($0)
                    && rssi($0) >= upgradeStrongRSSI && rssi($0) < 0
                    && (failedUntil[$0] ?? .distantPast) <= now && mobileAllowed($0)
            }.max { rssi($0) < rssi($1) }
            var pool = ranked
            if let fallback { pool.append(fallback) }
            list = order(pool, ranked: ranked, rssi: rssi, reachable: reachable)
        }
        if air == nil && mode == .wifi { list = Array(list.prefix(4)) }
        if mode != .wifi || ssid == nil {
            let skipped = list.filter { !mobileAllowed($0) }
            if !skipped.isEmpty { log("skipping \(skipped.joined(separator: ", ")) (left behind or resting after failures)") }
            list = list.filter { mobileAllowed($0) }
        }
        let now = Date()
        // The hotspot keeps its place after a failure; it is the way out when away.
        func failedLately(_ n: String) -> Bool {
            n != hotspotSSID && (failedUntil[n] ?? .distantPast) > now
        }
        let fresh = list.filter { !failedLately($0) }
        let stale = list.filter { failedLately($0) }
        return Candidates(names: fresh + stale, hotspotSeen: hotspotSeen, signals: air)
    }

    private static func order(_ pool: [String], ranked: [String], rssi: (String) -> Int,
                              reachable: (String, Bool) -> Bool) -> [String] {
        var seen = Set<String>()
        let uniq = pool.filter { seen.insert($0).inserted }
        let usable = usableRSSI
        var first: [String] = []
        for n in ranked where uniq.contains(n) {
            let r = rssi(n)
            if r >= usable || (r == Int.min && reachable(n, true)) { first.append(n) }
        }
        // No better registered Wi-Fi: the hotspot goes before merely saved networks,
        // even when no scan sees it.
        if uniq.contains(hotspotSSID) && !first.contains(hotspotSSID) { first.append(hotspotSSID) }
        let others = uniq.filter { !ranked.contains($0) && !first.contains($0) && rssi($0) >= usable }
            .sorted { rssi($0) > rssi($1) }
        let weak = uniq.filter { !first.contains($0) && !others.contains($0) && rssi($0) > Int.min }
            .sorted { rssi($0) > rssi($1) }
        return first + others + weak
    }

    /// A user activity assertion may help scanning with the lid closed.
    /// It does not request Instant Hotspot activation.
    /// When this process last declared user activity (it resets the idle clock).
    static var lastPulse: Date?

    /// Seconds since the last real keyboard or mouse input (IOHIDSystem).
    static func userIdleSeconds() -> Double {
        if let v = env["LIDGUARD_FAKE_IDLE_SECONDS"], let d = Double(v) { return d }
        let service = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("IOHIDSystem"))
        guard service != 0 else { return .infinity }
        defer { IOObjectRelease(service) }
        guard let v = IORegistryEntryCreateCFProperty(service, "HIDIdleTime" as CFString, kCFAllocatorDefault, 0)?
                .takeRetainedValue() as? NSNumber else { return .infinity }
        return v.doubleValue / 1_000_000_000
    }

    /// A network change we did not make counts as the user's own pick only
    /// when the lid is open and recent input overlaps the network change.
    /// Keyboard or trackpad use in the last 30 seconds, not our own activity pulse.
    static func recentRealInput() -> Bool {
        if let p = lastPulse, Date().timeIntervalSince(p) < 180 { return false }
        return userIdleSeconds() < 30
    }

    static func looksLikeUserPick(sincePreviousNetwork elapsed: TimeInterval) -> Bool {
        guard readLidState() == .open else { return false }
        if let p = lastPulse, Date().timeIntervalSince(p) < 180 { return false }
        // An input before we last saw the old network cannot explain a later
        // automatic switch. Allow a short overlap for association and DHCP.
        return userIdleSeconds() < min(120, elapsed + 8)
    }

    final class ActivityPulse {
        private var id: IOPMAssertionID = 0
        func begin() {
            guard NetGuard.env["LIDGUARD_NETWORKSETUP"] == nil else {
                NetGuard.log("user-activity pulse (test)")
                return
            }
            var newID: IOPMAssertionID = 0
            let r = IOPMAssertionDeclareUserActivity("lidguard: 네트워크 복구" as CFString,
                                                     kIOPMUserActiveLocal, &newID)
            if r == kIOReturnSuccess { id = newID }
            NetGuard.lastPulse = Date()
            NetGuard.log("user-activity pulse rc=\(r)")
        }
        func end() {
            if id != 0 { IOPMAssertionRelease(id); id = 0 }
        }
    }

    /// Association can precede DHCP and a default route. Unknown link state
    /// is not sufficient evidence to switch the radio off.
    static func linkActive(_ dev: String) -> Bool? {
        if fakeWifi {
            if let path = env["LIDGUARD_FAKE_LINK_FILE"], FileManager.default.fileExists(atPath: path) { return true }
            return primaryRoute().0 == dev
        }
        guard let store = SCDynamicStoreCreate(nil, "lidguard-link" as CFString, nil, nil),
              let link = SCDynamicStoreCopyValue(store, "State:/Network/Interface/\(dev)/Link" as CFString)
                as? [String: Any] else { return nil }
        return link[kSCPropNetLinkActive as String] as? Bool
    }

    /// nil means we left the radio alone. Re-read the link *after* the
    /// potentially slow HTTP check, immediately before switching power.
    static func cycleWifi(reason: String) -> Bool? {
        guard let dev = wifiDevice(), !internetOK(), primaryRoute().0 == nil,
              linkActive(dev) == false else {
            log("wifi restart skipped: online, route present or link not confirmed down")
            return nil
        }
        log("wifi off/on reason=\(reason)")
        _ = run(networksetup, ["-setairportpower", dev, "off"], timeout: 15)
        sleep(2)
        return powerOnIfNeeded(dev, acceptAny: true)
    }

    /// Wi-Fi power on; if macOS auto-joins a working network, that is enough
    /// (a concurrent networksetup join fails with -3900).
    static func powerOnIfNeeded(_ dev: String, acceptAny: Bool) -> Bool {
        guard !wifiPower(dev) else { return false }
        let (rc, out) = run(networksetup, ["-setairportpower", dev, "on"], timeout: 15)
        log("wifi power on rc=\(rc) \(out)")
        guard acceptAny else { sleep(3); return false }
        let wait = intEnv("LIDGUARD_NET_AUTOJOIN_WAIT", 20)
        var waited = 0
        while waited < wait {
            sleep(2); waited += 2
            let s = snapshot()
            if s.online {
                log("auto-join online after power on (\(waited)s) " + s.line)
                return true
            }
        }
        return false
    }

    /// The last network this process joined, so the keeper can tell its own
    /// switches from the user's (or macOS's).
    static var lastKeeperJoin: (ssid: String, at: Date)?

    /// macOS can associate before the scan starts, during it, or just as it
    /// finishes. A live link without an IP address is not an idle radio.
    final class Recovery {
        let dev: String
        private var active: Bool?
        private var route: (String?, String?)
        private var name: String?
        private var firstCheck = true

        init(_ dev: String) {
            self.dev = dev
            active = linkActive(dev)
            route = primaryRoute()
            name = currentSSID()
        }

        private func connectionStarted() -> Bool {
            let ssid = currentSSID()
            let now = primaryRoute()
            let up = linkActive(dev)
            let changed = (up == true && active != true) || (now.0 != nil && now != route)
                || (ssid != nil && ssid != name)
            active = up
            route = now
            name = ssid
            return changed
        }

        func onlineBeforeJoin() -> Bool {
            let s = snapshot()
            if goodNow(s) { return true }
            let first = firstCheck
            firstCheck = false
            let changed = connectionStarted()
            let existing = first && !isMobile(s.ssid) && (active == true || route.0 != nil || name != nil)
            if !changed && !existing {
                // Public link notifications can lag the end of a scan. Give
                // them a short window before the first offline association.
                guard first, active != true, route.0 == nil, name == nil else { return false }
                let quiet = intEnv("LIDGUARD_NET_JOIN_QUIET_MS", 2000)
                guard quiet > 0 else { return false }
                log("checking for macOS auto-join before first association (\(quiet)ms)")
                let end = ProcessInfo.processInfo.systemUptime + Double(quiet) / 1000
                repeat {
                    Thread.sleep(forTimeInterval: 0.2)
                    if connectionStarted() { break }
                } while ProcessInfo.processInfo.systemUptime < end
                guard active == true || route.0 != nil || name != nil else { return false }
            }
            let wait = intEnv("LIDGUARD_NET_AUTOJOIN_WAIT", 20)
            let cause = changed || !existing ? "link or route changed" : "link or route already present"
            log("\(cause) during recovery: waiting up to \(wait)s for macOS")
            let deadline = ProcessInfo.processInfo.systemUptime + Double(wait)
            while ProcessInfo.processInfo.systemUptime < deadline {
                sleep(1)
                if goodNow(snapshot()) { return true }
            }
            // Consume DHCP progress within this wait, so a stalled link
            // cannot renew the same timeout for every fallback candidate.
            _ = connectionStarted()
            log("macOS auto-join wait expired: continuing recovery")
            return false
        }
    }

    /// Directed scan and Wi-Fi association, not a Continuity activation request.
    static func associateByName(_ ssid: String, recovery: Recovery?) -> Bool {
        if fakeWifi { return false }
        return autoreleasepool {
            guard let iface = CWWiFiClient.shared().interface(),
                  let net = (try? iface.scanForNetworks(withName: ssid))?.first else { return false }
            if recovery?.onlineBeforeJoin() == true { return false }
            do {
                try iface.associate(to: net, password: nil)
                log("associated \(ssid) via CoreWLAN")
                return true
            } catch {
                log("associate \(ssid) via CoreWLAN failed: \(error.localizedDescription)")
                return false
            }
        }
    }

    /// Join one saved network, then wait for the internet.
    /// In offline recovery any working connection ends the search.
    /// Set by the last `join`: macOS reported a passing error (-3900, tmpErr, or a
    /// stale scan that "could not find" a network that is right there).
    static var lastJoinTransient = false

    static func join(_ ssid: String, dev: String, reason: String, recovery: Recovery? = nil) -> Bool {
        lastJoinTransient = false
        if recovery?.onlineBeforeJoin() == true {
            log("online before trying \(ssid): stopping")
            return true
        }
        if ssid == hotspotSSID && InstantHotspot.available {
            if let verified = activatePhone(reason: reason, recovery: recovery) { return verified }
            // Discovery can take seconds. Don't race a system recovery.
            if recovery?.onlineBeforeJoin() == true { return true }
        }
        let start = Date()
        let (rc, out) = run(networksetup, ["-setairportnetwork", dev, ssid], timeout: 40)
        // networksetup can exit 0 on failure; its message is the real result.
        let failed = rc != 0 || out.range(of: #"(?i)could not|failed|error|not find"#, options: .regularExpression) != nil
        log("join ssid=\(ssid) reason=\(reason) rc=\(rc)\(out.isEmpty ? "" : " out=\(out)")")
        if failed {
            lastJoinTransient = out.range(of: #"(?i)-3900|tmpErr|could not find network"#, options: .regularExpression) != nil
            // The command can report an error (-3900 when macOS auto-join runs at
            // the same time) while the Mac does end up on `ssid`. Look before
            // trying again: a second attempt would drop a good connection.
            if settledOn(ssid, since: start) {
                if !isMobile(ssid) { return true }  // a moving network still gets its speed check
            } else if recovery != nil && goodNow(snapshot()) {
                return true
            } else if reason == "upgrade" && ssid == hotspotSSID {
                // A second SSID association cannot request Continuity activation.
                // It can disconnect an auto-join after networksetup failed.
                log("hotspot upgrade failed: skipping duplicate association")
                return false
            } else if out.contains("Error: -3900") && reason != "manual-wifi" && reason != "manual-hotspot" {
                log("join conflict -3900: skipping duplicate CoreWLAN association ssid=\(ssid)")
                recordJoinFailure(ssid, output: out, recovering: recovery != nil)
                mobileFailed(ssid, why: "join")
                return false
            } else if isMobile(ssid) || snapshot().ssid == ssid || !associateByName(ssid, recovery: recovery) {
                recordJoinFailure(ssid, output: out, recovering: recovery != nil)
                mobileFailed(ssid, why: "join")
                return false
            }
        }
        lastKeeperJoin = (ssid, Date())
        // A phone hotspot often needs longer than a normal Wi-Fi to get internet
        // after the join (cellular wake-up), so do not give up on it at 20 s.
        let wait = ssid == hotspotSSID ? intEnv("LIDGUARD_NET_HOTSPOT_JOIN_WAIT", 45)
                                       : intEnv("LIDGUARD_NET_JOIN_WAIT", 20)
        var waited = 0
        while waited <= wait {
            if internetOK() {
                let (iface, router) = primaryRoute()
                // macOS can win the race even after a successful command.
                // Never label a different Wi-Fi router as the phone.
                if iface != dev { return false }
                if let actual = currentSSID() ?? router.flatMap({ routerMap()[$0] }), actual != ssid {
                    if let router { remember(router: router, ssid: actual) }
                    log("join target \(ssid) but online on \(actual): not confirmed")
                    return false
                }
                if iface == dev, let router { remember(router: router, ssid: ssid) }
                log(String(format: "joined %@ online after %.1fs router=%@", ssid, Date().timeIntervalSince(start), router ?? "-"))
                if isMobile(ssid) {
                    let min = Double(intEnv("LIDGUARD_NET_MIN_KBPS", 1000))
                    let kbps = downloadKbps()
                    log("speed on \(ssid): \(kbps.map { "\(Int($0)) kbit/s" } ?? "failed") (need \(Int(min)))")
                    if (kbps ?? 0) < min {
                        failedUntil[ssid] = Date().addingTimeInterval(600)
                        mobileFailed(ssid, why: "slow")
                        return false
                    }
                    mobileFails[ssid] = nil
                }
                failedUntil[ssid] = nil
                return true
            }
            sleep(2); waited += 2
        }
        failedUntil[ssid] = Date().addingTimeInterval(600)
        mobileFailed(ssid, why: "no internet")
        log("joined \(ssid) but still offline after \(wait)s")
        return false
    }

    /// After a join command reported an error: wait a little and check whether
    /// the Mac is on `ssid` with internet anyway.
    static func settledOn(_ ssid: String, since start: Date) -> Bool {
        let wait = intEnv("LIDGUARD_NET_SETTLE_WAIT", 15)
        let deadline = ProcessInfo.processInfo.systemUptime + Double(wait)
        while true {
            let s = snapshot()
            if s.online && s.ssid == ssid {
                lastKeeperJoin = (ssid, Date())
                failedUntil[ssid] = nil
                log(String(format: "join of %@ reported an error but the Mac is on it with internet (%.1fs): ok", ssid, Date().timeIntervalSince(start)))
                return true
            }
            if ProcessInfo.processInfo.systemUptime >= deadline { return false }
            sleep(1)
        }
    }

    enum SwitchResult { case online, failed, emptyScan }

    /// Try candidates in order until one is online.
    static func switchTo(_ mode: Mode, ssid: String?, reason: String,
                         allowBlindHotspot: Bool = true) -> SwitchResult {
        guard let dev = wifiDevice() else { log("switch skipped: no Wi-Fi device"); return .failed }
        if powerOnIfNeeded(dev, acceptAny: mode == .auto) { return .online }
        let recovery = mode == .auto ? Recovery(dev) : nil
        let plan = candidates(mode, ssid: ssid, dev: dev,
                              diagnostic: reason.hasPrefix("offline attempt=") ? reason : nil)
        if plan.names.isEmpty { log("switch \(mode.rawValue) reason=\(reason): no visible saved network") }
        var hotspotTried = false
        for name in plan.names {
            if name == hotspotSSID {
                if hotspotTried { continue }
                hotspotTried = plan.hotspotSeen
                if !hotspotTried && !allowBlindHotspot {
                    if InstantHotspot.available {
                        if recovery?.onlineBeforeJoin() == true { return .online }
                        if let verified = activatePhone(reason: reason, recovery: recovery) {
                            if verified || goodNow(snapshot()) { return .online }
                            hotspotTried = true
                        }
                    }
                    if InstantHotspot.enabled && !InstantHotspot.available {
                        log("hotspot unseen: direct activation unavailable cause=accessibility-denied")
                    } else {
                        log("hotspot unseen: leaving activation to macOS this pass")
                    }
                    continue
                }
            }
            if join(name, dev: dev, reason: reason, recovery: recovery) { return .online }
            let now = snapshot()
            if goodNow(now) {
                log("online on \(now.ssid ?? "?") after trying \(name): stopping")
                // A failed manual pick must not pin an unrelated working network.
                return recovery != nil || now.ssid == name ? .online : .failed
            }
            // A failed candidate may have taken long enough for the phone to appear.
            if recovery != nil && !hotspotTried && name != hotspotSSID && plan.names.contains(hotspotSSID)
                && probeByName(hotspotSSID) {
                hotspotTried = true
                log("\(hotspotSSID) appeared after \(name): trying it now")
                if join(hotspotSSID, dev: dev, reason: reason, recovery: recovery) { return .online }
            }
        }
        return plan.signals?.isEmpty == true && !hotspotTried ? .emptyScan : .failed
    }

    /// For agents. auto: change nothing while online. hotspot / wifi: manual
    /// switch, held for 30 minutes; skipped when already there and online.
    static func switchCommand(_ mode: Mode, ssid: String?) -> Int32 {
        let s = snapshot()
        let already: Bool
        switch mode {
        case .auto: already = s.online
        case .hotspot: already = s.online && s.isHotspot
        case .wifi: already = s.online && s.onWifi && !s.isHotspot && (ssid == nil || ssid == s.ssid)
        }
        if mode == .hotspot { dropKeep("hotspot requested") }
        if already {
            if mode != .auto, let cur = s.ssid { setPin(cur) }
            if mode == .wifi, s.rank == nil, let cur = s.ssid { keep(cur, why: "asked") }
            print("already " + s.line + " · " + s.korean)
            return 0
        }
        // One switch at a time: wait for the app's keeper if it is mid-switch.
        let fd = open(opLockPath, O_RDWR | O_CREAT, 0o600)
        if fd >= 0 { flock(fd, LOCK_EX) }
        defer { if fd >= 0 { flock(fd, LOCK_UN); close(fd) } }
        log("\(mode.rawValue) requested\(ssid.map { " ssid=\($0)" } ?? ""): " + s.line)
        var ok = switchTo(mode, ssid: ssid, reason: "manual-\(mode.rawValue)") == .online
        if !ok && mode != .auto && !snapshot().online {
            // A manual switch must not leave the Mac offline.
            log("manual \(mode.rawValue) failed and offline: falling back to auto")
            _ = switchTo(.auto, ssid: nil, reason: "manual-fallback")
        }
        let after = snapshot()
        if mode == .auto { ok = after.online }
        if ok, mode != .auto, let cur = after.ssid { setPin(cur) }
        if ok, mode == .wifi, after.rank == nil, !after.isHotspot, let cur = after.ssid { keep(cur, why: "asked") }
        print((ok ? "connected " : "failed ") + after.line + " · " + after.korean)
        return ok ? 0 : 1
    }

    static func keeperRunning() -> Bool {
        let fd = open(keeperLockPath, O_RDONLY)
        guard fd >= 0 else { return false }
        defer { close(fd) }
        if flock(fd, LOCK_EX | LOCK_NB) == 0 { flock(fd, LOCK_UN); return false }
        return true
    }
}

/// The automatic keeper. One per Mac (lock file); the app owns it.
final class NetKeeper {
    /// Called on the main queue after each check: (snapshot, busy).
    var onUpdate: ((NetGuard.Snapshot, Bool) -> Void)?

    private let wake = DispatchSemaphore(value: 0)
    private var stopFlag = false
    private var lockFD: Int32 = -1
    private var pathMonitor: NWPathMonitor?
    private var thread: Thread?
    private(set) var last: NetGuard.Snapshot?

    /// false when another keeper already holds the lock.
    @discardableResult
    func start() -> Bool {
        NetGuard.ensureDir()
        let fd = open(NetGuard.keeperLockPath, O_RDWR | O_CREAT, 0o600)
        guard fd >= 0, flock(fd, LOCK_EX | LOCK_NB) == 0 else {
            if fd >= 0 { close(fd) }
            return false
        }
        lockFD = fd
        stopFlag = false
        if !NetGuard.fakeWifi {
            // Route changes wake the loop at once instead of waiting for the next poll.
            let m = NWPathMonitor()
            m.pathUpdateHandler = { [weak self] _ in self?.wake.signal() }
            m.start(queue: DispatchQueue(label: "lidguard.net.path"))
            pathMonitor = m
        }
        let t = Thread { [weak self] in self?.loop() }
        t.name = "lidguard.net"
        t.qualityOfService = .utility
        thread = t
        t.start()
        return true
    }

    func stop() {
        stopFlag = true
        wake.signal()
        pathMonitor?.cancel()
        pathMonitor = nil
        for _ in 0..<50 where thread?.isFinished == false { usleep(100_000) }
        if lockFD >= 0 { flock(lockFD, LOCK_UN); close(lockFD); lockFD = -1 }
    }

    /// Check now (panel opened, ranking changed).
    func poke() { wake.signal() }

    private func sleepInterruptible(_ seconds: Int) {
        _ = wake.wait(timeout: .now() + .seconds(max(1, seconds)))
    }

    private func publish(_ s: NetGuard.Snapshot, busy: Bool) {
        last = s
        guard let cb = onUpdate else { return }
        DispatchQueue.main.async { cb(s, busy) }
    }

    /// Run `body` holding the switch lock; false when a manual switch holds it.
    private func withOpLock(_ body: () -> Void) -> Bool {
        let fd = open(NetGuard.opLockPath, O_RDWR | O_CREAT, 0o600)
        guard fd >= 0 else { body(); return true }
        defer { close(fd) }
        guard flock(fd, LOCK_EX | LOCK_NB) == 0 else { return false }
        body()
        flock(fd, LOCK_UN)
        return true
    }

    private func loop() {
        let g = NetGuard.self
        let poll = max(1, g.intEnv("LIDGUARD_NET_POLL", 60))
        let offlinePoll = max(1, g.intEnv("LIDGUARD_NET_OFFLINE_POLL", 5))
        let recheck = g.intEnv("LIDGUARD_NET_RECHECK", 3)
        let backoff = g.listEnv("LIDGUARD_NET_BACKOFF", [5, 10, 20, 40])
        let cooldown = g.intEnv("LIDGUARD_NET_COOLDOWN", 60)
        let scanEvery = max(1, g.intEnv("LIDGUARD_NET_SCAN_EVERY", 30))
        let minDwell = g.intEnv("LIDGUARD_NET_MIN_DWELL", 90)
        let upgradeBackoff = g.listEnv("LIDGUARD_NET_UPGRADE_BACKOFF", [120, 240, 360])
        let upgradeHits = max(1, g.intEnv("LIDGUARD_NET_UPGRADE_HITS", 3))
        // A passing macOS join error on a strong, fixed Wi-Fi is retried soon, not after the long backoff.
        let fastRetryDelay = max(1, g.intEnv("LIDGUARD_NET_UPGRADE_FAST_RETRY", 10))
        let fastRetryMax = max(0, g.intEnv("LIDGUARD_NET_UPGRADE_FAST_MAX", 2))
        let flapLimit = max(1, g.intEnv("LIDGUARD_NET_FLAP_LIMIT", 4))
        let flapWindow = TimeInterval(g.intEnv("LIDGUARD_NET_FLAP_WINDOW", 600))
        let flapFreeze = TimeInterval(g.intEnv("LIDGUARD_NET_FLAP_FREEZE", 180))
        g.log("keeper start pid=\(getpid()) ranking=\(g.ranking().joined(separator: " > ")) scan=\(scanEvery)s dwell=\(minDwell)s upgrade>=\(g.upgradeMinRSSI)dBm x\(upgradeHits)")

        var attempts = 0
        var nextAttempt = Date.distantPast
        var lastSwitch = Date.distantPast // launch is not a switch: an already-better network is taken after the scans
        var lastScanNote = ""
        var lastScan = Date.distantPast
        var candidate: String?           // higher-ranked network seen in the last scan
        var candidateHits = 0
        var candidateMisses = 0          // scans in a row without the candidate
        var candidateSince = Date()       // when the candidate was first seen
        let mobileReturn = TimeInterval(g.intEnv("LIDGUARD_NET_MOBILE_RETURN", 150))
        var blockedUntil: [String: Date] = [:]
        var upgradeFails: [String: Int] = [:]
        var fastRetries: [String: Int] = [:]
        var lastLine = ""
        var lastSSID: String?
        var previousNetworkAt = ProcessInfo.processInfo.systemUptime
        var switches: [Date] = []        // every change of network, ours or not
        var frozenUntil = Date.distantPast
        var nextCycle = Date.distantPast
        var outageStarted = false
        var cycled = false
        let cycleEvery = g.intEnv("LIDGUARD_NET_CYCLE_EVERY", 300)
        var lastLid = readLidState()

        var flaky: [Date] = []          // probe failures that recovered on recheck
        var flakySSID: String?
        let flakyLimit = max(1, g.intEnv("LIDGUARD_NET_FLAKY_LIMIT", 2))
        let flakyWindow = TimeInterval(g.intEnv("LIDGUARD_NET_FLAKY_WINDOW", 300))

        while !stopFlag {
            var s = g.snapshot()
            let firstFailed = !s.online
            if !s.online && recheck > 0 && !stopFlag && !g.isMobile(s.ssid) {
                // One quick recheck so a single dropped probe does not switch.
                sleepInterruptible(recheck)
                s = g.snapshot()
            }
            if s.line != lastLine { g.log("state " + s.line); lastLine = s.line }
            // A manual switch also reads and writes the retry history.
            if s.online {
                _ = withOpLock {
                    if s.onWifi, !s.isHotspot, s.rank == nil, let name = s.ssid, !g.isMobile(name) {
                        g.lastWorkingFallback = (name, Date())
                        g.failedUntil[name] = nil
                    } else {
                        g.lastWorkingFallback = nil
                    }
                }
            }
            if s.isHotspot && s.online {
                blockedUntil[g.hotspotSSID] = nil
                upgradeFails[g.hotspotSSID] = nil
            }
            let lid = readLidState()
            let lidBefore = lastLid
            if lid != lastLid { g.log("lid \(lid.rawValue)"); lastLid = lid; if lid == .open { wake.signal() } }
            publish(s, busy: false)
            if stopFlag { break }

            // A change of network we did not make: the user's own pick from
            // the Wi-Fi menu is held for a while; macOS auto-join is not, so
            // ranking can move back as soon as a better network is steady.
            if let cur = s.ssid, cur != lastSSID {
                if lastSSID != nil {
                    switches.append(Date())
                    let ours = g.lastKeeperJoin.map { $0.ssid == cur && Date().timeIntervalSince($0.at) < 90 } ?? false
                    if ours {
                        lastSwitch = Date()
                    } else if g.looksLikeUserPick(sincePreviousNetwork: ProcessInfo.processInfo.systemUptime - previousNetworkAt) {
                        if s.online && g.activePin() != cur {
                            g.setPin(cur)
                            g.log("user switch to \(cur) (lid open, input \(Int(g.userIdleSeconds()))s ago): holding it for \(g.intEnv("LIDGUARD_NET_PIN", 1800))s")
                        }
                        lastSwitch = Date()
                    } else {
                        let idle = g.userIdleSeconds()
                        g.log("macOS switched to \(cur) (lid \(readLidState().rawValue), input \(idle.isFinite ? "\(Int(idle))s" : "?") ago): not held")
                    }
                }
                lastSSID = cur
            }
            if s.ssid != nil { previousNetworkAt = ProcessInfo.processInfo.systemUptime }
            // Used by hand: lid open (or only just closed) with real input.
            if s.online, let cur = s.ssid {
                if let k = g.keptNetwork(), k != cur { g.dropKeep("now on \(cur)") }
                if s.onWifi, s.rank == nil, !s.isHotspot,
                   lid == .open || lidBefore == .open, g.recentRealInput() {
                    g.keep(cur, why: "in use")
                }
            }
            switches = switches.filter { Date().timeIntervalSince($0) < flapWindow }
            if switches.count >= flapLimit && frozenUntil < Date() {
                frozenUntil = Date().addingTimeInterval(flapFreeze)
                g.log("\(switches.count) network changes in \(Int(flapWindow))s: no ranking moves for \(Int(flapFreeze))s")
                switches.removeAll()
            }

            var wait = poll
            if !s.online {
                wait = offlinePoll
                candidate = nil; candidateHits = 0
                if !outageStarted {
                    outageStarted = true
                    cycled = false
                    // No operation lock during this window. Manual picks and
                    // route notifications still work, and retries cannot renew it.
                    let grace = g.intEnv("LIDGUARD_NET_HOTSPOT_GRACE", 15)
                    if grace > 0, s.wifiPower, !g.isMobile(s.ssid),
                       g.ranking().contains(g.hotspotSSID) {
                        nextAttempt = Date().addingTimeInterval(Double(grace))
                        g.log("waiting \(grace)s for macOS hotspot recovery before scanning")
                    }
                }
                // The network that just lost the internet goes to the back of the line.
                if let cur = s.ssid, attempts == 0 {
                    _ = withOpLock { g.failedUntil[cur] = Date().addingTimeInterval(600) }
                }
                if Date() >= nextAttempt {
                    g.dropKeep("offline")
                    attempts += 1
                    var ok = false
                    publish(s, busy: true)
                    let ran = withOpLock {
                        let pulse = NetGuard.ActivityPulse()
                        if readLidState() == .closed { pulse.begin() }
                        defer { pulse.end() }
                        let reason = "offline attempt=\(attempts)"
                        let result = g.switchTo(.auto, ssid: nil, reason: reason, allowBlindHotspot: attempts == 1)
                        ok = result == .online
                        if !ok && !stopFlag && attempts >= 2 && !cycled && Date() >= nextCycle {
                            if result != .emptyScan {
                                g.log("wifi restart skipped: scan not confirmed empty")
                            } else if let restored = g.cycleWifi(reason: reason) {
                                cycled = true
                                nextCycle = Date().addingTimeInterval(TimeInterval(cycleEvery))
                                ok = restored
                            }
                        }
                    }
                    if !ran {
                        attempts -= 1  // a manual switch is running; look again soon
                    } else if ok {
                        attempts = 0; nextAttempt = .distantPast; lastLine = ""
                        lastSwitch = Date(); wait = 1
                    } else if attempts >= backoff.count {
                        g.log("nothing worked after \(attempts) attempts; next try in \(cooldown)s")
                        nextAttempt = Date().addingTimeInterval(TimeInterval(cooldown))
                        attempts = 0
                    } else {
                        let w = backoff[min(attempts - 1, backoff.count - 1)]
                        g.log("retry in \(w)s")
                        nextAttempt = Date().addingTimeInterval(TimeInterval(w))
                    }
                }
            } else {
                outageStarted = false
                if attempts > 0 { g.log("recovered after \(attempts) attempt(s)") }
                attempts = 0; nextAttempt = .distantPast
                // Unstable connection: the internet keeps dropping for a moment.
                if s.ssid != flakySSID { flaky = []; flakySSID = s.ssid }
                if firstFailed {
                    flaky.append(Date())
                    g.log("unstable: probe failed then recovered on \(s.ssid ?? "?")")
                }
                flaky = flaky.filter { Date().timeIntervalSince($0) < flakyWindow }
                let userHeld = s.ssid != nil && g.activePin() == s.ssid
                if flaky.count >= flakyLimit { g.dropKeep("unstable") }
                let kept = s.ssid != nil && g.keptNetwork() == s.ssid
                if kept && candidate == g.hotspotSSID { candidate = nil; candidateHits = 0 }
                let dwellNow = Date().timeIntervalSince(lastSwitch) >= Double(minDwell)
                if !flaky.isEmpty { wait = min(wait, 20) }  // watch an unstable network closely
                if s.onWifi, let cur = s.ssid, flaky.count >= flakyLimit, !userHeld, dwellNow,
                   Date() >= frozenUntil {
                    // macOS (or ranking) put us on a network whose internet is not
                    // steady, e.g. a weak church Wi-Fi: go to one with a usable
                    // signal, the hotspot included even if only found by name.
                    publish(s, busy: true)
                    var moved: String?
                    let ran = withOpLock {
                        guard let dev = g.wifiDevice() else { return }
                        let plan = g.candidates(.auto, ssid: nil, dev: dev)
                        let targets = plan.names.filter {
                            // The connection recovered. A blind SSID join could drop it again.
                            if $0 == g.hotspotSSID && !plan.hotspotSeen { return false }
                            return $0 != cur && (plan.signals?[$0] ?? 0) >= g.usableRSSI
                        }
                        g.log("unstable on \(cur) (\(flaky.count) drops in \(Int(flakyWindow))s): trying [\(targets.joined(separator: ", "))]")
                        for t in targets {
                            if g.join(t, dev: dev, reason: "unstable") { moved = t; break }
                            let now = g.snapshot()
                            if now.online && now.ssid != cur { moved = now.ssid ?? t; break }
                        }
                        if !targets.isEmpty && moved == nil && !g.snapshot().online && !g.join(cur, dev: dev, reason: "unstable-back") {
                            _ = g.switchTo(.auto, ssid: nil, reason: "unstable-back")
                        }
                    }
                    if ran {
                        flaky = []; lastSwitch = Date(); lastLine = ""; wait = 1
                        if moved == nil { g.log("no steadier network found; staying on \(cur)") }
                    }
                } else if s.onWifi && s.rank != 0 && Date() >= frozenUntil {
                    // Not on the top-ranked network: look for a better one. A strong,
                    // steady higher-ranked network wins even over a held pick.
                    let unranked = s.rank == nil && s.ssid != nil
                    let every = unranked ? min(10, scanEvery) : (candidate != nil ? max(1, scanEvery / 2) : scanEvery)
                    wait = min(wait, poll, every)
                    if Date().timeIntervalSince(lastScan) >= Double(every) - 0.5 {
                        lastScan = Date()
                        // Lid closed: scans see little unless someone seems to be at the Mac.
                        let pulse = NetGuard.ActivityPulse()
                        if readLidState() == .closed { pulse.begin() }
                        var air = g.visibleNetworks() ?? [:]
                        let saved = g.wifiDevice().map { g.savedNetworks($0) } ?? []
                        let ranking = g.ranking()
                        let limit = s.rank ?? ranking.count
                        // A successful HTTP probe on public Wi-Fi used to hide
                        // the phone indefinitely if only a directed scan saw it.
                        if unranked, !kept, ranking.contains(g.hotspotSSID), air[g.hotspotSSID] == nil,
                           (blockedUntil[g.hotspotSSID] ?? .distantPast) <= Date(),
                           let r = g.signalByName(g.hotspotSSID), r < 0 {
                            air[g.hotspotSSID] = r
                            g.log("hotspot found by name on unranked Wi-Fi (\(r)dBm)")
                        }
                        // On phone data, ask for the better networks by name too.
                        if s.isHotspot {
                            for n in ranking.prefix(limit)
                            where air[n] == nil && saved.contains(n) && !g.isMobile(n) {
                                if let r = g.signalByName(n) { air[n] = r }
                            }
                        }
                        pulse.end()
                        let better = ranking.prefix(limit).first {
                            (air[$0] ?? Int.min) >= g.upgradeMinRSSI && (air[$0] ?? 0) < 0
                                && (saved.contains($0) || $0 == g.hotspotSSID)
                                && (blockedUntil[$0] ?? .distantPast) <= Date() && g.mobileAllowed($0)
                                && !(kept && $0 == g.hotspotSSID)
                        }
                        // A dormant Instant Hotspot has no RSSI yet. Only
                        // Settings can prove that the named phone is available.
                        let phone = g.hotspotSSID
                        if better == nil, unranked, !kept, !userHeld, !s.isHotspot,
                           ranking.contains(phone), air[phone] == nil,
                           (blockedUntil[phone] ?? .distantPast) <= Date(),
                           InstantHotspot.available {
                            var request: Bool?
                            _ = withOpLock {
                                request = g.activatePhone(reason: "unranked", expected: s,
                                                          cancelled: { self.stopFlag })
                            }
                            if let confirmed = request {
                                candidate = nil; candidateHits = 0; lastLine = ""
                                if confirmed { lastSwitch = Date() }
                                if !stopFlag { sleepInterruptible(1) }
                                continue
                            }
                        }
                        if let better, better != s.ssid {
                            if better != candidate { candidateSince = Date() }
                            candidateHits = better == candidate ? candidateHits + 1 : 1
                            candidate = better
                            candidateMisses = 0
                        } else if g.isMobile(candidate) {
                            candidate = nil; candidateHits = 0  // a moving network must stay strong throughout
                        } else if candidate != nil && candidateMisses < 2 {
                            // Scans often miss a network that is right there, every other
                            // time: keep the count over up to two misses.
                            candidateMisses += 1
                        } else {
                            candidate = nil; candidateHits = 0
                        }
                        // Fixed networks: strong needs one sighting, fair needs two.
                        // A moving one keeps the full count.
                        let needed = candidate == nil || g.isMobile(candidate) ? upgradeHits
                            : (candidate.flatMap { air[$0] } ?? Int.min) >= g.upgradeStrongRSSI ? 1
                            : min(2, upgradeHits)
                        // Do not wait out the normal dwell after an accidental
                        // weak auto-join. Preserve explicit holds and backoff.
                        let weakFallback = unranked && !userHeld && !kept &&
                            (s.ssid.flatMap { air[$0] } ?? 0) < g.upgradeStrongRSSI
                        let rescue = weakFallback && candidate == g.hotspotSSID
                            && (air[g.hotspotSSID] ?? Int.min) >= g.upgradeStrongRSSI
                        let dwellLeft = rescue ? 0 : max(0, Double(minDwell) - Date().timeIntervalSince(lastSwitch))
                        let dwellOK = dwellLeft == 0
                        // Why we move or not, whenever it changes.
                        let seen = ranking.prefix(limit).compactMap { n -> String? in
                            guard let r = air[n] else { return nil }
                            var t = "\(n)(\(r)"
                            if !saved.contains(n) { t += ",not-saved" }
                            if (blockedUntil[n] ?? .distantPast) > Date() { t += ",blocked" }
                            return t + ")"
                        }
                        let note = "upgrade-scan lid=\(readLidState().rawValue) seen=\(air.count) higher=[\(seen.joined(separator: " "))] need>=\(g.upgradeMinRSSI)dBm hits=\(candidate.map { "\($0):\(candidateHits)" } ?? "-")/\(needed) dwell-left=\(Int(dwellLeft))s"
                        let noteKey = note.replacingOccurrences(of: #"\(-\d+"#, with: "(", options: .regularExpression)
                        if noteKey != lastScanNote || candidate != nil { g.log(note); lastScanNote = noteKey }
                        // Move up only for a strong signal seen in several scans in a
                        // row; a weak higher-ranked network never replaces a working one.
                        let steadyFor = Date().timeIntervalSince(candidateSince)
                        let longEnough = !g.isMobile(candidate) || steadyFor >= mobileReturn
                        if let target = candidate, g.isMobile(target), candidateHits >= needed, !longEnough {
                            g.log("\(target) strong for \(Int(steadyFor))s; returning after \(Int(mobileReturn))s")
                        }
                        // Join only on a scan that just saw it.
                        if let target = candidate, candidateMisses == 0, candidateHits >= needed, dwellOK, longEnough,
                           !(target == g.hotspotSSID && userHeld && InstantHotspot.enabled) {
                            publish(s, busy: true)
                            var moved = false
                            // A missing Settings row is a discovery miss, not a
                            // failed Wi-Fi association. Never issue a second SSID
                            // command on a working fallback or charge upgrade backoff.
                            let useSettings = target == g.hotspotSSID && InstantHotspot.enabled
                            var attempted = false
                            var transientFail = false
                            let strongSignal = (air[target] ?? Int.min) >= g.upgradeStrongRSSI
                            let from = s.ssid
                            let ran = withOpLock {
                                guard let dev = g.wifiDevice() else { return }
                                // A directed scan can find the phone *because* macOS
                                // just activated it. Never join from a stale snapshot.
                                if useSettings && (!InstantHotspot.available || !g.settingsReady) { return }
                                if target == g.hotspotSSID {
                                    let delay = g.intEnv("LIDGUARD_NET_HOTSPOT_SETTLE", 5)
                                    let end = ProcessInfo.processInfo.systemUptime + Double(delay)
                                    while !stopFlag && ProcessInfo.processInfo.systemUptime < end {
                                        Thread.sleep(forTimeInterval: 0.25)
                                    }
                                }
                                guard !stopFlag else { return }
                                let (iface, router) = g.primaryRoute()
                                guard iface == dev, router == s.router,
                                      g.currentSSID().map({ $0 == from }) ?? true else {
                                    g.log("network changed during scan: cancelled upgrade to \(target)")
                                    return
                                }
                                if useSettings {
                                    guard let confirmed = g.activatePhone(reason: "upgrade", expected: s,
                                                                          cancelled: { self.stopFlag }) else { return }
                                    moved = confirmed
                                    // The activation path has its own retry timer.
                                    // Let the next snapshot handle any new outage.
                                    attempted = confirmed
                                    return
                                }
                                attempted = true
                                g.log("upgrade \(from ?? "?")(rank \(s.rank.map { "\($0 + 1)" } ?? "-")) -> \(target)(rank \((ranking.firstIndex(of: target) ?? 0) + 1))")
                                let recovery = g.Recovery(dev)
                                moved = g.join(target, dev: dev, reason: "upgrade")
                                let transientNow = g.lastJoinTransient
                                let now = g.snapshot()
                                if !moved && now.online && now.ssid == target && g.mobileAllowed(target) {
                                    moved = true
                                } else if !moved && g.goodNow(now) {
                                    // Online somewhere (macOS chose): keep it; ranking
                                    // moves on from there, without cutting it now.
                                    g.log("upgrade to \(target) not confirmed, but online on \(now.ssid ?? "?"): no rollback")
                                    // Still where we started: asking again soon is as safe as after a rollback.
                                    // On a third network macOS chose, keep the long backoff.
                                    if now.ssid == from { transientFail = transientNow }
                                } else if !moved {
                                    // macOS may have picked a third network after an error.
                                    // Leave time for DHCP and DNS before rolling back.
                                    let back = from.map {
                                        g.join($0, dev: dev, reason: "upgrade-rollback",
                                               recovery: now.ssid == target ? nil : recovery)
                                    } ?? false
                                    if !back { _ = g.switchTo(.auto, ssid: nil, reason: "upgrade-rollback") }
                                    transientFail = transientNow
                                }
                            }
                            if ran && !attempted {
                                candidate = nil; candidateHits = 0; wait = useSettings ? every : 1
                            } else if ran {
                                lastSwitch = Date(); lastLine = ""; wait = 1
                                candidate = nil; candidateHits = 0
                                let tries = fastRetries[target] ?? 0
                                if moved {
                                    upgradeFails[target] = nil
                                    fastRetries[target] = nil
                                } else if transientFail && strongSignal && !g.isMobile(target) && target != g.hotspotSSID
                                            && tries < fastRetryMax {
                                    // The attempt moved nobody (we are back where we were), so the
                                    // minimum stay does not apply; ask again after a short pause.
                                    fastRetries[target] = tries + 1
                                    blockedUntil[target] = Date().addingTimeInterval(TimeInterval(fastRetryDelay))
                                    lastSwitch = Date().addingTimeInterval(-TimeInterval(minDwell))
                                    lastScan = Date().addingTimeInterval(-TimeInterval(scanEvery) + TimeInterval(fastRetryDelay))
                                    g.log("transient join error on \(target): retry \(tries + 1)/\(fastRetryMax) in \(fastRetryDelay)s")
                                } else {
                                    fastRetries[target] = nil
                                    let n = (upgradeFails[target] ?? 0) + 1
                                    upgradeFails[target] = n
                                    let w = upgradeBackoff[min(n - 1, upgradeBackoff.count - 1)]
                                    blockedUntil[target] = Date().addingTimeInterval(TimeInterval(w))
                                    g.log("upgrade to \(target) failed; not again for \(w)s")
                                }
                            }
                        }
                    }
                } else {
                    candidate = nil; candidateHits = 0
                }
            }
            if !stopFlag { sleepInterruptible(wait) }
        }
        g.log("keeper stop")
    }
}
