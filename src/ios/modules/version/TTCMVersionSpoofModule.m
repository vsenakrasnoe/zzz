#import "TTCMVersionSpoofModule.h"
#import "../../TTCMConfig.h"
#import "../../TTCMLogger.h"
#import "../../TTCMSwizzle.h"

#import <objc/message.h>
#import <objc/runtime.h>
#include <stdatomic.h>

static _Atomic uint64_t sSpoofedRequestCount = 0;
static const void *kTTCMVersionReqCountedKey = &kTTCMVersionReqCountedKey;

#pragma mark - Version Code Computation (Verified against Info.plist 48.3.0 / 483034)

static inline BOOL TTCMVersionSpoofActive(void) {
    return [TTCMConfig shared].versionSpoofEnabled;
}

static NSString *TTCMRealShortVersion(void) {
    static NSString *cached = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        NSString *v = [[NSBundle mainBundle] objectForInfoDictionaryKey:@"CFBundleShortVersionString"];
        cached = (v.length > 0) ? [v copy] : @"48.3.0";
    });
    return cached;
}

static NSString *TTCMRealBundleVersion(void) {
    static NSString *cached = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        NSString *v = [[NSBundle mainBundle] objectForInfoDictionaryKey:@"CFBundleVersion"];
        cached = (v.length > 0) ? [v copy] : @"483034";
    });
    return cached;
}

// Extracts the 2-digit build suffix from CFBundleVersion (e.g. "483034" -> "34")
static NSString *TTCMRealBuildTail(void) {
    static NSString *tail = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        NSString *bv = TTCMRealBundleVersion();
        if (bv.length >= 2) {
            NSString *last2 = [bv substringFromIndex:bv.length - 2];
            NSCharacterSet *nonDigits = [[NSCharacterSet characterSetWithCharactersInString:@"0123456789"] invertedSet];
            if ([last2 rangeOfCharacterFromSet:nonDigits].location == NSNotFound) {
                tail = [last2 copy];
                return;
            }
        }
        tail = @"34";
    });
    return tail;
}

// Parses "X.Y.Z" into integer components
static BOOL TTCMParseXYZ(NSString *versionStr, NSInteger *outX, NSInteger *outY, NSInteger *outZ) {
    if (![TTCMConfig isValidAppVersionString:versionStr]) return NO;
    NSArray<NSString *> *parts = [versionStr componentsSeparatedByString:@"."];
    if (parts.count != 3) return NO;
    if (outX) *outX = parts[0].integerValue;
    if (outY) *outY = parts[1].integerValue;
    if (outZ) *outZ = parts[2].integerValue;
    return YES;
}

// Computes TikTok iOS CFBundleVersion / update_version_code format matching "48.3.0" -> "483034"
static NSString *TTCMComputeBundleCode(NSString *versionStr) {
    NSInteger x = 48, y = 3, z = 0;
    if (!TTCMParseXYZ(versionStr, &x, &y, &z)) {
        return TTCMRealBundleVersion();
    }
    return [NSString stringWithFormat:@"%ld%ld%ld%@", (long)x, (long)y, (long)z, TTCMRealBuildTail()];
}

// Computes zero-padded 6-digit numeric code matching "48.3.0" -> "480300"
static NSString *TTCMComputePaddedCode(NSString *versionStr) {
    NSInteger x = 48, y = 3, z = 0;
    if (!TTCMParseXYZ(versionStr, &x, &y, &z)) {
        return @"480300";
    }
    return [NSString stringWithFormat:@"%ld%02ld%02ld", (long)x, (long)y, (long)z];
}

// Preserves the exact representation format TikTok used for version_code / update_version_code / manifest_version_code
static NSString *TTCMFormatCodeValue(NSString *origStr, NSString *spoofXYZ) {
    NSString *spoofBundle = TTCMComputeBundleCode(spoofXYZ);
    if (![origStr isKindOfClass:[NSString class]] || origStr.length == 0) {
        return spoofBundle;
    }

    // 1. Dotted version string (e.g. version_code="48.3.0" on iOS)
    if ([origStr rangeOfString:@"."].location != NSNotFound) {
        return spoofXYZ;
    }

    NSString *realBundle = TTCMRealBundleVersion();
    NSString *realPadded = TTCMComputePaddedCode(TTCMRealShortVersion());
    NSString *spoofPadded = TTCMComputePaddedCode(spoofXYZ);

    // 2. Exact match or prefix match against real CFBundleVersion ("483034" / "48303400")
    if ([origStr isEqualToString:realBundle]) {
        return spoofBundle;
    }
    if (realBundle.length >= 4 && [origStr hasPrefix:realBundle]) {
        return [spoofBundle stringByAppendingString:[origStr substringFromIndex:realBundle.length]];
    }

    // 3. Exact match or prefix match against padded XXYYZZ ("480300" / "48030034")
    if ([origStr isEqualToString:realPadded]) {
        return spoofPadded;
    }
    if (realPadded.length >= 5 && [origStr hasPrefix:realPadded]) {
        return [spoofPadded stringByAppendingString:[origStr substringFromIndex:realPadded.length]];
    }

    // 4. Generic numeric code fallback -> TikTok iOS bundle code ("483034" style)
    return spoofBundle;
}

