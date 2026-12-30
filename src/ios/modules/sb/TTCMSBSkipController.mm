#import "TTCMSBSkipController.h"
#import "TTCMSBAudioExtractor.h"
#import "TTCMSBSubtitleAnalyzer.h"
#import "../../TTCMConfig.h"
#import "../../TTCMLogger.h"
#import "../../TTCMToast.h"

#import <QuartzCore/QuartzCore.h>
#import <objc/message.h>
#include <cmath>

static const NSUInteger kMaxCachedVideos = 250;
static const uint64_t kPollIntervalMs = 120;
static const CFTimeInterval kSkipCooldownSec = 0.45;

@implementation TTCMSBSkipController {
    NSString *_currentAwemeId;
    __weak id _currentPlayerController;
    __weak id _currentEngine;

    NSArray<TTCMSBSkipInterval *> *_activeIntervals;
    NSMutableIndexSet *_skippedIndices;
    double _lastObservedTime;
    CFTimeInterval _lastSkipTimestamp;
    BOOL _isPlaying;

    dispatch_source_t _pollTimer;
    BOOL _timerRunning;

    NSMutableDictionary<NSString *, NSArray<TTCMSBSkipInterval *> *> *_intervalCache;
    NSMutableArray<NSString *> *_cacheOrder;
    NSString *_inFlightAwemeId;
}

+ (instancetype)shared {
    static TTCMSBSkipController *instance = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        instance = [[TTCMSBSkipController alloc] init];
    });
    return instance;
}

- (instancetype)init {
    self = [super init];
    if (self) {
        _skippedIndices = [NSMutableIndexSet indexSet];
        _intervalCache = [NSMutableDictionary dictionary];
        _cacheOrder = [NSMutableArray array];
        [[NSNotificationCenter defaultCenter] addObserver:self
                                                 selector:@selector(clearIntervalCache)
                                                     name:@"TTCMSBDatabaseDidUpdateNotification"
                                                   object:nil];
    }
    return self;
}

#pragma mark - Public Lifecycle Entry Points

