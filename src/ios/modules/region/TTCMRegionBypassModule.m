#import "TTCMRegionBypassModule.h"
#import "../version/TTCMVersionSpoofModule.h"
#import "../../TTCMConfig.h"
#import "../../TTCMLogger.h"
#import "../../TTCMSwizzle.h"

#import <CoreTelephony/CTCarrier.h>
#import <CoreTelephony/CTTelephonyNetworkInfo.h>
#import <objc/message.h>
#import <objc/runtime.h>

#pragma mark - Helpers: Region Config & Param Rewriting

static __thread BOOL sInLocaleHook = NO;

static inline BOOL TTCMRegionActive(void) {
    return [TTCMConfig shared].regionBypassEnabled;
}

static inline TTCMRegionProfile *TTCMRegionCurrent(void) {
    return [[TTCMConfig shared] activeRegionProfile];
}

// Rewrites region/carrier keys inside a dictionary, then delegates to Module 6
// (TTCMVersionSpoofModule) if version spoofing is active (works even when Region Bypass is off).
static id TTCMPatchRegionDict(id dictObj, BOOL injectMissingCoreKeys) {
    if (![dictObj isKindOfClass:[NSDictionary class]]) return dictObj;

    id current = dictObj;
    if (TTCMRegionActive()) {
        NSDictionary *src = (NSDictionary *)dictObj;
        TTCMRegionProfile *profile = TTCMRegionCurrent();
        NSMutableDictionary *mut = nil;

        static NSSet<NSString *> *regionUpperKeys = nil;
        static NSSet<NSString *> *mccMncKeys = nil;
        static dispatch_once_t onceToken;
        dispatch_once(&onceToken, ^{
            regionUpperKeys = [NSSet setWithArray:@[
                @"region",
                @"sys_region",
                @"carrier_region",
                @"carrier_region_v2",
                @"residence",
                @"op_region",
                @"app_region",
                @"account_region",
                @"current_region",
                @"store_region",
                @"priority_region",
                @"sim_region"
            ]];
            mccMncKeys = [NSSet setWithArray:@[
                @"mcc_mnc",
                @"carrier_mcc_mnc"
            ]];
        });

        for (id key in src) {
            if (![key isKindOfClass:[NSString class]]) continue;
            NSString *k = (NSString *)key;
            if ([regionUpperKeys containsObject:k]) {
                if (!mut) mut = [src mutableCopy];
                mut[k] = profile.regionCode;
            } else if ([mccMncKeys containsObject:k]) {
                if (!mut) mut = [src mutableCopy];
                mut[k] = profile.mccMnc;
            } else if ([k isEqualToString:@"mcc"]) {
                if (!mut) mut = [src mutableCopy];
                mut[k] = profile.mcc;
            } else if ([k isEqualToString:@"mnc"]) {
                if (!mut) mut = [src mutableCopy];
                mut[k] = profile.mnc;
            } else if ([k isEqualToString:@"carrier_name"]) {
                if (!mut) mut = [src mutableCopy];
                mut[k] = profile.carrierName;
            }
        }

        if (injectMissingCoreKeys && src.count > 0) {
            if (!mut) mut = [src mutableCopy];
            mut[@"region"] = profile.regionCode;
            mut[@"sys_region"] = profile.regionCode;
            mut[@"carrier_region"] = profile.regionCode;
            mut[@"residence"] = profile.regionCode;
            mut[@"mcc_mnc"] = profile.mccMnc;
        }

        if (mut) current = mut;
    }

    return [TTCMVersionSpoofModule patchVersionParamsInDictionary:current];
}

// Rewrites ONLY already-present region query parameters on a TTHttpRequest's URL,
// then delegates version query/User-Agent spoofing to TTCMVersionSpoofModule.
static void TTCMPatchRequestURLIfNeeded(id httpRequest) {
    if (!httpRequest) return;

    if (TTCMRegionActive()) {
        SEL getURLSel = NSSelectorFromString(@"URL");
        SEL setURLSel = NSSelectorFromString(@"setURL:");
        if ([httpRequest respondsToSelector:getURLSel] && [httpRequest respondsToSelector:setURLSel]) {
            NSURL *origURL = ((NSURL * (*)(id, SEL))objc_msgSend)(httpRequest, getURLSel);
            if ([origURL isKindOfClass:[NSURL class]] && origURL.query.length > 0) {
                NSURLComponents *comps = [NSURLComponents componentsWithURL:origURL resolvingAgainstBaseURL:NO];
                if (comps && comps.queryItems.count > 0) {
                    TTCMRegionProfile *profile = TTCMRegionCurrent();
                    BOOL changed = NO;
                    NSMutableArray<NSURLQueryItem *> *newItems = [NSMutableArray arrayWithCapacity:comps.queryItems.count];

                    for (NSURLQueryItem *item in comps.queryItems) {
                        NSString *name = item.name;
                        if ([name isEqualToString:@"region"] ||
                            [name isEqualToString:@"sys_region"] ||
                            [name isEqualToString:@"carrier_region"] ||
                            [name isEqualToString:@"carrier_region_v2"] ||
                            [name isEqualToString:@"residence"] ||
                            [name isEqualToString:@"op_region"] ||
                            [name isEqualToString:@"app_region"] ||
                            [name isEqualToString:@"account_region"] ||
                            [name isEqualToString:@"current_region"] ||
                            [name isEqualToString:@"store_region"] ||
                            [name isEqualToString:@"priority_region"]) {
                            if (![item.value isEqualToString:profile.regionCode]) {
                                [newItems addObject:[NSURLQueryItem queryItemWithName:name value:profile.regionCode]];
                                changed = YES;
                                continue;
                            }
                        } else if ([name isEqualToString:@"mcc_mnc"] || [name isEqualToString:@"carrier_mcc_mnc"]) {
                            if (![item.value isEqualToString:profile.mccMnc]) {
                                [newItems addObject:[NSURLQueryItem queryItemWithName:name value:profile.mccMnc]];
                                changed = YES;
                                continue;
                            }
                        }
                        [newItems addObject:item];
                    }

                    if (changed) {
                        comps.queryItems = newItems;
                        NSURL *patched = comps.URL;
                        if (patched) {
                            ((void (*)(id, SEL, NSURL *))objc_msgSend)(httpRequest, setURLSel, patched);
                        }
                    }
                }
            }
        }
    }

    [TTCMVersionSpoofModule patchVersionInHttpRequest:httpRequest];
}

