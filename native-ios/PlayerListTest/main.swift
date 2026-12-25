// A file server that says "too many requests", or won't send a file: which episodes the iPhone's player asks for, and
// what it ends with — the app's own MPV.swift and FastLoad.swift with a real libmpv, on a Mac (the Windows app's
// PlayerListTest, check for check). No screen, no sound.
//
//   run.sh        (needs ffmpeg and mpv from Homebrew; prints ok / FAIL lines, "N passed, 0 failed"; exit 1 on a failure)
// One source body. Many apertures. No compulsory simultaneity.
import Foundation
import UIKit

setvbuf(stdout, nil, _IOLBF, 0)
// what the player reads of the app's other files
struct PlayJob {
    struct Item { let u: String; let s: Double?; let t: String?; let c: String? }
    let items: [Item]
    var sl: String?, al: String?, sc: String?, sb: String?, ss: String?, so: Int?, an: Int?, vb: Int?, be: String?, sa: String?, rb: String?
}
enum Prefetch { static func freeBytes() -> Int64 { 20 << 30 } }

var passed = 0, failed = 0
func check(_ what: String, _ ok: Bool, _ saw: String = "") { if ok { passed += 1; print("ok   " + what) } else { failed += 1; print("FAIL " + what + "  [" + saw + "]") } }

let port = Int(CommandLine.arguments[1])!
let groups = Array(CommandLine.arguments.dropFirst(2))
let base = "http://127.0.0.1:\(port)"
func asks(_ run: String) -> [(ep: Int, at: Double)] {
    let d = (try? Data(contentsOf: URL(string: "\(base)/_asks/\(run)")!)) ?? Data()
    return ((try? JSONSerialization.jsonObject(with: d)) as? [[Double]] ?? []).map { (Int($0[0]), $0[1]) }
}

final class Seen: MPVDelegate {
    let lock = NSLock()
    private var e: [Bool] = [], at = -1, b = 0
    weak var mpv: MPV?
    func mpvTime(_ position: Double, _ duration: Double) {}
    func mpvPaused(_ paused: Bool) {}
    func mpvBuffering(_ buffering: Bool) {}
    func mpvFile(_ index: Int) {}
    func mpvEnded(error: Bool) { lock.lock(); if e.isEmpty { at = (mpv?.playlistPos ?? -2) + 1 }; e.append(error); lock.unlock() }
    func mpvBusy() { lock.lock(); b += 1; lock.unlock() }
    var ends: [Bool] { lock.lock(); defer { lock.unlock() }; return e }
    var endedAt: Int { lock.lock(); defer { lock.unlock() }; return at }
    var busy: Int { lock.lock(); defer { lock.unlock() }; return b }
}

struct Result {
    var run = ""
    var ends: [Bool] = [], endedAt = -1, played = -1, pos = 0.0, top = 0.0, secs = 0.0, busy = 0, asked: [(ep: Int, at: Double)] = []
    var only1: Bool { !asked.isEmpty && asked.allSatisfy { $0.ep == 1 } }
    var stoppedAt1: Bool { ends == [true] && endedAt == 1 && only1 }
    var saw: String { "asked \(asked.prefix(40).map { String($0.ep) }.joined(separator: ",")) · ends \(ends) at \(endedAt) · played \(played) at \(String(format: "%.1f", pos)) (top \(String(format: "%.1f", top))) · \(String(format: "%.1f", secs)) s · busy said \(busy)" }
    // (the wait before its n-th next ask, on the server's clock)
    func gap(_ n: Int, _ s: Double) -> Bool { asked.count > n && asked[n].at - asked[n - 1].at > s - 0.2 && asked[n].at - asked[n - 1].at < s + 1.5 }
}

