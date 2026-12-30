#import "TTCMSBAudioExtractor.h"
#import "TTCMSBDatabaseManager.h"
#import "../../TTCMLogger.h"

#import <AVFoundation/AVFoundation.h>
#import <CoreMedia/CoreMedia.h>
#import <objc/message.h>
#import <os/lock.h>

#include <atomic>
#include <cstdint>
#include <cstring>
#include <unistd.h>
#include <vector>

static const uint64_t kMaxCacheCopyBytes = 80ULL * 1024ULL * 1024ULL;
static const uint64_t kMaxDownloadBytes = 60ULL * 1024ULL * 1024ULL;
static const size_t kMaxPcmBufferBytes = 16ULL * 1024ULL * 1024ULL; // ~1000s @ 8kHz mono int16
static const NSTimeInterval kDownloadReqTimeout = 8.0;
static const NSTimeInterval kDownloadResTimeout = 20.0;

@implementation TTCMSBAudioExtractor {
    dispatch_queue_t _workQueue;
    NSURLSession *_downloadSession;
    os_unfair_lock _taskLock;
    NSURLSessionDownloadTask *_activeDownloadTask;
    std::atomic<uint64_t> _generation;
}

+ (instancetype)shared {
    static TTCMSBAudioExtractor *instance = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        instance = [[TTCMSBAudioExtractor alloc] init];
    });
    return instance;
}

- (instancetype)init {
    self = [super init];
    if (self) {
        dispatch_queue_attr_t attr = dispatch_queue_attr_make_with_qos_class(
            DISPATCH_QUEUE_SERIAL, QOS_CLASS_USER_INITIATED, 0);
        _workQueue = dispatch_queue_create("com.ttcustommod.sb.extractor", attr);
        _taskLock = OS_UNFAIR_LOCK_INIT;
        _generation.store(0, std::memory_order_relaxed);

        NSURLSessionConfiguration *cfg = [NSURLSessionConfiguration ephemeralSessionConfiguration];
        cfg.timeoutIntervalForRequest = kDownloadReqTimeout;
        cfg.timeoutIntervalForResource = kDownloadResTimeout;
        cfg.URLCache = nil;
        cfg.requestCachePolicy = NSURLRequestReloadIgnoringLocalCacheData;
        cfg.HTTPMaximumConnectionsPerHost = 2;
        _downloadSession = [NSURLSession sessionWithConfiguration:cfg];

        [self cleanupStaleTempFiles];
    }
    return self;
}

- (void)cleanupStaleTempFiles {
    dispatch_async(_workQueue, ^{
        NSFileManager *fm = [NSFileManager defaultManager];
        NSString *tmpDir = NSTemporaryDirectory();
        NSArray<NSString *> *items = [fm contentsOfDirectoryAtPath:tmpDir error:nil];
        for (NSString *name in items) {
            if ([name hasPrefix:@"ttcm_sb_"]) {
                [fm removeItemAtPath:[tmpDir stringByAppendingPathComponent:name] error:nil];
            }
        }
    });
}

- (void)cancelCurrentTask {
    _generation.fetch_add(1, std::memory_order_acq_rel);

    os_unfair_lock_lock(&_taskLock);
    NSURLSessionDownloadTask *task = _activeDownloadTask;
    _activeDownloadTask = nil;
    os_unfair_lock_unlock(&_taskLock);

    if (task) {
        [task cancel];
    }
}

- (BOOL)isCancelledForGeneration:(uint64_t)gen {
    return _generation.load(std::memory_order_acquire) != gen;
}