#pragma mark - 1. System Hooks: CTCarrier / CTTelephonyNetworkInfo / NSLocale

static IMP orig_ct_mcc = NULL;
static NSString *hook_ct_mcc(id self, SEL _cmd) {
    NSString *orig = ((NSString * (*)(id, SEL))orig_ct_mcc)(self, _cmd);
    return TTCMRegionActive() ? TTCMRegionCurrent().mcc : orig;
}

static IMP orig_ct_mnc = NULL;
static NSString *hook_ct_mnc(id self, SEL _cmd) {
    NSString *orig = ((NSString * (*)(id, SEL))orig_ct_mnc)(self, _cmd);
    return TTCMRegionActive() ? TTCMRegionCurrent().mnc : orig;
}

static IMP orig_ct_iso = NULL;
static NSString *hook_ct_iso(id self, SEL _cmd) {
    NSString *orig = ((NSString * (*)(id, SEL))orig_ct_iso)(self, _cmd);
    return TTCMRegionActive() ? TTCMRegionCurrent().isoLower : orig;
}

static IMP orig_ct_name = NULL;
static NSString *hook_ct_name(id self, SEL _cmd) {
    NSString *orig = ((NSString * (*)(id, SEL))orig_ct_name)(self, _cmd);
    return TTCMRegionActive() ? TTCMRegionCurrent().carrierName : orig;
}

#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"

static CTCarrier *TTCMFallbackCarrier(void) {
    static CTCarrier *fallback = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        fallback = [[CTCarrier alloc] init];
    });
    return fallback;
}

static IMP orig_tni_providers = NULL;
static NSDictionary *hook_tni_providers(id self, SEL _cmd) {
    NSDictionary *orig = ((NSDictionary * (*)(id, SEL))orig_tni_providers)(self, _cmd);
    if (TTCMRegionActive() && (!orig || orig.count == 0)) {
        CTCarrier *fake = TTCMFallbackCarrier();
        if (fake) {
            return @{ @"0000000100000001": fake };
        }
    }
    return orig;
}

static IMP orig_tni_provider = NULL;
static id hook_tni_provider(id self, SEL _cmd) {
    id orig = ((id (*)(id, SEL))orig_tni_provider)(self, _cmd);
    if (TTCMRegionActive() && !orig) {
        return TTCMFallbackCarrier();
    }
    return orig;
}

#pragma clang diagnostic pop

// NSLocale hooks (with thread-local re-entrancy guard, supports concrete cluster subclasses)
static IMP orig_loc_country = NULL;
static NSString *hook_loc_country(id self, SEL _cmd) {
    NSString *orig = ((NSString * (*)(id, SEL))orig_loc_country)(self, _cmd);
    if (sInLocaleHook) return orig;
    sInLocaleHook = YES;
    NSString *res = TTCMRegionActive() ? TTCMRegionCurrent().regionCode : orig;
    sInLocaleHook = NO;
    return res;
}

static IMP orig_loc_region = NULL;
static NSString *hook_loc_region(id self, SEL _cmd) {
    NSString *orig = ((NSString * (*)(id, SEL))orig_loc_region)(self, _cmd);
    if (sInLocaleHook) return orig;
    sInLocaleHook = YES;
    NSString *res = TTCMRegionActive() ? TTCMRegionCurrent().regionCode : orig;
    sInLocaleHook = NO;
    return res;
}

static IMP orig_loc_objForKey = NULL;
static id hook_loc_objForKey(id self, SEL _cmd, NSLocaleKey key) {
    id orig = ((id (*)(id, SEL, NSLocaleKey))orig_loc_objForKey)(self, _cmd, key);
    if (sInLocaleHook || !key) return orig;
    if ([key isEqualToString:NSLocaleCountryCode]) {
        sInLocaleHook = YES;
        id res = TTCMRegionActive() ? TTCMRegionCurrent().regionCode : orig;
        sInLocaleHook = NO;
        return res;
    }
    return orig;
}

