#import "TTCMSBDatabaseManager.h"
#import "../../TTCMConfig.h"
#import "../../TTCMLogger.h"

#include "../../../core/sb_embedded_db.hpp"
#include "../../../core/sb_engine.hpp"
#include "../../../core/sb_snapshot.hpp"

#import <CommonCrypto/CommonDigest.h>
#import <os/lock.h>
#include <cstdio>
#include <fcntl.h>
#include <unistd.h>
#include <vector>

static const NSTimeInterval kAutoSyncIntervalSeconds = 24.0 * 3600.0;
static const NSTimeInterval kNetworkTimeoutSeconds = 5.0;

@implementation TTCMSBSkipInterval

- (instancetype)initWithStartSec:(double)startSec
                          endSec:(double)endSec
                       segmentId:(NSString *)segmentId
                     segmentName:(NSString *)segmentName
                           votes:(NSInteger)votes
                         partial:(BOOL)partial {
    self = [super init];
    if (self) {
        _startSec = startSec;
        _endSec = endSec;
        _segmentId = [segmentId copy];
        _segmentName = [segmentName copy];
        _votes = votes;
        _partial = partial;
    }
    return self;
}

@end

@implementation TTCMSBVideoSource
@end

@interface TTCMSBDatabaseStatus ()
@property (nonatomic, assign, readwrite) BOOL loaded;
@property (nonatomic, copy, readwrite) NSString *source;
@property (nonatomic, assign, readwrite) NSUInteger segmentCount;
@property (nonatomic, assign, readwrite) NSUInteger hashCount;
@property (nonatomic, copy, readwrite, nullable) NSString *sha256;
@property (nonatomic, copy, readwrite, nullable) NSString *updatedDateString;
@end

@implementation TTCMSBDatabaseStatus
@end

@implementation TTCMSBDatabaseManager {
    sb::SponsorBlockEngine _engine;
    dispatch_queue_t _ioQueue;
    dispatch_queue_t _syncQueue;
    dispatch_group_t _initialLoadGroup;
    os_unfair_lock _metaLock;
    BOOL _bootstrapped;
    BOOL _syncInProgress;
    NSString *_activeSource;
    NSString *_activeSHA256;
    NSString *_activeUpdatedDate;
}

+ (instancetype)shared {
    static TTCMSBDatabaseManager *instance = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        instance = [[TTCMSBDatabaseManager alloc] init];
    });
    return instance;
}

- (instancetype)init {
    self = [super init];
    if (self) {
        _ioQueue = dispatch_queue_create("com.ttcustommod.sb.db.io", DISPATCH_QUEUE_SERIAL);
        _syncQueue = dispatch_queue_create("com.ttcustommod.sb.db.sync", DISPATCH_QUEUE_SERIAL);
        _initialLoadGroup = dispatch_group_create();
        _metaLock = OS_UNFAIR_LOCK_INIT;
        _activeSource = @"none";
    }
    return self;
}

#pragma mark - Paths & Crypto Helpers

- (NSString *)storageDirectoryPath {
    NSArray<NSString *> *paths = NSSearchPathForDirectoriesInDomains(NSApplicationSupportDirectory, NSUserDomainMask, YES);
    NSString *base = paths.firstObject ?: NSTemporaryDirectory();
    NSString *dir = [base stringByAppendingPathComponent:@"TTCustomMod"];
    NSFileManager *fm = [NSFileManager defaultManager];
    if (![fm fileExistsAtPath:dir]) {
        [fm createDirectoryAtPath:dir withIntermediateDirectories:YES attributes:nil error:nil];
        NSURL *dirURL = [NSURL fileURLWithPath:dir];
        [dirURL setResourceValue:@YES forKey:NSURLIsExcludedFromBackupKey error:nil];
    }
    return dir;
}

- (NSString *)cachedDBPath {
    return [[self storageDirectoryPath] stringByAppendingPathComponent:@"sb_db.bin"];
}

- (NSString *)tempDBPath {
    return [[self storageDirectoryPath] stringByAppendingPathComponent:@"sb_db.bin.tmp"];
}