static void TTCMRecordSpoofedRequest(NSString *source) {
    uint64_t count = atomic_fetch_add_explicit(&sSpoofedRequestCount, 1, memory_order_relaxed) + 1;
    if (count == 1 || count == 10 || count == 50 || (count % 100) == 0) {
        NSString *spoof = [TTCMConfig shared].spoofedAppVersion;
        TTCMLog(@"VER", @"Spoofed req #%llu via %@ (real=%@ -> spoof=%@ / code=%@)",
                (unsigned long long)count, source, TTCMRealShortVersion(), spoof, TTCMComputeBundleCode(spoof));
    }
}

#pragma mark - User-Agent & Header Hooks

static IMP orig_serC_ua = NULL;
static id hook_serC_ua(id self, SEL _cmd) {
    id orig = ((id (*)(id, SEL))orig_serC_ua)(self, _cmd);
    if (!TTCMVersionSpoofActive() || ![orig isKindOfClass:[NSString class]]) return orig;
    return [TTCMVersionSpoofModule patchUserAgentString:(NSString *)orig] ?: orig;
}

static IMP orig_serC_defaultUA = NULL;
static id hook_serC_defaultUA(id self, SEL _cmd) {
    id orig = ((id (*)(id, SEL))orig_serC_defaultUA)(self, _cmd);
    if (!TTCMVersionSpoofActive() || ![orig isKindOfClass:[NSString class]]) return orig;
    return [TTCMVersionSpoofModule patchUserAgentString:(NSString *)orig] ?: orig;
}

static IMP orig_serC_buildHeaders = NULL;
static void hook_serC_buildHeaders(id self, SEL _cmd, id req) {
    ((void (*)(id, SEL, id))orig_serC_buildHeaders)(self, _cmd, req);
    if (TTCMVersionSpoofActive() && req) {
        [TTCMVersionSpoofModule patchVersionInHttpRequest:req];
    }
}

static IMP orig_serB_ua = NULL;
static id hook_serB_ua(id self, SEL _cmd) {
    id orig = ((id (*)(id, SEL))orig_serB_ua)(self, _cmd);
    if (!TTCMVersionSpoofActive() || ![orig isKindOfClass:[NSString class]]) return orig;
    return [TTCMVersionSpoofModule patchUserAgentString:(NSString *)orig] ?: orig;
}

#pragma mark - Force-Update Suppression Hooks (Verified TikTok 48.3.0 Classes)

static IMP orig_nvam_check = NULL;
static void hook_nvam_check(id self, SEL _cmd) {
    if (TTCMVersionSpoofActive()) {
        TTCMLog(@"VER", @"Blocked AWENewVersionAlertManager -checkAppNewVersion");
        return;
    }
    ((void (*)(id, SEL))orig_nvam_check)(self, _cmd);
}

static IMP orig_nvam_checkInhouse = NULL;
static void hook_nvam_checkInhouse(id self, SEL _cmd) {
    if (TTCMVersionSpoofActive()) return;
    ((void (*)(id, SEL))orig_nvam_checkInhouse)(self, _cmd);
}

static IMP orig_nvam_checkTF = NULL;
static void hook_nvam_checkTF(id self, SEL _cmd) {
    if (TTCMVersionSpoofActive()) return;
    ((void (*)(id, SEL))orig_nvam_checkTF)(self, _cmd);
}

static IMP orig_nvam_checkInhouseDelay = NULL;
static void hook_nvam_checkInhouseDelay(id self, SEL _cmd) {
    if (TTCMVersionSpoofActive()) return;
    ((void (*)(id, SEL))orig_nvam_checkInhouseDelay)(self, _cmd);
}

