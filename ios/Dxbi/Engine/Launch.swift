import Foundation

/**
 * A stream being started: what the screens show while the page hands it over and (for a torrent)
 * the on-device engine fetches its details. Covers the gap before the player's screen appears,
 * which a torrent can make long: no streaming server, so the phone fetches the file itself.
 */
struct Launch: Equatable {
    var title: String
    var subtitle: String
    var art: URL?
    /// The stream is a torrent: the engine's peers and speed are worth showing
    var torrent: Bool
    /// What's happening now ("Getting the stream ready…", "12% · 4 peers · 1.2 MB/s")
    var status: String
}