+ (NSString *)sha256HexForData:(NSData *)data {
    if (!data || data.length == 0) return @"";
    unsigned char digest[CC_SHA256_DIGEST_LENGTH];
    CC_SHA256(data.bytes, (CC_LONG)data.length, digest);
    NSMutableString *hex = [NSMutableString stringWithCapacity:CC_SHA256_DIGEST_LENGTH * 2];
    for (int i = 0; i < CC_SHA256_DIGEST_LENGTH; i++) {
        [hex appendFormat:@"%02x", digest[i]];
    }
    return [hex copy];
}

+ (BOOL)validateSnapshotData:(NSData *)data
              expectedSHA256:(nullable NSString *)expectedSHA256
                  outSHA256:(NSString * _Nullable * _Nullable)outSHA256
                outSegments:(size_t * _Nullable)outSegments
                   outError:(NSString * _Nullable * _Nullable)outError {
    if (!data || data.length < 12) {
        if (outError) *outError = @"Snapshot too small (< 12 bytes)";
        return NO;
    }

    const uint8_t *bytes = (const uint8_t *)data.bytes;
    if (bytes[0] != 'M' || bytes[1] != 'A' || bytes[2] != 'D' || bytes[3] != 'B') {
        if (outError) *outError = @"Invalid magic header (not MADB)";
        return NO;
    }

    NSString *actualSha = [self sha256HexForData:data];
    if (outSHA256) *outSHA256 = actualSha;

    if (expectedSHA256.length == 64 &&
        [actualSha caseInsensitiveCompare:expectedSHA256] != NSOrderedSame) {
        if (outError) {
            *outError = [NSString stringWithFormat:@"SHA-256 mismatch (got %@)", [actualSha substringToIndex:12]];
        }
        return NO;
    }

    sb::SnapshotReadResult res = sb::readSnapshot(bytes, data.length);
    if (!res.ok) {
        if (outError) {
            *outError = [NSString stringWithUTF8String:res.error.c_str()];
        }
        return NO;
    }
    if (res.entries.empty()) {
        if (outError) *outError = @"Snapshot contains 0 entries";
        return NO;
    }
    if (outSegments) *outSegments = res.entries.size();
    return YES;
}

- (BOOL)writeAtomicallyData:(NSData *)data toPath:(NSString *)finalPath error:(NSError **)errorOut {
    NSString *tmpPath = [self tempDBPath];
    const char *cTmp = tmpPath.fileSystemRepresentation;
    const char *cFinal = finalPath.fileSystemRepresentation;

    // Write to temporary file in same directory, fsync, then atomic POSIX rename()
    unlink(cTmp);
    int fd = open(cTmp, O_WRONLY | O_CREAT | O_TRUNC, 0644);
    if (fd < 0) {
        if (errorOut) {
            *errorOut = [NSError errorWithDomain:@"TTCMSBDatabase" code:10 userInfo:@{
                NSLocalizedDescriptionKey: @"Failed to open temp DB file for writing"
            }];
        }
        return NO;
    }

    const uint8_t *ptr = (const uint8_t *)data.bytes;
    size_t remaining = data.length;
    while (remaining > 0) {
        ssize_t written = write(fd, ptr, remaining);
        if (written <= 0) {
            close(fd);
            unlink(cTmp);
            if (errorOut) {
                *errorOut = [NSError errorWithDomain:@"TTCMSBDatabase" code:11 userInfo:@{
                    NSLocalizedDescriptionKey: @"Failed to write temp DB file"
                }];
            }
            return NO;
        }
        ptr += written;
        remaining -= (size_t)written;
    }

    fsync(fd);
    close(fd);

    if (rename(cTmp, cFinal) != 0) {
        unlink(cTmp);
        if (errorOut) {
            *errorOut = [NSError errorWithDomain:@"TTCMSBDatabase" code:12 userInfo:@{
                NSLocalizedDescriptionKey: @"Atomic rename failed for DB file"
            }];
        }
        return NO;
    }

    NSURL *finalURL = [NSURL fileURLWithPath:finalPath];
    [finalURL setResourceValue:@YES forKey:NSURLIsExcludedFromBackupKey error:nil];
    return YES;
}

