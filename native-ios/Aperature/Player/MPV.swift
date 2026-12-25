// A thin, thread-safe wrapper around libmpv (from MPVKit): options, the playlist, commands, and the properties the
// player screen follows (time, length, paused, loading, which file, tracks).
import Foundation
import UIKit
import Libmpv

final class MetalLayer: CAMetalLayer {
    // MoltenVK sometimes asks for a 1×1 drawable to finish presenting: ignore it (flicker / stuck 1×1)
    override var drawableSize: CGSize {
        get { super.drawableSize }
        set { if Int(newValue.width) > 1 && Int(newValue.height) > 1 { super.drawableSize = newValue } }
    }
    // EDR (HDR) mode can only be switched on the main thread
    override var wantsExtendedDynamicRangeContent: Bool {
        get { super.wantsExtendedDynamicRangeContent }
        set {
            if Thread.isMainThread { super.wantsExtendedDynamicRangeContent = newValue }
            else { DispatchQueue.main.sync { super.wantsExtendedDynamicRangeContent = newValue } }
        }
    }
}

struct Track {
    let id: Int
    let type: String        // "audio" / "sub"
    let title: String
    let lang: String
    let selected: Bool
    var label: String {
        let l = Locale.current.localizedString(forLanguageCode: lang) ?? lang.uppercased()
        let parts = [lang.isEmpty ? "" : l, title].filter { !$0.isEmpty }
        return parts.isEmpty ? (type == "sub" ? "Subtitles \(id)" : "Track \(id)") : parts.joined(separator: " · ")
    }
}

protocol MPVDelegate: AnyObject {
    func mpvTime(_ position: Double, _ duration: Double)
    func mpvPaused(_ paused: Bool)
    func mpvBuffering(_ buffering: Bool)
    func mpvFile(_ index: Int)
    func mpvEnded(error: Bool)
    func mpvBusy()          // (the file's server asked for a moment: it's asked again shortly)
}

final class MPV {
    private(set) var handle: OpaquePointer?
    private let queue = DispatchQueue(label: "aperature.mpv", qos: .userInitiated)
    weak var delegate: MPVDelegate?
    private var layerRef: MetalLayer

    // what the screen shows
    private(set) var position: Double = 0
    // v1.16.15: the buffer's size limit (bytes) and the free space when the player opened
    var maxBytes: Int64 = 0
    var freeAtStart: Int64 = 0
    private(set) var duration: Double = 0
    private(set) var playlistPos: Int = 0
    private(set) var everPlayed = false
    // v1.0.71 (iOS): per playlist entry (as Windows v1.0.66/67) — this entry has shown its time; and, after an entry that
    // wouldn't load, nothing more is taken from mpv (it had raced on through the rest of the list, nothing playing).
    // Both are only touched on `queue`.
    private var entryPlayed = false
    private var halted = false

    // v1.0.80 (iOS): files through the several-connections loader (FastLoad), as Windows v1.0.76: an episode that won't
    // start through it (an error before it shows, or nothing for 20 s) plays from its own address instead — and after two
    // of those this session, every file does (the loader steps aside by itself). Files that come through the PC on this
    // Wi-Fi (job.rb) are left as they are. `directTried` / `startedAt` are only touched on `queue`.
    private let job: PlayJob
    private let mapUrl: ((String) -> String)?
    private var directTried: [Bool]
    private var startedAt: Date?
    private var startWatch: DispatchSourceTimer?
    private static let loaderLock = NSLock()
    private static var fallbacks = 0
    private static var loaderOffNow = false
    private var directLive = -1    // (the entry now trying its own address)
    private var replay: Int64 = 0  // (mpv's own number of the entry being waited for — see `playAgain`; 0: none)
    #if PLAYER_TEST
    static var testOptions: [(String, String)] = []
    static func resetLoader(off: Bool = false) { loaderLock.lock(); fallbacks = 0; loaderOffNow = off; loaderLock.unlock() }
    #endif
    static var loaderOff: Bool { loaderLock.lock(); defer { loaderLock.unlock() }; return loaderOffNow }