static IMP orig_nvam_showAlert = NULL;
static void hook_nvam_showAlert(id self, SEL _cmd, id info, id confirmBlock, id cancelBlock) {
    if (TTCMVersionSpoofActive()) {
        TTCMLog(@"VER", @"Suppressed force/new-version alert dialog");
        return;
    }
    ((void (*)(id, SEL, id, id, id))orig_nvam_showAlert)(self, _cmd, info, confirmBlock, cancelBlock);
}

static IMP orig_nvam_isShowing = NULL;
static BOOL hook_nvam_isShowing(id self, SEL _cmd) {
    BOOL orig = ((BOOL (*)(id, SEL))orig_nvam_isShowing)(self, _cmd);
    return TTCMVersionSpoofActive() ? NO : orig;
}

static IMP orig_nvav_show = NULL;
static void hook_nvav_show(id self, SEL _cmd) {
    if (TTCMVersionSpoofActive()) {
        TTCMLog(@"VER", @"Suppressed AWENewVersionAlertView -show");
        return;
    }
    ((void (*)(id, SEL))orig_nvav_show)(self, _cmd);
}

static IMP orig_nvav_setupForceCancel = NULL;
static void hook_nvav_setupForceCancel(id self, SEL _cmd) {
    if (TTCMVersionSpoofActive()) return;
    ((void (*)(id, SEL))orig_nvav_setupForceCancel)(self, _cmd);
}

static IMP orig_nvau_shouldRemind = NULL;
static BOOL hook_nvau_shouldRemind(id self, SEL _cmd) {
    BOOL orig = ((BOOL (*)(id, SEL))orig_nvau_shouldRemind)(self, _cmd);
    return TTCMVersionSpoofActive() ? NO : orig;
}

static IMP orig_nvci_forceUpdate = NULL;
static id hook_nvci_forceUpdate(id self, SEL _cmd) {
    id orig = ((id (*)(id, SEL))orig_nvci_forceUpdate)(self, _cmd);
    if (!TTCMVersionSpoofActive()) return orig;
    if ([orig isKindOfClass:[NSString class]]) return @"0";
    if ([orig isKindOfClass:[NSNumber class]]) return @NO;
    return nil;
}

static IMP orig_nvci_setForceUpdate = NULL;
static void hook_nvci_setForceUpdate(id self, SEL _cmd, id val) {
    if (TTCMVersionSpoofActive()) {
        id safeVal = nil;
        if ([val isKindOfClass:[NSString class]]) safeVal = @"0";
        else if ([val isKindOfClass:[NSNumber class]]) safeVal = @NO;
        ((void (*)(id, SEL, id))orig_nvci_setForceUpdate)(self, _cmd, safeVal);
        return;
    }
    ((void (*)(id, SEL, id))orig_nvci_setForceUpdate)(self, _cmd, val);
}

static IMP orig_nvci_realVersionName = NULL;
static id hook_nvci_realVersionName(id self, SEL _cmd) {
    id orig = ((id (*)(id, SEL))orig_nvci_realVersionName)(self, _cmd);
    return TTCMVersionSpoofActive() ? [TTCMConfig shared].spoofedAppVersion : orig;
}

static IMP orig_nvci_realVersionCode = NULL;
static id hook_nvci_realVersionCode(id self, SEL _cmd) {
    id orig = ((id (*)(id, SEL))orig_nvci_realVersionCode)(self, _cmd);
    if (!TTCMVersionSpoofActive()) return orig;
    NSString *spoof = [TTCMConfig shared].spoofedAppVersion;
    if ([orig isKindOfClass:[NSNumber class]]) {
        return @(TTCMComputeBundleCode(spoof).longLongValue);
    }
    return TTCMFormatCodeValue([orig isKindOfClass:[NSString class]] ? (NSString *)orig : nil, spoof);
}

#pragma mark - Public API

@implementation TTCMVersionSpoofModule

+ (NSString *)realShortVersion {
    return TTCMRealShortVersion();
}

+ (NSString *)realBundleVersion {
    return TTCMRealBundleVersion();
}

+ (NSString *)computedSpoofedVersionCodeForVersion:(NSString *)versionStr {
    return TTCMComputeBundleCode(versionStr);
}

+ (uint64_t)spoofedRequestCount {
    return atomic_load_explicit(&sSpoofedRequestCount, memory_order_relaxed);
}