- (BOOL)loadDataIntoEngine:(NSData *)data
                    source:(NSString *)source
                    sha256:(NSString *)sha256
               updatedDate:(nullable NSString *)updatedDate
                  errorOut:(NSString * _Nullable * _Nullable)errorOut {
    std::string err;
    bool ok = _engine.loadSnapshotFromMemory((const uint8_t *)data.bytes, data.length, &err);
    if (!ok) {
        if (errorOut) *errorOut = [NSString stringWithUTF8String:err.c_str()];
        return NO;
    }

    os_unfair_lock_lock(&_metaLock);
    _activeSource = [source copy];
    _activeSHA256 = [sha256 copy];
    _activeUpdatedDate = [updatedDate copy];
    os_unfair_lock_unlock(&_metaLock);

    sb::EngineStats st = _engine.stats();
    TTCMLog(@"SB-DB", @"Loaded %@ DB: %zu active segments (%zu total), %zu hashes, sha=%@",
            source, st.activeSegments, st.totalSnapshotEntries, st.indexedHashes,
            sha256.length >= 12 ? [sha256 substringToIndex:12] : sha256);

    dispatch_async(dispatch_get_main_queue(), ^{
        [[NSNotificationCenter defaultCenter] postNotificationName:@"TTCMSBDatabaseDidUpdateNotification"
                                                            object:self];
    });
    return YES;
}

#pragma mark - Bootstrap & Offline Import

- (void)bootstrapAndAutoSyncIfNeeded {
    os_unfair_lock_lock(&_metaLock);
    BOOL already = _bootstrapped;
    _bootstrapped = YES;
    os_unfair_lock_unlock(&_metaLock);

    if (!already) {
        dispatch_group_enter(_initialLoadGroup);
        dispatch_async(_ioQueue, ^{
            [self loadInitialDatabaseOnIOQueue];
            dispatch_group_leave(self->_initialLoadGroup);

            TTCMConfig *cfg = [TTCMConfig shared];
            if (!cfg.sponsorBlockEnabled) return;

            NSTimeInterval now = [[NSDate date] timeIntervalSince1970];
            NSTimeInterval lastSync = cfg.lastDBSyncTimestamp;
            if (lastSync <= 0 || (now - lastSync) >= kAutoSyncIntervalSeconds) {
                [self syncNowWithCompletion:nil];
            } else {
                TTCMLog(@"SB-DB", @"Auto-sync skipped (last sync %.1fh ago)", (now - lastSync) / 3600.0);
            }
        });
    }
}

- (void)loadInitialDatabaseOnIOQueue {
    NSString *cachePath = [self cachedDBPath];
    NSData *cachedData = [NSData dataWithContentsOfFile:cachePath];
    if (cachedData.length >= 12) {
        NSString *sha = nil;
        NSString *err = nil;
        if ([TTCMSBDatabaseManager validateSnapshotData:cachedData
                                         expectedSHA256:nil
                                             outSHA256:&sha
                                           outSegments:NULL
                                              outError:&err]) {
            NSString *dateStr = [TTCMConfig shared].lastDBSyncDateString;
            if ([self loadDataIntoEngine:cachedData source:@"cached" sha256:sha updatedDate:dateStr errorOut:&err]) {
                return;
            }
        }
        TTCMLog(@"SB-DB", @"Cached DB invalid (%@), falling back to embedded DB", err ?: @"unknown");
    }

    // Immediate offline fallback to built-in embedded database
    if (sb::kEmbeddedDbSize >= 12) {
        NSData *embedded = [NSData dataWithBytesNoCopy:(void *)sb::kEmbeddedDbData
                                                length:sb::kEmbeddedDbSize
                                          freeWhenDone:NO];
        NSString *sha = [NSString stringWithUTF8String:sb::kEmbeddedDbSha256];
        NSString *dateStr = [NSString stringWithUTF8String:sb::kEmbeddedDbBuildDate];
        NSString *err = nil;
        if (![self loadDataIntoEngine:embedded source:@"embedded" sha256:sha updatedDate:dateStr errorOut:&err]) {
            TTCMLog(@"SB-DB", @"Embedded DB load failed: %@", err ?: @"unknown");
        }
    } else {
        TTCMLog(@"SB-DB", @"No cached or embedded DB available");
    }
}