- (void)analyzeVideoSource:(TTCMSBVideoSource *)source
                completion:(TTCMSBAnalysisCompletion)completion {
    if (!source || source.awemeId.length == 0) return;

    uint64_t myGen = _generation.fetch_add(1, std::memory_order_acq_rel) + 1;

    // Immediately cancel any previous in-flight download so we free bandwidth & unblock workQueue
    os_unfair_lock_lock(&_taskLock);
    NSURLSessionDownloadTask *prevTask = _activeDownloadTask;
    _activeDownloadTask = nil;
    os_unfair_lock_unlock(&_taskLock);
    if (prevTask) {
        [prevTask cancel];
    }

    dispatch_async(_workQueue, ^{
        @autoreleasepool {
            if ([self isCancelledForGeneration:myGen]) return;

            NSArray<TTCMSBSkipInterval *> *intervals = nil;
            BOOL succeeded = NO;

            // Priority 1: Ready local player cache (TTVideoEngine / AVMDLDataLoader)
            NSString *cachePath = [self resolveReadyLocalCachePathForSource:source];
            if (cachePath.length > 0 && ![self isCancelledForGeneration:myGen]) {
                NSString *stagedPath = [self stageLocalFileForAVAssetReader:cachePath generation:myGen];
                if (stagedPath.length > 0) {
                    @try {
                        intervals = [self decodeAndAnalyzeLocalFile:stagedPath generation:myGen succeeded:&succeeded];
                        if (succeeded) {
                            TTCMLog(@"SB-EXT", @"[%@] Analyzed from local cache (%lu matches)",
                                    source.awemeId, (unsigned long)intervals.count);
                        }
                    } @finally {
                        unlink(stagedPath.fileSystemRepresentation);
                    }
                }
            }

            // Priority 2: Background download (audioBitrateModels first, then playURL fallback)
            if (!succeeded && ![self isCancelledForGeneration:myGen]) {
                intervals = [self downloadDecodeAndAnalyzeSource:source generation:myGen succeeded:&succeeded];
            }

            if ([self isCancelledForGeneration:myGen]) {
                return;
            }

            NSArray<TTCMSBSkipInterval *> *finalIntervals = intervals ?: @[];
            if (completion) {
                dispatch_async(dispatch_get_main_queue(), ^{
                    if (![self isCancelledForGeneration:myGen]) {
                        completion(source.awemeId, finalIntervals, succeeded);
                    }
                });
            }
        }
    });
}

#pragma mark - Priority 1: Local Player Cache Lookup

- (nullable NSString *)resolveReadyLocalCachePathForSource:(TTCMSBVideoSource *)source {
    NSFileManager *fm = [NSFileManager defaultManager];

    // 1a. Explicit local file paths from player/engine
    for (NSString *path in source.localFilePaths) {
        if (![path isKindOfClass:[NSString class]] || path.length == 0) continue;
        NSString *cleanPath = path;
        if ([cleanPath hasPrefix:@"file://"]) {
            NSURL *u = [NSURL URLWithString:cleanPath];
            cleanPath = u.path ?: cleanPath;
        }
        NSDictionary *attrs = [fm attributesOfItemAtPath:cleanPath error:nil];
        unsigned long long fileSize = [attrs fileSize];
        if (fileSize > 4096 && fileSize <= kMaxCacheCopyBytes) {
            return cleanPath;
        }
    }

    // 1b. Query TTVideoEngine +ls_getCacheFileInfoByKey:
    Class engineCls = NSClassFromString(@"TTVideoEngine");
    SEL cacheInfoSel = NSSelectorFromString(@"ls_getCacheFileInfoByKey:");
    if (engineCls && [engineCls respondsToSelector:cacheInfoSel]) {
        typedef id (*GetCacheInfoFn)(id, SEL, NSString *);
        GetCacheInfoFn getInfo = (GetCacheInfoFn)objc_msgSend;

        SEL pathSel = NSSelectorFromString(@"localFilePath");
        SEL finishedSel = NSSelectorFromString(@"isFinished");
        SEL mediaSizeSel = NSSelectorFromString(@"mediaSize");
        SEL maxEndSel = NSSelectorFromString(@"maxCacheEnd");

        for (NSString *key in source.cacheKeys) {
            if (![key isKindOfClass:[NSString class]] || key.length == 0) continue;
            id info = getInfo((id)engineCls, cacheInfoSel, key);
            if (!info) continue;

            NSString *localPath = nil;
            if ([info respondsToSelector:pathSel]) {
                localPath = ((id (*)(id, SEL))objc_msgSend)(info, pathSel);
            }
            if (![localPath isKindOfClass:[NSString class]] || localPath.length == 0) continue;

            BOOL isFinished = NO;
            if ([info respondsToSelector:finishedSel]) {
                isFinished = ((BOOL (*)(id, SEL))objc_msgSend)(info, finishedSel);
            }
            if (!isFinished && [info respondsToSelector:mediaSizeSel] && [info respondsToSelector:maxEndSel]) {
                long long mediaSize = ((long long (*)(id, SEL))objc_msgSend)(info, mediaSizeSel);
                long long maxEnd = ((long long (*)(id, SEL))objc_msgSend)(info, maxEndSel);
                if (mediaSize > 4096 && maxEnd >= mediaSize) {
                    isFinished = YES;
                }
            }
            if (!isFinished) continue;

            NSDictionary *attrs = [fm attributesOfItemAtPath:localPath error:nil];
            unsigned long long fileSize = [attrs fileSize];
            if (fileSize > 4096 && fileSize <= kMaxCacheCopyBytes) {
                return localPath;
            }
        }
    }

    return nil;
}

