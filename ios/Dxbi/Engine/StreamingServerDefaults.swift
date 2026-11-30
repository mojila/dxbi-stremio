import Foundation

/**
 * The streaming server dx.bi for iPhone starts with.
 *
 * Stremio has two addresses for its streaming server (on a computer: Settings → Streaming):
 *  - "Streaming server URL", kept with the account, which Stremio and dx.bi use for streams;
 *  - "Streaming HTTPS endpoint", the server's own https address (Stremio keeps that one on the
 *    server, not with the account), which a browser — and so the phone's page, since iOS doesn't let
 *    it reach an http:// address — can be given instead.
 * Both start as below, and both can be changed in Profile → Playback.
 */
enum StreamingServerDefaults {
    /** Settings → Streaming → Streaming server URL (Stremio's own setting) */
    static let url = "https://stremio.mojila.my.id"

    /** Settings → Streaming → Streaming HTTPS endpoint (kept by the app, as Stremio keeps it on the server) */
    static let httpsEndpoint = "https://192-168-1-16.519b6502d940.stremio.rocks:12470"
    /** Where the app keeps the endpoint: Settings → Playback → Streaming HTTPS endpoint */
    static let endpointKey = "streamingHttpsEndpoint"

    /** An address on this phone: Stremio's own default, where no streaming server runs */
    static func isThisPhone(_ address: String) -> Bool {
        guard let host = URL(string: address)?.host else { return false }
        return host == "127.0.0.1" || host == "localhost" || host == "::1"
    }
}
