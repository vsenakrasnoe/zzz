/*
 * TTCustomMod - Dylib Entry Point (__attribute__((constructor)))
 * Non-jailbreak standalone tweak for TikTok 48.3.0 (E-Sign injection).
 *
 * Boot sequence:
 *   1. Initialize ring-buffer diagnostic logger & NSUserDefaults config.
 *   2. Install early system-level region bypass hooks (CTCarrier, NSLocale).
 *   3. Install MVP diagnostic gesture (triple-tap top-left -> copy ring log).
 *   4. Install TikTok / MusicallyCore modules (1: SponsorBlock, 2: Region Bypass, 3: Feed Filter)
 *      immediately if MusicallyCore is mapped, or as soon as dyld maps it.
 */

#import <Foundation/Foundation.h>
#import <mach-o/dyld.h>
#import <objc/runtime.h>
#include <atomic>

#import "TTCMConfig.h"
#import "TTCMDiagnosticGesture.h"
#import "TTCMLogger.h"
#import "modules/download/TTCMDownloadModule.h"
#import "modules/feed/TTCMFeedFilterModule.h"
#import "modules/playerui/TTCMPlayerUIModule.h"
#import "modules/region/TTCMRegionBypassModule.h"
#import "modules/sb/TTCMSponsorBlockModule.h"
#import "modules/version/TTCMVersionSpoofModule.h"

static std::atomic<bool> sTikTokModulesInstalled{false};

static void TTCMInstallTikTokModulesOnce(void) {
    bool expected = false;
    if (!sTikTokModulesInstalled.compare_exchange_strong(expected, true)) {
        return;
    }

    TTCMConfig *cfg = [TTCMConfig shared];
    TTCMLog(@"INIT", @"MusicallyCore ready — installing all 6 modules (SB=%d Sub=%d Region=%d[%@] Feed=%d DL=%d UI=%d Ver=%d[%@])",
            cfg.sponsorBlockEnabled ? 1 : 0,
            cfg.sponsorBlockSubtitlesEnabled ? 1 : 0,
            cfg.regionBypassEnabled ? 1 : 0,
            cfg.targetRegionCode,
            cfg.feedFilterEnabled ? 1 : 0,
            cfg.downloadNoWMEnabled ? 1 : 0,
            cfg.playerUIEnabled ? 1 : 0,
            cfg.versionSpoofEnabled ? 1 : 0,
            cfg.spoofedAppVersion);

    // Always install hooks safely; each hook respects its live NSUserDefaults module flag
    // so modules can be toggled independently at runtime in TTCustomMod Settings.
    [TTCMRegionBypassModule installTikTokHooks];
    [TTCMVersionSpoofModule install];
    [TTCMFeedFilterModule install];
    [TTCMDownloadModule install];
    [TTCMPlayerUIModule install];
    [TTCMSponsorBlockModule install];
}

static void TTCMOnImageAdded(const struct mach_header *mh, intptr_t vmaddr_slide) {
    (void)mh;
    (void)vmaddr_slide;
    if (sTikTokModulesInstalled.load(std::memory_order_acquire)) {
        return;
    }
    if (objc_getClass("AWEAwemeModel") != Nil) {
        TTCMInstallTikTokModulesOnce();
    }
}

__attribute__((constructor, used))
static void TTCustomModMain(void) {
    @autoreleasepool {
        NSString *bundleId = [NSBundle mainBundle].bundleIdentifier ?: @"unknown";
        NSString *appVer = [[NSBundle mainBundle] objectForInfoDictionaryKey:@"CFBundleShortVersionString"] ?: @"?";
        TTCMLog(@"INIT", @"TTCustomMod v1.0 loaded in %@ (v%@)", bundleId, appVer);

        // Prime default NSUserDefaults values
        (void)[TTCMConfig shared];

        // 1. Install early Foundation / CoreTelephony region bypass hooks
        [TTCMRegionBypassModule installSystemHooks];

        // 2. Install MVP triple-tap diagnostic gesture (copies ring log to clipboard)
        [TTCMDiagnosticGesture install];

        // 3. Install MusicallyCore hooks now if already mapped, else wait for dyld add-image callback
        if (objc_getClass("AWEAwemeModel") != Nil) {
            TTCMInstallTikTokModulesOnce();
        } else {
            TTCMLog(@"INIT", @"Waiting for MusicallyCore image load...");
            _dyld_register_func_for_add_image(TTCMOnImageAdded);
        }
    }
}
