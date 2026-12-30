/*
 * TTCustomMod - Module 1 (SponsorBlock) Runtime Hooks Installer
 * Hooks verified TikTok 48.3.0 player classes:
 *   - TTKMediaVideoPlayerController (-play, -pause, -stop, -containerDidEndDisplaying)
 *   - TTVideoEngine (-ls_setDirectURLs:..., -setDirectPlayURL:..., -play, -pause, -pause:, -stop)
 */
#pragma once

#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

@interface TTCMSponsorBlockModule : NSObject
+ (void)install;
@end

NS_ASSUME_NONNULL_END