// one play of a list, until it plays (`untilPlays`), ends, `until` says so, or `limit` seconds
func play(_ rule: String, _ episodes: Int, start: Double = 0, loader: Bool = true, untilPlays: Bool = true, limit: Double = 40, speed: String? = nil, until: ((MPV) -> Bool)? = nil, then: ((MPV) -> Void)? = nil) -> Result {
    let run = UUID().uuidString
    MPV.resetLoader(off: !loader)
    let job = PlayJob(items: (1...episodes).map { PlayJob.Item(u: "\(base)/\(rule)/\(run)/\($0).mkv", s: $0 == 1 && start > 0 ? start : nil, t: "Episode \($0)", c: "S1E\($0)") })
    let seen = Seen(), t0 = Date()
    let m = MPV(layer: MetalLayer(), job: job)
    seen.mpv = m; m.delegate = seen
    if let speed { m.setString("speed", speed) }
    var r = Result()
    r.run = run
    while Date().timeIntervalSince(t0) < limit && seen.ends.isEmpty {
        if m.playlistPos == 0 { r.top = max(r.top, m.position) }
        if untilPlays && m.entryShown && m.position > start + 0.2 { r.played = m.playlistPos + 1; r.pos = m.position; break }
        if let until, until(m) { break }
        usleep(20_000)
    }
    r.secs = Date().timeIntervalSince(t0)
    then?(m)
    usleep(700_000)      // (what it still asks for after that)
    r.ends = seen.ends; r.endedAt = seen.endedAt; r.busy = seen.busy
    m.destroy()
    r.asked = asks(run)
    return r
}
func wait(_ secs: Double, _ ok: () -> Bool) { let t = Date(); while Date().timeIntervalSince(t) < secs && !ok() { usleep(20_000) } }