// Copies local cache file to an isolated .mp4 temp path so AVURLAsset accepts extensionless
// MDL cache files and never races with TikTok's cache eviction.
- (nullable NSString *)stageLocalFileForAVAssetReader:(NSString *)srcPath generation:(uint64_t)gen {
    NSString *ext = srcPath.pathExtension.lowercaseString;
    BOOL hasMediaExt = ([ext isEqualToString:@"mp4"] || [ext isEqualToString:@"m4a"] ||
                        [ext isEqualToString:@"mov"] || [ext isEqualToString:@"mp3"] ||
                        [ext isEqualToString:@"aac"] || [ext isEqualToString:@"wav"]);
    NSString *targetExt = hasMediaExt ? ext : @"mp4";
    NSString *dstName = [NSString stringWithFormat:@"ttcm_sb_cache_%llu.%@",
                         (unsigned long long)gen, targetExt];
    NSString *dstPath = [NSTemporaryDirectory() stringByAppendingPathComponent:dstName];

    NSFileManager *fm = [NSFileManager defaultManager];
    unlink(dstPath.fileSystemRepresentation);

    NSError *copyErr = nil;
    if (![fm copyItemAtPath:srcPath toPath:dstPath error:&copyErr]) {
        TTCMLog(@"SB-EXT", @"Local cache stage copy failed: %@", copyErr.localizedDescription ?: @"io");
        return nil;
    }
    return dstPath;
}

#pragma mark - Priority 2: Background Download Fallback

+ (BOOL)isUsableRemoteURLString:(NSString *)urlStr {
    if (![urlStr isKindOfClass:[NSString class]] || urlStr.length < 10) return NO;
    if (!([urlStr hasPrefix:@"https://"] || [urlStr hasPrefix:@"http://"])) return NO;
    NSURL *u = [NSURL URLWithString:urlStr];
    NSString *host = u.host.lowercaseString;
    if (host.length == 0) return NO;
    if ([host isEqualToString:@"127.0.0.1"] || [host isEqualToString:@"localhost"] || [host isEqualToString:@"::1"]) {
        return NO;
    }
    return YES;
}