+ (void)logCurrentStatusWithReason:(NSString *)reason {
    TTCMConfig *cfg = [TTCMConfig shared];
    NSString *spoof = cfg.spoofedAppVersion;
    TTCMLog(@"VER", @"Status[%@]: enabled=%d real=%@(%@) spoof=%@(%@) patchedRequests=%llu",
            reason ?: @"info",
            cfg.versionSpoofEnabled ? 1 : 0,
            TTCMRealShortVersion(),
            TTCMRealBundleVersion(),
            spoof,
            TTCMComputeBundleCode(spoof),
            (unsigned long long)[self spoofedRequestCount]);
}

+ (nullable NSString *)patchUserAgentString:(nullable NSString *)ua {
    if (!TTCMVersionSpoofActive() || ![ua isKindOfClass:[NSString class]] || ua.length == 0) {
        return ua;
    }
    NSString *realShort = TTCMRealShortVersion();
    NSString *realBundle = TTCMRealBundleVersion();
    NSString *spoofShort = [TTCMConfig shared].spoofedAppVersion;
    NSString *spoofBundle = TTCMComputeBundleCode(spoofShort);

    NSString *out = ua;
    if (realShort.length > 0 && ![realShort isEqualToString:spoofShort] &&
        [out rangeOfString:realShort].location != NSNotFound) {
        out = [out stringByReplacingOccurrencesOfString:realShort withString:spoofShort];
    }
    if (realBundle.length > 0 && ![realBundle isEqualToString:spoofBundle] &&
        [out rangeOfString:realBundle].location != NSNotFound) {
        out = [out stringByReplacingOccurrencesOfString:realBundle withString:spoofBundle];
    }
    return out;
}

+ (id)patchVersionParamsInDictionary:(id)dictObj {
    if (!TTCMVersionSpoofActive()) return dictObj;
    if (![dictObj isKindOfClass:[NSDictionary class]]) return dictObj;

    NSDictionary *src = (NSDictionary *)dictObj;
    if (src.count == 0) return dictObj;

    NSString *spoofXYZ = [TTCMConfig shared].spoofedAppVersion;
    NSMutableDictionary *mut = nil;

    static NSSet<NSString *> *shortVerKeys = nil;
    static NSSet<NSString *> *codeVerKeys = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        shortVerKeys = [NSSet setWithArray:@[
            @"app_version",
            @"version_name"
        ]];
        codeVerKeys = [NSSet setWithArray:@[
            @"version_code",
            @"update_version_code",
            @"manifest_version_code"
        ]];
    });

    for (id key in src) {
        if (![key isKindOfClass:[NSString class]]) continue;
        NSString *k = (NSString *)key;

        if ([shortVerKeys containsObject:k]) {
            id origVal = src[k];
            if (![origVal isKindOfClass:[NSString class]] || ![(NSString *)origVal isEqualToString:spoofXYZ]) {
                if (!mut) mut = [src mutableCopy];
                mut[k] = spoofXYZ;
            }
        } else if ([codeVerKeys containsObject:k]) {
            id origVal = src[k];
            if ([origVal isKindOfClass:[NSNumber class]]) {
                NSString *formatted = TTCMFormatCodeValue([(NSNumber *)origVal stringValue], spoofXYZ);
                long long numVal = formatted.longLongValue;
                if (numVal > 0 && [(NSNumber *)origVal longLongValue] != numVal) {
                    if (!mut) mut = [src mutableCopy];
                    mut[k] = @(numVal);
                }
            } else if ([origVal isKindOfClass:[NSString class]]) {
                NSString *formatted = TTCMFormatCodeValue((NSString *)origVal, spoofXYZ);
                if (![(NSString *)origVal isEqualToString:formatted]) {
                    if (!mut) mut = [src mutableCopy];
                    mut[k] = formatted;
                }
            }
        }
    }

    return mut ?: dictObj;
}

