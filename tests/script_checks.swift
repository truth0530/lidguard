import Darwin
import Foundation

// Compiled with StartScript.swift by tests/test_script.sh. Never runs the
// script as root: syntax via `bash -n`, quoting via a non-admin osascript echo.
var failures = 0
func check(_ name: String, _ ok: Bool, _ detail: String = "") {
    print((ok ? "ok " : "FAIL ") + name + (detail.isEmpty ? "" : " (\(detail))"))
    if !ok { failures += 1 }
}
func run(_ path: String, _ args: [String], stdin: String? = nil) -> (Int32, String) {
    let p = Process(); p.executableURL = URL(fileURLWithPath: path); p.arguments = args
    let out = Pipe(); p.standardOutput = out; p.standardError = out
    let inp = Pipe(); if stdin != nil { p.standardInput = inp }
    try! p.run()
    if let stdin { inp.fileHandleForWriting.write(stdin.data(using: .utf8)!); try? inp.fileHandleForWriting.close() }
    let data = out.fileHandleForReading.readDataToEndOfFile(); p.waitUntilExit()
    return (p.terminationStatus, String(decoding: data, as: UTF8.self))
}

let resume = ["--resume-closed-until", "1900", "--open-unlimited"]
check("restore exact deadline", resumeDeadline(resume, now: 1000) == 1900)
check("reject expired timer", resumeDeadline(resume, now: 2000) == nil)
check("reject excessive timer", resumeDeadline(["--resume-closed-until", "99999", "--open-unlimited"], now: 1000) == nil)
check("no implicit restore", resumeDeadline([], now: 1000) == nil)

let weirdExe = "/Users/a b/Applications/잠자기 '방지'.app/Contents/MacOS/lidguard"
let weirdDir = "/Users/a b/Library/Application Support/lid\"guard'"
for (unlimited, acOnly, arm) in [(false, false, true), (true, true, false), (false, true, true)] {
    let script = buildStartScript(exe: weirdExe, closedUntil: unlimited ? 0 : 1_800_000_000, guiPid: 1234,
                                  acOnly: acOnly, unlimited: unlimited, armNow: arm,
                                  requestDir: weirdDir, requestUid: 501)
    let tag = "unlimited=\(unlimited) ac=\(acOnly) arm=\(arm)"
    let (rc, out) = run("/bin/bash", ["-n"], stdin: script)
    check("bash -n \(tag)", rc == 0, out)
    check("no /tmp path \(tag)", !script.contains("/tmp"))
    check("gen bumped in script \(tag)", script.contains("--gen \"$G\""))
    check("flags \(tag)", script.contains("--ac-only") == acOnly && script.contains("--closed-unlimited") == unlimited)
    // Same nesting as adminShell, minus admin: printf the script instead of running it.
    let cmd = "/usr/bin/printf %s \(shellQuote(script))"
    let (orc, echoed) = run("/usr/bin/osascript", ["-e", "do shell script \(appleQuote(cmd))"])
    check("osascript quoting round-trip \(tag)", orc == 0 && echoed.replacingOccurrences(of: "\r", with: "\n").trimmingCharacters(in: .newlines) == script.trimmingCharacters(in: .newlines))
    // The quoted args survive: parse the watchdog line with bash and look at argv.
    let probe = script.replacingOccurrences(of: "'\(weirdExe.replacingOccurrences(of: "'", with: "'\\''"))' --watchdog", with: "printf '[%s]\\n' --watchdog")
    let lines = probe.components(separatedBy: "\n")
    if let s = lines.firstIndex(where: { $0.contains("printf '[%s]") }) {
        let cmdLines = lines[s...].prefix(4).joined(separator: "\n")
            .replacingOccurrences(of: ">>\"$D/lidguard_watchdog.log\" 2>&1", with: "")
        let (_, argv) = run("/bin/bash", ["-c", "D=/x; G=7; " + cmdLines])
        check("request-dir arg intact \(tag)", argv.contains("[\(weirdDir)]"), argv)
    } else { check("watchdog line found \(tag)", false) }
}

// AdminHelper (지문으로 켜기). Never run as root: syntax, quoting, and the
// argument checks that stop the helper before anything privileged.
let helper = AdminHelper.helperScript()
check("helper bash -n", run("/bin/bash", ["-n"], stdin: helper).0 == 0)
check("helper no /tmp path", !helper.contains("/tmp"))
let install = AdminHelper.installScript(exe: weirdExe, user: "someone")
check("install bash -n", run("/bin/bash", ["-n"], stdin: install).0 == 0)
check("install validates sudoers", install.contains("visudo -cqf"))
let combined = install + "\n" + buildStartScript(exe: weirdExe, closedUntil: 1_800_000_000, guiPid: 1234,
    acOnly: false, unlimited: false, armNow: true, requestDir: weirdDir, requestUid: 501)
check("install+start bash -n", run("/bin/bash", ["-n"], stdin: combined).0 == 0)
let icmd = "/usr/bin/printf %s \(shellQuote(combined))"
let (irc, iecho) = run("/usr/bin/osascript", ["-e", "do shell script \(appleQuote(icmd))"])
check("install osascript quoting round-trip", irc == 0 && iecho.replacingOccurrences(of: "\r", with: "\n").trimmingCharacters(in: .newlines) == combined.trimmingCharacters(in: .newlines))
// The helper text written by printf in the install script is byte-identical.
let hcmd = "/usr/bin/printf %s \(shellQuote(helper))"
let (_, hecho) = run("/bin/bash", ["-c", hcmd])
check("helper printf round-trip", hecho == helper)

let tmpHelper = NSTemporaryDirectory() + "lidguard-admin-test-\(getpid())"
try! helper.write(toFile: tmpHelper, atomically: true, encoding: .utf8)
defer { unlink(tmpHelper) }
func helperRC(_ args: [String], uid: String?) -> Int32 {
    let env = uid.map { "SUDO_UID=\($0) " } ?? "SUDO_UID= "
    return run("/bin/bash", ["-c", env + "/bin/bash " + ([tmpHelper] + args).map(shellQuote).joined(separator: " ")]).0
}
let me = String(getuid())
check("helper refuses without sudo", helperRC(["stop"], uid: nil) == 2)
check("helper refuses unknown command", helperRC(["shell"], uid: me) == 2)
check("helper refuses bad start count", helperRC(["start", "1", "2"], uid: me) == 2)
check("helper refuses non-numeric until", helperRC(["start", "1;id", "2", "0", "0", "1"], uid: me) == 2)
check("helper refuses bad flag", helperRC(["start", "1", "2", "2", "0", "1"], uid: me) == 2)
check("helper refuses bad pid", helperRC(["stop", "12 13"], uid: me) == 2)

check("start args", AdminHelper.startArgs(closedUntil: 0, guiPid: 9, acOnly: true, unlimited: true, armNow: false)
      == ["-n", AdminHelper.helperPath, "start", "0", "9", "1", "1", "0"])
check("stop args", AdminHelper.stopArgs(pids: [5, 6]) == ["-n", AdminHelper.helperPath, "stop", "5", "6"])
check("user name ok", AdminHelper.validUserName("sshjt7") && AdminHelper.validUserName("kim.s_1"))
check("user name rejected", !AdminHelper.validUserName("a b") && !AdminHelper.validUserName("ALL=(ALL)")
      && !AdminHelper.validUserName("-x") && !AdminHelper.validUserName("") && !AdminHelper.validUserName("a\nb"))
exit(failures == 0 ? 0 : 1)
