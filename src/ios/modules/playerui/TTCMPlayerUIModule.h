/*
 * TTCustomMod - Module 5: Player UI Convenience & Native Settings Entry
 * - Forces visible & draggable progress bar on all videos including short clips
 *   (AWELongVideoControlModel, AWEPlayInteractionProgressManager, AWEFeedPlayerBottomProgressBar)
 * - Injects a TTMod button inside native TTKSettingsViewController
 */
#pragma once

#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

@interface TTCMPlayerUIModule : NSObject
+ (void)install;
@end

NS_ASSUME_NONNULL_END