- (void)handlePlaybackStartWithSource:(TTCMSBVideoSource *)source
                     playerController:(nullable id)playerController
                               engine:(nullable id)engine {
    if (![TTCMConfig shared].sponsorBlockEnabled) return;
    if (!source || source.awemeId.length == 0) return;

    dispatch_block_t work = ^{
        BOOL sameVideo = (self->_currentAwemeId && [self->_currentAwemeId isEqualToString:source.awemeId]);

        if (playerController) self->_currentPlayerController = playerController;
        if (engine) self->_currentEngine = engine;
        self->_isPlaying = YES;

        if (!sameVideo) {
            self->_currentAwemeId = [source.awemeId copy];
            self->_activeIntervals = nil;
            [self->_skippedIndices removeAllIndexes];
            self->_lastObservedTime = 0.0;
            self->_lastSkipTimestamp = 0.0;
            [self stopPollingTimer];

            // Cancel previous video's background extraction & subtitle analysis immediately on swipe
            if (![self->_inFlightAwemeId isEqualToString:source.awemeId]) {
                [[TTCMSBAudioExtractor shared] cancelCurrentTask];
                [[TTCMSBSubtitleAnalyzer shared] cancelCurrentTask];
                self->_inFlightAwemeId = nil;
            }
        }

        // Check in-memory cache first (covers looping & revisiting videos with 0 work)
        NSArray<TTCMSBSkipInterval *> *cached = self->_intervalCache[source.awemeId];
        if (cached) {
            self->_activeIntervals = cached;
            if (cached.count > 0) {
                [self startPollingTimerIfNeeded];
                [self pollPlaybackTime];
            }
            return;
        }

        // Avoid kicking off duplicate extraction when both playerController & engine call -play
        if ([self->_inFlightAwemeId isEqualToString:source.awemeId]) {
            return;
        }

        // Ensure we have at least one cache path/key, remote URL, or subtitle URL before running
        if (source.localFilePaths.count == 0 &&
            source.cacheKeys.count == 0 &&
            source.audioOnlyURLs.count == 0 &&
            source.videoURLs.count == 0 &&
            source.subtitleURLs.count == 0) {
            return;
        }

        self->_inFlightAwemeId = [source.awemeId copy];
        __weak __typeof__(self) weakSelf = self;

        // 1. Audio fingerprint analysis (primary core)
        if (source.localFilePaths.count > 0 || source.cacheKeys.count > 0 ||
            source.audioOnlyURLs.count > 0 || source.videoURLs.count > 0) {
            [[TTCMSBAudioExtractor shared] analyzeVideoSource:source
                                                   completion:^(NSString *awemeId,
                                                                NSArray<TTCMSBSkipInterval *> *intervals,
                                                                BOOL succeeded) {
                TTCMSBSkipController *strongSelf = weakSelf;
                if (!strongSelf) return;

                if ([strongSelf->_inFlightAwemeId isEqualToString:awemeId]) {
                    strongSelf->_inFlightAwemeId = nil;
                }

                if (succeeded) {
                    [strongSelf mergeAndActivateIntervals:intervals forAwemeId:awemeId cacheEmpty:YES];
                }
            }];
        } else {
            self->_inFlightAwemeId = nil;
        }

        // 2. Subtitle stopword fallback (runs concurrently & merges with audio results)
        if ([TTCMConfig shared].sponsorBlockSubtitlesEnabled && source.subtitleURLs.count > 0) {
            [[TTCMSBSubtitleAnalyzer shared] analyzeSubtitlesForAwemeId:source.awemeId
                                                           subtitleURLs:source.subtitleURLs
                                                             completion:^(NSString *awemeId,
                                                                          NSArray<TTCMSBSkipInterval *> *subIntervals) {
                TTCMSBSkipController *strongSelf = weakSelf;
                if (!strongSelf || subIntervals.count == 0) return;
                [strongSelf mergeAndActivateIntervals:subIntervals forAwemeId:awemeId cacheEmpty:NO];
            }];
        }
    };

    if ([NSThread isMainThread]) {
        work();
    } else {
        dispatch_async(dispatch_get_main_queue(), work);
    }
}

- (void)handlePlaybackStopForObject:(nullable id)playerOrEngine {
    if (!playerOrEngine) return;

    dispatch_block_t work = ^{
        BOOL matchesPlayer = (self->_currentPlayerController != nil && self->_currentPlayerController == playerOrEngine);
        BOOL matchesEngine = (self->_currentEngine != nil && self->_currentEngine == playerOrEngine);
        if (!matchesPlayer && !matchesEngine) {
            // Ignore pause/stop from recycled or preloaded offscreen cells
            return;
        }
        self->_isPlaying = NO;
        [self stopPollingTimer];
    };

    if ([NSThread isMainThread]) {
        work();
    } else {
        dispatch_async(dispatch_get_main_queue(), work);
    }
}

- (void)clearIntervalCache {
    dispatch_block_t work = ^{
        [self->_intervalCache removeAllObjects];
        [self->_cacheOrder removeAllObjects];
    };
    if ([NSThread isMainThread]) {
        work();
    } else {
        dispatch_async(dispatch_get_main_queue(), work);
    }
}