+ (void)patchVersionInHttpRequest:(id)httpRequest {
    if (!TTCMVersionSpoofActive() || !httpRequest) return;

    NSString *spoofXYZ = [TTCMConfig shared].spoofedAppVersion;
    BOOL requestModified = NO;
    BOOL hasVersionParams = NO;

    // 1. Rewrite ONLY already-present version query params on TTHttpRequest.URL
    SEL getURLSel = NSSelectorFromString(@"URL");
    SEL setURLSel = NSSelectorFromString(@"setURL:");
    if ([httpRequest respondsToSelector:getURLSel] && [httpRequest respondsToSelector:setURLSel]) {
        NSURL *origURL = ((NSURL * (*)(id, SEL))objc_msgSend)(httpRequest, getURLSel);
        if ([origURL isKindOfClass:[NSURL class]] && origURL.query.length > 0) {
            NSURLComponents *comps = [NSURLComponents componentsWithURL:origURL resolvingAgainstBaseURL:NO];
            if (comps && comps.queryItems.count > 0) {
                BOOL urlChanged = NO;
                NSMutableArray<NSURLQueryItem *> *newItems = [NSMutableArray arrayWithCapacity:comps.queryItems.count];

                for (NSURLQueryItem *item in comps.queryItems) {
                    NSString *name = item.name;
                    if ([name isEqualToString:@"app_version"] || [name isEqualToString:@"version_name"]) {
                        hasVersionParams = YES;
                        if (![item.value isEqualToString:spoofXYZ]) {
                            [newItems addObject:[NSURLQueryItem queryItemWithName:name value:spoofXYZ]];
                            urlChanged = YES;
                            continue;
                        }
                    } else if ([name isEqualToString:@"version_code"] ||
                               [name isEqualToString:@"update_version_code"] ||
                               [name isEqualToString:@"manifest_version_code"]) {
                        hasVersionParams = YES;
                        NSString *formatted = TTCMFormatCodeValue(item.value, spoofXYZ);
                        if (![item.value isEqualToString:formatted]) {
                            [newItems addObject:[NSURLQueryItem queryItemWithName:name value:formatted]];
                            urlChanged = YES;
                            continue;
                        }
                    }
                    [newItems addObject:item];
                }

                if (urlChanged) {
                    comps.queryItems = newItems;
                    NSURL *patched = comps.URL;
                    if (patched) {
                        ((void (*)(id, SEL, NSURL *))objc_msgSend)(httpRequest, setURLSel, patched);
                        requestModified = YES;
                    }
                }
            }
        }
    }

    // 2. Patch User-Agent header on TTHttpRequest if present
    SEL getHeadersSel = NSSelectorFromString(@"allHTTPHeaderFields");
    SEL setHeadersSel = NSSelectorFromString(@"setAllHTTPHeaderFields:");
    SEL setHeaderValSel = NSSelectorFromString(@"awenf_setValue:forHTTPHeaderField:");
    if ([httpRequest respondsToSelector:getHeadersSel]) {
        id hdrObj = ((id (*)(id, SEL))objc_msgSend)(httpRequest, getHeadersSel);
        if ([hdrObj isKindOfClass:[NSDictionary class]]) {
            NSDictionary *headers = (NSDictionary *)hdrObj;
            NSString *uaKey = nil;
            NSString *uaVal = nil;
            for (id k in headers) {
                if ([k isKindOfClass:[NSString class]] &&
                    [(NSString *)k caseInsensitiveCompare:@"User-Agent"] == NSOrderedSame) {
                    uaKey = (NSString *)k;
                    id v = headers[k];
                    if ([v isKindOfClass:[NSString class]]) uaVal = (NSString *)v;
                    break;
                }
            }
            if (uaKey && uaVal.length > 0) {
                NSString *patchedUA = [self patchUserAgentString:uaVal];
                if (patchedUA && ![patchedUA isEqualToString:uaVal]) {
                    if ([httpRequest respondsToSelector:setHeaderValSel]) {
                        ((void (*)(id, SEL, id, id))objc_msgSend)(httpRequest, setHeaderValSel, patchedUA, uaKey);
                        requestModified = YES;
                    } else if ([httpRequest respondsToSelector:setHeadersSel]) {
                        NSMutableDictionary *mutHdrs = [headers mutableCopy];
                        mutHdrs[uaKey] = patchedUA;
                        ((void (*)(id, SEL, id))objc_msgSend)(httpRequest, setHeadersSel, mutHdrs);
                        requestModified = YES;
                    }
                }
            }
        }
    }

    if ((requestModified || hasVersionParams) &&
        !objc_getAssociatedObject(httpRequest, kTTCMVersionReqCountedKey)) {
        objc_setAssociatedObject(httpRequest, kTTCMVersionReqCountedKey, @YES, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        TTCMRecordSpoofedRequest(@"TTHttpRequest");
    }
}

+ (void)install {
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        int hooked = 0;

        // Serializer User-Agent & headers (does not collide with TTCMRegionBypassModule's URLRequest* hooks)
        if (TTCMSwizzleInstanceNamed(@"TTHTTPRequestSerializerBaseChromium", NSSelectorFromString(@"userAgentString"), (IMP)hook_serC_ua, &orig_serC_ua)) hooked++;
        if (TTCMSwizzleInstanceNamed(@"TTHTTPRequestSerializerBaseChromium", NSSelectorFromString(@"defaultUserAgentString"), (IMP)hook_serC_defaultUA, &orig_serC_defaultUA)) hooked++;
        if (TTCMSwizzleInstanceNamed(@"TTHTTPRequestSerializerBaseChromium", NSSelectorFromString(@"_buildRequestHeaders:"), (IMP)hook_serC_buildHeaders, &orig_serC_buildHeaders)) hooked++;
        if (TTCMSwizzleInstanceNamed(@"TTHTTPRequestSerializerBase", NSSelectorFromString(@"userAgentString"), (IMP)hook_serB_ua, &orig_serB_ua)) hooked++;

        // Force-update / new-version alert suppression (verified TikTok 48.3.0 classes)
        if (TTCMSwizzleInstanceNamed(@"AWENewVersionAlertManager", NSSelectorFromString(@"checkAppNewVersion"), (IMP)hook_nvam_check, &orig_nvam_check)) hooked++;
        if (TTCMSwizzleInstanceNamed(@"AWENewVersionAlertManager", NSSelectorFromString(@"checkAppNewVersionInhouse"), (IMP)hook_nvam_checkInhouse, &orig_nvam_checkInhouse)) hooked++;
        if (TTCMSwizzleInstanceNamed(@"AWENewVersionAlertManager", NSSelectorFromString(@"checkAppNewVersionTestFlight"), (IMP)hook_nvam_checkTF, &orig_nvam_checkTF)) hooked++;
        if (TTCMSwizzleInstanceNamed(@"AWENewVersionAlertManager", NSSelectorFromString(@"checkAppNewVersionInhouseWithDelay"), (IMP)hook_nvam_checkInhouseDelay, &orig_nvam_checkInhouseDelay)) hooked++;
        if (TTCMSwizzleInstanceNamed(@"AWENewVersionAlertManager", NSSelectorFromString(@"showAlertViewWithInfo:confirmAction:cancelAction:"), (IMP)hook_nvam_showAlert, &orig_nvam_showAlert)) hooked++;
        if (TTCMSwizzleInstanceNamed(@"AWENewVersionAlertManager", NSSelectorFromString(@"isNewVersionAlertShowing"), (IMP)hook_nvam_isShowing, &orig_nvam_isShowing)) hooked++;

        if (TTCMSwizzleInstanceNamed(@"AWENewVersionAlertView", NSSelectorFromString(@"show"), (IMP)hook_nvav_show, &orig_nvav_show)) hooked++;
        if (TTCMSwizzleInstanceNamed(@"AWENewVersionAlertView", NSSelectorFromString(@"setupForceCancel"), (IMP)hook_nvav_setupForceCancel, &orig_nvav_setupForceCancel)) hooked++;
        if (TTCMSwizzleClassNamed(@"AWENewVersionAlertUtils", NSSelectorFromString(@"appShouldRemindNewVersion"), (IMP)hook_nvau_shouldRemind, &orig_nvau_shouldRemind)) hooked++;

        if (TTCMSwizzleInstanceNamed(@"AWENewVersionCheckInfo", NSSelectorFromString(@"forceUpdate"), (IMP)hook_nvci_forceUpdate, &orig_nvci_forceUpdate)) hooked++;
        if (TTCMSwizzleInstanceNamed(@"AWENewVersionCheckInfo", NSSelectorFromString(@"setForceUpdate:"), (IMP)hook_nvci_setForceUpdate, &orig_nvci_setForceUpdate)) hooked++;
        if (TTCMSwizzleInstanceNamed(@"AWENewVersionCheckInfo", NSSelectorFromString(@"realVersionName"), (IMP)hook_nvci_realVersionName, &orig_nvci_realVersionName)) hooked++;
        if (TTCMSwizzleInstanceNamed(@"AWENewVersionCheckInfo", NSSelectorFromString(@"realVersionCode"), (IMP)hook_nvci_realVersionCode, &orig_nvci_realVersionCode)) hooked++;

        TTCMLog(@"VER", @"Module 6 installed (%d hooks active)", hooked);
        [self logCurrentStatusWithReason:@"boot"];
    });
}

@end
