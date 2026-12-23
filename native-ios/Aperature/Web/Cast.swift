// Casting to a Chromecast or a TV with it built in: this app finds them on the Wi-Fi and carries the bytes; what is said to
// the TV is the page's (web/js/castlink.js, where the messages both ways are listed).
//   · finding: Bonjour (_googlecast._tcp) while the page's list of TVs is open, and only then (iOS asks once for "Local Network")
//   · the connection: TLS to the TV, one message at a time, each with its length in front
// One source body. Many apertures. No compulsory simultaneity.
import Foundation
import Network
import Security

final class Cast {
    var tell: (([String: Any]) -> Void)?          // to the page (on the main queue)

    private struct Device { let id: String, name: String, model: String, endpoint: NWEndpoint }
    private static let maxMessage = 65536
    private let queue = DispatchQueue(label: "com.txslicknick.aperature.cast")
    private var devices: [String: Device] = [:]
    private var links: [Int: NWConnection] = [:]
    private var browser: NWBrowser?

    func handle(_ m: [String: Any]) {
        let id = (m["id"] as? NSNumber)?.intValue ?? 0
        queue.async { [self] in
            switch m["op"] as? String {
            case "reset":
                stopFinding()
                let all = links.values
                links = [:]
                all.forEach(finish)
            case "find":
                if (m["on"] as? Bool) == true { find() } else { stopFinding() }
            case "open": open(id, m["dev"] as? String ?? "")
            case "send":
                if let c = links[id], let d = Data(base64Encoded: m["data"] as? String ?? "") { send(d, on: c) }
            case "close":
                if let c = links.removeValue(forKey: id) { finish(c) }
            default: break
            }
        }
    }
    private func say(_ v: [String: Any]) { DispatchQueue.main.async { [weak self] in self?.tell?(v) } }

    // ---- finding
    private func find() {
        guard browser == nil else { return }
        tellDevices()
        let b = NWBrowser(for: .bonjourWithTXTRecord(type: "_googlecast._tcp", domain: nil), using: .tcp)
        b.browseResultsChangedHandler = { [weak self] results, _ in self?.found(results) }
        // (Local Network not allowed yet, or the Wi-Fi changed: asked again while the list is open)
        b.stateUpdateHandler = { [weak self, weak b] state in
            guard case .failed = state, let self, let b, self.browser === b else { return }
            self.stopFinding()
            self.queue.asyncAfter(deadline: .now() + 1) { if self.browser == nil { self.find() } }
        }
        browser = b
        b.start(queue: queue)
    }
    private func stopFinding() { browser?.cancel(); browser = nil }
    private func found(_ results: Set<NWBrowser.Result>) {
        for r in results {
            guard case .bonjour(let txt) = r.metadata, let id = txt["id"], !id.isEmpty else { continue }
            let model = txt["md"] ?? ""
            let name = [txt["fn"] ?? "", model, "TV"].first { !$0.isEmpty }!
            devices[id] = Device(id: id, name: name, model: model, endpoint: r.endpoint)
        }
        tellDevices()
    }
    private func tellDevices() {
        let list = devices.values.sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
        say(["ev": "devices", "list": list.map { ["id": $0.id, "name": $0.name, "model": $0.model] }])
    }

    // ---- connections
    private func open(_ id: Int, _ dev: String) {
        guard let d = devices[dev] else { say(["ev": "closed", "id": id, "why": "unknown"]); return }
        // A Cast device makes its own certificate, so there is no name or authority to check here: who it is gets proven right
        // after, by the key Google gave it (the page: castauth.js), before anything else is said to it.
        var cert: Data?
        let tls = NWProtocolTLS.Options()
        sec_protocol_options_set_min_tls_protocol_version(tls.securityProtocolOptions, .TLSv12)
        sec_protocol_options_set_verify_block(tls.securityProtocolOptions, { _, trust, done in
            let chain = SecTrustCopyCertificateChain(sec_trust_copy_ref(trust).takeRetainedValue()) as? [SecCertificate]
            cert = chain?.first.map { SecCertificateCopyData($0) as Data }
            done(cert != nil)
        }, queue)
        let tcp = NWProtocolTCP.Options()
        tcp.noDelay = true
        tcp.connectionTimeout = 6
        let c = NWConnection(to: d.endpoint, using: NWParameters(tls: tls, tcp: tcp))
        links[id] = c
        c.stateUpdateHandler = { [weak self, weak c] state in
            guard let self, let c else { return }
            switch state {
            case .ready:
                guard self.links[id] === c, let cert else { return }
                self.say(["ev": "open", "id": id, "cert": cert.base64EncodedString()])
                self.receive(id, c)
            case .failed(let e): self.lost(id, c, "\(e)")
            default: break
            }
        }
        c.start(queue: queue)
    }
    private func receive(_ id: Int, _ c: NWConnection) {
        c.receive(minimumIncompleteLength: 4, maximumLength: 4) { [weak self, weak c] head, _, _, _ in
            guard let self, let c, self.links[id] === c else { return }
            guard let head, head.count == 4 else { self.lost(id, c, "closed"); return }
            let n = head.reduce(0) { $0 << 8 | Int($1) }
            guard n > 0, n <= Self.maxMessage else { self.lost(id, c, "size"); return }
            c.receive(minimumIncompleteLength: n, maximumLength: n) { [weak self, weak c] body, _, _, _ in
                guard let self, let c, self.links[id] === c else { return }
                guard let body, body.count == n else { self.lost(id, c, "closed"); return }
                self.say(["ev": "data", "id": id, "data": body.base64EncodedString()])
                self.receive(id, c)
            }
        }
    }
    private func send(_ d: Data, on c: NWConnection) {
        var m = withUnsafeBytes(of: UInt32(d.count).bigEndian) { Data($0) }
        m.append(d)
        c.send(content: m, completion: .contentProcessed { _ in })
    }
    // what was already said goes out first
    private func finish(_ c: NWConnection) {
        guard c.state == .ready else { c.cancel(); return }
        c.send(content: nil, contentContext: .finalMessage, isComplete: true, completion: .contentProcessed { _ in c.cancel() })
    }
    private func lost(_ id: Int, _ c: NWConnection, _ why: String) {
        guard links[id] === c else { return }
        links[id] = nil
        c.cancel()
        say(["ev": "closed", "id": id, "why": why])
    }
}
