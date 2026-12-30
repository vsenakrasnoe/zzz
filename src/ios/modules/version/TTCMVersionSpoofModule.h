/*
 * TTCustomMod - Module 6: App Version Spoofing & Force-Update Suppression
 * - Rewrites TikTok outgoing request version params (app_version, version_name,
 *   version_code, update_version_code, manifest_version_code) & User-Agent version
 * - Suppresses force-update / new-version dialogs (AWENewVersionAlertManager /
 *   AWENewVersionAlertView / AWENewVersionAlertUtils / AWENewVersionCheckInfo)
 * - Integrates seamlessly with TTCMRegionBypassModule's network hooks
 */
#pragma once

#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

@interface TTCMVersionSpoofModule : NSObject

+ (void)install;

// Shared network-layer helpers invoked from TTCMRegionBypassModule's serializer/commonParams hooks.
+ (id)patchVersionParamsInDictionary:(id)dictObj;
+ (void)patchVersionInHttpRequest:(id)httpRequest;
+ (nullable NSString *)patchUserAgentString:(nullable NSString *)ua;

// Diagnostics & status
+ (NSString *)realShortVersion;
+ (NSString *)realBundleVersion;
+ (NSString *)computedSpoofedVersionCodeForVersion:(NSString *)versionStr;
+ (uint64_t)spoofedRequestCount;
+ (void)logCurrentStatusWithReason:(NSString *)reason;

@end

NS_ASSUME_NONNULL_END