+ (NSArray<TTCMSBSkipInterval *> *)coalesceIntervals:(NSArray<TTCMSBSkipInterval *> *)combined {
    if (combined.count <= 1) return combined ?: @[];
    NSArray<TTCMSBSkipInterval *> *sorted =
        [combined sortedArrayUsingComparator:^NSComparisonResult(TTCMSBSkipInterval *a, TTCMSBSkipInterval *b) {
            if (a.startSec < b.startSec) return NSOrderedAscending;
            if (a.startSec > b.startSec) return NSOrderedDescending;
            return NSOrderedSame;
        }];

    NSMutableArray<TTCMSBSkipInterval *> *merged = [NSMutableArray arrayWithCapacity:sorted.count];
    for (TTCMSBSkipInterval *iv in sorted) {
        TTCMSBSkipInterval *last = merged.lastObject;
        if (last && iv.startSec <= last.endSec + 0.5) {
            double newEnd = MAX(last.endSec, iv.endSec);
            // Prefer audio-fingerprint metadata over subtitle metadata when overlapping
            BOOL preferCurrent = ([last.segmentId isEqualToString:@"subtitle"] && ![iv.segmentId isEqualToString:@"subtitle"]);
            TTCMSBSkipInterval *pick = preferCurrent ? iv : last;
            TTCMSBSkipInterval *combinedIv = [[TTCMSBSkipInterval alloc] initWithStartSec:last.startSec
                                                                                   endSec:newEnd
                                                                                segmentId:pick.segmentId
                                                                              segmentName:pick.segmentName
                                                                                    votes:MAX(last.votes, iv.votes)
                                                                                  partial:last.partial && iv.partial];
            merged[merged.count - 1] = combinedIv;
        } else {
            [merged addObject:iv];
        }
    }
    return [merged copy];
}

- (void)mergeAndActivateIntervals:(NSArray<TTCMSBSkipInterval *> *)incoming
                       forAwemeId:(NSString *)awemeId
                       cacheEmpty:(BOOL)cacheEmpty {
    if (awemeId.length == 0) return;
    NSArray<TTCMSBSkipInterval *> *existing = _intervalCache[awemeId];
    if (!existing && incoming.count == 0 && !cacheEmpty) {
        return;
    }

    NSMutableArray<TTCMSBSkipInterval *> *combined = [NSMutableArray array];
    if (existing.count > 0) [combined addObjectsFromArray:existing];
    if (incoming.count > 0) [combined addObjectsFromArray:incoming];
    NSArray<TTCMSBSkipInterval *> *merged = [TTCMSBSkipController coalesceIntervals:combined];

    [self storeIntervals:merged forAwemeId:awemeId];
    if ([_currentAwemeId isEqualToString:awemeId]) {
        _activeIntervals = merged;
        [_skippedIndices removeAllIndexes];
        if (_isPlaying && merged.count > 0) {
            [self startPollingTimerIfNeeded];
            [self pollPlaybackTime];
        }
    }
}

- (void)handleLiveSubtitleMatchAtPtsMs:(int64_t)ptsMs
                            durationMs:(int64_t)durationMs
                        matchedKeyword:(NSString *)keyword
                                engine:(nullable id)engine {
    if (![TTCMConfig shared].sponsorBlockEnabled || ![TTCMConfig shared].sponsorBlockSubtitlesEnabled) return;
    dispatch_async(dispatch_get_main_queue(), ^{
        if (!self->_isPlaying) return;
        if (engine && self->_currentEngine && engine != self->_currentEngine) return;

        CFTimeInterval now = CACurrentMediaTime();
        if ((now - self->_lastSkipTimestamp) < kSkipCooldownSec) return;

        double cur = 0.0, dur = 0.0;
        if (![self readPlaybackTime:&cur duration:&dur]) return;

        double startSec = (ptsMs > 0) ? ((double)ptsMs / 1000.0) : cur;
        double endSec = (durationMs > 0) ? (startSec + (double)durationMs / 1000.0 + 0.25) : (cur + 2.0);
        if (endSec < cur + 1.2) endSec = cur + 1.5;
        if (dur > 0.5 && endSec >= dur - 0.30) {
            endSec = MAX(0.0, dur - 0.25);
        }
        if (endSec <= cur + 0.2) return;

        self->_lastSkipTimestamp = now;
        self->_lastObservedTime = endSec;
        if ([self seekToTime:endSec]) {
            TTCMLog(@"SB-SUB", @"[%@] Live subtitle skip (kw=%@) %.2fs -> %.2fs",
                    self->_currentAwemeId ?: @"?", keyword ?: @"?", cur, endSec);
            if ([TTCMConfig shared].sponsorBlockShowSkipToast) {
                NSString *toast = [NSString stringWithFormat:@"Пропущено (субт.): %@ → %@",
                                   [TTCMSBSkipController formatTimestamp:cur],
                                   [TTCMSBSkipController formatTimestamp:endSec]];
                [TTCMToast showText:toast duration:1.3];
            }
        }
    });
}

