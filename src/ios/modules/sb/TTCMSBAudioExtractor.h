/*
 * TTCustomMod - Module 1 (SponsorBlock) Audio Extractor & Analyzer
 * - Strictly operates AVAssetReader on local file:// URLs only
 * - Priority 1: ready local player cache (TTVideoEngine / AVMDLDataLoader)
 * - Priority 2: lightweight background download (audioBitrateModels -> playURL) into NSTemporaryDirectory()
 * - Decodes directly to 8000 Hz mono 16-bit LinearPCM via CoreAudio (with automatic sb_pcm fallback)
 * - Supports immediate cancellation on rapid video swipe and deletes temp files right after decode
 */
#pragma once

#import <Foundation/Foundation.h>
#import "TTCMSBTypes.h"

NS_ASSUME_NONNULL_BEGIN

typedef void (^TTCMSBAnalysisCompletion)(NSString *awemeId,
                                         NSArray<TTCMSBSkipInterval *> *intervals,
                                         BOOL succeeded);

@interface TTCMSBAudioExtractor : NSObject

+ (instancetype)shared;

// Cancels any in-flight download or decode, then extracts & analyzes audio on a background queue.
// Completion is invoked on the main queue ONLY if this request was not superseded by a newer video.
- (void)analyzeVideoSource:(TTCMSBVideoSource *)source
                completion:(TTCMSBAnalysisCompletion)completion;

// Immediately cancels any ongoing download or decode task.
- (void)cancelCurrentTask;

@end

NS_ASSUME_NONNULL_END