// Separate IMP slots for concrete __NSCFLocale subclass (NSLocale is a class cluster)
static IMP orig_cfloc_country = NULL;
static NSString *hook_cfloc_country(id self, SEL _cmd) {
    NSString *orig = ((NSString * (*)(id, SEL))orig_cfloc_country)(self, _cmd);
    if (sInLocaleHook) return orig;
    sInLocaleHook = YES;
    NSString *res = TTCMRegionActive() ? TTCMRegionCurrent().regionCode : orig;
    sInLocaleHook = NO;
    return res;
}

static IMP orig_cfloc_objForKey = NULL;
static id hook_cfloc_objForKey(id self, SEL _cmd, NSLocaleKey key) {
    id orig = ((id (*)(id, SEL, NSLocaleKey))orig_cfloc_objForKey)(self, _cmd, key);
    if (sInLocaleHook || !key) return orig;
    if ([key isEqualToString:NSLocaleCountryCode]) {
        sInLocaleHook = YES;
        id res = TTCMRegionActive() ? TTCMRegionCurrent().regionCode : orig;
        sInLocaleHook = NO;
        return res;
    }
    return orig;
}

#pragma mark - 2. TikTok Carrier & Region Managers

static IMP orig_ttr_iso = NULL;
static id hook_ttr_iso(id self, SEL _cmd) {
    id orig = ((id (*)(id, SEL))orig_ttr_iso)(self, _cmd);
    return TTCMRegionActive() ? TTCMRegionCurrent().isoLower : orig;
}

static IMP orig_ttr_mcc = NULL;
static id hook_ttr_mcc(id self, SEL _cmd) {
    id orig = ((id (*)(id, SEL))orig_ttr_mcc)(self, _cmd);
    return TTCMRegionActive() ? TTCMRegionCurrent().mcc : orig;
}

static IMP orig_ttr_mnc = NULL;
static id hook_ttr_mnc(id self, SEL _cmd) {
    id orig = ((id (*)(id, SEL))orig_ttr_mnc)(self, _cmd);
    return TTCMRegionActive() ? TTCMRegionCurrent().mnc : orig;
}

static IMP orig_ttr_name = NULL;
static id hook_ttr_name(id self, SEL _cmd) {
    id orig = ((id (*)(id, SEL))orig_ttr_name)(self, _cmd);
    return TTCMRegionActive() ? TTCMRegionCurrent().carrierName : orig;
}

// TIKTOKRegionManager class methods
#define DEFINE_REGION_STR_HOOK(suffix, field)                                        \
    static IMP orig_##suffix = NULL;                                                 \
    static id hook_##suffix(id self, SEL _cmd) {                                     \
        id orig = ((id (*)(id, SEL))orig_##suffix)(self, _cmd);                      \
        return TTCMRegionActive() ? TTCMRegionCurrent().field : orig;                \
    }

#define DEFINE_REGION_SETTER_HOOK(suffix, field)                                     \
    static IMP orig_##suffix = NULL;                                                 \
    static void hook_##suffix(id self, SEL _cmd, id val) {                           \
        id arg = TTCMRegionActive() ? TTCMRegionCurrent().field : val;               \
        ((void (*)(id, SEL, id))orig_##suffix)(self, _cmd, arg);                     \
    }

DEFINE_REGION_STR_HOOK(trm_region, regionCode)
DEFINE_REGION_STR_HOOK(trm_localRegion, regionCode)
DEFINE_REGION_STR_HOOK(trm_systemRegion, regionCode)
DEFINE_REGION_STR_HOOK(trm_carrierRegion, regionCode)
DEFINE_REGION_STR_HOOK(trm_storeRegion, regionCode)
DEFINE_REGION_STR_HOOK(trm_currentRegionV2, regionCode)
DEFINE_REGION_STR_HOOK(trm_mccmnc, mccMnc)

static IMP orig_trm_isRegion = NULL;
static BOOL hook_trm_isRegion(id self, SEL _cmd, id regionArg) {
    BOOL orig = ((BOOL (*)(id, SEL, id))orig_trm_isRegion)(self, _cmd, regionArg);
    if (!TTCMRegionActive()) return orig;
    if ([regionArg isKindOfClass:[NSString class]]) {
        return [(NSString *)regionArg caseInsensitiveCompare:TTCMRegionCurrent().regionCode] == NSOrderedSame;
    }
    return orig;
}

static IMP orig_trm_isInRegions = NULL;
static BOOL hook_trm_isInRegions(id self, SEL _cmd, id regionsArg) {
    BOOL orig = ((BOOL (*)(id, SEL, id))orig_trm_isInRegions)(self, _cmd, regionsArg);
    if (!TTCMRegionActive()) return orig;
    NSString *target = TTCMRegionCurrent().regionCode;
    if ([regionsArg isKindOfClass:[NSArray class]] || [regionsArg isKindOfClass:[NSSet class]]) {
        for (id item in regionsArg) {
            if ([item isKindOfClass:[NSString class]] &&
                [(NSString *)item caseInsensitiveCompare:target] == NSOrderedSame) {
                return YES;
            }
        }
        return NO;
    }
    return orig;
}

