import Foundation
import LocalAuthentication

/// The app side of AdminHelper: is the helper installed and current, and
/// the owner authentication sheet (Touch ID, or the login password).
enum TouchAuth {
    enum Result: Equatable {
        case ok
        case canceled
        case failed(String)
    }

    static var enabled: Bool {
        get { UserDefaults.standard.bool(forKey: AdminHelper.enabledKey) }
        set { UserDefaults.standard.set(newValue, forKey: AdminHelper.enabledKey) }
    }

    /// True when the helper text, the watchdog copy and the sudoers rule all
    /// match this build. Any mismatch means the next start uses the password
    /// once and refreshes them.
    static func ready(exe: String) -> Bool {
        guard let text = try? String(contentsOfFile: AdminHelper.helperPath, encoding: .utf8),
              text == AdminHelper.helperScript() else { return false }
        guard let installed = KeeperHealth.fingerprint(URL(fileURLWithPath: AdminHelper.watchdogPath)),
              installed == KeeperHealth.fingerprint(URL(fileURLWithPath: exe)) else { return false }
        return runTool("/usr/bin/sudo", ["-n", "-l", AdminHelper.helperPath]).status == 0
    }

    /// Blocks the calling (background) thread until the sheet is answered.
    static func authenticate(reason: String) -> Result {
        let context = LAContext()
        context.localizedFallbackTitle = "암호 사용"
        var error: NSError?
        guard context.canEvaluatePolicy(.deviceOwnerAuthentication, error: &error) else {
            return .failed(error?.localizedDescription ?? "Touch ID와 암호 인증을 쓸 수 없습니다")
        }
        let done = DispatchSemaphore(value: 0)
        var result = Result.failed("인증하지 못했습니다")
        context.evaluatePolicy(.deviceOwnerAuthentication, localizedReason: reason) { success, err in
            if success {
                result = .ok
            } else if let code = (err as? LAError)?.code,
                      code == .userCancel || code == .appCancel || code == .systemCancel {
                result = .canceled
            } else {
                result = .failed(err?.localizedDescription ?? "인증하지 못했습니다")
            }
            done.signal()
        }
        done.wait()
        return result
    }

    /// sudo -n through the helper. Never prompts; fails when the rule is gone.
    static func runHelper(_ args: [String]) -> (Bool, String) {
        let r = runTool("/usr/bin/sudo", args)
        return (r.status == 0, r.output)
    }
}
