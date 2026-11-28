# Local torrents on iOS (branch `ios-local-torrents`)

Goal: the iPad/iPhone app downloads and plays torrents itself — no computer
streaming server needed. Same UX as dx.bi TV on Android (torrents play on the
device; the player shows peers/speed while it gets going).

## Why it's a project, not a toggle

- iOS has no torrent engine today: desktop uses Stremio's `server.js` (Node),
  Android TV bundles a native torrent library. The iOS app only knows
  `http(s)` URLs and a *network* streaming-server address
  (`Page.swift`: "no torrentUrl: an iPhone can't download torrents itself").
- iOS suspends background apps, so downloads only progress while the app is
  alive (foreground or background audio during playback — already claimed via
  `.playback` in `Playback.swift`). Full offline downloading needs
  `BGProcessingTask` scheduling (Phase 5).

## Architecture

```
 Engine (WKWebView page, unchanged JS)
   │ play payload (torrent: infoHash/magnet/fileIdx + file list)
   ▼
 TorrentCenter (new, Swift actor)
   ├─ TorrentEngine (ObjC++ wrapper over libtorrent 2.x static XCFramework)
   │    session + add_magnet_uri / add_torrent + sequential download,
   │    progress/peers/eta callbacks, resume data, storage quota
   ├─ LocalHTTPServer (new, Network.framework or GCDWebServer-style,
   │    127.0.0.1, ephemeral port): serves downloaded pieces with HTTP Range
   │    support exactly like stremio-server's stream endpoint
   └─ rewrites payload url → http://127.0.0.1:PORT/<infoHash>/<fileIdx>
        ▼
 Playback → MPV.load(local URL) — unchanged player path
```

JS changes are minimal on purpose: keep `findServers`/`serverUp` as-is; when
no network server is configured AND the stream is a torrent, native routes it
to `TorrentCenter` instead of erroring ("couldn't reach streaming server").

## Phases

- [ ] **0. Fork + branch** — `mojila/dxbi-stremio`, branch `ios-local-torrents`.
- [ ] **1. libtorrent XCFramework** — `ios/TorrentEngine/vendor/`:
      pinned libtorrent 2.0.x + Boost headers + build script
      (`build-libtorrent.sh`: CMake + ios-cmake toolchain, arm64 device +
      arm64 simulator slices, static `.xcframework`). The long pole.
- [ ] **2. ObjC++ wrapper** — `ios/Dxbi/Torrent/TorrentEngine.{h,mm}`:
      session lifecycle, add magnet/torrent file, file selection (largest media
      file default, like TV), sequential mode, alerts→progress delegate,
      resume-data save/load, per-torrent storage under
      `Library/Caches/torrents` with quota + eviction.
- [ ] **3. Local HTTP server** — `ios/Dxbi/Torrent/LocalHTTPServer.swift`:
      `GET /<infoHash>/<fileIdx>` with `Range` support, piece-availability
      aware (503/Retry while buffering, like stremio-server), HEAD support for
      mpv probing.
- [ ] **4. Wiring** — `TorrentCenter.swift`: intercept play payloads whose
      stream needs a server; download → serve → rewrite URL; progress/peers
      surface in `PlayerScreen` (buffering overlay); errors back to page
      (`stremio?.closed(error:)`), fallback to network server if configured.
- [ ] **5. Background + settings** — keep-alive during playback (already have
      audio mode); Settings UI: storage used / clear cache, seeding on/off,
      cellular on/off; `BGProcessingTask` for queued downloads (stretch).
- [ ] **6. Device test** — signed Release build → iPad: magnet → metadata →
      first-bytes time, seek (Range) test, peers/speed overlay, lock-screen +
      PiP still fine, no-server + server-configured + debrid regressions.

## Risks / notes

- libtorrent iOS build (Boost/OpenSSL) is the crux; precedents: iTorrent,
  dTorrent ship libtorrent on iOS, so it's proven possible.
- Free Apple ID provisioning: app must be reinstalled weekly (same as today).
- Upstream drift: keep torrent code in `ios/Dxbi/Torrent/` + `vendor/` script
  so rebasing on `notdxbi/dxbi-stremio` stays trivial.
- This branch keeps the network-server path intact (setting still wins when
  configured) and never touches Android/desktop/TV code.
