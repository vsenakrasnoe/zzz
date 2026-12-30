/*
 * TTCustomMod - Module 5: Compact Settings & Tools Menu
 * Features:
 *   - Independent toggles for all 5 modules (NSUserDefaults)
 *   - Target region selector for no-VPN bypass
 *   - Feed filter granular toggles (Ads / Live / Shop)
 *   - SponsorBlock DB status, mirror URL editor, manual sync, offline file import (UIDocumentPicker)
 *   - Subtitle fallback toggle & stopwords editor
 *   - 1-tap watermark-free download of active post (PHPhotoLibrary)
 *   - Copy diagnostic ring-buffer log
 */
#pragma once

#import <UIKit/UIKit.h>

NS_ASSUME_NONNULL_BEGIN

@interface TTCMSettingsViewController : UITableViewController

+ (void)presentFromTopMostViewController;

@end

NS_ASSUME_NONNULL_END
