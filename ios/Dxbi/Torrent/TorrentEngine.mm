// TorrentEngine.mm — libtorrent session wrapper. See TorrentEngine.h.
//
// Runtime choices (documented in LOCAL_TORRENTS_PLAN.md):
// - No OpenSSL in the vendor build: UDP + http trackers, DHT, PEX and peer
//   encryption all work; only https trackers and SSL peers are off.
// - LSD / UPnP / NAT-PMP off (no multicast entitlement on free provisioning);
//   DHT + trackers find peers.
// - Sequential download + piece deadlines driven by the HTTP server's reads,
//   mirroring Android's PieceStream.

#import "TorrentEngine.h"

#include <libtorrent/session.hpp>
#include <libtorrent/add_torrent_params.hpp>
#include <libtorrent/magnet_uri.hpp>
#include <libtorrent/torrent_info.hpp>
#include <libtorrent/torrent_handle.hpp>
#include <libtorrent/torrent_status.hpp>
#include <libtorrent/alert_types.hpp>
#include <libtorrent/read_resume_data.hpp>
#include <libtorrent/write_resume_data.hpp>
#include <libtorrent/bencode.hpp>
#include <libtorrent/bdecode.hpp>
#include <libtorrent/error_code.hpp>
#include <libtorrent/hex.hpp>
#include <libtorrent/sha1_hash.hpp>

#include <map>
#include <memory>
#include <string>

namespace lt = libtorrent;

@implementation TorrentStatus
@end

namespace {

bool isVideoFile(std::string const &name) {
    auto lower = name;
    for (auto &c : lower) c = (char)tolower((unsigned char)c);
    const char *exts[] = {".mkv", ".mp4", ".avi", ".mov", ".m4v", ".ts", ".webm", ".wmv", ".mpg", ".mpeg", ".3gp", ".flv", ".ogv"};
    for (auto e : exts) {
        size_t len = strlen(e);
        if (lower.size() >= len && lower.compare(lower.size() - len, len, e) == 0) return true;
    }
    return false;
}

lt::sha1_hash hashFromHex(NSString *hex) {
    std::string s([hex UTF8String] ?: "");
    lt::sha1_hash h;
    if (s.size() != 40 || !lt::aux::from_hex(s, h.data())) return lt::sha1_hash();
    return h;
}

} // namespace

@interface TorrentEngine () {
    std::unique_ptr<lt::session> _session;
    std::string _storage;
    std::map<std::string, std::string> _errors; // info-hash hex -> message
    std::map<std::string, int> _files;          // info-hash hex -> chosen file index
}
@end

@implementation TorrentEngine

- (instancetype)initWithStorageDir:(NSString *)storageDir {
    if ((self = [super init])) {
        _storage = std::string([storageDir UTF8String] ?: "");
        lt::settings_pack pack;
        pack.set_bool(lt::settings_pack::enable_lsd, false);
        pack.set_bool(lt::settings_pack::enable_upnp, false);
        pack.set_bool(lt::settings_pack::enable_natpmp, false);
        pack.set_bool(lt::settings_pack::enable_dht, true);
        pack.set_str(lt::settings_pack::dht_bootstrap_nodes,
                     "router.bittorrent.com:6881,dht.transmissionbt.com:6881,router.utorrent.com:6881");
        pack.set_str(lt::settings_pack::listen_interfaces, "0.0.0.0:0,[::]:0");
        pack.set_bool(lt::settings_pack::announce_to_all_trackers, true);
        pack.set_bool(lt::settings_pack::announce_to_all_tiers, true);
        pack.set_int(lt::settings_pack::active_downloads, 3);
        pack.set_int(lt::settings_pack::active_seeds, 3);
        pack.set_str(lt::settings_pack::user_agent, "dx.bi (iOS)");
        _session = std::make_unique<lt::session>(pack);
    }
    return self;
}

- (void)drainAlerts {
    std::vector<lt::alert *> alerts;
    _session->pop_alerts(&alerts);
    for (auto *a : alerts) {
        std::string hex;
        NSString *message = nil;
        if (auto *e = lt::alert_cast<lt::torrent_error_alert>(a)) {
            hex = e->handle.info_hashes().v1.to_string();
            message = @(e->error.message().c_str());
        } else if (auto *e = lt::alert_cast<lt::file_error_alert>(a)) {
            hex = e->handle.info_hashes().v1.to_string();
            message = @(e->error.message().c_str());
        } else if (auto *e = lt::alert_cast<lt::metadata_failed_alert>(a)) {
            hex = e->handle.info_hashes().v1.to_string();
            message = @"Couldn't fetch this torrent's details. Try another stream.";
        }
        if (message) _errors[hex] = std::string([message UTF8String] ?: "");
    }
}

