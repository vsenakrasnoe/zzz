#import "TTCMSwizzle.h"
#import "TTCMLogger.h"
#import <os/lock.h>

static os_unfair_lock sSwizzleLock = OS_UNFAIR_LOCK_INIT;
static NSMutableSet<NSString *> *sHookedKeys = nil;

static BOOL TTCMSwizzleImpl(Class cls, SEL sel, IMP newImp, IMP *outOrigImp, BOOL isClassMethod) {
    if (!cls || !sel || !newImp || !outOrigImp) return NO;

    Class targetClass = isClassMethod ? object_getClass((id)cls) : cls;
    if (!targetClass) return NO;

    os_unfair_lock_lock(&sSwizzleLock);
    if (!sHookedKeys) {
        sHookedKeys = [NSMutableSet set];
    }
    NSString *key = [NSString stringWithFormat:@"%s:%s:%d",
                     class_getName(cls), sel_getName(sel), isClassMethod ? 1 : 0];
    if ([sHookedKeys containsObject:key]) {
        os_unfair_lock_unlock(&sSwizzleLock);
        return YES;
    }

    Method method = class_getInstanceMethod(targetClass, sel);
    if (!method) {
        os_unfair_lock_unlock(&sSwizzleLock);
        TTCMLog(@"HOOK", @"MISS %@ %s %@", isClassMethod ? @"+" : @"-", class_getName(cls), NSStringFromSelector(sel));
        return NO;
    }

    IMP origImp = method_getImplementation(method);
    const char *typeEncoding = method_getTypeEncoding(method);
    if (!origImp || !typeEncoding) {
        os_unfair_lock_unlock(&sSwizzleLock);
        return NO;
    }

    // Store original IMP before exposing newImp to other threads
    *outOrigImp = origImp;
    __sync_synchronize();

    // If method is inherited from superclass, add a direct override on targetClass
    // so superclass IMP stays untouched and origImp safely chains to superclass.
    if (!class_addMethod(targetClass, sel, newImp, typeEncoding)) {
        method_setImplementation(method, newImp);
    }

    [sHookedKeys addObject:key];
    os_unfair_lock_unlock(&sSwizzleLock);
    TTCMLog(@"HOOK", @"OK %@ %s %@", isClassMethod ? @"+" : @"-", class_getName(cls), NSStringFromSelector(sel));
    return YES;
}

BOOL TTCMSwizzleInstanceMethod(Class cls, SEL sel, IMP newImp, IMP *outOrigImp) {
    return TTCMSwizzleImpl(cls, sel, newImp, outOrigImp, NO);
}

BOOL TTCMSwizzleClassMethod(Class cls, SEL sel, IMP newImp, IMP *outOrigImp) {
    return TTCMSwizzleImpl(cls, sel, newImp, outOrigImp, YES);
}

BOOL TTCMSwizzleInstanceNamed(NSString *className, SEL sel, IMP newImp, IMP *outOrigImp) {
    Class cls = NSClassFromString(className);
    if (!cls) {
        TTCMLog(@"HOOK", @"MISS CLASS %@ for -%@", className, NSStringFromSelector(sel));
        return NO;
    }
    return TTCMSwizzleInstanceMethod(cls, sel, newImp, outOrigImp);
}

BOOL TTCMSwizzleClassNamed(NSString *className, SEL sel, IMP newImp, IMP *outOrigImp) {
    Class cls = NSClassFromString(className);
    if (!cls) {
        TTCMLog(@"HOOK", @"MISS CLASS %@ for +%@", className, NSStringFromSelector(sel));
        return NO;
    }
    return TTCMSwizzleClassMethod(cls, sel, newImp, outOrigImp);
}
