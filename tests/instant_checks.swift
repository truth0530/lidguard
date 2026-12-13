import Foundation

@main
enum InstantChecks {
    static func main() {
        let phone = "Example’s iPhone"
        let marker = "wifi-network-\(phone)-hotspot"
        typealias Row = InstantHotspot.Row
        let exact = Row(name: phone, marker: marker, actions: ["세부사항", "연결"])
        let wifi = Row(name: phone, marker: "wifi-network-\(phone)-signal", actions: ["연결"])
        let other = Row(name: phone + " 2", marker: marker, actions: ["연결"])
        func select(_ rows: [Row]) -> Int? {
            InstantHotspot.match(rows, phone: phone)?.action
        }
        precondition(select([wifi, exact, other]) == 1)
        precondition(select([wifi, other]) == nil)
        precondition(select([exact, exact]) == nil)
        precondition(select([Row(name: phone, marker: marker, actions: ["연결 해제", "Disconnect", "AXPress"])]) == nil)
        precondition(select([Row(name: phone, marker: marker, actions: ["Connect", "Join"])]) == nil)
        precondition(select([Row(name: phone, marker: marker, actions: ["Join"])]) == 0)
        precondition(select([Row(name: phone, marker: "wifi-network-other-hotspot", actions: ["Connect"])]) == nil)
        func health(_ installed: String?, _ trusted: Bool, enabled: Bool = true) -> KeeperHealth {
            KeeperHealth(running: "a", installedBuild: installed, enabled: enabled, trusted: trusted)
        }
        precondition(health("a", true).warning.isEmpty)
        precondition(health("b", true).warning.contains("재실행"))
        precondition(health("a", false).warning.contains("권한"))
        precondition(health("a", false, enabled: false).warning.isEmpty)
        precondition(health("b", false).warning.contains("권한") && health("b", false).warning.contains("재실행"))
        precondition(health(nil, true).warning.contains("파일"))
        precondition([1,2,3,9].map { NetGuard.discoveryDelay(misses: $0) } == [15,30,90,90])
        var image = InstalledImage()
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: file) }
        precondition(image.fingerprint(at: file) == nil)
        try! Data("old".utf8).write(to: file, options: .atomic)
        let initial = image.fingerprint(at: file)
        precondition(initial != nil && image.fingerprint(at: file) == initial)
        try! Data("new".utf8).write(to: file, options: .atomic)
        precondition(image.fingerprint(at: file) != initial)
        print("instant hotspot selector and keeper warnings passed")
    }
}
