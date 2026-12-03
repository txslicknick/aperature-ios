// v1.12: "Save in Aperature" downloads made by the app itself. The page can't save most streams (their hosts don't
// allow web pages to read them: "This stream's host doesn't allow saving inside apps"); the app has no such limit.
//   web → app:  { type: 'download', id, url, name, auto?, key? } · { type: 'download-cancel', id } · { type: 'download-delete', id }
//               { type: 'download-keep', ids: [...] }   (files not on this list and not downloading are deleted)
//               { type: 'download-ack', id }            (the page has taken that download's ending: forget it)
//   app → web:  window.__apDl({ id, got, total }) while saving, then { id, done: true, size } or { id, error } or { id, cancelled: true }
//               window.__apDlSync({ running: [ids], finished: [{ id, done, size, ext } | { id, error } | { id, cancelled }] })
//               — when the page opens: what went on while it wasn't there (v1.0.60)
// v1.0.60: the downloads are done by the system (background URLSessions), so they go on — and finish — with Aperature closed.
// What each task is (its id, extension, whether the page's own, which episode) is kept on the task itself (taskDescription), and
// how each ended is kept in a file until the page has taken it (ack), so nothing depends on the app having stayed open.
// A saved file plays as "apdl:<id>" in a play job (PlayJob turns it into the file on this iPhone).
// One source body. Many apertures. No compulsory simultaneity.
import Foundation
import UIKit
import CryptoKit

