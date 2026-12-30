/*
 * TTCustomMod - Module 1/5: SponsorBlock Subtitle Fallback Analyzer
 * - Fetches timed captions (WebVTT / SRT / TikTok JSON) off the main thread
 * - Matches cue text against configurable stopwords (local + GitHub mirror stopwords.json)
 * - Cancels immediately on rapid video swipe
 */
#pragma once

#import <Foundation/Foundation.h>
#import "TTCMSBTypes.h"

NS_ASSUME_NONNULL_BEGIN

typedef void (^TTCMSBSubtitleCompletion)(NSString *awemeId,
                                         NSArray<TTCMSBSkipInterval *> *intervals);

@interface TTCMSBSubtitleAnalyzer : NSObject

+ (instancetype)shared;

// Cancels any previous subtitle fetch and scans subtitleURLs in background.
// Calls completion on main queue ONLY if request is still active.
- (void)analyzeSubtitlesForAwemeId:(NSString *)awemeId
                      subtitleURLs:(NSArray<NSString *> *)subtitleURLs
                        completion:(TTCMSBSubtitleCompletion)completion;

// Immediately cancels any ongoing subtitle fetch/parse task.
- (void)cancelCurrentTask;

// Checks a single live caption string against active stopwords; returns matched keyword or nil.
+ (nullable NSString *)matchedStopwordInText:(NSString *)text;

@end

NS_ASSUME_NONNULL_END
