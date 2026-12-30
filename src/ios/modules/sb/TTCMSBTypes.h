/*
 * TTCustomMod - Module 1 (SponsorBlock) Shared Objective-C Models
 */
#pragma once

#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

@interface TTCMSBSkipInterval : NSObject

@property (nonatomic, assign, readonly) double startSec;
@property (nonatomic, assign, readonly) double endSec;
@property (nonatomic, copy, readonly) NSString *segmentId;
@property (nonatomic, copy, readonly) NSString *segmentName;
@property (nonatomic, assign, readonly) NSInteger votes;
@property (nonatomic, assign, readonly) BOOL partial;

- (instancetype)initWithStartSec:(double)startSec
                          endSec:(double)endSec
                       segmentId:(NSString *)segmentId
                     segmentName:(NSString *)segmentName
                           votes:(NSInteger)votes
                         partial:(BOOL)partial;

@end

@interface TTCMSBVideoSource : NSObject

@property (nonatomic, copy) NSString *awemeId;
@property (nonatomic, copy) NSArray<NSString *> *localFilePaths;
@property (nonatomic, copy) NSArray<NSString *> *cacheKeys;
@property (nonatomic, copy) NSArray<NSString *> *audioOnlyURLs;
@property (nonatomic, copy) NSArray<NSString *> *videoURLs;
@property (nonatomic, copy) NSArray<NSString *> *subtitleURLs;

@end

NS_ASSUME_NONNULL_END
