// Finds the pretend TV of tests/cast-tv.mjs, connects, asks what it runs, and hangs up (Aperature/Web/Cast.swift, the file the
// app is built with; on a Mac):  node cast-tv.mjs 8009 "Test TV" quiet  ·  dns-sd -R … ·  cast-test <the TV's certificate hash>
import CryptoKit
import Foundation

var failed = 0
func ok(_ name: String, _ good: Bool, _ more: String = "") { print((good ? "ok   " : "FAIL ") + name + (good ? "" : "  " + more)); if !good { failed += 1 } }

var heard: [[String: Any]] = []
let cast = Cast()
cast.tell = { heard.append($0) }
func next(_ ev: String, _ secs: Double = 8, _ fits: ([String: Any]) -> Bool = { _ in true }) -> [String: Any]? {
    let until = Date().addingTimeInterval(secs)
    while Date() < until {
        while !heard.isEmpty { let m = heard.removeFirst(); if m["ev"] as? String == ev, fits(m) { return m } }
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))
    }
    return nil
}
func list(_ m: [String: Any]) -> [[String: String]] { m["list"] as? [[String: String]] ?? [] }

cast.handle(["op": "open", "id": 1, "dev": "nobody"])
ok("a TV it hasn't found", next("closed")?["why"] as? String == "unknown")

cast.handle(["op": "find", "on": true])
let seen = next("devices", 20) { list($0).contains { $0["name"] == "Test TV" } }
let tv = seen.flatMap { list($0).first { $0["name"] == "Test TV" } }
ok("finds the TV", tv?["model"] == "Chromecast" && tv?["id"]?.count == 32, "\(String(describing: seen))")
cast.handle(["op": "find", "on": false])
guard let dev = tv?["id"] else { exit(1) }

cast.handle(["op": "open", "id": 2, "dev": dev])
let cert = (next("open")?["cert"] as? String).flatMap { Data(base64Encoded: $0) } ?? Data()
ok("connects, and has the TV's certificate", SHA256.hash(data: cert).map { String(format: "%02x", $0) }.joined() == CommandLine.arguments.last)

func say(_ id: Int, _ ns: String, _ json: String) {
    func field(_ n: UInt8, _ s: String) -> Data { Data([n << 3 | 2, UInt8(s.utf8.count)]) + Data(s.utf8) }
    let m = Data([8, 0]) + field(2, "sender-0") + field(3, "receiver-0") + field(4, ns) + Data([40, 0]) + field(6, json)
    cast.handle(["op": "send", "id": id, "data": m.base64EncodedString()])
}
for i in 1...20 { say(2, "urn:x-cast:com.google.cast.receiver", "{\"type\":\"GET_STATUS\",\"requestId\":\(i)}") }
var whole = true
for i in 1...20 {
    let d = (next("data")?["data"] as? String).flatMap { Data(base64Encoded: $0) } ?? Data()
    if !String(decoding: d, as: UTF8.self).contains("\"requestId\":\(i),") { whole = false; break }
}
ok("messages both ways, whole and in order", whole)

cast.handle(["op": "close", "id": 2])
ok("hanging up says nothing more", next("closed", 1) == nil)
cast.handle(["op": "open", "id": 3, "dev": dev])
ok("connects again", next("open") != nil)
cast.handle(["op": "reset"])
ok("a reset lets go of it all", next("closed", 1) == nil)
print(failed == 0 ? "all passed" : "\(failed) failed")
exit(failed == 0 ? 0 : 1)
