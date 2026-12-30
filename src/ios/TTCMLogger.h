/*
 * TTCustomMod - Thread-safe Ring-Buffer Diagnostic Logger
 * Allows copying recent events/errors directly on iPhone without a Mac.
 */
#pragma once

#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

@interface TTCMLogger : NSObject

+ (instancetype)shared;

- (void)logTag:(NSString *)tag format:(NSString *)format, ... NS_FORMAT_FUNCTION(2, 3);
- (NSString *)exportLogText;
- (void)clear;

@end

#define TTCMLog(tag, fmt, ...) [[TTCMLogger shared] logTag:(tag) format:(fmt), ##__VA_ARGS__]

NS_ASSUME_NONNULL_END
