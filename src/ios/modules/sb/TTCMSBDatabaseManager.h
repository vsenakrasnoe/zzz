/*
 * TTCustomMod - Module 1 (SponsorBlock) Database Manager
 * - Instant offline start via built-in embedded MADB snapshot fallback
 * - Fail-safe background auto-update every 24h from public GitHub mirror (<= 5s timeout)
 * - Direct MidTano CDN fallback, strict MADB + SHA-256 + parser validation, atomic file swap
 * - Offline manual import API for Stage 4 settings UI
 */
#pragma once

#import <Foundation/Foundation.h>
#include <stddef.h>
#include <stdint.h>
#import "TTCMSBTypes.h"

NS_ASSUME_NONNULL_BEGIN

@interface TTCMSBDatabaseStatus : NSObject
@property (nonatomic, assign, readonly) BOOL loaded;
@property (nonatomic, copy, readonly) NSString *source;       // @"cached", @"embedded", @"imported", @"none"
@property (nonatomic, assign, readonly) NSUInteger segmentCount;
@property (nonatomic, assign, readonly) NSUInteger hashCount;
@property (nonatomic, copy, readonly, nullable) NSString *sha256;
@property (nonatomic, copy, readonly, nullable) NSString *updatedDateString;
@end

@interface TTCMSBDatabaseManager : NSObject

+ (instancetype)shared;

// Loads cached DB (or embedded fallback) off the main thread, then triggers 24h auto-sync if due.
- (void)bootstrapAndAutoSyncIfNeeded;

// Triggers manual sync immediately (used by Settings UI or auto-sync).
- (void)syncNowWithCompletion:(nullable void (^)(BOOL updated, NSString *statusMessage))completion;

// Imports a local MADB db.bin file selected by the user (validates & atomically replaces cache).
- (BOOL)importDatabaseFromFileURL:(NSURL *)fileURL error:(NSError * _Nullable * _Nullable)errorOut;

// Thread-safe PCM analysis against the active in-memory SponsorBlock index.
- (NSArray<TTCMSBSkipInterval *> *)analyzePcmInt16:(const int16_t *)samples
                                        frameCount:(size_t)frameCount
                                        sampleRate:(int32_t)sampleRate
                                          channels:(int32_t)channels;

- (NSArray<TTCMSBSkipInterval *> *)analyzePcmFloat:(const float *)samples
                                        frameCount:(size_t)frameCount
                                        sampleRate:(int32_t)sampleRate
                                          channels:(int32_t)channels;

- (TTCMSBDatabaseStatus *)currentStatus;

@end

NS_ASSUME_NONNULL_END
