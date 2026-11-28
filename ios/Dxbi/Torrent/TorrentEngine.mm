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

#include <LibTorrent/libtorrent/session.hpp>
#include <LibTorrent/libtorrent/add_torrent_params.hpp>
#include <LibTorrent/libtorrent/magnet_uri.hpp>
#include <LibTorrent/libtorrent/torrent_info.hpp>
#include <LibTorrent/libtorrent/torrent_handle.hpp>
#include <LibTorrent/libtorrent/torrent_status.hpp>
#include <LibTorrent/libtorrent/alert_types.hpp>
#include <LibTorrent/libtorrent/read_resume_data.hpp>
#include <LibTorrent/libtorrent/write_resume_data.hpp>
#include <LibTorrent/libtorrent/bencode.hpp>
#include <LibTorrent/libtorrent/bdecode.hpp>
#include <LibTorrent/libtorrent/error_code.hpp>
#include <LibTorrent/libtorrent/hex.hpp>
#include <LibTorrent/libtorrent/sha1_hash.hpp>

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
        if (lower.size() >= strlen(e) && lower.compare(lower.size() - strlen(e), strlen(e), e) == 0) return true;
    }
    return false;
}

lt::sha1_hash hashFromHex(NSString *hex, lt::error_code &ec) {
    std::string s([hex UTF8String] ?: "");
    if (s.size() != 40) { ec = lt::errors::invalid_info_hash; return lt::sha1_hash(); }
    lt::sha1_hash h;
    if (!lt::aux::from_hex(s, h.data())) ec = lt::errors::invalid_info_hash;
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
        if (auto *e = lt::alert_cast<lt::torrent_error_alert>(a)) {
            _errors[e->handle.info_hashes().v1.to_string()] = e->error.message();
        } else if (auto *e = lt::alert_cast<lt::file_error_alert>(a)) {
            _errors[e->handle.info_hashes().v1.to_string()] = e->error.message();
        } else if (auto *e = lt::alert_cast<lt::metadata_failed_alert>(a)) {
            _errors[e->handle.info_hashes().v1.to_string()] = "Couldn't fetch this torrent's details. Try another stream.";
        }
    }
}

- (nullable lt::torrent_handle)handleFor:(NSString *)infoHash {
    lt::error_code ec;
    auto h = hashFromHex(infoHash, ec);
    if (ec) return std::nullopt;
    auto found = _session->find_torrent(lt::info_hash_t(h));
    if (!found.is_valid()) return std::nullopt;
    return found;
}

- (BOOL)addMagnet:(NSString *)magnet fileIndex:(NSInteger)fileIndex error:(NSError **)error {
    auto fail = ^BOOL(NSString *message) {
        if (error) *error = [NSError errorWithDomain:@"dx.bi.torrent" code:1
                                            userInfo:@{NSLocalizedDescriptionKey: message}];
        return NO;
    };
    // Storage sanity: refuse when the disk is nearly full
    if (YES) {
        NSError *fsError = nil;
        auto attrs = [[NSFileManager defaultManager] attributesOfFileSystemForPath:@(_storage.c_str()) error:&fsError];
        long long free = [attrs[NSFileSystemFreeSize] longLongValue];
        if (!fsError && free > 0 && free < 500 * 1024 * 1024) {
            return fail(@"Not enough free space on this iPhone to download the torrent.");
        }
    }
    lt::error_code ec;
    lt::add_torrent_params atp = lt::parse_magnet_uri([magnet UTF8String] ?: "", ec);
    if (ec) return fail(@"Couldn't start the torrent. Try another stream.");
    std::string hex = atp.info_hashes.v1.to_string();
    if (_session->find_torrent(atp.info_hashes).is_valid()) return YES; // already there
    atp.save_path = _storage;
    // Resume data from a previous run, if any
    {
        NSString *resume = [NSString stringWithFormat:@"@%@/%@.resume",
                            @(_storage.c_str()), @((hex).c_str())];
        if (NSData *data = [NSData dataWithContentsOfFile:resume]) {
            lt::bdecode_node node;
            lt::error_code dec_ec;
            lt::bdecode({(const char *)data.bytes, (int)data.length}, node, dec_ec);
            if (!dec_ec) atp = lt::read_resume_data(node);
        }
    }
    lt::torrent_handle h = _session->add_torrent(std::move(atp));
    _errors.erase(hex);
    // File choice waits for metadata (done lazily in -chooseFile below on first status/filePath)
    _files[hex] = (int)fileIndex;
    h.set_sequential_download(true);
    h.resume();
    (void)h;
    return YES;
}