- (nullable NSArray<TTCMSBSkipInterval *> *)downloadDecodeAndAnalyzeSource:(TTCMSBVideoSource *)source
                                                                generation:(uint64_t)gen
                                                                 succeeded:(BOOL *)outSucceeded {
    if (outSucceeded) *outSucceeded = NO;

    // Build prioritized candidates: audio-only URLs first (small payload), then fallback video URLs
    NSMutableArray<NSDictionary *> *candidates = [NSMutableArray array];
    NSMutableSet<NSString *> *seen = [NSMutableSet set];

    for (NSString *u in source.audioOnlyURLs) {
        if ([TTCMSBAudioExtractor isUsableRemoteURLString:u] && ![seen containsObject:u]) {
            [seen addObject:u];
            [candidates addObject:@{ @"url": u, @"ext": @"m4a", @"kind": @"audio" }];
            if (candidates.count >= 2) break;
        }
    }
    NSUInteger videoAdded = 0;
    for (NSString *u in source.videoURLs) {
        if ([TTCMSBAudioExtractor isUsableRemoteURLString:u] && ![seen containsObject:u]) {
            [seen addObject:u];
            [candidates addObject:@{ @"url": u, @"ext": @"mp4", @"kind": @"video" }];
            videoAdded++;
            if (videoAdded >= 2) break;
        }
    }

    for (NSDictionary *cand in candidates) {
        if ([self isCancelledForGeneration:gen]) return nil;

        NSString *urlStr = cand[@"url"];
        NSString *ext = cand[@"ext"];
        NSString *kind = cand[@"kind"];
        NSURL *url = [NSURL URLWithString:urlStr];
        if (!url) continue;

        NSString *downloadedPath = [self downloadURL:url extension:ext generation:gen];
        if (downloadedPath.length == 0) continue;

        NSArray<TTCMSBSkipInterval *> *intervals = nil;
        BOOL ok = NO;
        @try {
            if (![self isCancelledForGeneration:gen]) {
                intervals = [self decodeAndAnalyzeLocalFile:downloadedPath generation:gen succeeded:&ok];
            }
        } @finally {
            unlink(downloadedPath.fileSystemRepresentation);
        }

        if (ok) {
            if (outSucceeded) *outSucceeded = YES;
            TTCMLog(@"SB-EXT", @"[%@] Analyzed from %@ stream (%lu matches)",
                    source.awemeId, kind, (unsigned long)intervals.count);
            return intervals;
        }
    }

    return nil;
}

- (nullable NSString *)downloadURL:(NSURL *)url
                         extension:(NSString *)ext
                        generation:(uint64_t)gen {
    if ([self isCancelledForGeneration:gen]) return nil;

    NSMutableURLRequest *req = [NSMutableURLRequest requestWithURL:url
                                                       cachePolicy:NSURLRequestReloadIgnoringLocalCacheData
                                                   timeoutInterval:kDownloadReqTimeout];
    [req setValue:@"*/*" forHTTPHeaderField:@"Accept"];

    __block NSString *savedPath = nil;
    __block NSError *dlError = nil;
    __block NSInteger statusCode = 0;

    dispatch_semaphore_t sem = dispatch_semaphore_create(0);
    NSString *dstName = [NSString stringWithFormat:@"ttcm_sb_dl_%llu.%@",
                         (unsigned long long)gen, ext ?: @"mp4"];
    NSString *dstPath = [NSTemporaryDirectory() stringByAppendingPathComponent:dstName];

    NSURLSessionDownloadTask *task =
        [_downloadSession downloadTaskWithRequest:req
                                completionHandler:^(NSURL *location, NSURLResponse *response, NSError *error) {
            if ([response isKindOfClass:[NSHTTPURLResponse class]]) {
                statusCode = ((NSHTTPURLResponse *)response).statusCode;
            }
            dlError = error;

            if (!error && location && (statusCode == 200 || statusCode == 206) &&
                ![self isCancelledForGeneration:gen]) {
                NSFileManager *fm = [NSFileManager defaultManager];
                NSDictionary *attrs = [fm attributesOfItemAtPath:location.path error:nil];
                unsigned long long sz = [attrs fileSize];
                if (sz > 1024 && sz <= kMaxDownloadBytes) {
                    unlink(dstPath.fileSystemRepresentation);
                    if ([fm moveItemAtPath:location.path toPath:dstPath error:nil]) {
                        savedPath = dstPath;
                    }
                }
            }
            dispatch_semaphore_signal(sem);
        }];

    os_unfair_lock_lock(&_taskLock);
    if ([self isCancelledForGeneration:gen]) {
        os_unfair_lock_unlock(&_taskLock);
        [task cancel];
        return nil;
    }
    _activeDownloadTask = task;
    os_unfair_lock_unlock(&_taskLock);

    [task resume];

    dispatch_time_t waitUntil = dispatch_time(DISPATCH_TIME_NOW, (int64_t)((kDownloadResTimeout + 1.0) * NSEC_PER_SEC));
    if (dispatch_semaphore_wait(sem, waitUntil) != 0) {
        [task cancel];
    }

    os_unfair_lock_lock(&_taskLock);
    if (_activeDownloadTask == task) {
        _activeDownloadTask = nil;
    }
    os_unfair_lock_unlock(&_taskLock);

    if (!savedPath && ![self isCancelledForGeneration:gen]) {
        TTCMLog(@"SB-EXT", @"Download failed (status=%ld, err=%@)",
                (long)statusCode, dlError.localizedDescription ?: @"invalid_size");
    }
    return savedPath;
}