// TTKStoreRegionManager / TTKStoreRegionModel / TTKStoreRegionService / ATSRegionCacheManager
DEFINE_REGION_STR_HOOK(srm_fromTTNet, regionCode)
DEFINE_REGION_STR_HOOK(srm_fromCache, regionCode)
DEFINE_REGION_STR_HOOK(srmodel_storeRegion, regionCode)
DEFINE_REGION_SETTER_HOOK(srmodel_setStoreRegion, regionCode)
DEFINE_REGION_STR_HOOK(srs_getStoreRegion, regionCode)
DEFINE_REGION_STR_HOOK(srs_storeRegion, regionCode)
DEFINE_REGION_STR_HOOK(ats_getRegion, regionCode)
DEFINE_REGION_STR_HOOK(ats_region, regionCode)
DEFINE_REGION_STR_HOOK(ats_storeRegionFromCache, regionCode)

// TTInstallIDManager & BDInstallGlobalConfig
DEFINE_REGION_STR_HOOK(tid_currentAppRegion, regionCode)
DEFINE_REGION_SETTER_HOOK(tid_setCurrentAppRegion, regionCode)
DEFINE_REGION_STR_HOOK(bd_currentAppRegion, regionCode)
DEFINE_REGION_SETTER_HOOK(bd_setCurrentAppRegion, regionCode)

#pragma mark - 3. TTNetworkManager & TTNetworkManagerChromium

static IMP orig_nm_userBlockedState = NULL;
static BOOL hook_nm_userBlockedState(id self, SEL _cmd) {
    BOOL orig = ((BOOL (*)(id, SEL))orig_nm_userBlockedState)(self, _cmd);
    return TTCMRegionActive() ? NO : orig;
}

static IMP orig_nmc_userBlockedState = NULL;
static BOOL hook_nmc_userBlockedState(id self, SEL _cmd) {
    BOOL orig = ((BOOL (*)(id, SEL))orig_nmc_userBlockedState)(self, _cmd);
    return TTCMRegionActive() ? NO : orig;
}

static IMP orig_nmc_setUserBlocked = NULL;
static void hook_nmc_setUserBlocked(id self, SEL _cmd, BOOL blocked) {
    ((void (*)(id, SEL, BOOL))orig_nmc_setUserBlocked)(self, _cmd, TTCMRegionActive() ? NO : blocked);
}

static IMP orig_nmc_setUserBlockedInternal = NULL;
static void hook_nmc_setUserBlockedInternal(id self, SEL _cmd, BOOL blocked) {
    ((void (*)(id, SEL, BOOL))orig_nmc_setUserBlockedInternal)(self, _cmd, TTCMRegionActive() ? NO : blocked);
}

DEFINE_REGION_STR_HOOK(nm_userRegion, regionCode)
DEFINE_REGION_STR_HOOK(nmc_userRegion, regionCode)
DEFINE_REGION_SETTER_HOOK(nmc_setUserRegion, regionCode)
DEFINE_REGION_SETTER_HOOK(nmc_setUserRegionInternal, regionCode)

static IMP orig_nm_commonParams = NULL;
static id hook_nm_commonParams(id self, SEL _cmd) {
    id orig = ((id (*)(id, SEL))orig_nm_commonParams)(self, _cmd);
    return TTCMPatchRegionDict(orig, YES);
}

static IMP orig_nmc_pickCommonParams = NULL;
static id hook_nmc_pickCommonParams(id self, SEL _cmd, id url) {
    id orig = ((id (*)(id, SEL, id))orig_nmc_pickCommonParams)(self, _cmd, url);
    return TTCMPatchRegionDict(orig, YES);
}

static IMP orig_nmc_pickCommonParamsLvl = NULL;
static id hook_nmc_pickCommonParamsLvl(id self, SEL _cmd, id url, int level) {
    id orig = ((id (*)(id, SEL, id, int))orig_nmc_pickCommonParamsLvl)(self, _cmd, url, level);
    return TTCMPatchRegionDict(orig, YES);
}

#pragma mark - 4. AWENetworkCommonParamUtilites & AWENetworkCommonParamNonSensitive

#define DEFINE_DICT_PATCH_HOOK0(suffix, injectCore)                                  \
    static IMP orig_##suffix = NULL;                                                 \
    static id hook_##suffix(id self, SEL _cmd) {                                     \
        id orig = ((id (*)(id, SEL))orig_##suffix)(self, _cmd);                      \
        return TTCMPatchRegionDict(orig, injectCore);                                \
    }

#define DEFINE_DICT_PATCH_HOOK1(suffix, injectCore)                                  \
    static IMP orig_##suffix = NULL;                                                 \
    static id hook_##suffix(id self, SEL _cmd, id arg1) {                            \
        id orig = ((id (*)(id, SEL, id))orig_##suffix)(self, _cmd, arg1);            \
        return TTCMPatchRegionDict(orig, injectCore);                                \
    }

