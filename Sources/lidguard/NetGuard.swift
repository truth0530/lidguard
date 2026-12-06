// Hotspot keeper: `lidguard --net <status|connect|watch|start|stop|learn>`.
//
// Runs as the logged-in user (no admin rights, no prompts), separately from
// the GUI and the root watchdog, so it keeps working with the lid closed and
// can be started, stopped and queried from a terminal or another agent.
//
// Rule (1.9.1): staying online comes first. While the current connection
// reaches the internet nothing is changed. When it stops, the keeper switches
// to a visible saved network that works: the hotspot first, then the other
// saved Wi-Fi networks in macOS's preferred order. It never forces a working
// Wi-Fi connection over to the hotspot. Only saved networks are joined; their
// order and auto-join settings are never edited.
//
// The current SSID is hidden from processes without Location permission, so
// the status line tells the hotspot apart by its router hardware address
// (`NetworkSignature`), recorded after joining the hotspot or by `learn`.
//
// Test hooks (environment): LIDGUARD_NETWORKSETUP, LIDGUARD_CURL,
// LIDGUARD_NET_DIR, LIDGUARD_NET_POLL, LIDGUARD_NET_BACKOFF (comma list),
// LIDGUARD_NET_COOLDOWN, LIDGUARD_NET_JOIN_WAIT, LIDGUARD_NET_AUTOJOIN_WAIT,
// LIDGUARD_NET_RECHECK, LIDGUARD_FAKE_NET_SIG_FILE, LIDGUARD_FAKE_SCAN_FILE.

import Foundation
import SystemConfiguration
import CoreWLAN

enum NetGuard {
    /// The preferred network. The apostrophe is U+2019, exactly as macOS
    /// stores it in the preferred network list.
    static let hotspotSSID = "kwang\u{2019}s18"

    static let env = ProcessInfo.processInfo.environment

    static var dir: String {
        if let d = env["LIDGUARD_NET_DIR"], !d.isEmpty { return d }
        return NSHomeDirectory() + "/Library/Application Support/lidguard"
    }
    static var logPath: String { dir + "/net.log" }
    static var pidPath: String { dir + "/net.pid" }
    static var lockPath: String { dir + "/net.lock" }
    static var knownPath: String { dir + "/net_known_routers" }
    static var stopPath: String { dir + "/net_stop" }

    static var networksetup: String { env["LIDGUARD_NETWORKSETUP"] ?? "/usr/sbin/networksetup" }
    static var curl: String { env["LIDGUARD_CURL"] ?? "/usr/bin/curl" }

    static func intEnv(_ key: String, _ def: Int) -> Int {
        if let v = env[key], let n = Int(v), n >= 0 { return n }
        return def
    }

    // MARK: entry