- (BOOL)importDatabaseFromFileURL:(NSURL *)fileURL error:(NSError **)errorOut {
    if (!fileURL) {
        if (errorOut) {
            *errorOut = [NSError errorWithDomain:@"TTCMSBDatabase" code:1 userInfo:@{
                NSLocalizedDescriptionKey: @"Empty file URL"
            }];
        }
        return NO;
    }

    BOOL accessed = [fileURL startAccessingSecurityScopedResource];
    NSData *data = [NSData dataWithContentsOfURL:fileURL options:0 error:errorOut];
    if (accessed) {
        [fileURL stopAccessingSecurityScopedResource];
    }
    if (!data) return NO;

    NSString *sha = nil;
    NSString *valErr = nil;
    if (![TTCMSBDatabaseManager validateSnapshotData:data
                                     expectedSHA256:nil
                                         outSHA256:&sha
                                       outSegments:NULL
                                          outError:&valErr]) {
        if (errorOut) {
            *errorOut = [NSError errorWithDomain:@"TTCMSBDatabase" code:2 userInfo:@{
                NSLocalizedDescriptionKey: valErr ?: @"Invalid MADB snapshot file"
            }];
        }
        return NO;
    }

    if (![self writeAtomicallyData:data toPath:[self cachedDBPath] error:errorOut]) {
        return NO;
    }

    NSISO8601DateFormatter *fmt = [[NSISO8601DateFormatter alloc] init];
    NSString *dateStr = [fmt stringFromDate:[NSDate date]];
    NSString *loadErr = nil;
    if (![self loadDataIntoEngine:data source:@"imported" sha256:sha updatedDate:dateStr errorOut:&loadErr]) {
        if (errorOut) {
            *errorOut = [NSError errorWithDomain:@"TTCMSBDatabase" code:3 userInfo:@{
                NSLocalizedDescriptionKey: loadErr ?: @"Engine rejected snapshot"
            }];
        }
        return NO;
    }

    TTCMConfig *cfg = [TTCMConfig shared];
    cfg.lastDBSyncTimestamp = [[NSDate date] timeIntervalSince1970];
    cfg.lastDBSyncedSHA256 = sha;
    cfg.lastDBSyncDateString = dateStr;
    return YES;
}

#pragma mark - Network Sync (Fail-Safe <= 5s Timeout)

- (NSURLSession *)createFailSafeSession {
    NSURLSessionConfiguration *cfg = [NSURLSessionConfiguration ephemeralSessionConfiguration];
    cfg.timeoutIntervalForRequest = kNetworkTimeoutSeconds;
    cfg.timeoutIntervalForResource = kNetworkTimeoutSeconds;
    cfg.requestCachePolicy = NSURLRequestReloadIgnoringLocalCacheData;
    cfg.URLCache = nil;
    cfg.waitsForConnectivity = NO;
    return [NSURLSession sessionWithConfiguration:cfg];
}

// Synchronous helper strictly executed on _ioQueue (never main thread).
- (nullable NSData *)fetchURL:(NSURL *)url
                  httpStatus:(NSInteger *)outStatus
                       error:(NSError **)outError {
    if (!url) return nil;
    NSURLSession *session = [self createFailSafeSession];
    NSMutableURLRequest *req = [NSMutableURLRequest requestWithURL:url
                                                       cachePolicy:NSURLRequestReloadIgnoringLocalCacheData
                                                   timeoutInterval:kNetworkTimeoutSeconds];
    [req setValue:@"TTCustomMod/1.0" forHTTPHeaderField:@"User-Agent"];
    [req setValue:@"no-cache" forHTTPHeaderField:@"Cache-Control"];

    __block NSData *resultData = nil;
    __block NSError *resultErr = nil;
    __block NSInteger statusCode = 0;

    dispatch_semaphore_t sem = dispatch_semaphore_create(0);
    NSURLSessionDataTask *task = [session dataTaskWithRequest:req
                                            completionHandler:^(NSData *data, NSURLResponse *response, NSError *error) {
        if ([response isKindOfClass:[NSHTTPURLResponse class]]) {
            statusCode = ((NSHTTPURLResponse *)response).statusCode;
        }
        resultData = data;
        resultErr = error;
        dispatch_semaphore_signal(sem);
    }];
    [task resume];

    dispatch_time_t waitTime = dispatch_time(DISPATCH_TIME_NOW, (int64_t)((kNetworkTimeoutSeconds + 0.5) * NSEC_PER_SEC));
    if (dispatch_semaphore_wait(sem, waitTime) != 0) {
        [task cancel];
        [session invalidateAndCancel];
        if (outStatus) *outStatus = 0;
        if (outError) {
            *outError = [NSError errorWithDomain:NSURLErrorDomain code:NSURLErrorTimedOut userInfo:@{
                NSLocalizedDescriptionKey: @"Hard 5s timeout exceeded"
            }];
        }
        return nil;
    }

    [session finishTasksAndInvalidate];
    if (outStatus) *outStatus = statusCode;
    if (outError) *outError = resultErr;

    if (resultErr || statusCode != 200 || resultData.length == 0) {
        return nil;
    }
    return resultData;
}