#pragma mark - Bounded LRU Interval Cache

- (void)storeIntervals:(NSArray<TTCMSBSkipInterval *> *)intervals forAwemeId:(NSString *)awemeId {
    if (awemeId.length == 0) return;
    if (!_intervalCache[awemeId]) {
        [_cacheOrder addObject:awemeId];
    }
    _intervalCache[awemeId] = intervals ?: @[];

    while (_cacheOrder.count > kMaxCachedVideos) {
        NSString *evict = _cacheOrder.firstObject;
        [_cacheOrder removeObjectAtIndex:0];
        if (evict) [_intervalCache removeObjectForKey:evict];
    }
}

#pragma mark - Lightweight Polling Timer (No TTVideoEngine Observer Conflict)

- (void)startPollingTimerIfNeeded {
    if (_timerRunning || !_isPlaying || _activeIntervals.count == 0) return;

    if (!_pollTimer) {
        _pollTimer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, dispatch_get_main_queue());
        dispatch_source_set_timer(_pollTimer,
                                  dispatch_time(DISPATCH_TIME_NOW, (int64_t)(kPollIntervalMs * NSEC_PER_MSEC)),
                                  kPollIntervalMs * NSEC_PER_MSEC,
                                  25 * NSEC_PER_MSEC);
        __weak __typeof__(self) weakSelf = self;
        dispatch_source_set_event_handler(_pollTimer, ^{
            [weakSelf pollPlaybackTime];
        });
    }

    _timerRunning = YES;
    dispatch_resume(_pollTimer);
}

- (void)stopPollingTimer {
    if (_pollTimer && _timerRunning) {
        _timerRunning = NO;
        dispatch_suspend(_pollTimer);
    }
}

#pragma mark - Player Reading & Seeking

- (BOOL)readPlaybackTime:(double *)outTime duration:(double *)outDuration {
    id player = _currentPlayerController;
    id engine = _currentEngine;
    if (!player && !engine) return NO;

    // Avoid issuing overlapping seeks while TTVideoEngine is mid-seek
    if (engine) {
        SEL seekingSel = NSSelectorFromString(@"isSeeking");
        if ([engine respondsToSelector:seekingSel]) {
            BOOL seeking = ((BOOL (*)(id, SEL))objc_msgSend)(engine, seekingSel);
            if (seeking) return NO;
        }
    }

    SEL timeSel = NSSelectorFromString(@"currentPlaybackTime");
    SEL durSel = NSSelectorFromString(@"duration");

    double cur = -1.0;
    double dur = 0.0;

    if (player && [player respondsToSelector:timeSel]) {
        cur = ((double (*)(id, SEL))objc_msgSend)(player, timeSel);
        if ([player respondsToSelector:durSel]) {
            dur = ((double (*)(id, SEL))objc_msgSend)(player, durSel);
        }
    } else if (engine && [engine respondsToSelector:timeSel]) {
        cur = ((double (*)(id, SEL))objc_msgSend)(engine, timeSel);
        if ([engine respondsToSelector:durSel]) {
            dur = ((double (*)(id, SEL))objc_msgSend)(engine, durSel);
        }
    }

    if (dur <= 0.0 && engine && [engine respondsToSelector:durSel]) {
        dur = ((double (*)(id, SEL))objc_msgSend)(engine, durSel);
    }

    if (std::isnan(cur) || std::isinf(cur) || cur < 0.0) return NO;
    if (std::isnan(dur) || std::isinf(dur) || dur < 0.0) dur = 0.0;

    if (outTime) *outTime = cur;
    if (outDuration) *outDuration = dur;
    return YES;
}

