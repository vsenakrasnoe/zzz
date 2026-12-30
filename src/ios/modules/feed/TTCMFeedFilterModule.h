/*
 * TTCustomMod - Module 3: Official Ad Filtering & Feed Cleaning
 * Removes official TikTok ads, and optionally Live cards & Shop/e-commerce cards,
 * using verified TikTok 48.3.0 AWEAwemeModel selectors while preserving pagination safety.
 */
#pragma once

#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

@interface TTCMFeedFilterModule : NSObject
+ (void)install;
@end

NS_ASSUME_NONNULL_END