- (void)syncNowWithCompletion:(nullable void (^)(BOOL updated, NSString *statusMessage))completion {
    dispatch_async(_syncQueue, ^{
        os_unfair_lock_lock(&self->_metaLock);
        if (self->_syncInProgress) {
            os_unfair_lock_unlock(&self->_metaLock);
            if (completion) {
                dispatch_async(dispatch_get_main_queue(), ^{
                    completion(NO, @"Обновление уже выполняется");
                });
            }
            return;
        }
        self->_syncInProgress = YES;
        NSString *currentSha = [self->_activeSHA256 copy];
        os_unfair_lock_unlock(&self->_metaLock);

        BOOL updated = NO;
        NSString *message = @"Не удалось обновить (используется локальная база)";

        @try {
            TTCMConfig *cfg = [TTCMConfig shared];
            NSString *mirrorBase = cfg.sponsorBlockMirrorBaseURL;
            while ([mirrorBase hasSuffix:@"/"]) {
                mirrorBase = [mirrorBase substringToIndex:mirrorBase.length - 1];
            }

            // 1. Check mirror meta.json first
            NSString *remoteSha = nil;
            NSString *remoteUpdatedAt = nil;
            NSURL *mirrorDBURL = nil;
            BOOL alreadyUpToDate = NO;

            if (mirrorBase.length > 0) {
                NSURL *metaURL = [NSURL URLWithString:[mirrorBase stringByAppendingString:@"/meta.json"]];
                NSInteger metaStatus = 0;
                NSError *metaErr = nil;
                NSData *metaData = [self fetchURL:metaURL httpStatus:&metaStatus error:&metaErr];
                if (metaData.length > 0) {
                    id obj = [NSJSONSerialization JSONObjectWithData:metaData options:0 error:nil];
                    if ([obj isKindOfClass:[NSDictionary class]]) {
                        NSDictionary *meta = (NSDictionary *)obj;
                        if ([meta[@"sha256"] isKindOfClass:[NSString class]]) {
                            remoteSha = meta[@"sha256"];
                        }
                        if ([meta[@"updated_at"] isKindOfClass:[NSString class]]) {
                            remoteUpdatedAt = meta[@"updated_at"];
                        }
                        if ([meta[@"download_url"] isKindOfClass:[NSString class]]) {
                            NSString *dl = meta[@"download_url"];
                            if ([dl hasPrefix:@"https://"] || [dl hasPrefix:@"http://"]) {
                                mirrorDBURL = [NSURL URLWithString:dl];
                            }
                        }
                        if (!mirrorDBURL) {
                            mirrorDBURL = [NSURL URLWithString:[mirrorBase stringByAppendingString:@"/db.bin"]];
                        }

                        if (remoteSha.length == 64 && currentSha.length == 64 &&
                            [remoteSha caseInsensitiveCompare:currentSha] == NSOrderedSame) {
                            alreadyUpToDate = YES;
                            cfg.lastDBSyncTimestamp = [[NSDate date] timeIntervalSince1970];
                            if (remoteUpdatedAt.length > 0) {
                                cfg.lastDBSyncDateString = remoteUpdatedAt;
                            }
                            message = @"База актуальна";
                            TTCMLog(@"SB-DB", @"Mirror meta.json matches active DB (sha=%@)", [remoteSha substringToIndex:12]);
                        }
                    } else {
                        TTCMLog(@"SB-DB", @"Mirror meta.json returned non-JSON payload");
                    }
                } else {
                    TTCMLog(@"SB-DB", @"Mirror meta.json failed (status=%ld, err=%@)",
                            (long)metaStatus, metaErr.localizedDescription ?: @"none");
                    mirrorDBURL = [NSURL URLWithString:[mirrorBase stringByAppendingString:@"/db.bin"]];
                }
            }

            if (!alreadyUpToDate) {
                // Build candidate download list: GitHub mirror first, then direct MidTano CDN fallback
                NSMutableArray<NSURL *> *candidates = [NSMutableArray array];
                if (mirrorDBURL) [candidates addObject:mirrorDBURL];
                NSURL *directURL = [NSURL URLWithString:TTCMDirectMidTanoDBURL];
                if (directURL && ![candidates containsObject:directURL]) {
                    [candidates addObject:directURL];
                }

                for (NSUInteger i = 0; i < candidates.count; i++) {
                    NSURL *candidate = candidates[i];
                    BOOL isMirror = (i == 0 && mirrorDBURL != nil);
                    NSInteger status = 0;
                    NSError *err = nil;
                    NSData *dbData = [self fetchURL:candidate httpStatus:&status error:&err];
                    if (!dbData) {
                        TTCMLog(@"SB-DB", @"Fetch %@ failed (status=%ld, err=%@)",
                                isMirror ? @"mirror" : @"direct", (long)status, err.localizedDescription ?: @"none");
                        continue;
                    }

                    NSString *actualSha = nil;
                    size_t segCount = 0;
                    NSString *valErr = nil;
                    NSString *expectedSha = isMirror ? remoteSha : nil;
                    if (![TTCMSBDatabaseManager validateSnapshotData:dbData
                                                     expectedSHA256:expectedSha
                                                         outSHA256:&actualSha
                                                       outSegments:&segCount
                                                          outError:&valErr]) {
                        TTCMLog(@"SB-DB", @"Rejected %@ payload: %@", isMirror ? @"mirror" : @"direct", valErr ?: @"invalid");
                        continue;
                    }

                    // If content matches active DB (e.g. direct fallback when meta.json failed)
                    if (currentSha.length == 64 && [actualSha caseInsensitiveCompare:currentSha] == NSOrderedSame) {
                        cfg.lastDBSyncTimestamp = [[NSDate date] timeIntervalSince1970];
                        message = @"База актуальна";
                        TTCMLog(@"SB-DB", @"Downloaded DB matches active SHA (%@)", [actualSha substringToIndex:12]);
                        break;
                    }

                    NSError *writeErr = nil;
                    if (![self writeAtomicallyData:dbData toPath:[self cachedDBPath] error:&writeErr]) {
                        TTCMLog(@"SB-DB", @"Atomic save failed: %@", writeErr.localizedDescription ?: @"io");
                        continue;
                    }

                    NSString *dateStr = remoteUpdatedAt;
                    if (dateStr.length == 0) {
                        NSISO8601DateFormatter *fmt = [[NSISO8601DateFormatter alloc] init];
                        dateStr = [fmt stringFromDate:[NSDate date]];
                    }

                    NSString *loadErr = nil;
                    if ([self loadDataIntoEngine:dbData source:@"cached" sha256:actualSha updatedDate:dateStr errorOut:&loadErr]) {
                        cfg.lastDBSyncTimestamp = [[NSDate date] timeIntervalSince1970];
                        cfg.lastDBSyncedSHA256 = actualSha;
                        cfg.lastDBSyncDateString = dateStr;
                        updated = YES;
                        message = [NSString stringWithFormat:@"База обновлена (%zu записей)", segCount];
                        break;
                    } else {
                        TTCMLog(@"SB-DB", @"Engine load failed after write: %@", loadErr ?: @"unknown");
                    }
                }
            }

            // Fail-safe mirror stopwords.json sync (only updates if user did not customize stopwords)
            if (mirrorBase.length > 0 && !cfg.sponsorBlockStopwordsCustomized) {
                NSURL *swURL = [NSURL URLWithString:[mirrorBase stringByAppendingString:@"/stopwords.json"]];
                NSInteger swStatus = 0;
                NSData *swData = [self fetchURL:swURL httpStatus:&swStatus error:nil];
                if (swData.length > 0) {
                    id swObj = [NSJSONSerialization JSONObjectWithData:swData options:0 error:nil];
                    NSArray *keywords = nil;
                    if ([swObj isKindOfClass:[NSDictionary class]] &&
                        [((NSDictionary *)swObj)[@"keywords"] isKindOfClass:[NSArray class]]) {
                        keywords = ((NSDictionary *)swObj)[@"keywords"];
                    } else if ([swObj isKindOfClass:[NSArray class]]) {
                        keywords = (NSArray *)swObj;
                    }
                    if (keywords.count > 0) {
                        cfg.sponsorBlockStopwords = keywords;
                        TTCMLog(@"SB-SUB", @"Synced %lu stopwords from mirror", (unsigned long)keywords.count);
                    }
                }
            }
        } @catch (NSException *ex) {
            TTCMLog(@"SB-DB", @"Exception during sync: %@", ex.reason ?: ex.name);
        }

        os_unfair_lock_lock(&self->_metaLock);
        self->_syncInProgress = NO;
        os_unfair_lock_unlock(&self->_metaLock);

        if (completion) {
            dispatch_async(dispatch_get_main_queue(), ^{
                completion(updated, message);
            });
        }
    });
}