DEFINE_DICT_PATCH_HOOK0(awenp_cls_commonParameters, YES)
DEFINE_DICT_PATCH_HOOK1(awenp_cls_commonParametersForURL, YES)
DEFINE_DICT_PATCH_HOOK0(awenp_commonParams, YES)
DEFINE_DICT_PATCH_HOOK1(awenp_commonParamsForURL, YES)
DEFINE_DICT_PATCH_HOOK0(awenp_buildCommonParams, YES)
DEFINE_DICT_PATCH_HOOK0(awenp_buildConsistent, YES)
DEFINE_DICT_PATCH_HOOK0(awenp_buildDynamic, YES)

DEFINE_DICT_PATCH_HOOK0(awens_cls_commonParams, YES)
DEFINE_DICT_PATCH_HOOK0(awens_commonParams, YES)

#pragma mark - 5. TTHTTPRequestSerializerBaseChromium & TTHTTPRequestSerializerBase

static IMP orig_serC_reqFull = NULL;
static id hook_serC_reqFull(id self, SEL _cmd, id url, id header, id params, id method, id bodyBlock, id commonParams) {
    id p = TTCMPatchRegionDict(params, NO);
    id cp = TTCMPatchRegionDict(commonParams, YES);
    id req = ((id (*)(id, SEL, id, id, id, id, id, id))orig_serC_reqFull)(self, _cmd, url, header, p, method, bodyBlock, cp);
    TTCMPatchRequestURLIfNeeded(req);
    return req;
}

static IMP orig_serC_reqBypass = NULL;
static id hook_serC_reqBypass(id self, SEL _cmd, id url, id header, id params, id method, id bodyBlock, id commonParams, BOOL bypass) {
    id p = TTCMPatchRegionDict(params, NO);
    id cp = TTCMPatchRegionDict(commonParams, YES);
    id req = ((id (*)(id, SEL, id, id, id, id, id, id, BOOL))orig_serC_reqBypass)(self, _cmd, url, header, p, method, bodyBlock, cp, bypass);
    TTCMPatchRequestURLIfNeeded(req);
    return req;
}

static IMP orig_serC_reqShort = NULL;
static id hook_serC_reqShort(id self, SEL _cmd, id url, id params, id method, id bodyBlock, id commonParams) {
    id p = TTCMPatchRegionDict(params, NO);
    id cp = TTCMPatchRegionDict(commonParams, YES);
    id req = ((id (*)(id, SEL, id, id, id, id, id))orig_serC_reqShort)(self, _cmd, url, p, method, bodyBlock, cp);
    TTCMPatchRequestURLIfNeeded(req);
    return req;
}

static IMP orig_serC_reqModel = NULL;
static id hook_serC_reqModel(id self, SEL _cmd, id model, id commonParams) {
    id cp = TTCMPatchRegionDict(commonParams, YES);
    id req = ((id (*)(id, SEL, id, id))orig_serC_reqModel)(self, _cmd, model, cp);
    TTCMPatchRequestURLIfNeeded(req);
    return req;
}

static IMP orig_serB_reqFull = NULL;
static id hook_serB_reqFull(id self, SEL _cmd, id url, id header, id params, id method, id bodyBlock, id commonParams) {
    id p = TTCMPatchRegionDict(params, NO);
    id cp = TTCMPatchRegionDict(commonParams, YES);
    id req = ((id (*)(id, SEL, id, id, id, id, id, id))orig_serB_reqFull)(self, _cmd, url, header, p, method, bodyBlock, cp);
    TTCMPatchRequestURLIfNeeded(req);
    return req;
}

static IMP orig_serB_reqBypass = NULL;
static id hook_serB_reqBypass(id self, SEL _cmd, id url, id header, id params, id method, id bodyBlock, id commonParams, BOOL bypass) {
    id p = TTCMPatchRegionDict(params, NO);
    id cp = TTCMPatchRegionDict(commonParams, YES);
    id req = ((id (*)(id, SEL, id, id, id, id, id, id, BOOL))orig_serB_reqBypass)(self, _cmd, url, header, p, method, bodyBlock, cp, bypass);
    TTCMPatchRequestURLIfNeeded(req);
    return req;
}

#pragma mark - Module Installers

@implementation TTCMRegionBypassModule

