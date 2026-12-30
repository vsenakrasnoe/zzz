/*
 * TTCustomMod - MVP Diagnostic Gesture
 * Triple-tap in the top-left corner of the screen copies the diagnostic ring log
 * to UIPasteboard and shows a toast ("Лог скопирован").
 */
#pragma once

#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

@interface TTCMDiagnosticGesture : NSObject
+ (void)install;
@end

NS_ASSUME_NONNULL_END