#pragma mark - Analysis API

+ (sb::Strictness)configuredStrictness {
    NSString *s = [TTCMConfig shared].sponsorBlockStrictness;
    if ([s isEqualToString:@"loose"]) return sb::Strictness::Loose;
    if ([s isEqualToString:@"strict"]) return sb::Strictness::Strict;
    return sb::Strictness::Normal;
}

+ (NSArray<TTCMSBSkipInterval *> *)convertIntervals:(const std::vector<sb::SkipInterval> &)raw {
    if (raw.empty()) return @[];
    NSMutableArray<TTCMSBSkipInterval *> *out = [NSMutableArray arrayWithCapacity:raw.size()];
    for (const auto &iv : raw) {
        NSString *segId = [NSString stringWithUTF8String:iv.segmentId.c_str()] ?: @"";
        NSString *segName = [NSString stringWithUTF8String:iv.segmentName.c_str()] ?: @"";
        TTCMSBSkipInterval *item = [[TTCMSBSkipInterval alloc] initWithStartSec:iv.startSec
                                                                         endSec:iv.endSec
                                                                      segmentId:segId
                                                                    segmentName:segName
                                                                          votes:(NSInteger)iv.votes
                                                                        partial:iv.partial ? YES : NO];
        [out addObject:item];
    }
    return [out copy];
}

