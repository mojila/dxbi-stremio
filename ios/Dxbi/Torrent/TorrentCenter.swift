import Foundation

/**
 * On-device torrents: adds the magnet, serves the chosen file over
 * http://127.0.0.1:<port>/t/<infoHash> (mirrors Android's
 * `TorrentEngine.open` → `http://127.0.0.1:$port/t/<hash>`), and reports
 * progress for the player overlay. One torrent streams at a time; a second
 * play switches over (matching one player on screen).
 *
 * Errors are plain messages for the page's toast ("Couldn't start the
 * torrent…"), mirroring dxbi-tv.js.
 */
@MainActor
final class TorrentCenter: LocalHTTPServer.Source {

    static let shared = TorrentCenter()

    /// What the player overlay shows while pieces arrive.
    struct Progress {
        var fraction: Double = 0
        var downloadRate: Double = 0
        var peers: Int = 0
        var seeds: Int = 0
        var state: String = "metadata"
    }

    private(set) var progress = Progress()
    var onProgress: ((Progress) -> Void)?

    /**
     * The torrent being fetched (the page asked for its address, it isn't playing yet): what the
     * tone above the screens shows in the meantime. False from when the engine leaves the session
     * (the stream failed) until the next play.
     */
    private(set) var starting = false
    var onStarting: (() -> Void)?

    /// The engine outlives MainActor hops: libtorrent handles are thread-safe.
    private final class EngineBox: @unchecked Sendable { var engine: TorrentEngine? }
    private let box = EngineBox()
    private var engine: TorrentEngine? {
        get { box.engine }
        set { box.engine = newValue }
    }

    private let server = LocalHTTPServer()
    private(set) var activeInfoHash: String?
    private var poller: Task<Void, Never>?
    private let extraTrackers = [
        "udp://tracker.opentrackr.org:1337/announce",
        "udp://open.stealth.si:80/announce",
        "udp://exodus.desync.com:6969/announce",
    ]

    // MARK: - Play

    /**
     * Starts (or reuses) the torrent and returns its local stream URL.
     * Throws Failure with a user-facing message (shown as a toast).
     */
    func localURL(infoHash: String, fileIdx: Int, trackers: [String], name: String) async throws -> String {
        starting = true
        onStarting?()
        do { return try await fetch(infoHash: infoHash, fileIdx: fileIdx, trackers: trackers, name: name) }
        catch {
            starting = false
            onStarting?()
            throw error
        }
    }

    private func fetch(infoHash: String, fileIdx: Int, trackers: [String], name: String) async throws -> String {
        let hash = infoHash.lowercased()
        let engine = try requireEngine()
        if activeInfoHash != hash {
            release()
            let magnet = Self.magnet(hash: hash, trackers: trackers + extraTrackers, name: name)
            do {
                try engine.addMagnet(magnet, fileIndex: fileIdx)
            } catch {
                throw Failure(message: (error as NSError).localizedDescription)
            }
            activeInfoHash = hash
            startPolling(hash: hash)
        }
        if server.port == nil {
            try server.start(source: self)
        }
        guard let port = server.port else {
            throw Failure(message: "Couldn't start the torrent. Try another stream.")
        }
        // Wait for metadata (file list) so the size is known, like Android's fetchMagnet
        for _ in 0..<240 {
            let status = engine.status(forInfoHash: hash)
            if status.fileSize > 0 { break }
            if status.state == "error" {
                let message = status.errorMessage
                release()
                throw Failure(message: message ?? "Couldn't fetch this torrent's details. Try another stream.")
            }
            try? await Task.sleep(for: .milliseconds(250))
        }
        guard engine.status(forInfoHash: hash).fileSize > 0 else {
            release()
            throw Failure(message: "Couldn't fetch this torrent's details. Try another stream.")
        }
        return "http://127.0.0.1:\(port)/t/\(hash)"
    }