+ (void)installSystemHooks {
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        int hooked = 0;

        // CTCarrier
        if (TTCMSwizzleInstanceNamed(@"CTCarrier", @selector(mobileCountryCode), (IMP)hook_ct_mcc, &orig_ct_mcc)) hooked++;
        if (TTCMSwizzleInstanceNamed(@"CTCarrier", @selector(mobileNetworkCode), (IMP)hook_ct_mnc, &orig_ct_mnc)) hooked++;
        if (TTCMSwizzleInstanceNamed(@"CTCarrier", @selector(isoCountryCode), (IMP)hook_ct_iso, &orig_ct_iso)) hooked++;
        if (TTCMSwizzleInstanceNamed(@"CTCarrier", @selector(carrierName), (IMP)hook_ct_name, &orig_ct_name)) hooked++;

        // CTTelephonyNetworkInfo
        if (TTCMSwizzleInstanceNamed(@"CTTelephonyNetworkInfo",
                                     NSSelectorFromString(@"serviceSubscriberCellularProviders"),
                                     (IMP)hook_tni_providers, &orig_tni_providers)) hooked++;
        if (TTCMSwizzleInstanceNamed(@"CTTelephonyNetworkInfo",
                                     NSSelectorFromString(@"subscriberCellularProvider"),
                                     (IMP)hook_tni_provider, &orig_tni_provider)) hooked++;

        // NSLocale + concrete cluster subclass (__NSCFLocale)
        Class locCls = [NSLocale class];
        if (TTCMSwizzleInstanceMethod(locCls, NSSelectorFromString(@"countryCode"), (IMP)hook_loc_country, &orig_loc_country)) hooked++;
        if (TTCMSwizzleInstanceMethod(locCls, NSSelectorFromString(@"regionCode"), (IMP)hook_loc_region, &orig_loc_region)) hooked++;
        if (TTCMSwizzleInstanceMethod(locCls, @selector(objectForKey:), (IMP)hook_loc_objForKey, &orig_loc_objForKey)) hooked++;

        Class concreteLocaleCls = [[NSLocale currentLocale] class];
        if (concreteLocaleCls && concreteLocaleCls != locCls) {
            if (TTCMSwizzleInstanceMethod(concreteLocaleCls, NSSelectorFromString(@"countryCode"), (IMP)hook_cfloc_country, &orig_cfloc_country)) hooked++;
            if (TTCMSwizzleInstanceMethod(concreteLocaleCls, @selector(objectForKey:), (IMP)hook_cfloc_objForKey, &orig_cfloc_objForKey)) hooked++;
        }

        TTCMLog(@"REGION", @"System hooks installed (%d active, target=%@)",
                hooked, [TTCMConfig shared].targetRegionCode);
    });
}