    static func main(_ rawArgs: [String]) -> Int32 {
        let args = Array(rawArgs.dropFirst())  // drop "--net"
        try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true,
                                                 attributes: [.posixPermissions: 0o700])
        switch args.first ?? "status" {
        case "status":
            let s = snapshot()
            print(s.line + " watcher=" + watcherState())
            return s.healthy ? 0 : 1
        case "auto", "connect":
            return switchCommand(.auto, ssid: nil)
        case "hotspot":
            return switchCommand(.hotspot, ssid: nil)
        case "wifi":
            return switchCommand(.wifi, ssid: args.count > 1 ? args[1] : nil)
        case "watch":
            return watch()
        case "start":
            if let pid = runningWatcher() {
                print("already-running pid=\(pid)")
                return 0
            }
            unlink(stopPath)
            let rc = Watchdog.spawnDetachedTo(["--net", "watch"], log: logPath)
            if rc == 0 {
                // Give the child a moment to take the lock and write its pid.
                for _ in 0..<20 {
                    if let pid = runningWatcher() { print("started pid=\(pid)"); return 0 }
                    usleep(100_000)
                }
            }
            print("start-failed")
            return 1
        case "stop":
            FileManager.default.createFile(atPath: stopPath, contents: Data())
            if let pid = runningWatcher() {
                kill(pid, SIGTERM)
                print("stopped pid=\(pid)")
            } else {
                print("not-running")
            }
            return 0
        case "learn":
            let s = snapshot()
            guard s.onWifi, let r = s.router else {
                print("learn-failed: Wi-Fi가 기본 경로가 아니거나 라우터 주소가 없습니다")
                return 1
            }
            remember(router: r)
            log("learn router=\(r)")
            print("learned router=\(r)")
            return 0
        default:
            FileHandle.standardError.write(
                "usage: lidguard --net status|auto|hotspot|wifi [SSID]|watch|start|stop|learn\n".data(using: .utf8)!)
            return 2
        }
    }

    // MARK: observation

    struct Snapshot {
        var wifiDevice: String?
        var wifiPower: Bool
        var onWifi: Bool       // the Wi-Fi device carries the default route
        var router: String?    // router hardware address on that route
        var known: Bool        // router recorded as the hotspot's
        var online: Bool

        var healthy: Bool { online }
        var hasKnownRouters: Bool

        var line: String {
            let net: String
            if !wifiPower { net = "wifi-off" }
            else if !onWifi { net = "not-on-wifi" }
            else if known { net = "hotspot" }
            else { net = "wifi" }
            return "online=\(online ? "yes" : "no") network=\(net) router=\(router ?? "-") wifi=\(wifiDevice ?? "-")"
        }
    }

    static func snapshot() -> Snapshot {
        let dev = wifiDevice()
        let power = dev.map { wifiPower($0) } ?? false
        let (primaryIf, router) = primaryRoute()
        let onWifi = dev != nil && primaryIf == dev
        let known = knownRouters()
        let r = onWifi ? router : nil
        return Snapshot(wifiDevice: dev, wifiPower: power, onWifi: onWifi, router: r,
                        known: r.map { known.contains($0) } ?? false,
                        online: internetOK(), hasKnownRouters: !known.isEmpty)
    }

    static func run(_ exe: String, _ args: [String], timeout: TimeInterval = 40) -> (Int32, String) {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: exe)
        p.arguments = args
        let pipe = Pipe()
        p.standardOutput = pipe
        p.standardError = pipe
        do { try p.run() } catch { return (127, "\(error)") }
        let deadline = Date().addingTimeInterval(timeout)
        while p.isRunning && Date() < deadline { usleep(50_000) }
        if p.isRunning { p.terminate(); p.waitUntilExit(); return (124, "timeout") }
        let out = String(data: pipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
        return (p.terminationStatus, out.trimmingCharacters(in: .whitespacesAndNewlines))
    }

    static var cachedDevice: String??
    static func wifiDevice() -> String? {
        if let c = cachedDevice { return c }
        let (_, out) = run(networksetup, ["-listallhardwareports"], timeout: 10)
        var found: String?
        var sawWifi = false
        for line in out.split(separator: "\n") {
            if line.hasPrefix("Hardware Port:") { sawWifi = line.contains("Wi-Fi") || line.contains("AirPort") }
            else if sawWifi, line.hasPrefix("Device:") {
                found = line.replacingOccurrences(of: "Device:", with: "").trimmingCharacters(in: .whitespaces)
                break
            }
        }
        cachedDevice = .some(found)
        return found
    }

    static func wifiPower(_ dev: String) -> Bool {
        let (_, out) = run(networksetup, ["-getairportpower", dev], timeout: 10)
        return out.hasSuffix(": On") || out.hasSuffix(" On")
    }

    /// (primary interface, router hardware address) from SystemConfiguration.
    static func primaryRoute() -> (String?, String?) {
        if let f = env["LIDGUARD_FAKE_NET_SIG_FILE"] {
            // "en0 76:d5:e8:21:d9:64" or empty for no route.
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

    /// HTTPS by hostname (works over NAT64/CLAT right after a reconnect).
    static func internetOK() -> Bool {
        let (rc, out) = run(curl, ["-sS", "-I", "-m", "5", "-o", "/dev/null", "-w", "%{http_code}",
                                   "https://captive.apple.com/hotspot-detect.html"], timeout: 8)
        return rc == 0 && out.hasPrefix("2")
    }

    static func knownRouters() -> Set<String> {
        guard let s = try? String(contentsOfFile: knownPath, encoding: .utf8) else { return [] }
        return Set(s.split(separator: "\n").map { $0.trimmingCharacters(in: .whitespaces).lowercased() }.filter { !$0.isEmpty })
    }

    static func remember(router: String) {
        var k = knownRouters()
        guard !k.contains(router) else { return }
        k.insert(router)
        try? (k.sorted().joined(separator: "\n") + "\n").write(toFile: knownPath, atomically: true, encoding: .utf8)
    }

    // MARK: action

    static func log(_ msg: String) {
        let f = DateFormatter()
        f.dateFormat = "yyyy-MM-dd'T'HH:mm:ss"
        let line = "\(f.string(from: Date())) \(msg)\n"
        if let h = FileHandle(forWritingAtPath: logPath) {
            h.seekToEndOfFile(); h.write(line.data(using: .utf8)!); try? h.close()
        } else {
            FileManager.default.createFile(atPath: logPath, contents: line.data(using: .utf8),
                                           attributes: [.posixPermissions: 0o600])
        }
    }

    enum Mode: String { case auto, hotspot, wifi }

    /// Saved networks in macOS's preferred order.
    static func savedNetworks(_ dev: String) -> [String] {
        let (_, out) = run(networksetup, ["-listpreferredwirelessnetworks", dev], timeout: 10)
        return out.split(separator: "\n").filter { $0.hasPrefix("\t") }
            .map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
    }

    /// SSIDs on the air now, or nil when the scan failed.
    static func visibleNetworks() -> Set<String>? {
        if let f = env["LIDGUARD_FAKE_SCAN_FILE"] {
            guard let s = try? String(contentsOfFile: f, encoding: .utf8) else { return nil }
            return Set(s.split(separator: "\n").map(String.init).filter { !$0.isEmpty })
        }
        guard let iface = CWWiFiClient.shared().interface(),
              let nets = try? iface.scanForNetworks(withSSID: nil) else { return nil }
        let names = Set(nets.compactMap { $0.ssid })
        // Names hidden (no Location access) is not "nothing on the air".
        return names.isEmpty && !nets.isEmpty ? nil : names
    }

    /// Networks to try, best first. Only saved networks.
    static func candidates(_ mode: Mode, ssid: String?, dev: String) -> [String] {
        let saved = savedNetworks(dev)
        var list: [String]
        switch mode {
        case .hotspot: list = [hotspotSSID]
        case .wifi:
            if let want = ssid { list = saved.contains(want) ? [want] : [] }
            else { list = saved.filter { $0 != hotspotSSID } }
        case .auto: list = [hotspotSSID] + saved.filter { $0 != hotspotSSID }
        }
        if mode != .hotspot { list = list.filter { saved.contains($0) } }
        if let seen = visibleNetworks() {
            list = list.filter { seen.contains($0) }
        } else {
            list = Array(list.prefix(4))  // no scan: try only the top few
        }
        return list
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

    /// Join one saved network, then wait for the internet.
    static func join(_ ssid: String, dev: String, reason: String) -> Bool {
        let start = Date()
        let (rc, out) = run(networksetup, ["-setairportnetwork", dev, ssid], timeout: 40)
        // networksetup can exit 0 on failure; its message is the real result.
        let failed = rc != 0 || out.range(of: #"(?i)could not|failed|error|not find"#, options: .regularExpression) != nil
        log("join ssid=\(ssid) reason=\(reason) rc=\(rc)\(out.isEmpty ? "" : " out=\(out)")")
        if failed { return false }
        let wait = intEnv("LIDGUARD_NET_JOIN_WAIT", 30)
        var waited = 0
        while waited <= wait {
            let s = snapshot()
            if s.online {
                if ssid == hotspotSSID, s.onWifi, let r = s.router { remember(router: r) }
                log(String(format: "joined %@ online after %.1fs router=%@", ssid, Date().timeIntervalSince(start), s.router ?? "-"))
                return true
            }
            sleep(2); waited += 2
        }
        log("joined \(ssid) but still offline after \(wait)s")
        return false
    }

    /// Try candidates in order until one is online.
    static func switchTo(_ mode: Mode, ssid: String?, reason: String) -> Bool {
        guard let dev = wifiDevice() else { log("switch skipped: no Wi-Fi device"); return false }
        if powerOnIfNeeded(dev, acceptAny: mode == .auto) { return true }
        let list = candidates(mode, ssid: ssid, dev: dev)
        if list.isEmpty { log("switch \(mode.rawValue) reason=\(reason): no visible saved network"); return false }
        for name in list {
            if join(name, dev: dev, reason: reason) { return true }
        }
        return false
    }

    /// For other agents. auto: change nothing while online. hotspot / wifi:
    /// manual switch, skipped when already there and online.
    static func switchCommand(_ mode: Mode, ssid: String?) -> Int32 {
        let s = snapshot()
        let already: Bool
        switch mode {
        case .auto: already = s.online
        case .hotspot: already = s.online && s.known
        case .wifi: already = s.online && s.onWifi && !s.known && ssid == nil
        }
        if already {
            print("already " + s.line)
            return 0
        }
        log("\(mode.rawValue) requested\(ssid.map { " ssid=\($0)" } ?? ""): " + s.line)
        let ok = switchTo(mode, ssid: ssid, reason: "manual-\(mode.rawValue)")
        let after = snapshot()
        print((ok ? "connected " : "failed ") + after.line)
        return ok ? 0 : 1
    }

    static func runningWatcher() -> pid_t? {
        guard let s = try? String(contentsOfFile: pidPath, encoding: .utf8),
              let pid = pid_t(s.trimmingCharacters(in: .whitespacesAndNewlines)), pid > 0 else { return nil }
        // The lock tells a live watcher from a stale pid file.
        let fd = open(lockPath, O_RDONLY)
        guard fd >= 0 else { return nil }
        defer { close(fd) }
        if flock(fd, LOCK_EX | LOCK_NB) == 0 { flock(fd, LOCK_UN); return nil }
        return kill(pid, 0) == 0 || errno == EPERM ? pid : nil
    }

    static func watcherState() -> String {
        runningWatcher().map { "running(pid=\($0))" } ?? "stopped"
    }

    // MARK: watch loop

    static var stopRequested = false

    static func watch() -> Int32 {
        let fd = open(lockPath, O_RDWR | O_CREAT, 0o600)
        guard fd >= 0, flock(fd, LOCK_EX | LOCK_NB) == 0 else {
            print("already-running")
            return 0
        }
        try? "\(getpid())\n".write(toFile: pidPath, atomically: true, encoding: .utf8)
        signal(SIGTERM) { _ in NetGuard.stopRequested = true }
        signal(SIGINT) { _ in NetGuard.stopRequested = true }
        let poll = max(1, intEnv("LIDGUARD_NET_POLL", 10))
        let recheck = intEnv("LIDGUARD_NET_RECHECK", 3)
        let backoff = (env["LIDGUARD_NET_BACKOFF"] ?? "5,10,20,40,80")
            .split(separator: ",").compactMap { Int($0) }
        let cooldown = intEnv("LIDGUARD_NET_COOLDOWN", 120)
        log("watch start pid=\(getpid()) rule=online-first prefer=\(hotspotSSID) poll=\(poll)s backoff=\(backoff) cooldown=\(cooldown)s")

        var attempts = 0
        var nextAttempt = Date.distantPast
        var lastLine = ""

        while !stopRequested && !FileManager.default.fileExists(atPath: stopPath) {
            var s = snapshot()
            if s.line != lastLine { log("state " + s.line); lastLine = s.line }

            if !s.online && recheck > 0 {
                // One quick recheck so a single dropped probe does not switch.
                sleep(UInt32(recheck))
                s = snapshot()
            }
            if s.online {
                if attempts > 0 { log("recovered after \(attempts) attempt(s)") }
                attempts = 0; nextAttempt = .distantPast
            } else if Date() >= nextAttempt {
                attempts += 1
                if switchTo(.auto, ssid: nil, reason: "offline attempt=\(attempts)") {
                    attempts = 0; nextAttempt = .distantPast; lastLine = ""
                } else if attempts >= backoff.count {
                    log("giving up for \(cooldown)s after \(attempts) attempts")
                    nextAttempt = Date().addingTimeInterval(TimeInterval(cooldown))
                    attempts = 0
                } else {
                    let wait = backoff[min(attempts - 1, backoff.count - 1)]
                    log("retry in \(wait)s")
                    nextAttempt = Date().addingTimeInterval(TimeInterval(wait))
                }
            }
            var slept = 0
            while slept < poll && !stopRequested && !FileManager.default.fileExists(atPath: stopPath) {
                sleep(1); slept += 1
            }
        }
        log("watch stop")
        unlink(pidPath)
        return 0
    }
}