#pragma mark - AVAssetReader PCM Decode (8 kHz Mono Int16 Target)

- (nullable NSArray<TTCMSBSkipInterval *> *)decodeAndAnalyzeLocalFile:(NSString *)filePath
                                                           generation:(uint64_t)gen
                                                            succeeded:(BOOL *)outSucceeded {
    if (outSucceeded) *outSucceeded = NO;
    if ([self isCancelledForGeneration:gen]) return nil;

    NSURL *fileURL = [NSURL fileURLWithPath:filePath];
    AVURLAsset *asset = [AVURLAsset URLAssetWithURL:fileURL
                                            options:@{ AVURLAssetPreferPreciseDurationAndTimingKey: @NO }];

#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
    NSArray<AVAssetTrack *> *audioTracks = [asset tracksWithMediaType:AVMediaTypeAudio];
#pragma clang diagnostic pop

    AVAssetTrack *audioTrack = audioTracks.firstObject;
    if (!audioTrack) {
        return nil;
    }

    NSError *readerErr = nil;
    AVAssetReader *reader = [[AVAssetReader alloc] initWithAsset:asset error:&readerErr];
    if (!reader || readerErr) {
        TTCMLog(@"SB-EXT", @"AVAssetReader init failed: %@", readerErr.localizedDescription ?: @"unknown");
        return nil;
    }

    // Request hardware/CoreAudio conversion straight to MidTano's exact 8000 Hz mono 16-bit PCM
    NSDictionary *outputSettings = @{
        AVFormatIDKey: @(kAudioFormatLinearPCM),
        AVSampleRateKey: @(8000.0),
        AVNumberOfChannelsKey: @(1),
        AVLinearPCMBitDepthKey: @(16),
        AVLinearPCMIsFloatKey: @NO,
        AVLinearPCMIsBigEndianKey: @NO,
        AVLinearPCMIsNonInterleaved: @NO,
    };

    AVAssetReaderTrackOutput *output =
        [[AVAssetReaderTrackOutput alloc] initWithTrack:audioTrack outputSettings:outputSettings];
    output.alwaysCopiesSampleData = NO;

    if (![reader canAddOutput:output]) {
        return nil;
    }
    [reader addOutput:output];

    if (![reader startReading]) {
        TTCMLog(@"SB-EXT", @"AVAssetReader startReading failed: %@", reader.error.localizedDescription ?: @"unknown");
        return nil;
    }

    std::vector<uint8_t> pcmBytes;
    pcmBytes.reserve(8000 * 2 * 30); // ~30s initial reserve (~480 KB)

    int32_t actualSampleRate = 8000;
    int32_t actualChannels = 1;
    BOOL actualIsFloat = NO;
    uint32_t actualBitsPerChannel = 16;
    BOOL inspectedFormat = NO;

    while (reader.status == AVAssetReaderStatusReading) {
        if ([self isCancelledForGeneration:gen]) {
            [reader cancelReading];
            return nil;
        }

        CMSampleBufferRef sampleBuffer = [output copyNextSampleBuffer];
        if (!sampleBuffer) break;

        if (!inspectedFormat) {
            CMFormatDescriptionRef fmt = CMSampleBufferGetFormatDescription(sampleBuffer);
            if (fmt) {
                const AudioStreamBasicDescription *asbd = CMAudioFormatDescriptionGetStreamBasicDescription(fmt);
                if (asbd && asbd->mSampleRate > 0 && asbd->mChannelsPerFrame > 0) {
                    actualSampleRate = (int32_t)(asbd->mSampleRate + 0.5);
                    actualChannels = (int32_t)asbd->mChannelsPerFrame;
                    actualIsFloat = (asbd->mFormatFlags & kAudioFormatFlagIsFloat) != 0;
                    actualBitsPerChannel = asbd->mBitsPerChannel;
                    inspectedFormat = YES;
                }
            }
        }

        CMBlockBufferRef blockBuffer = CMSampleBufferGetDataBuffer(sampleBuffer);
        if (blockBuffer) {
            size_t len = CMBlockBufferGetDataLength(blockBuffer);
            if (len > 0) {
                size_t remainingCap = (pcmBytes.size() < kMaxPcmBufferBytes) ? (kMaxPcmBufferBytes - pcmBytes.size()) : 0;
                size_t toCopy = (len < remainingCap) ? len : remainingCap;
                if (toCopy > 0) {
                    size_t oldSize = pcmBytes.size();
                    pcmBytes.resize(oldSize + toCopy);
                    OSStatus st = CMBlockBufferCopyDataBytes(blockBuffer, 0, toCopy, pcmBytes.data() + oldSize);
                    if (st != kCMBlockBufferNoErr) {
                        pcmBytes.resize(oldSize);
                    }
                }
            }
        }

        CFRelease(sampleBuffer);

        if (pcmBytes.size() >= kMaxPcmBufferBytes) {
            [reader cancelReading];
            break;
        }
    }

    if ([self isCancelledForGeneration:gen]) {
        return nil;
    }

    if (pcmBytes.empty()) {
        return nil;
    }

    NSArray<TTCMSBSkipInterval *> *intervals = @[];
    if (actualIsFloat && actualBitsPerChannel == 32) {
        size_t bytesPerFrame = (size_t)actualChannels * sizeof(float);
        size_t frameCount = pcmBytes.size() / bytesPerFrame;
        if (frameCount > 0) {
            intervals = [[TTCMSBDatabaseManager shared] analyzePcmFloat:(const float *)pcmBytes.data()
                                                             frameCount:frameCount
                                                             sampleRate:actualSampleRate
                                                               channels:actualChannels];
            if (outSucceeded) *outSucceeded = YES;
        }
    } else if (!actualIsFloat && actualBitsPerChannel == 16) {
        size_t bytesPerFrame = (size_t)actualChannels * sizeof(int16_t);
        size_t frameCount = pcmBytes.size() / bytesPerFrame;
        if (frameCount > 0) {
            intervals = [[TTCMSBDatabaseManager shared] analyzePcmInt16:(const int16_t *)pcmBytes.data()
                                                             frameCount:frameCount
                                                             sampleRate:actualSampleRate
                                                               channels:actualChannels];
            if (outSucceeded) *outSucceeded = YES;
        }
    } else {
        TTCMLog(@"SB-EXT", @"Unsupported decoded PCM format: float=%d bits=%u sr=%d ch=%d",
                actualIsFloat ? 1 : 0, actualBitsPerChannel, actualSampleRate, actualChannels);
    }

    return intervals;
}

@end