- (lt::torrent_handle)handleFor:(NSString *)infoHash {
    lt::sha1_hash h = hashFromHex(infoHash);
    if (h.is_all_zeros()) return lt::torrent_handle();
    return _session->find_torrent(h);
}

- (BOOL)addMagnet:(NSString *)magnet fileIndex:(NSInteger)fileIndex error:(NSError **)error {
    auto fail = ^BOOL(NSString *message) {
        if (error) *error = [NSError errorWithDomain:@"dx.bi.torrent" code:1
                                            userInfo:@{NSLocalizedDescriptionKey: message}];
        return NO;
    };
    // Storage sanity: refuse when the disk is nearly full
    {
        NSError *fsError = nil;
        auto attrs = [[NSFileManager defaultManager] attributesOfFileSystemForPath:@(_storage.c_str()) error:&fsError];
        long long free = [attrs[NSFileSystemFreeSize] longLongValue];
        if (!fsError && free > 0 && free < 500 * 1024 * 1024) {
            return fail(@"Not enough free space on this iPhone to download the torrent.");
        }
    }
    lt::error_code ec;
    lt::add_torrent_params atp = lt::parse_magnet_uri([magnet UTF8String] ?: "", ec);
    if (ec || !atp.info_hashes.has_v1()) return fail(@"Couldn't start the torrent. Try another stream.");
    std::string hex = atp.info_hashes.v1.to_string();
    if (_session->find_torrent(atp.info_hashes.v1).is_valid()) return YES; // already there
    atp.save_path = _storage;
    atp.storage_mode = lt::storage_mode_sparse;
    // Resume data from a previous run, if any
    {
        NSString *resume = [NSString stringWithFormat:@"@%@/%@.resume", @(_storage.c_str()), @(hex.c_str())];
        if (NSData *data = [NSData dataWithContentsOfFile:resume]) {
            lt::bdecode_node node;
            lt::error_code dec_ec;
            const char *begin = (const char *)data.bytes;
            lt::bdecode(begin, begin + data.length, node, dec_ec);
            if (!dec_ec) {
                lt::add_torrent_params resumed = lt::read_resume_data(node);
                resumed.save_path = _storage;
                atp = resumed;
            }
        }
    }
    lt::torrent_handle h = _session->add_torrent(std::move(atp));
    (void)h;
    _errors.erase(hex);
    // File choice waits for metadata (done lazily in -chooseFile on first status/filePath)
    _files[hex] = (int)fileIndex;
    h.set_sequential_download(true);
    h.resume();
    return YES;
}

/// Picks the file once metadata is in: fileIdx when valid, else biggest video file.
- (int)chooseFile:(lt::torrent_handle)h hex:(const std::string &)hex {
    if (!h.has_metadata()) return -2;
    auto files = h.torrent_file()->files();
    int count = files.num_files();
    int wanted = _files[hex];
    auto isVideo = [&](int i) { return isVideoFile(files.file_path(i)); };
    if (wanted < 0 || wanted >= count || !isVideo(wanted)) {
        wanted = -1;
        std::int64_t biggest = -1;
        for (int i = 0; i < count; i++) {
            if (!isVideo(i)) continue;
            if (files.file_size(i) > biggest) { biggest = files.file_size(i); wanted = i; }
        }
        if (wanted < 0) { // no video file: biggest of all
            for (int i = 0; i < count; i++) {
                if (files.file_size(i) > biggest) { biggest = files.file_size(i); wanted = i; }
            }
        }
    }
    _files[hex] = wanted;
    for (int i = 0; i < count; i++) h.file_priority(lt::file_index_t(i), i == wanted ? 1 : 0);
    return wanted;
}