final class Downloads: NSObject, URLSessionDownloadDelegate {
    static let shared = Downloads()
    static let dir: URL = {
        let d = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].appendingPathComponent("downloads", isDirectory: true)
        try? FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
        var v = URLResourceValues(); v.isExcludedFromBackup = true
        var dd = d; try? dd.setResourceValues(v)
        return d
    }()

    static func validId(_ id: String) -> Bool { id.range(of: "^[A-Za-z0-9_-]{1,64}$", options: .regularExpression) != nil }

    // the saved file for an id (any extension)
    static func file(id: String) -> URL? {
        guard validId(id), let files = try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil) else { return nil }
        return files.first { $0.lastPathComponent.hasPrefix(id + ".") && !$0.lastPathComponent.hasSuffix(".part") }
    }

    var send: (([String: Any]) -> Void)?
    var sendSync: (([String: Any]) -> Void)?
    var bgCompletion: (() -> Void)?          // iOS woke the app for the system's downloads: said when the events are all handled

    // what a task is: kept on the task (survives the app being closed)
    private struct Meta: Codable { var id: String; var ext: String; var auto: Bool; var key: String? }
    private var manual: URLSession!
    private var automatic: URLSession!       // the page's own (download-ahead): the system picks the moment (Wi-Fi, power)
    private let lock = NSLock()
    private var byId: [String: URLSessionDownloadTask] = [:]
    private var reported: Set<Int> = []       // tasks that already said how they ended (this launch)
    private var lastSent: [Int: Date] = [:]
    private var bg: UIBackgroundTaskIdentifier = .invalid
    private var outcomes: [[String: Any]] = []   // how downloads ended, until the page has taken them (kept in a file)
    private let outcomesFile = Downloads.dir.appendingPathComponent("outcomes.json")

    override init() {
        super.init()
        func config(_ id: String, auto: Bool) -> URLSessionConfiguration {
            let c = URLSessionConfiguration.background(withIdentifier: id)
            c.sessionSendsLaunchEvents = true
            c.isDiscretionary = auto
            c.allowsCellularAccess = !auto
            c.timeoutIntervalForRequest = 60
            c.timeoutIntervalForResource = 24 * 3600
            c.httpMaximumConnectionsPerHost = 2
            return c
        }
        manual = URLSession(configuration: config("lol.aperature.downloads", auto: false), delegate: self, delegateQueue: OperationQueue())
        automatic = URLSession(configuration: config("lol.aperature.downloads.auto", auto: true), delegate: self, delegateQueue: OperationQueue())
        if let d = try? Data(contentsOf: outcomesFile), let o = (try? JSONSerialization.jsonObject(with: d)) as? [[String: Any]] { outcomes = o }
        // downloads the system went on with while the app was closed: known again
        for s in [manual!, automatic!] {
            s.getTasksWithCompletionHandler { [weak self] _, _, downloads in
                guard let self else { return }
                self.lock.lock()
                for t in downloads { if let m = Downloads.meta(t) { self.byId[m.id] = t } }
                self.lock.unlock()
            }
        }
    }

    private static func meta(_ t: URLSessionTask) -> Meta? {
        guard let d = t.taskDescription?.data(using: .utf8) else { return nil }
        return try? JSONDecoder().decode(Meta.self, from: d)
    }

    private func post(_ m: [String: Any]) { DispatchQueue.main.async { self.send?(m) } }

    // ---- how downloads ended, until the page has them
    private func writeOutcomes(_ o: [[String: Any]]) {
        if let d = try? JSONSerialization.data(withJSONObject: o) { try? d.write(to: outcomesFile, options: .atomic) }
    }
    private func remember(_ m: [String: Any]) {
        lock.lock()
        outcomes.removeAll { ($0["id"] as? String) == (m["id"] as? String) }
        outcomes.append(m)
        let o = outcomes
        lock.unlock()
        writeOutcomes(o)
    }
    func ack(id: String) {
        lock.lock()
        outcomes.removeAll { ($0["id"] as? String) == id }
        let o = outcomes
        lock.unlock()
        writeOutcomes(o)
    }
    // the page opened: what is still going and what ended meanwhile
    func tellSync() {
        lock.lock(); let running = Array(byId.keys); let done = outcomes; lock.unlock()
        DispatchQueue.main.async { self.sendSync?(["running": running, "finished": done]) }
    }

    // v1.0.59: what an automatic download had when it was held back or dropped, kept for the next try (URLSession checks the file is
    // still the same one and asks the server for the rest; if not, it starts from the start)
    private static let resumeDir: URL = {
        let d = dir.appendingPathComponent("resume", isDirectory: true)
        try? FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
        return d
    }()
    private static func resumeFile(_ key: String) -> URL {
        let h = Insecure.SHA1.hash(data: Data(key.utf8)).map { String(format: "%02x", $0) }.joined().prefix(24)
        return resumeDir.appendingPathComponent(h + ".data")
    }
    private func saveResume(_ key: String?, _ data: Data?) {
        guard let key, !key.isEmpty, let data, !data.isEmpty else { return }
        try? data.write(to: Downloads.resumeFile(key), options: .atomic)
    }
    private func dropResume(_ key: String?) { if let key, !key.isEmpty { try? FileManager.default.removeItem(at: Downloads.resumeFile(key)) } }

    func start(id: String, url: String, name: String, auto: Bool = false, key: String? = nil) {
        if auto && !DlGate.shared.ok { let m: [String: Any] = ["id": id, "cancelled": true, "paused": DlGate.shared.why]; post(m); return }
        guard Downloads.validId(id), let u = URL(string: url), let sch = u.scheme?.lowercased(), sch == "http" || sch == "https" else {
            let m: [String: Any] = ["id": id, "error": "That stream can't be saved."]; post(m); return
        }
        var ext = (name as NSString).pathExtension.lowercased()
        if ext.isEmpty || ext.count > 5 || ext.range(of: "^[a-z0-9]+$", options: .regularExpression) == nil { ext = u.pathExtension.lowercased() }
        if ext.isEmpty || ext.count > 5 || ext.range(of: "^[a-z0-9]+$", options: .regularExpression) == nil { ext = "mkv" }
        let session: URLSession = auto ? automatic : manual
        var req = URLRequest(url: u)
        if auto { req.allowsExpensiveNetworkAccess = false; req.allowsConstrainedNetworkAccess = false }
        // (an automatic one goes on from what it had, when there is something and it's less than 3 days old)
        var t = session.downloadTask(with: req)
        if auto, let key, !key.isEmpty, let f = try? Downloads.resumeFile(key).resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate,
           Date().timeIntervalSince(f) < 3 * 86400, let data = try? Data(contentsOf: Downloads.resumeFile(key)), !data.isEmpty {
            t = session.downloadTask(withResumeData: data)
        }
        let m = Meta(id: id, ext: ext, auto: auto, key: auto ? key : nil)
        t.taskDescription = (try? JSONEncoder().encode(m)).flatMap { String(data: $0, encoding: .utf8) }
        lock.lock(); byId[id] = t; lock.unlock()
        holdBackground()
        t.resume()
    }

    // the gate closed (mobile data, low battery, Low Power Mode): the automatic ones stop; the page starts them again when it opens
    func pauseAuto() {
        lock.lock(); let tasks = byId.values.filter { Downloads.meta($0)?.auto == true }; lock.unlock()
        for t in tasks { let key = Downloads.meta(t)?.key; t.cancel(byProducingResumeData: { [weak self] data in self?.saveResume(key, data) }) }
    }

    func cancel(id: String) {
        lock.lock(); let t = byId[id]; lock.unlock()
        if let t { dropResume(Downloads.meta(t)?.key) }   // (you stopped it: nothing is kept)
        t?.cancel()
    }

    func delete(id: String) {
        cancel(id: id)
        if let f = Downloads.file(id: id) { try? FileManager.default.removeItem(at: f) }
    }

    // everything the page no longer knows about (and isn't downloading, or waiting to be taken) goes
    func keep(ids: [String]) {
        let keep = Set(ids)
        lock.lock(); let running = Set(byId.keys); let pending = Set(outcomes.compactMap { $0["id"] as? String }); lock.unlock()
        guard let files = try? FileManager.default.contentsOfDirectory(at: Downloads.dir, includingPropertiesForKeys: nil) else { return }
        for f in files where !f.hasDirectoryPath && f.lastPathComponent != "outcomes.json" {
            let id = String(f.lastPathComponent.split(separator: ".").first ?? "")
            if !keep.contains(id) && !running.contains(id) && !pending.contains(id) { try? FileManager.default.removeItem(at: f) }
        }
    }

    // a few more minutes when Aperature goes to the background mid-download
    private func holdBackground() {
        DispatchQueue.main.async {
            guard self.bg == .invalid else { return }
            self.bg = UIApplication.shared.beginBackgroundTask(withName: "Aperature downloads") { [weak self] in self?.releaseBackground() }
        }
    }
    private func releaseBackground() {
        DispatchQueue.main.async {
            guard self.bg != .invalid else { return }
            UIApplication.shared.endBackgroundTask(self.bg)
            self.bg = .invalid
        }
    }

    private func finish(_ task: URLSessionTask, _ msg: [String: Any]) {
        lock.lock()
        let first = reported.insert(task.taskIdentifier).inserted
        if let e = Downloads.meta(task), byId[e.id]?.taskIdentifier == task.taskIdentifier { byId[e.id] = nil }
        let none = byId.isEmpty
        lock.unlock()
        if first {
            if msg["done"] != nil || msg["error"] != nil || msg["cancelled"] != nil { remember(msg) }
            post(msg)
        }
        if none { releaseBackground() }
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didWriteData bytesWritten: Int64, totalBytesWritten: Int64, totalBytesExpectedToWrite: Int64) {
        guard let e = Downloads.meta(downloadTask) else { return }
        lock.lock(); let last = lastSent[downloadTask.taskIdentifier]; lock.unlock()
        if totalBytesWritten == bytesWritten, totalBytesExpectedToWrite > 0, Prefetch.freeBytes() < totalBytesExpectedToWrite + (1 << 30) {
            finish(downloadTask, ["id": e.id, "error": "Not enough free space on this iPhone for that download (\(ByteCountFormatter.string(fromByteCount: totalBytesExpectedToWrite, countStyle: .file)))."])
            downloadTask.cancel()
            return
        }
        if let last, Date().timeIntervalSince(last) < 0.5 { return }
        lock.lock(); lastSent[downloadTask.taskIdentifier] = Date(); lock.unlock()
        post(["id": e.id, "got": totalBytesWritten, "total": max(totalBytesExpectedToWrite, 0)])
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didFinishDownloadingTo location: URL) {
        guard let e = Downloads.meta(downloadTask) else { return }
        let code = (downloadTask.response as? HTTPURLResponse)?.statusCode ?? 0
        guard (200..<300).contains(code) else {
            finish(downloadTask, ["id": e.id, "error": code == 401 || code == 403 ? "The stream's host refused the download (HTTP \(code))." : "Download failed (HTTP \(code))."])
            return
        }
        let dest = Downloads.dir.appendingPathComponent("\(e.id).\(e.ext)")
        try? FileManager.default.removeItem(at: dest)
        do { try FileManager.default.moveItem(at: location, to: dest) } catch {
            finish(downloadTask, ["id": e.id, "error": "Not enough free space on this iPhone for that download."]); return
        }
        let size = (try? FileManager.default.attributesOfItem(atPath: dest.path)[.size] as? NSNumber)?.int64Value ?? 0
        let expected = downloadTask.countOfBytesExpectedToReceive
        if expected > 0 && size < expected {
            try? FileManager.default.removeItem(at: dest)
            finish(downloadTask, ["id": e.id, "error": "The download was cut off. Try again."]); return
        }
        dropResume(e.key)
        finish(downloadTask, ["id": e.id, "done": true, "size": size, "ext": e.ext])
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        guard let e = Downloads.meta(task) else { return }
        if let err = error as NSError? {
            // a dropped connection leaves what came: the next try goes on from it (a cancelled one saved its own)
            if err.code != NSURLErrorCancelled, let data = err.userInfo[NSURLSessionDownloadTaskResumeData] as? Data { saveResume(e.key, data) }
            else if err.code != NSURLErrorCancelled { dropResume(e.key) }
            if err.code == NSURLErrorCancelled { finish(task, ["id": e.id, "cancelled": true]) }
            else if err.code == NSURLErrorNotConnectedToInternet { finish(task, ["id": e.id, "error": "You're offline."]) }
            else { finish(task, ["id": e.id, "error": "The download stopped before it finished. Try again."]) }
        } else {
            finish(task, ["id": e.id, "error": "The download stopped before it finished. Try again."])   // only if nothing above answered
        }
        lock.lock(); lastSent[task.taskIdentifier] = nil; lock.unlock()
    }

    // iOS woke the app for downloads that finished while it was closed: all their events are in
    func urlSessionDidFinishEvents(forBackgroundURLSession session: URLSession) {
        DispatchQueue.main.async { self.bgCompletion?(); self.bgCompletion = nil }
    }
}
