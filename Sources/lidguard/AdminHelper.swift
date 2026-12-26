import Darwin
import Foundation

// Touch ID or password for the closed-lid mode.
//
// Without this, every start runs `osascript … with administrator privileges`,
// whose dialog only takes the admin password. With it turned on, the admin
// password is entered once to install a small root-owned helper and a sudoers
// rule for that helper only. After that each start shows the macOS owner
// authentication sheet (Touch ID, or the login password) and runs the helper
// with `sudo -n`.
//
// What the helper may do as root, and nothing else:
//   start  run the root-owned copy of the watchdog with validated numeric options
//   stop   kill lidguard watchdog processes and set disablesleep 0
//   uninstall  remove the sudoers rule, the helper and the watchdog copy
// The watchdog it runs is a root-owned copy, so replacing the app bundle
// (owned by the user) cannot change what runs as root. After an app update the
// copy no longer matches, and the next start falls back to the password once
// and refreshes it.
//
// Kept free of AppKit so tests/test_script.sh can compile it on its own.

enum AdminHelper {
    static let dir = "/Library/PrivilegedHelperTools"
    static let helperPath = "\(dir)/lidguard-admin"
    static let watchdogPath = "\(dir)/lidguard-watchdog"
    static let sudoersPath = "/etc/sudoers.d/lidguard"
    static let enabledKey = "touchIDAdmin"
    /// Bumped whenever helperScript changes, so an old helper is replaced.
    static let version = 1

    /// The root helper. Every value it gets from the caller is checked to be a
    /// plain number or 0/1. The user and the request dir come from sudo
    /// (SUDO_UID) and the directory service, never from arguments.
    static func helperScript(stateDir: String = "/var/run/lidguard") -> String {
        func q(_ v: String) -> String { "'" + v.replacingOccurrences(of: "'", with: "'\\''") + "'" }
        return """
        #!/bin/bash
        # lidguard-admin v\(version): root helper for 잠자기 방지 (lidguard).
        # Installed by the app when 지문으로 켜기 is turned on. Runs only via
        # sudo -n from \(sudoersPath). Remove with: sudo \(helperPath) uninstall
        set -u
        PATH=/usr/bin:/bin:/usr/sbin:/sbin
        export PATH
        D=\(q(stateDir))
        W=\(q(watchdogPath))
        num() { case "$1" in ''|*[!0-9]*) return 1;; esac; return 0; }
        bit() { case "$1" in 0|1) return 0;; esac; return 1; }
        U="${SUDO_UID:-}"
        num "$U" || { echo "sudo로만 실행합니다"; exit 2; }
        NAME=$(/usr/bin/id -un "$U" 2>/dev/null) || { echo "사용자를 찾지 못했습니다"; exit 2; }
        HOME_DIR=$(/usr/bin/dscl . -read "/Users/$NAME" NFSHomeDirectory 2>/dev/null | /usr/bin/sed -n 's/^NFSHomeDirectory: //p' | /usr/bin/head -1)
        [ -n "$HOME_DIR" ] || { echo "홈 폴더를 찾지 못했습니다"; exit 2; }
        R="$HOME_DIR/Library/Application Support/lidguard"

        case "${1:-}" in
        start)
          [ $# -eq 6 ] || { echo "start 인자 수가 맞지 않습니다"; exit 2; }
          UNTIL=$2; GUI=$3; AC=$4; UNL=$5; ARM=$6
          num "$UNTIL" && num "$GUI" && bit "$AC" && bit "$UNL" && bit "$ARM" || { echo "잘못된 인자"; exit 2; }
          [ -f "$W" ] && [ ! -L "$W" ] && [ -x "$W" ] || { echo "워치독 사본이 없습니다"; exit 3; }
          if [ -L "$D" ]; then echo "상태 폴더가 링크입니다"; exit 1; fi
          /bin/mkdir -p "$D" && /usr/sbin/chown root:wheel "$D" && /bin/chmod 755 "$D" || exit 1
          G=$(/bin/cat "$D/lidguard_gen" 2>/dev/null | /usr/bin/tr -cd '0-9')
          G=$(( ${G:-0} + 1 ))
          /bin/rm -f "$D/lidguard_gen" "$D/lidguard_watchdog.pid"
          echo "$G" > "$D/lidguard_gen" && /bin/chmod 644 "$D/lidguard_gen" || exit 1
          if [ "$ARM" = 1 ]; then /usr/bin/pmset -a disablesleep 1 || exit 1; fi
          set -- --watchdog --daemonize --gen "$G" --closed-until "$UNTIL" --sleepnow-if-closed \\
            --gui-pid "$GUI" --pidfile "$D/lidguard_watchdog.pid" --request-dir "$R" --request-uid "$U"
          if [ "$AC" = 1 ]; then set -- "$@" --ac-only; fi
          if [ "$UNL" = 1 ]; then set -- "$@" --closed-unlimited; fi
          "$W" "$@" >>"$D/lidguard_watchdog.log" 2>&1
          for i in $(/usr/bin/seq 1 30); do
            PID=$(/usr/bin/tr -d '[:space:]' < "$D/lidguard_watchdog.pid" 2>/dev/null)
            if [ -n "$PID" ] && /bin/kill -0 "$PID" 2>/dev/null; then
              exit 0
            fi
            /bin/sleep 0.1
          done
          /usr/bin/pmset -a disablesleep 0
          echo "워치독이 시작되지 않았습니다"
          exit 1
          ;;
        stop)
          shift
          for P in "$@"; do
            num "$P" || { echo "잘못된 pid"; exit 2; }
          done
          for P in "$@"; do
            C=$(/bin/ps -p "$P" -o command= 2>/dev/null)
            case "$C" in
              */lidguard\\ --watchdog*|*/lidguard-watchdog\\ --watchdog*) /bin/kill "$P" 2>/dev/null ;;
            esac
          done
          /usr/bin/pmset -a disablesleep 0
          exit 0
          ;;
        uninstall)
          /bin/rm -f \(q(sudoersPath)) "$W"
          /bin/rm -f "$0"
          echo "지문으로 켜기를 해제했습니다"
          exit 0
          ;;
        *)
          echo "usage: sudo $0 start|stop|uninstall"
          exit 2
          ;;
        esac

        """
    }