func tests() {
    func group(_ g: String) -> Bool { groups.isEmpty || groups.contains(g) }
    if group("list") {
        let ok = play("ok", 3, start: 20)
        check("a healthy list: episode 1 plays, from its resume point", ok.played == 1 && ok.pos >= 20 && ok.only1, ok.saw)
        for code in [404, 403, 500] {
            let r = play("all\(code)", 18, untilPlays: false)
            check("every file refused (\(code)): it stops at episode 1, asks for no other and says so once", r.stoppedAt1, r.saw)
        }
        check("dead links don't count against the loader", !MPV.loaderOff)
        let own = play("once", 4, start: 20)
        check("refused through the loader, fine from its own address: episode 1 plays, from its resume point", own.played == 1 && own.pos >= 20 && own.only1, own.saw)
        let next = play("next", 4, untilPlays: false, speed: "50")
        check("episode 1 plays to its end, episode 2 won't load: it stops at 2, never asks for 3", next.ends == [true] && next.endedAt == 2 && next.asked.map { $0.ep }.max() == 2, next.saw)
        let one = play("all404", 1, untilPlays: false)
        check("a film (one file) refused: an error, once", one.stoppedAt1, one.saw)
        let plain = play("all404", 5, loader: false, untilPlays: false)
        check("the same without the loader", plain.stoppedAt1, plain.saw)
        let plainBusy = play("busy", 5, start: 20, loader: false)
        check("busy, without the loader: the same episode plays after its waits, from its resume point", plainBusy.played == 1 && plainBusy.pos >= 20 && plainBusy.only1, plainBusy.saw)
        _ = play("ok", 3, then: { m in m.next(); wait(8) { m.playlistPos == 1 && m.entryShown }; check("Next still goes to episode 2", m.playlistPos == 1 && m.entryShown, "at \(m.playlistPos)") })
        _ = play("ok", 3, start: 20, then: { m in
            m.reroute(0, url: "\(base)/ok/low/1.mkv", viaPC: false, at: 50)
            wait(8) { m.playlistPos == 0 && m.entryShown && m.position >= 49 && m.position < 60 }
            check("a lower stream: episode 1 goes on from it, at the same second", m.playlistPos == 0 && m.position >= 49 && m.rerouted != nil && m.getString("path") == m.rerouted && m.getInt("playlist-count") == 3, "at \(m.playlistPos) \(m.position) \(m.getString("path") ?? "")")
        })
        _ = play("ok", 3, start: 20, then: { m in
            m.reroute(0, url: "\(base)/all404/gone/1.mkv", viaPC: false, at: m.position)
            usleep(300_000); wait(8) { m.rerouted == nil && m.entryShown }
            check("a lower stream that won't play: back to episode 1's own file, and not called a switch", m.playlistPos == 0 && m.entryShown && m.rerouted == nil && m.position >= 19, "at \(m.playlistPos) \(m.position) \(m.rerouted ?? "-")")
        })
        _ = play("all404", 3, untilPlays: false, then: { m in
            m.reroute(0, url: "\(base)/ok/pc/1.mkv", viaPC: true, at: 0)
            wait(8) { m.entryShown }
            check("after its error, through the PC: episode 1 plays, and the rest of the list is still there", m.playlistPos == 0 && m.entryShown && m.getInt("playlist-count") == 3, "at \(m.playlistPos) of \(m.getInt("playlist-count"))")
        })
        let w = { (n: Int, s: Double, a: Double?) in FastLoad.busyWait(asked: n, waited: s, after: a) }
        check("the waits: 2, 4, 8, 16 s, then enough", w(0, 0, nil) == 2 && w(1, 2, nil) == 4 && w(2, 6, nil) == 8 && w(3, 14, nil) == 16 && w(4, 30, nil) == nil)
        check("the server's own time is kept; too long is enough", w(0, 0, 7) == 7 && w(0, 0, 0) == 1 && w(0, 0, 3600) == nil)
    }
    if group("wait") {
        let r = play("busy", 18, start: 20)
        check("busy twice: the same episode plays after 2 + 4 s, from its resume point; no other is asked for", r.played == 1 && r.pos >= 20 && r.gap(1, 2) && r.gap(2, 4) && r.only1, r.saw)
        let a = play("after", 5)
        check("busy with a Retry-After of 3 s: that long", a.played == 1 && a.gap(1, 3) && a.only1, a.saw)
        let h = play("hour", 5, untilPlays: false)
        check("busy for an hour: said at once, asked once", h.stoppedAt1 && h.asked.count == 1 && h.secs < 5, h.saw)
        let c = play("all429", 5, untilPlays: false, limit: 1)
        let n0 = c.asked.count
        usleep(5_000_000)
        check("the player closed while it waits: nothing more is asked for", n0 == 1 && asks(c.run).count == 1, c.saw)
    }
    if group("give-up") {
        let r = play("all429", 18, untilPlays: false, limit: 55)
        check("busy throughout: 5 asks of episode 1 over 30 s, then its error; no other is asked for", r.stoppedAt1 && r.asked.count == 5 && r.secs > 29 && r.secs < 45, r.saw)
        check("…and the screen is told it's waiting", r.busy >= 3, r.saw)
    }
    if group("mid") {
        let r = play("mid", 6, untilPlays: false, limit: 60, speed: "20", until: { $0.playlistPos == 1 })
        check("busy for 5 s while it plays: episode 1 plays to its end without breaking off, then episode 2", r.ends.isEmpty && r.top > 140, r.saw)
    }
    if group("mid-gone") {
        let r = play("midgone", 6, untilPlays: false, limit: 90, speed: "20")
        check("busy for good while it plays: an error at episode 1, no other is asked for", r.stoppedAt1, r.saw)
    }
    if group("hang") {
        let r = play("hang", 6, start: 20, limit: 50)
        check("a server that says nothing: the same episode, asked again, plays", r.played == 1 && r.pos >= 20 && r.only1, r.saw)
    }
    print("\(passed) passed, \(failed) failed")
    exit(failed == 0 ? 0 : 1)
}

MPV.testOptions = [("vo", "null"), ("ao", "null"), ("gpu-api", "auto"), ("gpu-context", "auto"), ("force-window", "no")]
DispatchQueue.global().asyncAfter(deadline: .now() + 300) { print("FAIL the test took over 5 minutes"); exit(2) }
Thread.detachNewThread { tests() }
dispatchMain()
