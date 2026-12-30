/*
 * TTCustomMod - Configuration & NSUserDefaults Flags
 * Each of the 5 modules has an independent enable toggle.
 */
#pragma once

#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

// Default public GitHub mirror branch (no auth required) & direct MidTano CDN fallback
#ifndef SB_MIRROR_BASE_URL
#define SB_MIRROR_BASE_URL "https://raw.githubusercontent.com/vsenakrasnoe/zzz/db-mirror"
#endif

static NSString * const TTCMDefaultMirrorBaseURL = @SB_MIRROR_BASE_URL;
static NSString * const TTCMDirectMidTanoDBURL   = @"https://cdn.sponblocktikitoki.dpdns.org/db.bin";

// NSUserDefaults keys
static NSString * const TTCMKeyModuleSponsorBlockEnabled   = @"ttcm.module.sponsorblock.enabled";
static NSString * const TTCMKeyModuleRegionBypassEnabled   = @"ttcm.module.region_bypass.enabled";
static NSString * const TTCMKeyModuleFeedFilterEnabled     = @"ttcm.module.feed_filter.enabled";
static NSString * const TTCMKeyModuleDownloadNoWMEnabled   = @"ttcm.module.download_nowm.enabled";
static NSString * const TTCMKeyModulePlayerUIEnabled       = @"ttcm.module.player_ui.enabled";
static NSString * const TTCMKeyModuleVersionSpoofEnabled   = @"ttcm.module.version_spoof.enabled";

// Module 1 (SponsorBlock) settings
static NSString * const TTCMKeySBMirrorBaseURL             = @"ttcm.sb.mirror_base_url";
static NSString * const TTCMKeySBStrictness                = @"ttcm.sb.strictness"; // @"loose" | @"normal" | @"strict"
static NSString * const TTCMKeySBRetimedEnabled            = @"ttcm.sb.retimed_enabled";
static NSString * const TTCMKeySBShowSkipToast             = @"ttcm.sb.show_skip_toast";
static NSString * const TTCMKeySBLastSyncTimestamp         = @"ttcm.sb.last_sync_ts";
static NSString * const TTCMKeySBLastSyncedSHA256          = @"ttcm.sb.last_synced_sha256";
static NSString * const TTCMKeySBLastSyncDateString        = @"ttcm.sb.last_sync_date_str";
static NSString * const TTCMKeySBSubtitlesEnabled          = @"ttcm.sb.subtitles_enabled";
static NSString * const TTCMKeySBStopwords                 = @"ttcm.sb.stopwords";
static NSString * const TTCMKeySBStopwordsCustomized       = @"ttcm.sb.stopwords_customized";

// Module 2 (Region bypass) settings
static NSString * const TTCMKeyRegionCode                  = @"ttcm.region.code"; // @"US", @"DE", @"KZ", @"BY", @"GB", etc.

// Module 3 (Feed filter) granular toggles
static NSString * const TTCMKeyFilterAdsEnabled            = @"ttcm.feed.filter_ads";
static NSString * const TTCMKeyFilterLiveEnabled           = @"ttcm.feed.filter_live";
static NSString * const TTCMKeyFilterShopEnabled           = @"ttcm.feed.filter_shop";

// Module 6 (App version spoof) settings
static NSString * const TTCMKeySpoofedAppVersion           = @"ttcm.version.spoofed_app_version";
static NSString * const TTCMDefaultSpoofedAppVersion       = @"48.3.0";

@interface TTCMRegionProfile : NSObject
@property (nonatomic, copy, readonly) NSString *regionCode;   // e.g. @"US"
@property (nonatomic, copy, readonly) NSString *isoLower;     // e.g. @"us"
@property (nonatomic, copy, readonly) NSString *mcc;          // e.g. @"310"
@property (nonatomic, copy, readonly) NSString *mnc;          // e.g. @"260"
@property (nonatomic, copy, readonly) NSString *mccMnc;       // e.g. @"310260"
@property (nonatomic, copy, readonly) NSString *carrierName;  // e.g. @"T-Mobile"
@end

@interface TTCMConfig : NSObject

+ (instancetype)shared;

// Independent module flags
@property (nonatomic, assign) BOOL sponsorBlockEnabled;
@property (nonatomic, assign) BOOL regionBypassEnabled;
@property (nonatomic, assign) BOOL feedFilterEnabled;
@property (nonatomic, assign) BOOL downloadNoWMEnabled;
@property (nonatomic, assign) BOOL playerUIEnabled;
@property (nonatomic, assign) BOOL versionSpoofEnabled;

// SponsorBlock options
@property (nonatomic, copy) NSString *sponsorBlockMirrorBaseURL;
@property (nonatomic, copy) NSString *sponsorBlockStrictness;
@property (nonatomic, assign) BOOL sponsorBlockRetimedEnabled;
@property (nonatomic, assign) BOOL sponsorBlockShowSkipToast;
@property (nonatomic, assign) NSTimeInterval lastDBSyncTimestamp;
@property (nonatomic, copy, nullable) NSString *lastDBSyncedSHA256;
@property (nonatomic, copy, nullable) NSString *lastDBSyncDateString;
@property (nonatomic, assign) BOOL sponsorBlockSubtitlesEnabled;
@property (nonatomic, copy) NSArray<NSString *> *sponsorBlockStopwords;
@property (nonatomic, assign) BOOL sponsorBlockStopwordsCustomized;
+ (NSArray<NSString *> *)defaultStopwords;
- (void)resetStopwordsToDefault;

// Region options
@property (nonatomic, copy) NSString *targetRegionCode;
- (TTCMRegionProfile *)activeRegionProfile;
+ (NSArray<NSString *> *)supportedRegionCodes;

// Feed filter granular options
@property (nonatomic, assign) BOOL filterAdsEnabled;
@property (nonatomic, assign) BOOL filterLiveEnabled;
@property (nonatomic, assign) BOOL filterShopEnabled;

// Module 6: App version spoof options
@property (nonatomic, copy) NSString *spoofedAppVersion;
+ (BOOL)isValidAppVersionString:(nullable NSString *)version;

@end

NS_ASSUME_NONNULL_END
