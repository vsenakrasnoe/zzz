/*
 * TTCustomMod - Module 2: Region Bypass (No VPN)
 * Spoofs carrier, locale, TikTok region managers, blocked state, and network common params.
 * All target classes and selectors verified against TikTok 48.3.0 (MusicallyCore).
 */
#pragma once

#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

@interface TTCMRegionBypassModule : NSObject

// Early system-framework hooks (CTCarrier, CTTelephonyNetworkInfo, NSLocale).
// Safe to call in __attribute__((constructor)) before TikTok initializes.
+ (void)installSystemHooks;

// TikTok / MusicallyCore hooks (TTReachability, TIKTOKRegionManager, TTKStoreRegionManager,
// TTNetworkManager, AWENetworkCommonParamUtilites, TTHTTPRequestSerializerBaseChromium).
+ (void)installTikTokHooks;

@end

NS_ASSUME_NONNULL_END