- (BOOL)seekToTime:(double)targetSec {
    id player = _currentPlayerController;
    id engine = _currentEngine;

    // Prefer TTKMediaVideoPlayerController so scrubber UI & captions remain in sync
    SEL vcSeekSel = NSSelectorFromString(@"seekToTime:completion:");
    if (player && [player respondsToSelector:vcSeekSel]) {
        typedef void (*SeekFn)(id, SEL, double, void (^)(BOOL));
        ((SeekFn)objc_msgSend)(player, vcSeekSel, targetSec, nil);
        return YES;
    }

    SEL engSeekSel = NSSelectorFromString(@"setCurrentPlaybackTime:complete:");
    if (engine && [engine respondsToSelector:engSeekSel]) {
        typedef void (*EngSeekFn)(id, SEL, double, void (^)(BOOL));
        ((EngSeekFn)objc_msgSend)(engine, engSeekSel, targetSec, nil);
        return YES;
    }

    return NO;
}

+ (NSString *)formatTimestamp:(double)seconds {
    int total = (int)std::lround(seconds < 0.0 ? 0.0 : seconds);
    int mins = total / 60;
    int secs = total % 60;
    return [NSString stringWithFormat:@"%d:%02d", mins, secs];
}

- (void)pollPlaybackTime {
    if (![TTCMConfig shared].sponsorBlockEnabled || !_isPlaying || _activeIntervals.count == 0) {
        [self stopPollingTimer];
        return;
    }

    double cur = 0.0;
    double dur = 0.0;
    if (![self readPlaybackTime:&cur duration:&dur]) {
        if (!_currentPlayerController && !_currentEngine) {
            [self stopPollingTimer];
        }
        return;
    }

    // Detect loop wraparound or user scrubbing backward to reset skipped markers
    if (cur + 1.0 < _lastObservedTime) {
        [_skippedIndices removeAllIndexes];
    } else {
        [_activeIntervals enumerateObjectsUsingBlock:^(TTCMSBSkipInterval *iv, NSUInteger idx, BOOL *stop) {
            (void)stop;
            if ([self->_skippedIndices containsIndex:idx] && cur < iv.startSec - 0.6) {
                [self->_skippedIndices removeIndex:idx];
            }
        }];
    }
    _lastObservedTime = cur;

    CFTimeInterval now = CACurrentMediaTime();
    if ((now - _lastSkipTimestamp) < kSkipCooldownSec) {
        return;
    }

    for (NSUInteger i = 0; i < _activeIntervals.count; i++) {
        if ([_skippedIndices containsIndex:i]) continue;

        TTCMSBSkipInterval *iv = _activeIntervals[i];
        if (cur >= (iv.startSec - 0.08) && cur < (iv.endSec - 0.15)) {
            double targetSec = iv.endSec;
            if (dur > 0.5 && targetSec >= (dur - 0.30)) {
                targetSec = dur - 0.25;
                if (targetSec < 0.0) targetSec = 0.0;
            }

            if (targetSec <= cur + 0.15) {
                [_skippedIndices addIndex:i];
                continue;
            }

            [_skippedIndices addIndex:i];
            _lastSkipTimestamp = now;
            _lastObservedTime = targetSec;

            if ([self seekToTime:targetSec]) {
                TTCMLog(@"SB-SKIP", @"[%@] Skipped %.2fs -> %.2fs (seg=%@ votes=%ld)",
                        _currentAwemeId ?: @"?", iv.startSec, targetSec,
                        iv.segmentName ?: @"", (long)iv.votes);

                if ([TTCMConfig shared].sponsorBlockShowSkipToast) {
                    NSString *toast = [NSString stringWithFormat:@"Пропущено: %@ → %@",
                                       [TTCMSBSkipController formatTimestamp:iv.startSec],
                                       [TTCMSBSkipController formatTimestamp:iv.endSec]];
                    [TTCMToast showText:toast duration:1.3];
                }
            }
            break;
        }
    }
}

@end
