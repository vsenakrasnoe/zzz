/*
 * TTCustomMod - Module 1 (SponsorBlock) Skip Controller
 * - Tracks the active playing video (TTKMediaVideoPlayerController / TTVideoEngine)
 * - Bounded in-memory interval cache keyed by awemeId (zero recomputation on video loops)
 * - Lightweight main-queue dispatch timer (avoids overwriting TTVideoEngine's singular timeObserver)
 * - Instant seek past matched sponsor segments with anti-bounce cooldown, loop reset, and toast
 */
#pragma once

#import <Foundation/Foundation.h>
#import "TTCMSBTypes.h"

NS_ASSUME_NONNULL_BEGIN

@interface TTCMSBSkipController : NSObject

+ (instancetype)shared;

// Called when a video begins playback on TTKMediaVideoPlayerController or TTVideoEngine.
- (void)handlePlaybackStartWithSource:(TTCMSBVideoSource *)source
                     playerController:(nullable id)playerController
                               engine:(nullable id)engine;

// Called when a player pauses, stops, or leaves screen. Only affects tracking if it matches active player.
- (void)handlePlaybackStopForObject:(nullable id)playerOrEngine;

// Live subtitle backup callback from TTKMediaSubtitleController when a stopword appears in real time.
- (void)handleLiveSubtitleMatchAtPtsMs:(int64_t)ptsMs
                            durationMs:(int64_t)durationMs
                        matchedKeyword:(NSString *)keyword
                                engine:(nullable id)engine;

// Clears cached interval analysis results (e.g. after DB update or settings change).
- (void)clearIntervalCache;

@end

NS_ASSUME_NONNULL_END
