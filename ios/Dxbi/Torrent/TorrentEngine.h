// TorrentEngine.h — on-device torrent engine (libtorrent), Objective-C++ front.
//
// One session per process. Torrents are identified by lowercase 40-hex info hash.
// The chosen file's bytes are read through -readBytes (which waits for pieces,
// like Android's PieceStream) and served to mpv by LocalHTTPServer.

#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

/// Snapshot of one torrent, polled from Swift.
@interface TorrentStatus : NSObject
/// metadata | downloading | seeding | stalled | error
@property (nonatomic, copy) NSString *state;
/// 0..1 of the chosen file (or whole torrent when no file chosen yet)
@property (nonatomic) double progress;
/// bytes/sec down
@property (nonatomic) double downloadRate;
/// bytes/sec up
@property (nonatomic) double uploadRate;
@property (nonatomic) NSInteger peers;
@property (nonatomic) NSInteger seeds;
/// total bytes of the chosen file (0 until metadata arrives)
@property (nonatomic) long long fileSize;
/// set when state == error
@property (nonatomic, copy, nullable) NSString *errorMessage;
@end

@interface TorrentEngine : NSObject

- (instancetype)init NS_UNAVAILABLE;
/// storageDir holds downloaded files + resume data (e.g. Library/Caches/torrents).
- (instancetype)initWithStorageDir:(NSString *)storageDir NS_DESIGNATED_INITIALIZER;

/// Adds a magnet (xt=urn:btih:<hash> + &tr= trackers). Picks fileIndex, or the
/// biggest video file when fileIndex < 0. Prioritises sequential download.
/// Returns NO + error when the magnet is invalid or storage is exhausted.
- (BOOL)addMagnet:(NSString *)magnet
        fileIndex:(NSInteger)fileIndex
            error:(NSError **)error;

/// Poll roughly once a second from Swift.
- (TorrentStatus *)statusForInfoHash:(NSString *)infoHash;

/// Absolute path of the chosen file (nil until metadata arrives).
- (nullable NSString *)filePathForInfoHash:(NSString *)infoHash;

/// Piece length / count of the torrent (0 until metadata arrives).
- (NSInteger)pieceLengthForInfoHash:(NSString *)infoHash;
- (NSInteger)pieceCountForInfoHash:(NSString *)infoHash;
- (BOOL)havePiece:(NSInteger)piece infoHash:(NSString *)infoHash;
/// Ask libtorrent to fetch this piece within deadlineMs (playback streaming).
- (void)requestPiece:(NSInteger)piece infoHash:(NSString *)infoHash deadlineMs:(NSInteger)deadlineMs;

/// Which piece holds this file offset (piece, offset inside piece).
- (NSInteger)pieceForFileOffset:(long long)offset
                       inPiece:(NSInteger *)inPiece
                      infoHash:(NSString *)infoHash;

/// Deletes the torrent from the session. Deletes downloaded files only when
/// deleteFiles is YES (resume data is always kept for re-adding).
- (void)removeTorrent:(NSString *)infoHash deleteFiles:(BOOL)deleteFiles;

@end

NS_ASSUME_NONNULL_END