    init(layer: MetalLayer, job: PlayJob) {
        layerRef = layer
        self.job = job
        directTried = Array(repeating: false, count: job.items.count)
        let rb = job.rb
        if MPV.loaderOff {
            mapUrl = nil
        } else {
            mapUrl = { (u: String) -> String in
                if let rb, !rb.isEmpty, u.hasPrefix(rb) { return u }
                return FastLoad.map(u)
            }
        }
        guard let h = mpv_create() else { return }
        handle = h
        set("wid", int64: &layerRef)
        // the picture: Metal through MoltenVK, the phone's hardware decoder (HEVC, HDR, AV1 on new iPhones)
        opt("vo", "gpu-next"); opt("gpu-api", "vulkan"); opt("gpu-context", "moltenvk")
        // the phone's decoder when it can (HEVC, HDR, AV1), FFmpeg's own decoders for everything else (VC-1, MPEG-2,
        // 10-bit H.264, old DivX/XviD…) — the same FFmpeg Outplayer and VLC are built on
        opt("hwdec", "videotoolbox,videotoolbox-copy,no"); opt("hwdec-codecs", "all"); opt("vd-lavc-threads", "0"); opt("video-rotate", "no")
        opt("tone-mapping", "auto"); opt("target-colorspace-hint", "yes")    // HDR / Dolby Vision on the phone's screen
        // every audio format plays (TrueHD, DTS-HD MA, FLAC, Opus…): decoded here, mixed for the speakers or AirPods
        opt("audio-channels", "auto-safe"); opt("audio-fallback-to-null", "yes")
        // odd files: look further into them before deciding what's in them
        // v1.16.35: not 50 MB / 20 s any more — that made every file read that much before it started (Outplayer starts
        // at once with FFmpeg's usual look); 5 MB / 3 s still finds every track in odd files
        opt("demuxer-lavf-probesize", "5000000"); opt("demuxer-lavf-analyzeduration", "3")
        // v1.9.6 (what Outplayer-class players do on top of the same FFmpeg): let the phone's decoder try every profile
        // (10-bit H.264, odd HEVC levels) and fall back to FFmpeg's own decoder mid-file if it gives up; mend broken
        // timestamps / damaged packets instead of stopping; read subtitles in any text encoding; a browser's
        // User-Agent for hosts that turn players away
        opt("vd-lavc-check-hw-profile", "no"); opt("vd-lavc-software-fallback", "yes"); opt("hwdec-software-fallback", "yes")
        opt("demuxer-lavf-o", "fflags=+genpts+discardcorrupt"); opt("vd-lavc-skiploopfilter", "default")
        opt("sub-codepage", "auto"); opt("sub-fix-timing", "yes"); opt("embeddedfonts", "yes"); opt("sub-ass-override", "scale")
        opt("user-agent", "Mozilla/5.0 (iPhone; CPU iPhone OS 17_0 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/17.0 Mobile/15E148 Safari/604.1")
        opt("demuxer-mkv-subtitle-preroll", "index")   // (v1.16.35: seeks don't re-read from far back)
        // big files shouldn't stop to load (a phone's memory: ~0.5 GB ahead)
        // the buffer: on the iPhone's storage (not in memory), big enough for 5 minutes of a 4K remux, reading
        // 10 minutes ahead of where you are
        let cacheDir = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0].appendingPathComponent("player", isDirectory: true)
        try? FileManager.default.createDirectory(at: cacheDir, withIntermediateDirectories: true)
        opt("cache", "yes"); opt("cache-on-disk", "yes"); opt("cache-dir", cacheDir.path)
        opt("demuxer-cache-dir", cacheDir.path)   // (v1.17.26: newer mpv names it this — without it the buffer couldn't go on the disk)
        // v1.9.6: the whole episode loads while you watch, as much as the iPhone has room for (leaving 3 GB free)
        let gib: Int64 = 1 << 30
        let free = Prefetch.freeBytes()
        let maxBytes = max(gib, min(24 * gib, free - 3 * gib))
        self.maxBytes = maxBytes; self.freeAtStart = free
        opt("demuxer-max-bytes", "\(maxBytes >> 20)MiB"); opt("demuxer-max-back-bytes", "1GiB")   // (v1.0.58: a skip back is from the buffer: ~5 minutes of a 25 Mbps file)
        opt("demuxer-readahead-secs", "86400"); opt("cache-secs", "86400"); opt("network-timeout", "60")
        // v1.9.6: fewer stops to load — bigger network reads, and after a stop it gathers 8 s before going on
        opt("stream-buffer-size", "4MiB"); opt("cache-pause-wait", "2")   // (v1.16.35: a stall waits 2 s, not 8)
        opt("stream-lavf-o", "reconnect=1,reconnect_streamed=1,reconnect_on_network_error=1,reconnect_on_http_error=5xx,reconnect_delay_max=5,multiple_requests=1")
        // subtitles and audio in your languages (Aperature's settings for this profile and show)
        if let sl = job.sl, sl == "-" { opt("sid", "no") }
        else if let sl = job.sl, !sl.isEmpty { opt("slang", sl + ((job.sa ?? "").isEmpty || (job.sa ?? "").contains("eng") ? ",en,eng" : "")) }   // (v1.14.0: English fallback only when it's one of the profile's)
        if let al = job.al, !al.isEmpty { opt("alang", al) }
        opt("subs-with-matching-audio", "yes")   // (v1.17.23: English subtitles with English audio — mpv left them off, or showed only signs)
        opt("subs-fallback", "yes"); opt("sub-font-size", "46"); opt("sub-border-size", "2.5")
        // v1.9.8: the profile's subtitle look (Aperature › Profile)
        if let ss = job.ss, let fs = ["s": "38", "m": "46", "l": "54", "xl": "64"][ss] { opt("sub-font-size", fs) }
        for (k, v) in MPV.subLook(sc: job.sc, sb: job.sb, so: job.so ?? 100) { opt(k, v) }
        opt("volume-max", "400"); if let vb = job.vb, vb > 100, vb <= 400 { opt("af", MPV.theaterFilter(vb, eq: job.be)) }   // v1.13.2: Boost's theater sound (v1.17.4: or the profile's own; v1.0.125: its gain is in the chain, mpv's volume stays 100)
        opt("keep-open", job.an == 0 ? "always" : "yes");   // (v1.12.5: autoplay off: each episode stops at its end) opt("idle", "yes"); opt("ytdl", "no"); opt("input-default-bindings", "no")
        opt("audio-client-name", "Aperature")
        #if PLAYER_TEST
        for (k, v) in MPV.testOptions { opt(k, v) }   // (../../PlayerListTest: no screen, no sound)
        #endif
        mpv_request_log_messages(h, "no")
        mpv_initialize(h)
        mpv_hook_add(h, 1, "on_load", 50)   // (see `direct`)
        mpv_observe_property(h, 1, "time-pos", MPV_FORMAT_DOUBLE)
        mpv_observe_property(h, 2, "duration", MPV_FORMAT_DOUBLE)
        mpv_observe_property(h, 3, "pause", MPV_FORMAT_FLAG)
        mpv_observe_property(h, 4, "paused-for-cache", MPV_FORMAT_FLAG)
        mpv_observe_property(h, 5, "playlist-pos", MPV_FORMAT_INT64)
        mpv_observe_property(h, 6, "eof-reached", MPV_FORMAT_FLAG)
        mpv_observe_property(h, 7, "video-params/sig-peak", MPV_FORMAT_DOUBLE)
        mpv_set_wakeup_callback(h, { ctx in
            guard let ctx else { return }
            Unmanaged<MPV>.fromOpaque(ctx).takeUnretainedValue().drain()
        }, Unmanaged.passUnretained(self).toOpaque())