/// Picks the file once metadata is in: fileIdx when valid, else biggest video file.
- (int)chooseFile:(lt::torrent_handle)h hex:(const std::string &)hex {
    if (!h.has_metadata()) return -2;
    auto ti = h.torrent_file();
    int count = ti->num_files();
    int wanted = _files[hex];
    auto isVideo = [&](int i) { return isVideoFile(ti->files().file_path(i)); };
    if (wanted < 0 || wanted >= count || !isVideo(wanted)) {
        wanted = -1;
        std::int64_t biggest = -1;
        for (int i = 0; i < count; i++) {
            if (!isVideo(i)) continue;
            if (ti->files().file_size(i) > biggest) { biggest = ti->files().file_size(i); wanted = i; }
        }
        if (wanted < 0) { // no video file: biggest of all
            for (int i = 0; i < count; i++) {
                if (ti->files().file_size(i) > biggest) { biggest = ti->files().file_size(i); wanted = i; }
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
    auto found = [self handleFor:infoHash];
    if (!found) {
        auto it = _errors.find(hex);
        if (it != _errors.end()) { s.state = @"error"; s.errorMessage = @(it->second.c_str()); }
        return s;
    }
    lt::torrent_handle h = *found;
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
    auto ti = h.torrent_file();
    std::int64_t total = ti->files().file_size(file);
    s.fileSize = total;
    s.progress = total > 0 && (int)fp.size() > file ? (double)fp[file] / (double)total : st.progress;
    if (h.is_seeding()) s.state = @"seeding";
    else if (st.download_rate == 0 && s.progress < 1 && st.num_peers == 0) s.state = @"stalled";
    else s.state = @"downloading";
    return s;
}

- (nullable NSString *)filePathForInfoHash:(NSString *)infoHash {
    auto found = [self handleFor:infoHash];
    if (!found || !found->has_metadata()) return nil;
    std::string hex([infoHash UTF8String] ?: "");
    int file = [self chooseFile:*found hex:hex];
    if (file < 0) return nil;
    std::string path = found->status().save_path + "/" + found->torrent_file()->files().file_path(file);
    return @(path.c_str());
}

- (NSInteger)pieceLengthForInfoHash:(NSString *)infoHash {
    auto found = [self handleFor:infoHash];
    if (!found || !found->has_metadata()) return 0;
    return found->torrent_file()->piece_length();
}

- (NSInteger)pieceCountForInfoHash:(NSString *)infoHash {
    auto found = [self handleFor:infoHash];
    if (!found || !found->has_metadata()) return 0;
    return found->torrent_file()->num_pieces();
}

- (BOOL)havePiece:(NSInteger)piece infoHash:(NSString *)infoHash {
    auto found = [self handleFor:infoHash];
    if (!found) return NO;
    return found->have_piece(lt::piece_index_t((int)piece));
}

- (void)requestPiece:(NSInteger)piece infoHash:(NSString *)infoHash deadlineMs:(NSInteger)deadlineMs {
    auto found = [self handleFor:infoHash];
    if (!found) return;
    found->set_piece_deadline(lt::piece_index_t((int)piece), (int)deadlineMs,
                              lt::torrent_handle::alert_when_available);
}

- (NSInteger)pieceForFileOffset:(long long)offset inPiece:(NSInteger *)inPiece infoHash:(NSString *)infoHash {
    auto found = [self handleFor:infoHash];
    if (!found || !found->has_metadata()) return -1;
    std::string hex([infoHash UTF8String] ?: "");
    int file = _files[hex];
    if (file < 0) return -1;
    lt::peer_request r = found->torrent_file()->map_file(lt::file_index_t(file), offset, 0);
    if (inPiece) *inPiece = r.start;
    return (NSInteger)(int)r.piece;
}

- (void)removeTorrent:(NSString *)infoHash deleteFiles:(BOOL)deleteFiles {
    auto found = [self handleFor:infoHash];
    std::string hex([infoHash UTF8String] ?: "");
    if (found) {
        // Keep resume data so re-adding is instant
        found->save_resume_data();
        for (int i = 0; i < 40; i++) {
            std::vector<lt::alert *> alerts;
            _session->pop_alerts(&alerts);
            for (auto *a : alerts) {
                if (auto *rd = lt::alert_cast<lt::save_resume_data_alert>(a)) {
                    if (rd->handle == *found) {
                        std::vector<char> out = lt::write_resume_data_buf(rd->params);
                        NSString *path = [NSString stringWithFormat:@"@%@/%@.resume",
                                          @(_storage.c_str()), infoHash];
                        [NSData dataWithBytes:out.data() length:out.size()];
                        [[NSData dataWithBytes:out.data() length:out.size()] writeToFile:path atomically:YES];
                        i = 40;
                        break;
                    }
                }
            }
            if (i < 40) [NSThread sleepForTimeInterval:0.05];
        }
        _session->remove_torrent(*found, deleteFiles ? lt::session::delete_files : lt::session::save_info_hash);
    }
    _files.erase(hex);
    if (deleteFiles) {
        NSString *resume = [NSString stringWithFormat:@"@%@/%@.resume", @(_storage.c_str()), infoHash];
        [[NSFileManager defaultManager] removeItemAtPath:resume error:nil];
    }
}

@end
