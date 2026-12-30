/*
 * TTCustomMod - Translucent Non-Blocking Toast Overlay
 */
#pragma once

#import <UIKit/UIKit.h>

NS_ASSUME_NONNULL_BEGIN

@interface TTCMToast : NSObject

// Displays a compact pill toast near top-center (safe area) for `duration` seconds without blocking touches.
+ (void)showText:(NSString *)text duration:(NSTimeInterval)duration;

// Convenience with default 1.3s duration.
+ (void)showText:(NSString *)text;

@end

NS_ASSUME_NONNULL_END