    /** The player closed: stop serving. The torrent leaves the session (resume
        data + files kept, so replaying resumes instantly). */
    func release() {
        poller?.cancel()
        poller = nil
        progress = Progress()
        starting = false
        if let hash = activeInfoHash {
            activeInfoHash = nil
            let box = box
            Task.detached { box.engine?.removeTorrent(hash, deleteFiles: false) }
        }
    }

    /** Full reset (e.g. "clear cache" in Settings): stops everything, deletes files. */
    func reset() {
        if let hash = activeInfoHash { box.engine?.removeTorrent(hash, deleteFiles: true) }
        release()
    }

    // MARK: - LocalHTTPServer.Source

    nonisolated func streamSize(infoHash: String) -> Int64? {
        let size = box.engine?.status(forInfoHash: infoHash).fileSize ?? 0
        return size > 0 ? size : nil
    }

    nonisolated func mimeType(infoHash: String) -> String {
        let path = box.engine?.filePath(forInfoHash: infoHash) ?? ""
        switch (path as NSString).pathExtension.lowercased() {
        case "mkv": return "video/x-matroska"
        case "avi": return "video/x-msvideo"
        case "mov": return "video/quicktime"
        default: return "video/mp4"
        }
    }

    /// Reads file bytes, waiting for pieces (up to ~2 min per 256 KB chunk).
    nonisolated func read(infoHash: String, offset: Int64, length: Int) async -> Data? {
        guard let engine = box.engine else { return nil }
        guard let path = engine.filePath(forInfoHash: infoHash) else { return nil }
        let pieceLength = engine.pieceLength(forInfoHash: infoHash)
        guard pieceLength > 0 else { return nil }
        // Ask for the pieces covering this range, then wait for them
        var inPiece = 0
        let first = engine.piece(forFileOffset: offset, inPiece: &inPiece, infoHash: infoHash)
        let last = engine.piece(forFileOffset: offset + Int64(length) - 1, inPiece: &inPiece, infoHash: infoHash)
        guard first >= 0, last >= first else { return nil }
        for p in first...last {
            engine.requestPiece(p, infoHash: infoHash, deadlineMs: 15000)
        }
        let deadline = Date().addingTimeInterval(120)
        for p in first...last {
            while !engine.havePiece(p, infoHash: infoHash) {
                if Date() > deadline { return nil }
                try? await Task.sleep(for: .milliseconds(100))
            }
        }
        guard let handle = try? FileHandle(forReadingFrom: URL(fileURLWithPath: path)) else { return nil }
        defer { try? handle.close() }
        try? handle.seek(toOffset: UInt64(offset))
        return try? handle.read(upToCount: length)
    }

    // MARK: - Private

    private func requireEngine() throws -> TorrentEngine {
        if let engine { return engine }
        let dir = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first!
            .appendingPathComponent("torrents", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let engine = TorrentEngine(storageDir: dir.path)
        self.engine = engine
        return engine
    }

    private static func magnet(hash: String, trackers: [String], name: String) -> String {
        var parts = ["magnet:?xt=urn:btih:\(hash)"]
        if !name.isEmpty, let encoded = name.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) {
            parts.append("dn=\(encoded)")
        }
        for tr in Set(trackers).prefix(12) {
            if let encoded = tr.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) {
                parts.append("tr=\(encoded)")
            }
        }
        return parts.joined(separator: "&")
    }

    private func startPolling(hash: String) {
        poller?.cancel()
        poller = Task { [weak self] in
            while !Task.isCancelled {
                guard let self else { return }
                let s = self.box.engine?.status(forInfoHash: hash)
                self.progress = Progress(
                    fraction: s?.progress ?? 0,
                    downloadRate: s?.downloadRate ?? 0,
                    peers: s?.peers ?? 0,
                    seeds: s?.seeds ?? 0,
                    state: s?.state ?? "metadata"
                )
                self.onProgress?(self.progress)
                try? await Task.sleep(for: .seconds(1))
            }
        }
    }

    struct Failure: LocalizedError {
        let message: String
        var errorDescription: String? { message }
    }
}