- (NSArray<TTCMSBSkipInterval *> *)analyzePcmInt16:(const int16_t *)samples
                                        frameCount:(size_t)frameCount
                                        sampleRate:(int32_t)sampleRate
                                          channels:(int32_t)channels {
    if (!samples || frameCount == 0 || sampleRate <= 0 || channels <= 0) return @[];
    // Wait briefly only for the <5ms initial local DB load (never blocks on network sync)
    if (!_engine.stats().loaded) {
        dispatch_group_wait(_initialLoadGroup, dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.0 * NSEC_PER_SEC)));
    }

    sb::Strictness strictness = [TTCMSBDatabaseManager configuredStrictness];
    bool retimed = [TTCMConfig shared].sponsorBlockRetimedEnabled ? true : false;
    std::vector<sb::SkipInterval> res = _engine.analyzePcmInt16(samples, frameCount, sampleRate, channels, strictness, retimed);
    return [TTCMSBDatabaseManager convertIntervals:res];
}

- (NSArray<TTCMSBSkipInterval *> *)analyzePcmFloat:(const float *)samples
                                        frameCount:(size_t)frameCount
                                        sampleRate:(int32_t)sampleRate
                                          channels:(int32_t)channels {
    if (!samples || frameCount == 0 || sampleRate <= 0 || channels <= 0) return @[];
    if (!_engine.stats().loaded) {
        dispatch_group_wait(_initialLoadGroup, dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.0 * NSEC_PER_SEC)));
    }

    sb::Strictness strictness = [TTCMSBDatabaseManager configuredStrictness];
    bool retimed = [TTCMConfig shared].sponsorBlockRetimedEnabled ? true : false;
    std::vector<sb::SkipInterval> res = _engine.analyzePcmFloat(samples, frameCount, sampleRate, channels, strictness, retimed);
    return [TTCMSBDatabaseManager convertIntervals:res];
}

- (TTCMSBDatabaseStatus *)currentStatus {
    sb::EngineStats st = _engine.stats();
    TTCMSBDatabaseStatus *status = [[TTCMSBDatabaseStatus alloc] init];
    status.loaded = st.loaded ? YES : NO;
    status.segmentCount = (NSUInteger)st.activeSegments;
    status.hashCount = (NSUInteger)st.indexedHashes;

    os_unfair_lock_lock(&_metaLock);
    status.source = _activeSource ?: @"none";
    status.sha256 = _activeSHA256;
    status.updatedDateString = _activeUpdatedDate;
    os_unfair_lock_unlock(&_metaLock);
    return status;
}

@end
