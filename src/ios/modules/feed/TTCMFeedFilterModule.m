#import "TTCMFeedFilterModule.h"
#import "../../TTCMConfig.h"
#import "../../TTCMLogger.h"
#import "../../TTCMSwizzle.h"

#import <objc/message.h>
#import <objc/runtime.h>

#pragma mark - Safe AWEAwemeModel Predicates (Verified 48.3.0 Encodings)

static inline BOOL TTCMCallBool(id target, SEL sel) {
    if (!target || !sel || ![target respondsToSelector:sel]) return NO;
    return ((BOOL (*)(id, SEL))objc_msgSend)(target, sel);
}

static inline id TTCMCallObject(id target, SEL sel) {
    if (!target || !sel || ![target respondsToSelector:sel]) return nil;
    return ((id (*)(id, SEL))objc_msgSend)(target, sel);
}

static inline BOOL TTCMNonEmptyValue(id obj) {
    if (!obj || obj == [NSNull null]) return NO;
    if ([obj isKindOfClass:[NSString class]]) return [(NSString *)obj length] > 0;
    if ([obj isKindOfClass:[NSArray class]]) return [(NSArray *)obj count] > 0;
    if ([obj isKindOfClass:[NSDictionary class]]) return [(NSDictionary *)obj count] > 0;
    return YES;
}

static BOOL TTCMIsOfficialAd(id model) {
    static SEL selIsAds, selIsSoftAds, selHasAd, selIsAdsOrPseudo, selIsNoAccountAd, selOriginAdInfo, selAdStoryVideo;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        selIsAds         = NSSelectorFromString(@"isAds");
        selIsSoftAds     = NSSelectorFromString(@"isSoftAds");
        selHasAd         = NSSelectorFromString(@"hasAd");
        selIsAdsOrPseudo = NSSelectorFromString(@"isAdsOrPseudoAds");
        selIsNoAccountAd = NSSelectorFromString(@"isNoAccountAd");
        selOriginAdInfo  = NSSelectorFromString(@"originAdInfo");
        selAdStoryVideo  = NSSelectorFromString(@"adStoryVideo");
    });

    if (TTCMCallBool(model, selIsAds)) return YES;
    if (TTCMCallBool(model, selIsSoftAds)) return YES;
    if (TTCMCallBool(model, selHasAd)) return YES;
    if (TTCMCallBool(model, selIsAdsOrPseudo)) return YES;
    if (TTCMCallBool(model, selIsNoAccountAd)) return YES;
    if (TTCMNonEmptyValue(TTCMCallObject(model, selOriginAdInfo))) return YES;
    if (TTCMNonEmptyValue(TTCMCallObject(model, selAdStoryVideo))) return YES;
    return NO;
}

static BOOL TTCMIsLiveItem(id model) {
    static SEL selIsLive, selIsLiveHighlight, selIsLivePlaceholder;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        selIsLive            = NSSelectorFromString(@"isLive");
        selIsLiveHighlight   = NSSelectorFromString(@"isLiveHighlightCard");
        selIsLivePlaceholder = NSSelectorFromString(@"isLivePlaybackPlaceholder");
    });

    if (TTCMCallBool(model, selIsLive)) return YES;
    if (TTCMCallBool(model, selIsLiveHighlight)) return YES;
    if (TTCMCallBool(model, selIsLivePlaceholder)) return YES;
    return NO;
}

static BOOL TTCMIsShopItem(id model) {
    static SEL selHasProductsVSA, selIsLiveHasProducts, selProductInfo, selOutflowProduct, selSelectionCard;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        selHasProductsVSA    = NSSelectorFromString(@"hasProductsOfVSA");
        selIsLiveHasProducts = NSSelectorFromString(@"isLiveHasProducts");
        selProductInfo       = NSSelectorFromString(@"productInfo");
        selOutflowProduct    = NSSelectorFromString(@"outflowProductData");
        selSelectionCard     = NSSelectorFromString(@"feedProductSelectionCardProductInfoModel");
    });

    if (TTCMCallBool(model, selHasProductsVSA)) return YES;
    if (TTCMCallBool(model, selIsLiveHasProducts)) return YES;
    if (TTCMNonEmptyValue(TTCMCallObject(model, selProductInfo))) return YES;
    if (TTCMNonEmptyValue(TTCMCallObject(model, selOutflowProduct))) return YES;
    if (TTCMNonEmptyValue(TTCMCallObject(model, selSelectionCard))) return YES;
    return NO;
}

static BOOL TTCMShouldFilterAweme(id model, NSUInteger *outReason) {
    if (!model) return NO;
    TTCMConfig *cfg = [TTCMConfig shared];
    if (!cfg.feedFilterEnabled) return NO;

    if (cfg.filterAdsEnabled && TTCMIsOfficialAd(model)) {
        if (outReason) *outReason = 1; // Ad
        return YES;
    }
    if (cfg.filterLiveEnabled && TTCMIsLiveItem(model)) {
        if (outReason) *outReason = 2; // Live
        return YES;
    }
    if (cfg.filterShopEnabled && TTCMIsShopItem(model)) {
        if (outReason) *outReason = 3; // Shop
        return YES;
    }
    return NO;
}

