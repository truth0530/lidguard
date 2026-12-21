import Foundation
import CryptoKit

/// The version number is shared by local builds. Capture the launch image
/// once, before an installer can move the app to a backup directory.
struct KeeperHealth: Equatable {
    static let installed = URL(fileURLWithPath: "/Applications/잠자기방지.app/Contents/MacOS/lidguard")
    static func fingerprint(_ url: URL?) -> String? {
        guard let url, let data = try? Data(contentsOf: url) else { return nil }
        return SHA256.hash(data: data).prefix(10).map { String(format: "%02x", $0) }.joined()
    }

    let running: String?
    let installedBuild: String?
    let enabled: Bool
    let trusted: Bool

    var warning: String {
        var parts: [String] = []
        if running == nil || installedBuild == nil {
            parts.append("설치 파일 확인 필요")
        } else if running != installedBuild {
            parts.append("설치본 변경 · 앱 재실행 필요")
        }
        if enabled && !trusted { parts.append("핫스팟 손쉬운 사용 권한 필요 · 여기를 눌러 설정 열기") }
        return parts.joined(separator: " / ")
    }
    var needsAccessibility: Bool { enabled && !trusted }
    var diagnostic: String {
        "keeper health pid=\(getpid()) running=\(running ?? "unknown") installed=\(installedBuild ?? "unknown") instant=\(enabled) accessibility=\(trusted) warning=\(warning.isEmpty ? "none" : warning)"
    }
}

/// Avoid reading the whole executable on every poll, including on battery.
struct InstalledImage {
    private var stamp: String?
    private var digest: String?

    mutating func fingerprint(at url: URL) -> String? {
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: url.path),
              let inode = attrs[.systemFileNumber] as? NSNumber,
              let modified = attrs[.modificationDate] as? Date else { return nil }
        let current = "\(inode)-\(modified.timeIntervalSince1970)"
        if current != stamp || digest == nil {
            stamp = current
            digest = KeeperHealth.fingerprint(url)
        }
        return digest
    }
}
