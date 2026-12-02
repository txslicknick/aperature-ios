// v1.0.59 (the owner: "keep the next episodes downloaded, automatically"): when the page's own, automatic downloads may run
// on this iPhone — over Wi-Fi (not mobile data, a personal hotspot or Low Data Mode), and while charging or with more than
// half the battery, and not in Low Power Mode. Downloads you start yourself are not held by this. The page is told
// (window.__apDlGate) whenever it changes and every 20 s.
import Foundation
import Network
import UIKit

final class DlGate {
    static let shared = DlGate()
    private(set) var ok = true
    private(set) var why = ""
    var changed: (() -> Void)?
    private let monitor = NWPathMonitor()
    private var expensive = false

    // the decision itself (no phone needed to test it): why = "" when allowed
    static func decide(expensive: Bool, charging: Bool, level: Float, lowPower: Bool) -> (ok: Bool, why: String) {
        if expensive { return (false, "mobile data") }
        if lowPower { return (false, "Low Power Mode") }
        if !charging && level >= 0 && level < 0.5 { return (false, "battery under half") }
        return (true, "")
    }

    private init() {
        DispatchQueue.main.async {
            UIDevice.current.isBatteryMonitoringEnabled = true
            let nc = NotificationCenter.default
            for n in [UIDevice.batteryLevelDidChangeNotification, UIDevice.batteryStateDidChangeNotification, Notification.Name.NSProcessInfoPowerStateDidChange] {
                nc.addObserver(forName: n, object: nil, queue: .main) { [weak self] _ in self?.recompute() }
            }
            self.recompute()
        }
        monitor.pathUpdateHandler = { [weak self] p in
            self?.expensive = p.isExpensive || p.isConstrained
            DispatchQueue.main.async { self?.recompute() }
        }
        monitor.start(queue: DispatchQueue(label: "aperature.dlgate", qos: .utility))
    }

    func recompute() {
        let d = UIDevice.current
        let charging = d.batteryState == .charging || d.batteryState == .full
        let r = DlGate.decide(expensive: expensive, charging: charging, level: d.batteryLevel, lowPower: ProcessInfo.processInfo.isLowPowerModeEnabled)
        let was = (ok, why)
        ok = r.ok; why = r.why
        if was.0 != ok || was.1 != why { changed?() }
    }
}