// Filters an NSArray of AWEAwemeModel safely without ever turning a non-empty feed batch
// into an empty array that could stall TikTok's feed pagination cursor.
static NSArray *TTCMFilterAwemeArray(NSArray *input, NSString *sourceTag) {
    if (![input isKindOfClass:[NSArray class]] || input.count == 0) return input;

    TTCMConfig *cfg = [TTCMConfig shared];
    if (!cfg.feedFilterEnabled || (!cfg.filterAdsEnabled && !cfg.filterLiveEnabled && !cfg.filterShopEnabled)) {
        return input;
    }

    static Class awemeCls = Nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        awemeCls = NSClassFromString(@"AWEAwemeModel");
    });

    NSMutableArray *kept = [NSMutableArray arrayWithCapacity:input.count];
    NSUInteger removedAds = 0, removedLive = 0, removedShop = 0;
    id fallbackCandidate = nil;

    for (id item in input) {
        if (awemeCls && ![item isKindOfClass:awemeCls]) {
            [kept addObject:item];
            continue;
        }
        NSUInteger reason = 0;
        if (TTCMShouldFilterAweme(item, &reason)) {
            if (reason == 1) removedAds++;
            else if (reason == 2) {
                removedLive++;
                if (!fallbackCandidate) fallbackCandidate = item;
            } else if (reason == 3) {
                removedShop++;
                if (!fallbackCandidate) fallbackCandidate = item;
            }
        } else {
            [kept addObject:item];
        }
    }

    NSUInteger totalRemoved = removedAds + removedLive + removedShop;
    if (totalRemoved == 0) {
        return input;
    }

    // Pagination safety guard: never return an empty array for a non-empty feed response
    if (kept.count == 0) {
        id keepOne = fallbackCandidate ?: input.lastObject;
        if (keepOne) {
            [kept addObject:keepOne];
            TTCMLog(@"FEED", @"[%@] Batch was 100%% filtered (%lu/%lu); kept 1 fallback item to protect pagination",
                    sourceTag, (unsigned long)totalRemoved, (unsigned long)input.count);
        }
    } else {
        TTCMLog(@"FEED", @"[%@] Filtered %lu/%lu items (ads=%lu live=%lu shop=%lu)",
                sourceTag, (unsigned long)totalRemoved, (unsigned long)input.count,
                (unsigned long)removedAds, (unsigned long)removedLive, (unsigned long)removedShop);
    }

    return [input isKindOfClass:[NSMutableArray class]] ? kept : [kept copy];
}

#pragma mark - Hook Implementations

// 1. AWEAwemeResponseModel
static IMP orig_resp_setAwemeList = NULL;
static void hook_resp_setAwemeList(id self, SEL _cmd, id list) {
    id filtered = TTCMFilterAwemeArray(list, @"Resp.awemeList");
    ((void (*)(id, SEL, id))orig_resp_setAwemeList)(self, _cmd, filtered);
}

static IMP orig_resp_setSplashList = NULL;
static void hook_resp_setSplashList(id self, SEL _cmd, id list) {
    TTCMConfig *cfg = [TTCMConfig shared];
    if (cfg.feedFilterEnabled && cfg.filterAdsEnabled && [list isKindOfClass:[NSArray class]] && [(NSArray *)list count] > 0) {
        TTCMLog(@"FEED", @"[Resp.splash] Cleared %lu awesomeSplash ads", (unsigned long)[(NSArray *)list count]);
        list = @[];
    }
    ((void (*)(id, SEL, id))orig_resp_setSplashList)(self, _cmd, list);
}

// 2. AWEHotListDataController (For You feed)
static IMP orig_hot_transfer1 = NULL;
static id hook_hot_transfer1(id self, SEL _cmd, id array) {
    id res = ((id (*)(id, SEL, id))orig_hot_transfer1)(self, _cmd, TTCMFilterAwemeArray(array, @"Hot.transfer"));
    return TTCMFilterAwemeArray(res, @"Hot.transferOut");
}

static IMP orig_hot_transfer2 = NULL;
static id hook_hot_transfer2(id self, SEL _cmd, id array, NSInteger pullType) {
    id res = ((id (*)(id, SEL, id, NSInteger))orig_hot_transfer2)(self, _cmd, TTCMFilterAwemeArray(array, @"Hot.transferPull"), pullType);
    return TTCMFilterAwemeArray(res, @"Hot.transferPullOut");
}

static IMP orig_hot_refresh = NULL;
static id hook_hot_refresh(id self, SEL _cmd, id array, BOOL cleanRefresh, id requestId) {
    id filtered = TTCMFilterAwemeArray(array, @"Hot.refresh");
    return ((id (*)(id, SEL, id, BOOL, id))orig_hot_refresh)(self, _cmd, filtered, cleanRefresh, requestId);
}