        // the playlist: the file, then the next episodes; each with its own title and start
        for (i, it) in job.items.enumerated() {
            var o: [String] = []
            if let s = it.s, s > 0 { o.append("start=\(Int(s))") }
            if let t = it.t, !t.isEmpty { o.append("force-media-title=%\(t.utf8.count)%\(t)") }
            command(["loadfile", mapUrl?(it.u) ?? it.u, i == 0 ? "replace" : "append", "-1", o.joined(separator: ",")])   // (v1.0.80 (iOS): through FastLoad)
        }
        // v1.0.80 (iOS): nothing shown 20 s after an entry started through the loader: from its own address instead
        // (and with a server that asked for a moment, the wait is the loader's: it's said on the picture)
        do {
            let t = DispatchSource.makeTimerSource(queue: queue)
            t.schedule(deadline: .now() + 5, repeating: 5)
            t.setEventHandler { [weak self] in
                guard let self, self.handle != nil, !self.halted, !self.entryPlayed, let s = self.startedAt else { return }
                if FastLoad.waiting(self.getString("path") ?? "") {
                    self.startedAt = Date()
                    DispatchQueue.main.async { self.delegate?.mpvBusy() }
                    return
                }
                guard self.mapUrl != nil, Date().timeIntervalSince(s) > 20 else { return }
                self.startedAt = nil
                _ = self.direct(self.playlistPos)
            }
            t.resume()
            startWatch = t
        }
    }

    // v1.0.80 (iOS): entry i once more, straight from its own address, where it is in the playlist (on `queue`)
    // As Windows v1.0.108: by the time an entry's end reached us, mpv was already opening the next one. Putting the entry
    // back in the list then didn't play it ("insert-at-play" only plays when nothing is), so the next episode failed the
    // same way, and the next, down to the last. Now mpv asks before it opens any entry (its on_load hook) and is answered
    // in turn, after the end of the one before: an episode played again, or a stop, comes before the next is asked for.
    private func direct(_ i: Int) -> Bool {
        guard i >= 0, i < job.items.count, i < directTried.count, !directTried[i] else { return false }
        let it = job.items[i]
        let other: String
        if let mapUrl {
            // (a server that says it's busy had its waits in the loader already: asking it another way only adds to it)
            if rerouted == nil && FastLoad.wasBusy(mapUrl(it.u)) { return false }
            other = it.u
        } else {
            // (the loader stepped aside this session: the other way is through it — it waits for a busy server, mpv doesn't)
            if let rb = job.rb, !rb.isEmpty, it.u.hasPrefix(rb) { return false }
            other = FastLoad.map(it.u)
            if other == it.u { return false }   // (a file on this iPhone: there is no other way)
        }
        directTried[i] = true
        // (only a file that then plays from its own address counts against the loader, as Windows v1.0.100: a dead link
        // isn't the loader's fault — see PLAYBACK_RESTART)
        directLive = mapUrl != nil ? i : -1
        rerouted = nil   // (a lower stream that wouldn't play: this is the way back, not the switch)
        put(i, other, from: position > 1 ? position : (it.s ?? 0))
        return true
    }
    // entry i from this address, from this second, playing now
    private func put(_ i: Int, _ url: String, from: Double) {
        var o: [String] = []
        if from > 0 { o.append("start=\(Int(from))") }
        if let t = job.items[i].t, !t.isEmpty { o.append("force-media-title=%\(t.utf8.count)%\(t)") }
        command(["loadfile", url, "insert-at", String(i), o.joined(separator: ",")])
        playAgain(i)
        command(["playlist-remove", String(i + 1)])
    }
    // entry i, when mpv may be on another one by now: what that one says until i starts isn't i's
    private func playAgain(_ i: Int) {
        replay = Int64(getString("playlist/\(i)/id") ?? "") ?? 0
        command(["playlist-play-index", String(i)])
    }
    // it won't play: mpv stops, nothing more is taken from it, and the screen hears it. The list stays, for `reroute`.
    private func giveUp() {
        halted = true
        command(["stop", "keep-playlist"])
        DispatchQueue.main.async { self.delegate?.mpvEnded(error: true) }
    }

    // v1.0.58: entry i from another address (this account's PC, or back to the source), where it is — also after mpv gave
    // up on it. `direct` addresses go through the several-connections loader, as at the start.
    func reroute(_ i: Int, url: String, viaPC: Bool, at pos: Double) {
        queue.async { [weak self] in
            guard let self, self.handle != nil, i >= 0, i < self.job.items.count else { return }
            self.halted = false
            self.entryPlayed = false
            let u = viaPC ? url : (self.mapUrl?(url) ?? url)
            self.rerouted = u
            self.put(i, u, from: pos > 1 ? pos : 0)   // (it was added the way `direct` was: the next episode played instead)
        }
    }
    // when the last jump was (a load right after one is the jump, not a stop to load)
    private(set) var seekedAt = Date.distantPast
    // the address mpv was last given by `reroute` (what plays now, if `path` says so), and whether this entry has shown a frame
    private(set) var rerouted: String?
    var entryShown: Bool { entryPlayed }

    // ---- options and properties
    private func opt(_ name: String, _ value: String) { if let h = handle { mpv_set_option_string(h, name, value) } }
    private func set<T>(_ name: String, int64 ref: inout T) { if let h = handle { withUnsafeMutablePointer(to: &ref) { mpv_set_option(h, name, MPV_FORMAT_INT64, $0) } } }

    func setFlag(_ name: String, _ on: Bool) {
        guard let h = handle else { return }
        var v: Int32 = on ? 1 : 0
        mpv_set_property(h, name, MPV_FORMAT_FLAG, &v)
    }
    // v1.12.5: the profile's subtitle look as mpv options: colour, box / outline, and opacity (every colour's alpha)
    // v1.13.2: Boost's theater sound at a level (101–400): deep bass, clearer voices, a compressor that lifts quiet
    // dialogue and holds the loud parts, a limiter — more of each the further past 100 it goes. "" = the file as it is.
    // v1.0.125: the Windows player's chain, now that this app's MPVKit is our own build with FFmpeg's compressor and
    // limiter in it (txslicknick/aperature-ios, workflow "MPVKit (Boost filters)"). mpv's own volume stays at 100: its
    // gain is cubic (400% = +36 dB) and comes after the filters, so no limiter could hold it. Boost's gain is the chain's
    // first step instead (level / 100, as on the website), and its last is a limiter at -1.5 dBFS run at 192 kHz (so the
    // peaks between samples are caught too), back to 48 kHz. Measured on the Boost reel (libmpv 0.42, this exact chain):
    // true peaks -1.2 to -1.4 dBTP at every level; -18.7 / -14.8 / -13.6 / -11.0 / -9.4 / -9.0 / -8.9 / -8.6 LUFS at
    // 100 / 125 / 150 / 200 / 250 / 300 / 350 / 400 %. (The raw gain before this clipped from 101%: +12.7 dBTP at 150%.)
    static func theaterFilter(_ level: Int, eq: String? = nil) -> String {
        if level <= 100 { return "" }
        if let tuned = tunedFilter(level, eq) { return tuned }   // v1.17.4
        let t = min(1.0, Double(level - 100) / 300.0)
        let eq = "lowshelf=f=65:g=" + f1(4 + 14 * t) + ",bass=g=" + f1(4 + 12 * t) + ":f=120,equalizer=f=3000:t=q:w=1:g=" + f1(1 + 3 * t) + ",treble=g=" + f1(1 + 7 * t) + ":f=7000"
        let comp = "acompressor=threshold=" + f1(-14 - 18 * t) + "dB:ratio=" + f1(2.5 + 5.5 * t) + ":attack=8:release=180:knee=" + f1(4 + 4 * t) + ":makeup=" + f1(1 + 1.5 * t)
        // the bass and the rest each get their own compressor (split at 200 Hz), then the detail over the upper part
        let detail = "crystalizer=i=" + f1(1 + 0.75 * t) + ",aexciter=amount=" + f1(1 + 1.5 * t) + ":drive=6:freq=5000,highshelf=f=9500:g=" + f1(1.5 + 2.25 * t)
        return chain(level, eq, comp, detail)
    }

    // v1.17.4: the profile's own Boost (Settings › Sound › Tune your Boost), from the job's be: "b1,…,b7,detail,even" —
    // the seven bands (dB, ±12) as they play at 300%, then Detail and Even out (0–100). At a level every band is
    // × (level − 100) / 200 (±15 dB at most), so 200% is half and 400% one and a half times; Detail and Even out the
    // same way. Then the same split compressor, detail and limiter as Theater (v1.0.125: as on Windows).
    // nil = no tuning we can read: Theater.
    static let eqBands = [60, 150, 400, 1000, 2400, 6000, 15000]
    static func tunedFilter(_ level: Int, _ be: String?) -> String? {
        guard level > 100, let be else { return nil }
        let p = be.split(separator: ",", omittingEmptySubsequences: false).map { Double($0) }
        guard p.count == 9, p.allSatisfy({ ($0 ?? .nan).isFinite }) else { return nil }
        let v = p.map { $0 ?? 0 }
        let k = min(1.5, Double(level - 100) / 200)
        let eq = (0..<7).map { i -> String in
            let g = f1(max(-15, min(15, max(-12, min(12, v[i])) * k)))
            return i == 0 ? "lowshelf=f=60:g=" + g : i == 6 ? "highshelf=f=15000:g=" + g : "equalizer=f=\(eqBands[i]):t=q:w=1:g=" + g
        }.joined(separator: ",")
        let d = max(0, min(100, v[7])) * k / 100, e = max(0, min(100, v[8])) * k / 100   // (0–1.5 each)
        // Even out: off at 0 (ratio 1); at 50 (tuned, at 300%) a −18 dB threshold and 5:1
        let comp = "acompressor=threshold=" + f1(max(-50, -36 * e)) + "dB:ratio=" + f1(min(20, 1 + 8 * e)) + ":attack=8:release=180:knee=" + f1(min(8, 2 + 4 * e)) + ":makeup=" + f1(1 + 1.5 * min(1, e))
        // Detail: at 50 (tuned, at 300%) about Theater's at 300%
        let detail = "crystalizer=i=" + f1(3 * d) + ",aexciter=amount=" + f1(4 * d) + ":drive=6:freq=5000,highshelf=f=9500:g=" + f1(6 * d)
        return chain(level, eq, comp, detail)
    }

    private static func f1(_ x: Double) -> String { String(format: "%.1f", locale: Locale(identifier: "en_US_POSIX"), x + 0) }
    // gain → bands → (bass | rest + detail), each compressed → mixed → limiter at -1.5 dBFS, 4× oversampled → 48 kHz
    private static func chain(_ level: Int, _ eq: String, _ comp: String, _ detail: String) -> String {
        let gain = String(format: "%.4f", locale: Locale(identifier: "en_US_POSIX"), Double(level) / 100)
        return "lavfi=[volume=" + gain + "," + eq + ",acrossover=split=200[apl][aph];[apl]" + comp + "[apcl];[aph]" + comp + "," + detail
            + "[apch];[apcl][apch]amix=inputs=2:normalize=0,aresample=192000,alimiter=limit=0.84:attack=5:release=60:level=disabled,aresample=48000]"
    }

    static func subLook(sc: String?, sb: String?, so: Int) -> [(String, String)] {
        let op = so >= 25 && so <= 100 ? Double(so) / 100 : 1
        func a(_ full: Int) -> String { String(format: "%02X", Int((Double(full) * op).rounded())) }
        var rgb = "FFFFFF"
        if let sc, sc.range(of: "^#[0-9A-Fa-f]{6}$", options: .regularExpression) != nil { rgb = String(sc.dropFirst()).uppercased() }
        var o: [(String, String)] = [("sub-color", "#" + a(255) + rgb)]
        switch sb ?? "box" {
        case "solid": o += [("sub-border-style", "opaque-box"), ("sub-border-color", "#" + a(255) + "000000"), ("sub-shadow-offset", "0")]
        case "plain": o += [("sub-border-style", "outline-and-shadow"), ("sub-border-size", "0"), ("sub-shadow-offset", "1"), ("sub-shadow-color", "#" + a(0x80) + "000000")]   // v1.13.4: just the words
        case "none": o += [("sub-border-style", "outline-and-shadow"), ("sub-border-size", "3"), ("sub-shadow-offset", "1.5"), ("sub-border-color", "#" + a(255) + "000000"), ("sub-shadow-color", "#" + a(0xC0) + "000000")]
        default: o += [("sub-border-style", "background-box"), ("sub-back-color", "#" + a(0x9E) + "000000"), ("sub-border-size", "2")]
        }
        return o
    }
    func setString(_ name: String, _ value: String) { if let h = handle { mpv_set_property_string(h, name, value) } }
    func getString(_ name: String) -> String? {
        guard let h = handle, let c = mpv_get_property_string(h, name) else { return nil }
        defer { mpv_free(c) }
        return String(cString: c)
    }
    func getInt(_ name: String) -> Int { Int(getString(name) ?? "") ?? 0 }

    func command(_ args: [String]) {
        guard let h = handle else { return }
        var cargs: [UnsafePointer<CChar>?] = args.map { UnsafePointer(strdup($0)) }
        cargs.append(nil)
        defer { for p in cargs where p != nil { free(UnsafeMutablePointer(mutating: p!)) } }
        mpv_command(h, &cargs)
    }

    // ---- what the screen does
    func togglePause() { setFlag("pause", !(getString("pause") == "yes")) }
    // v1.0.58: a skip lands on the nearest keyframe (at once, from what is already loaded); exact seeks stay for where you
    // were (coming back to the app, a stuck file) — see `kick`
    func seek(by s: Double) { command(["seek", String(s), "relative+keyframes"]) }
    func seek(to s: Double) { command(["seek", String(s), "absolute+keyframes"]) }
    func next() { command(["playlist-next", "force"]) }
    // v1.9.6: a downloaded episode takes its place in the playlist (append, move into place, drop the address it replaces)
    func replaceEntry(_ index: Int, path: String, title: String?) {
        let count = getInt("playlist-count")
        guard index > playlistPos, index < count else { return }
        var o = ""
        if let t = title, !t.isEmpty { o = "force-media-title=%\(t.utf8.count)%\(t)" }
        command(["loadfile", path, "append", "-1", o])
        command(["playlist-move", String(count), String(index)])
        command(["playlist-remove", String(index + 1)])
    }

    var hasNext: Bool { playlistPos + 1 < getInt("playlist-count") }

    func tracks() -> [Track] {
        let n = getInt("track-list/count")
        return (0..<max(0, n)).compactMap { i in
            let type = getString("track-list/\(i)/type") ?? ""
            guard type == "audio" || type == "sub" else { return nil }
            return Track(id: getInt("track-list/\(i)/id"), type: type, title: getString("track-list/\(i)/title") ?? "",
                         lang: getString("track-list/\(i)/lang") ?? "", selected: getString("track-list/\(i)/selected") == "yes")
        }
    }
    func select(_ t: Track?, type: String) { setString(type == "sub" ? "sid" : "aid", t.map { String($0.id) } ?? "no") }

    // ---- events (mpv's thread → ours → the screen's)
    private func drain() {
        queue.async { [weak self] in
            guard let self, let h = self.handle else { return }
            while true {
                guard let ev = mpv_wait_event(h, 0) else { break }
                let e = ev.pointee
                if e.event_id == MPV_EVENT_NONE { break }
                switch e.event_id {
                case MPV_EVENT_PROPERTY_CHANGE:
                    guard let raw = e.data else { continue }
                    let prop = raw.assumingMemoryBound(to: mpv_event_property.self).pointee
                    let name = String(cString: prop.name)
                    let data = prop.data
                    switch (name, prop.format) {
                    case ("time-pos", MPV_FORMAT_DOUBLE):
                        if !self.halted && self.replay == 0 {
                            if let d = data { self.position = d.assumingMemoryBound(to: Double.self).pointee; self.everPlayed = true; self.entryPlayed = true }
                            let p = self.position, du = self.duration
                            DispatchQueue.main.async { self.delegate?.mpvTime(p, du) }
                        }
                    case ("duration", MPV_FORMAT_DOUBLE):
                        if let d = data { self.duration = d.assumingMemoryBound(to: Double.self).pointee }
                    case ("pause", MPV_FORMAT_FLAG):
                        let v = data.map { $0.assumingMemoryBound(to: Int32.self).pointee != 0 } ?? false
                        DispatchQueue.main.async { self.delegate?.mpvPaused(v) }
                    case ("paused-for-cache", MPV_FORMAT_FLAG):
                        let v = data.map { $0.assumingMemoryBound(to: Int32.self).pointee != 0 } ?? false
                        DispatchQueue.main.async { self.delegate?.mpvBuffering(v) }
                    case ("playlist-pos", MPV_FORMAT_INT64):
                        // v1.0.71 (iOS): a new entry starts from nothing — the last one's time and length stayed until the
                        // new file's first time-pos (closing then saved the new episode at the old one's position; the
                        // stuck-loading check "kicked" the new file to the old one's time)
                        if let d = data, !self.halted, self.replay == 0 {
                            let i = Int(d.assumingMemoryBound(to: Int64.self).pointee)
                            if i >= 0 {
                                if i != self.playlistPos { self.position = 0; self.duration = 0 }
                                self.playlistPos = i
                                DispatchQueue.main.async { self.delegate?.mpvFile(i) }
                            }
                        }
                    case ("eof-reached", MPV_FORMAT_FLAG):
                        let v = data.map { $0.assumingMemoryBound(to: Int32.self).pointee != 0 } ?? false
                        // the last file played to its end (keep-open holds it): done
                        // v1.0.124 (Nick: Remake Our Life! E5 "just stopped" at 20:25 of 23:40 — its source stopped sending): the last
                        // file "at its end" long before its real end is a failure, not the end — the page plays another file of this
                        // episode from that second (the END_FILE rule above never sees it: keep-open holds the last file instead)
                        if v && !self.hasNext && !self.halted {
                            let p = self.position, d = self.duration
                            if d > 120 && p >= 0 && p < d - 90 && p < d * 0.9 {
                                self.giveUp()
                            } else {
                                DispatchQueue.main.async { self.delegate?.mpvEnded(error: false) }
                            }
                        }
                    case ("video-params/sig-peak", MPV_FORMAT_DOUBLE):
                        // HDR on a screen that shows it: let the picture through as HDR
                        if let d = data, d.assumingMemoryBound(to: Double.self).pointee > 1.0 {
                            DispatchQueue.main.async { if (UIScreen.main.potentialEDRHeadroom) > 1.0 { self.layerRef.wantsExtendedDynamicRangeContent = true } }
                        }
                    default: break
                    }
                case MPV_EVENT_SEEK:
                    self.seekedAt = Date()
                case MPV_EVENT_START_FILE:
                    // v1.0.71 (iOS): each entry starts unplayed the moment mpv starts it (the playlist-pos change can land
                    // after this entry has already ended)
                    if self.halted { break }
                    if self.replay != 0 {
                        let id = e.data.map { $0.assumingMemoryBound(to: mpv_event_start_file.self).pointee.playlist_entry_id } ?? 0
                        // (or the one mpv is on now: Next was pressed meanwhile)
                        if id != self.replay && self.getString("playlist/\(self.getString("playlist-pos") ?? "-1")/id") != String(id) { break }
                        self.replay = 0
                    }
                    self.entryPlayed = false
                    self.startedAt = Date()   // v1.0.80 (iOS)
                    if let s = self.getString("playlist-pos"), let i = Int(s), i >= 0, i != self.playlistPos {
                        self.playlistPos = i; self.position = 0; self.duration = 0
                    }
                case MPV_EVENT_HOOK:
                    if let raw = e.data { mpv_hook_continue(h, raw.assumingMemoryBound(to: mpv_event_hook.self).pointee.id) }
                case MPV_EVENT_PLAYBACK_RESTART:
                    if self.directLive >= 0 && self.directLive == self.playlistPos && !self.halted {
                        self.directLive = -1
                        MPV.loaderLock.lock()
                        MPV.fallbacks += 1
                        if MPV.fallbacks >= 2 { MPV.loaderOffNow = true }
                        MPV.loaderLock.unlock()
                    }
                case MPV_EVENT_END_FILE:
                    if let raw = e.data, !self.halted, self.replay == 0 {
                        let end = raw.assumingMemoryBound(to: mpv_event_end_file.self).pointee
                        // v1.0.71 (iOS): an entry that won't load stops here with its error. Before, only when nothing had
                        // ever played and it was the last: a later episode that failed was skipped silently (mpv went on
                        // to the next, and the next), and a failed last one left a black screen with nothing reported.
                        // v1.0.80 (iOS): …but first once more, straight from its own address (it may be the loader that
                        // couldn't start it)
                        if end.reason == MPV_END_FILE_REASON_ERROR && !self.entryPlayed && self.direct(self.playlistPos) {
                            // (playing again from its own address)
                        } else if end.reason == MPV_END_FILE_REASON_ERROR && !self.entryPlayed {
                            self.giveUp()
                        } else if end.reason == MPV_END_FILE_REASON_ERROR
                                    || (end.reason == MPV_END_FILE_REASON_EOF && !self.entryPlayed)
                                    || (end.reason == MPV_END_FILE_REASON_EOF && self.duration > 120 && self.position >= 0 && self.position < self.duration - 90 && self.position < self.duration * 0.9) {
                            // v1.0.104 (the owner: resuming from another device "keeps not trying another file and instead skips
                            // ahead"): a file that broke after it started, ended before it ever showed (a resume point past its
                            // end) or stopped long before its end never lets mpv go on to the next episode — it stops with its
                            // error and the page plays another file of THIS episode from the same second
                            self.giveUp()
                        }
                    }
                case MPV_EVENT_SHUTDOWN:
                    return
                default:
                    break
                }
            }
        }
    }

    // v1.16.34: back from another app (Messages, say) after a while: iOS has closed the connection the file came
    // over, so it never started again — it's opened again right where you were (still paused)
    private var bgPos: Double = -1
    private var bgAt: Date?
    func pauseForBackground(_ bg: Bool) {
        if bg {
            bgPos = position; bgAt = Date()
            setFlag("pause", true); setString("vid", "no")
        } else {
            // v1.0.80 (iOS): the loader keeps serving while the app plays in the background (nothing closes it there); if
            // iOS took its socket away while the app was suspended, it's open again (same port) before mpv reads on
            if mapUrl != nil { FastLoad.wake() }
            setString("vid", "auto")
            let away = bgAt.map { Date().timeIntervalSince($0) } ?? 0
            bgAt = nil
            // v1.0.71 (iOS): where it is now, not where it was when the app went away — played on from the lock screen /
            // AirPods in the background, coming back jumped back to the spot it was left at
            if away > 10 && bgPos > 0 && position > 0 { command(["seek", String(format: "%.3f", position), "absolute+exact"]) }
        }
    }
    // v1.16.34: playing but stuck loading: the same spot asked for again (a fresh connection)
    func kick() { if position > 0 { command(["seek", String(format: "%.3f", position), "absolute+exact"]) } }

    // stop and free it (on its own thread, after the last events)
    func destroy() {
        guard let h = handle else { return }
        handle = nil
        startWatch?.cancel(); startWatch = nil   // v1.0.80 (iOS)
        // v1.0.71 (iOS): mpv holds this object unretained (its wakeup callback) and the layer as a raw pointer (wid). The
        // player let go of this object straight after destroy(), so a time-pos wakeup before mpv_terminate_destroy ran
        // reached freed memory (a crash on close / Next), and the picture could still draw into a freed layer. Now: no
        // more wakeups, and this object (with its layer) lives until mpv has let go, then is released on the main thread.
        mpv_set_wakeup_callback(h, nil, nil)
        queue.async { [self] in
            mpv_terminate_destroy(h)
            DispatchQueue.main.async { withExtendedLifetime(self) {} }
        }
    }
}