    /// Admin script (run once with the password) that installs or refreshes
    /// the helper, the watchdog copy and the sudoers rule. Ends without exit
    /// on success, so a start script can follow it in the same admin shell.
    static func installScript(exe: String, user: String) -> String {
        func q(_ v: String) -> String { "'" + v.replacingOccurrences(of: "'", with: "'\\''") + "'" }
        let rule = "\(user) ALL=(root) NOPASSWD: \(helperPath)\n"
        return """
        H=\(q(dir))
        if [ -L "$H" ]; then echo "도우미 폴더가 링크입니다"; exit 1; fi
        if [ ! -d "$H" ]; then /bin/mkdir -p "$H" && /usr/sbin/chown root:wheel "$H" && /bin/chmod 755 "$H" || exit 1; fi
        /bin/rm -f "$H/.lidguard-watchdog.new" "$H/.lidguard-admin.new"
        /usr/bin/install -o root -g wheel -m 755 \(q(exe)) "$H/.lidguard-watchdog.new" || exit 1
        /bin/mv -f "$H/.lidguard-watchdog.new" \(q(watchdogPath)) || exit 1
        /usr/bin/printf %s \(q(helperScript())) > "$H/.lidguard-admin.new" || exit 1
        /usr/sbin/chown root:wheel "$H/.lidguard-admin.new" && /bin/chmod 755 "$H/.lidguard-admin.new" || exit 1
        /bin/mv -f "$H/.lidguard-admin.new" \(q(helperPath)) || exit 1
        S=/private/etc/sudoers.d
        /bin/mkdir -p "$S" || exit 1
        /bin/rm -f "$S/.lidguard.new"
        /usr/bin/printf %s \(q(rule)) > "$S/.lidguard.new" || exit 1
        /usr/sbin/chown root:wheel "$S/.lidguard.new" && /bin/chmod 440 "$S/.lidguard.new" || exit 1
        /usr/sbin/visudo -cqf "$S/.lidguard.new" || { /bin/rm -f "$S/.lidguard.new"; echo "sudoers 규칙 확인에 실패했습니다"; exit 1; }
        /bin/mv -f "$S/.lidguard.new" \(q(sudoersPath)) || exit 1
        """
    }

    /// Admin script that removes everything installScript added.
    static func uninstallScript() -> String {
        func q(_ v: String) -> String { "'" + v.replacingOccurrences(of: "'", with: "'\\''") + "'" }
        return "/bin/rm -f \(q(sudoersPath)) \(q(helperPath)) \(q(watchdogPath)); exit 0"
    }

    /// sudo arguments for a start, matching the password path's start script.
    static func startArgs(closedUntil: Int, guiPid: Int32, acOnly: Bool, unlimited: Bool, armNow: Bool) -> [String] {
        ["-n", helperPath, "start", String(max(0, closedUntil)), String(guiPid),
         acOnly ? "1" : "0", unlimited ? "1" : "0", armNow ? "1" : "0"]
    }

    static func stopArgs(pids: [Int32]) -> [String] {
        ["-n", helperPath, "stop"] + pids.map { String($0) }
    }

    /// The user name is written into a sudoers rule. Accept only plain names.
    static func validUserName(_ name: String) -> Bool {
        !name.isEmpty && name.count <= 64 && name.unicodeScalars.allSatisfy {
            ("a"..."z").contains($0) || ("A"..."Z").contains($0) || ("0"..."9").contains($0)
                || $0 == "." || $0 == "_" || $0 == "-"
        } && name.first != "-"
    }
}