+ (void)installTikTokHooks {
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        int hooked = 0;

        // TTReachability
        if (TTCMSwizzleClassNamed(@"TTReachability", NSSelectorFromString(@"primaryCarrierIsoCountryCode"), (IMP)hook_ttr_iso, &orig_ttr_iso)) hooked++;
        if (TTCMSwizzleClassNamed(@"TTReachability", NSSelectorFromString(@"primaryCarrierMobileCountryCode"), (IMP)hook_ttr_mcc, &orig_ttr_mcc)) hooked++;
        if (TTCMSwizzleClassNamed(@"TTReachability", NSSelectorFromString(@"primaryCarrierMobileNetworkCode"), (IMP)hook_ttr_mnc, &orig_ttr_mnc)) hooked++;
        if (TTCMSwizzleClassNamed(@"TTReachability", NSSelectorFromString(@"primaryCarrierCarrierName"), (IMP)hook_ttr_name, &orig_ttr_name)) hooked++;

        // TIKTOKRegionManager
        if (TTCMSwizzleClassNamed(@"TIKTOKRegionManager", NSSelectorFromString(@"region"), (IMP)hook_trm_region, &orig_trm_region)) hooked++;
        if (TTCMSwizzleClassNamed(@"TIKTOKRegionManager", NSSelectorFromString(@"localRegion"), (IMP)hook_trm_localRegion, &orig_trm_localRegion)) hooked++;
        if (TTCMSwizzleClassNamed(@"TIKTOKRegionManager", NSSelectorFromString(@"systemRegion"), (IMP)hook_trm_systemRegion, &orig_trm_systemRegion)) hooked++;
        if (TTCMSwizzleClassNamed(@"TIKTOKRegionManager", NSSelectorFromString(@"carrierRegion"), (IMP)hook_trm_carrierRegion, &orig_trm_carrierRegion)) hooked++;
        if (TTCMSwizzleClassNamed(@"TIKTOKRegionManager", NSSelectorFromString(@"storeRegion"), (IMP)hook_trm_storeRegion, &orig_trm_storeRegion)) hooked++;
        if (TTCMSwizzleClassNamed(@"TIKTOKRegionManager", NSSelectorFromString(@"currentRegionV2"), (IMP)hook_trm_currentRegionV2, &orig_trm_currentRegionV2)) hooked++;
        if (TTCMSwizzleClassNamed(@"TIKTOKRegionManager", NSSelectorFromString(@"mccmnc"), (IMP)hook_trm_mccmnc, &orig_trm_mccmnc)) hooked++;
        if (TTCMSwizzleClassNamed(@"TIKTOKRegionManager", NSSelectorFromString(@"isRegion:"), (IMP)hook_trm_isRegion, &orig_trm_isRegion)) hooked++;
        if (TTCMSwizzleClassNamed(@"TIKTOKRegionManager", NSSelectorFromString(@"isInRegions:"), (IMP)hook_trm_isInRegions, &orig_trm_isInRegions)) hooked++;

        // Store & cache region managers
        if (TTCMSwizzleInstanceNamed(@"TTKStoreRegionManager", NSSelectorFromString(@"storeRegionFromTTNet"), (IMP)hook_srm_fromTTNet, &orig_srm_fromTTNet)) hooked++;
        if (TTCMSwizzleInstanceNamed(@"TTKStoreRegionManager", NSSelectorFromString(@"storeRegionFromCache"), (IMP)hook_srm_fromCache, &orig_srm_fromCache)) hooked++;
        if (TTCMSwizzleInstanceNamed(@"TTKStoreRegionModel", NSSelectorFromString(@"storeRegion"), (IMP)hook_srmodel_storeRegion, &orig_srmodel_storeRegion)) hooked++;
        if (TTCMSwizzleInstanceNamed(@"TTKStoreRegionModel", NSSelectorFromString(@"setStoreRegion:"), (IMP)hook_srmodel_setStoreRegion, &orig_srmodel_setStoreRegion)) hooked++;
        if (TTCMSwizzleInstanceNamed(@"TTKStoreRegionService", NSSelectorFromString(@"getStoreRegion"), (IMP)hook_srs_getStoreRegion, &orig_srs_getStoreRegion)) hooked++;
        if (TTCMSwizzleInstanceNamed(@"TTKStoreRegionService", NSSelectorFromString(@"storeRegion"), (IMP)hook_srs_storeRegion, &orig_srs_storeRegion)) hooked++;
        if (TTCMSwizzleInstanceNamed(@"ATSRegionCacheManager", NSSelectorFromString(@"getRegion"), (IMP)hook_ats_getRegion, &orig_ats_getRegion)) hooked++;
        if (TTCMSwizzleInstanceNamed(@"ATSRegionCacheManager", NSSelectorFromString(@"region"), (IMP)hook_ats_region, &orig_ats_region)) hooked++;
        if (TTCMSwizzleInstanceNamed(@"ATSRegionCacheManager", NSSelectorFromString(@"storeRegionFromCache"), (IMP)hook_ats_storeRegionFromCache, &orig_ats_storeRegionFromCache)) hooked++;

        // Install ID & BDInstallGlobalConfig
        if (TTCMSwizzleInstanceNamed(@"TTInstallIDManager", NSSelectorFromString(@"currentAppRegion"), (IMP)hook_tid_currentAppRegion, &orig_tid_currentAppRegion)) hooked++;
        if (TTCMSwizzleInstanceNamed(@"TTInstallIDManager", NSSelectorFromString(@"setCurrentAppRegion:"), (IMP)hook_tid_setCurrentAppRegion, &orig_tid_setCurrentAppRegion)) hooked++;
        if (TTCMSwizzleInstanceNamed(@"BDInstallGlobalConfig", NSSelectorFromString(@"currentAppRegion"), (IMP)hook_bd_currentAppRegion, &orig_bd_currentAppRegion)) hooked++;
        if (TTCMSwizzleInstanceNamed(@"BDInstallGlobalConfig", NSSelectorFromString(@"setCurrentAppRegion:"), (IMP)hook_bd_setCurrentAppRegion, &orig_bd_setCurrentAppRegion)) hooked++;

        // TTNetworkManager & TTNetworkManagerChromium (includes -userBlockedState -> NO)
        if (TTCMSwizzleInstanceNamed(@"TTNetworkManager", NSSelectorFromString(@"userBlockedState"), (IMP)hook_nm_userBlockedState, &orig_nm_userBlockedState)) hooked++;
        if (TTCMSwizzleInstanceNamed(@"TTNetworkManager", NSSelectorFromString(@"userRegion"), (IMP)hook_nm_userRegion, &orig_nm_userRegion)) hooked++;
        if (TTCMSwizzleInstanceNamed(@"TTNetworkManager", NSSelectorFromString(@"commonParams"), (IMP)hook_nm_commonParams, &orig_nm_commonParams)) hooked++;

        if (TTCMSwizzleInstanceNamed(@"TTNetworkManagerChromium", NSSelectorFromString(@"userBlockedState"), (IMP)hook_nmc_userBlockedState, &orig_nmc_userBlockedState)) hooked++;
        if (TTCMSwizzleInstanceNamed(@"TTNetworkManagerChromium", NSSelectorFromString(@"setUserBlockedState:"), (IMP)hook_nmc_setUserBlocked, &orig_nmc_setUserBlocked)) hooked++;
        if (TTCMSwizzleInstanceNamed(@"TTNetworkManagerChromium", NSSelectorFromString(@"setUserBlockedStateInternal:"), (IMP)hook_nmc_setUserBlockedInternal, &orig_nmc_setUserBlockedInternal)) hooked++;
        if (TTCMSwizzleInstanceNamed(@"TTNetworkManagerChromium", NSSelectorFromString(@"userRegion"), (IMP)hook_nmc_userRegion, &orig_nmc_userRegion)) hooked++;
        if (TTCMSwizzleInstanceNamed(@"TTNetworkManagerChromium", NSSelectorFromString(@"setUserRegion:"), (IMP)hook_nmc_setUserRegion, &orig_nmc_setUserRegion)) hooked++;
        if (TTCMSwizzleInstanceNamed(@"TTNetworkManagerChromium", NSSelectorFromString(@"setUserRegionInternal:"), (IMP)hook_nmc_setUserRegionInternal, &orig_nmc_setUserRegionInternal)) hooked++;
        if (TTCMSwizzleInstanceNamed(@"TTNetworkManagerChromium", NSSelectorFromString(@"pickCommonParams:"), (IMP)hook_nmc_pickCommonParams, &orig_nmc_pickCommonParams)) hooked++;
        if (TTCMSwizzleInstanceNamed(@"TTNetworkManagerChromium", NSSelectorFromString(@"pickCommonParams:commonParamLevel:"), (IMP)hook_nmc_pickCommonParamsLvl, &orig_nmc_pickCommonParamsLvl)) hooked++;

        // AWENetworkCommonParamUtilites & NonSensitive
        if (TTCMSwizzleClassNamed(@"AWENetworkCommonParamUtilites", NSSelectorFromString(@"commonParameters"), (IMP)hook_awenp_cls_commonParameters, &orig_awenp_cls_commonParameters)) hooked++;
        if (TTCMSwizzleClassNamed(@"AWENetworkCommonParamUtilites", NSSelectorFromString(@"commonParametersForURLString:"), (IMP)hook_awenp_cls_commonParametersForURL, &orig_awenp_cls_commonParametersForURL)) hooked++;
        if (TTCMSwizzleInstanceNamed(@"AWENetworkCommonParamUtilites", NSSelectorFromString(@"commonParams"), (IMP)hook_awenp_commonParams, &orig_awenp_commonParams)) hooked++;
        if (TTCMSwizzleInstanceNamed(@"AWENetworkCommonParamUtilites", NSSelectorFromString(@"commonParamsForURLString:"), (IMP)hook_awenp_commonParamsForURL, &orig_awenp_commonParamsForURL)) hooked++;
        if (TTCMSwizzleInstanceNamed(@"AWENetworkCommonParamUtilites", NSSelectorFromString(@"buildCommonParams"), (IMP)hook_awenp_buildCommonParams, &orig_awenp_buildCommonParams)) hooked++;
        if (TTCMSwizzleInstanceNamed(@"AWENetworkCommonParamUtilites", NSSelectorFromString(@"buildConsistentCommonParams"), (IMP)hook_awenp_buildConsistent, &orig_awenp_buildConsistent)) hooked++;
        if (TTCMSwizzleInstanceNamed(@"AWENetworkCommonParamUtilites", NSSelectorFromString(@"buildDynamicCommonParams"), (IMP)hook_awenp_buildDynamic, &orig_awenp_buildDynamic)) hooked++;

        if (TTCMSwizzleClassNamed(@"AWENetworkCommonParamNonSensitive", NSSelectorFromString(@"commonParamsNonSensitive"), (IMP)hook_awens_cls_commonParams, &orig_awens_cls_commonParams)) hooked++;
        if (TTCMSwizzleInstanceNamed(@"AWENetworkCommonParamNonSensitive", NSSelectorFromString(@"commonParams"), (IMP)hook_awens_commonParams, &orig_awens_commonParams)) hooked++;

        // Request serializers
        if (TTCMSwizzleInstanceNamed(@"TTHTTPRequestSerializerBaseChromium",
                                     NSSelectorFromString(@"URLRequestWithURL:headerField:params:method:constructingBodyBlock:commonParams:"),
                                     (IMP)hook_serC_reqFull, &orig_serC_reqFull)) hooked++;
        if (TTCMSwizzleInstanceNamed(@"TTHTTPRequestSerializerBaseChromium",
                                     NSSelectorFromString(@"URLRequestWithURL:headerField:params:method:constructingBodyBlock:commonParams:bypassXWwwFormUrlencoded:"),
                                     (IMP)hook_serC_reqBypass, &orig_serC_reqBypass)) hooked++;
        if (TTCMSwizzleInstanceNamed(@"TTHTTPRequestSerializerBaseChromium",
                                     NSSelectorFromString(@"URLRequestWithURL:params:method:constructingBodyBlock:commonParams:"),
                                     (IMP)hook_serC_reqShort, &orig_serC_reqShort)) hooked++;
        if (TTCMSwizzleInstanceNamed(@"TTHTTPRequestSerializerBaseChromium",
                                     NSSelectorFromString(@"URLRequestWithRequestModel:commonParams:"),
                                     (IMP)hook_serC_reqModel, &orig_serC_reqModel)) hooked++;

        if (TTCMSwizzleInstanceNamed(@"TTHTTPRequestSerializerBase",
                                     NSSelectorFromString(@"URLRequestWithURL:headerField:params:method:constructingBodyBlock:commonParams:"),
                                     (IMP)hook_serB_reqFull, &orig_serB_reqFull)) hooked++;
        if (TTCMSwizzleInstanceNamed(@"TTHTTPRequestSerializerBase",
                                     NSSelectorFromString(@"URLRequestWithURL:headerField:params:method:constructingBodyBlock:commonParams:bypassXWwwFormUrlencoded:"),
                                     (IMP)hook_serB_reqBypass, &orig_serB_reqBypass)) hooked++;

        TTCMLog(@"REGION", @"Module 2 TikTok hooks installed (%d active, target=%@)",
                hooked, [TTCMConfig shared].targetRegionCode);
    });
}

@end