static IMP orig_hot_loadmore = NULL;
static id hook_hot_loadmore(id self, SEL _cmd, id array, id requestId) {
    id filtered = TTCMFilterAwemeArray(array, @"Hot.loadmore");
    return ((id (*)(id, SEL, id, id))orig_hot_loadmore)(self, _cmd, filtered, requestId);
}

// 3. TTKFeedBaseDataController
static IMP orig_base_transfer = NULL;
static id hook_base_transfer(id self, SEL _cmd, id array) {
    id res = ((id (*)(id, SEL, id))orig_base_transfer)(self, _cmd, TTCMFilterAwemeArray(array, @"Base.transfer"));
    return TTCMFilterAwemeArray(res, @"Base.transferOut");
}

static IMP orig_base_refresh = NULL;
static id hook_base_refresh(id self, SEL _cmd, id array, BOOL cleanRefresh, id requestId) {
    id filtered = TTCMFilterAwemeArray(array, @"Base.refresh");
    return ((id (*)(id, SEL, id, BOOL, id))orig_base_refresh)(self, _cmd, filtered, cleanRefresh, requestId);
}

static IMP orig_base_loadmore = NULL;
static id hook_base_loadmore(id self, SEL _cmd, id array, id requestId) {
    id filtered = TTCMFilterAwemeArray(array, @"Base.loadmore");
    return ((id (*)(id, SEL, id, id))orig_base_loadmore)(self, _cmd, filtered, requestId);
}

// 4. TTKFriendsFeedDataController
static IMP orig_friends_transfer = NULL;
static id hook_friends_transfer(id self, SEL _cmd, id response) {
    id res = ((id (*)(id, SEL, id))orig_friends_transfer)(self, _cmd, response);
    return TTCMFilterAwemeArray(res, @"Friends.transfer");
}

#pragma mark - Module Install

@implementation TTCMFeedFilterModule

+ (void)install {
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        int hooked = 0;

        if (TTCMSwizzleInstanceNamed(@"AWEAwemeResponseModel",
                                     NSSelectorFromString(@"setAwemeList:"),
                                     (IMP)hook_resp_setAwemeList, &orig_resp_setAwemeList)) hooked++;
        if (TTCMSwizzleInstanceNamed(@"AWEAwemeResponseModel",
                                     NSSelectorFromString(@"setAwesomeSplashList:"),
                                     (IMP)hook_resp_setSplashList, &orig_resp_setSplashList)) hooked++;

        if (TTCMSwizzleInstanceNamed(@"AWEHotListDataController",
                                     NSSelectorFromString(@"transferAwemeListIfNeededWithArray:"),
                                     (IMP)hook_hot_transfer1, &orig_hot_transfer1)) hooked++;
        if (TTCMSwizzleInstanceNamed(@"AWEHotListDataController",
                                     NSSelectorFromString(@"transferAwemeListIfNeededWithArray:pullType:"),
                                     (IMP)hook_hot_transfer2, &orig_hot_transfer2)) hooked++;
        if (TTCMSwizzleInstanceNamed(@"AWEHotListDataController",
                                     NSSelectorFromString(@"_refreshDataSourceWithArray:cleanRefresh:requestId:"),
                                     (IMP)hook_hot_refresh, &orig_hot_refresh)) hooked++;
        if (TTCMSwizzleInstanceNamed(@"AWEHotListDataController",
                                     NSSelectorFromString(@"_loadmoreDataSourceWithArray:requestId:"),
                                     (IMP)hook_hot_loadmore, &orig_hot_loadmore)) hooked++;

        if (TTCMSwizzleInstanceNamed(@"TTKFeedBaseDataController",
                                     NSSelectorFromString(@"transferAwemeListIfNeededWithArray:"),
                                     (IMP)hook_base_transfer, &orig_base_transfer)) hooked++;
        if (TTCMSwizzleInstanceNamed(@"TTKFeedBaseDataController",
                                     NSSelectorFromString(@"_refreshDataSourceWithArray:cleanRefresh:requestId:"),
                                     (IMP)hook_base_refresh, &orig_base_refresh)) hooked++;
        if (TTCMSwizzleInstanceNamed(@"TTKFeedBaseDataController",
                                     NSSelectorFromString(@"_loadmoreDataSourceWithArray:requestId:"),
                                     (IMP)hook_base_loadmore, &orig_base_loadmore)) hooked++;

        if (TTCMSwizzleInstanceNamed(@"TTKFriendsFeedDataController",
                                     NSSelectorFromString(@"transferResponseToAwemeList:"),
                                     (IMP)hook_friends_transfer, &orig_friends_transfer)) hooked++;

        TTCMLog(@"FEED", @"Module 3 installed (%d hooks active)", hooked);
    });
}

@end