- (TorrentStatus *)statusForInfoHash:(NSString *)infoHash {
    TorrentStatus *s = [TorrentStatus new];
    s.state = @"metadata";
    [self drainAlerts];
    std::string hex([infoHash UTF8String] ?: "");
    lt::torrent_handle h = [self handleFor:infoHash];
    if (!h.is_valid()) {
        auto it = _errors.find(hex);
        if (it != _errors.end()) { s.state = @"error"; s.errorMessage = @(it->second.c_str()); }
        return s;
    }
    auto it = _errors.find(hex);
    if (it != _errors.end() && h.status().errc) {
        s.state = @"error";
        s.errorMessage = @(it->second.c_str());
        return s;
    }
    if (!h.has_metadata()) return s;
    int file = [self chooseFile:h hex:hex];
    if (file < 0) {
        s.state = @"error";
        s.errorMessage = @"Couldn't start the torrent. Try another stream.";
        return s;
    }
    lt::torrent_status st = h.status();
    s.downloadRate = st.download_rate;
    s.uploadRate = st.upload_rate;
    s.peers = st.num_peers;
    s.seeds = st.num_seeds;
    std::vector<std::int64_t> fp;
    h.file_progress(fp);
    auto total = h.torrent_file()->files().file_size(file);
    s.fileSize = total;
    s.progress = total > 0 && (int)fp.size() > file ? (double)fp[file] / (double)total : st.progress;
    if (st.is_seeding) s.state = @"seeding";
    else if (st.download_rate == 0 && s.progress < 1 && st.num_peers == 0) s.state = @"stalled";
    else s.state = @"downloading";
    return s;
}

- (nullable NSString *)filePathForInfoHash:(NSString *)infoHash {
    lt::torrent_handle h = [self handleFor:infoHash];
    if (!h.is_valid() || !h.has_metadata()) return nil;
    std::string hex([infoHash UTF8String] ?: "");
    int file = [self chooseFile:h hex:hex];
    if (file < 0) return nil;
    std::string path = h.status().save_path + "/" + h.torrent_file()->files().file_path(file);
    return @(path.c_str());
}

- (NSInteger)pieceLengthForInfoHash:(NSString *)infoHash {
    lt::torrent_handle h = [self handleFor:infoHash];
    if (!h.is_valid() || !h.has_metadata()) return 0;
    return h.torrent_file()->piece_length();
}

- (NSInteger)pieceCountForInfoHash:(NSString *)infoHash {
    lt::torrent_handle h = [self handleFor:infoHash];
    if (!h.is_valid() || !h.has_metadata()) return 0;
    return h.torrent_file()->num_pieces();
}

- (BOOL)havePiece:(NSInteger)piece infoHash:(NSString *)infoHash {
    lt::torrent_handle h = [self handleFor:infoHash];
    if (!h.is_valid()) return NO;
    return h.have_piece(lt::piece_index_t((int)piece));
}

- (void)requestPiece:(NSInteger)piece infoHash:(NSString *)infoHash deadlineMs:(NSInteger)deadlineMs {
    lt::torrent_handle h = [self handleFor:infoHash];
    if (!h.is_valid()) return;
    h.set_piece_deadline(lt::piece_index_t((int)piece), (int)deadlineMs,
                         lt::torrent_handle::alert_when_available);
}

- (NSInteger)pieceForFileOffset:(long long)offset inPiece:(NSInteger *)inPiece infoHash:(NSString *)infoHash {
    lt::torrent_handle h = [self handleFor:infoHash];
    if (!h.is_valid() || !h.has_metadata()) return -1;
    std::string hex([infoHash UTF8String] ?: "");
    int file = _files[hex];
    if (file < 0) return -1;
    lt::peer_request r = h.torrent_file()->map_file(lt::file_index_t(file), offset, 0);
    if (inPiece) *inPiece = r.start;
    return (NSInteger)(int)r.piece;
}

- (void)removeTorrent:(NSString *)infoHash deleteFiles:(BOOL)deleteFiles {
    lt::torrent_handle h = [self handleFor:infoHash];
    std::string hex([infoHash UTF8String] ?: "");
    if (h.is_valid()) {
        // Keep resume data so re-adding is instant
        h.save_resume_data();
        for (int i = 0; i < 40; i++) {
            std::vector<lt::alert *> alerts;
            _session->pop_alerts(&alerts);
            bool saved = false;
            for (auto *a : alerts) {
                if (auto *rd = lt::alert_cast<lt::save_resume_data_alert>(a)) {
                    if (rd->handle == h) {
                        std::vector<char> out = lt::write_resume_data_buf(rd->params);
                        NSString *path = [NSString stringWithFormat:@"@%@/%@.resume", @(_storage.c_str()), infoHash];
                        [[NSData dataWithBytes:out.data() length:out.size()] writeToFile:path atomically:YES];
                        saved = true;
                        break;
                    }
                }
            }
            if (saved) break;
            [NSThread sleepForTimeInterval:0.05];
        }
        _session->remove_torrent(h, deleteFiles ? lt::session::delete_files : lt::remove_flags_t{});
    }
    _files.erase(hex);
    if (deleteFiles) {
        NSString *resume = [NSString stringWithFormat:@"@%@/%@.resume", @(_storage.c_str()), infoHash];
        [[NSFileManager defaultManager] removeItemAtPath:resume error:nil];
    }
}

@end
