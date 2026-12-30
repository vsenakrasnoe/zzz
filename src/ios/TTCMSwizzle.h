/*
 * TTCustomMod - Safe Objective-C Runtime Swizzling Helpers
 * Zero jailbreak dependencies (pure <objc/runtime.h>).
 * Verifies class & selector presence, preserves IMP chaining, never crashes if absent.
 */
#pragma once

#import <Foundation/Foundation.h>
#import <objc/runtime.h>

NS_ASSUME_NONNULL_BEGIN

#ifdef __cplusplus
extern "C" {
#endif

// Swizzles an instance method on `cls` safely using IMP replacement + class_addMethod fallback.
// Stores original IMP into `*outOrigImp` BEFORE installing `newImp` (thread-safe).
BOOL TTCMSwizzleInstanceMethod(Class _Nullable cls, SEL sel, IMP newImp, IMP _Nonnull * _Nonnull outOrigImp);

// Swizzles a class method on `cls` (operates on metaclass).
BOOL TTCMSwizzleClassMethod(Class _Nullable cls, SEL sel, IMP newImp, IMP _Nonnull * _Nonnull outOrigImp);

// Convenience by class name string (logs missing class/selector to TTCMLogger without crashing).
BOOL TTCMSwizzleInstanceNamed(NSString *className, SEL sel, IMP newImp, IMP _Nonnull * _Nonnull outOrigImp);
BOOL TTCMSwizzleClassNamed(NSString *className, SEL sel, IMP newImp, IMP _Nonnull * _Nonnull outOrigImp);

#ifdef __cplusplus
}
#endif

NS_ASSUME_NONNULL_END
