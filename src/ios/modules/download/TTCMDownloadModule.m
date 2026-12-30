#import "TTCMDownloadModule.h"
#import "../../TTCMConfig.h"
#import "../../TTCMLogger.h"
#import "../../TTCMSwizzle.h"
#import "../../TTCMToast.h"

#import <Photos/Photos.h>
#import <objc/message.h>
#import <objc/runtime.h>
#import <os/lock.h>

static os_unfair_lock sActiveAwemeLock = OS_UNFAIR_LOCK_INIT;
static __weak id sLastActiveAwemeModel = nil;

#pragma mark - Helpers: Clean Max-Quality URL Extraction

static inline BOOL TTCMDownloadActive(void) {
    return [TTCMConfig shared].downloadNoWMEnabled;
}

static inline id TTCMGetObj(id target, SEL sel) {
    if (!target || !sel || ![target respondsToSelector:sel]) return nil;
    return ((id (*)(id, SEL))objc_msgSend)(target, sel);
}

static NSArray<NSString *> *TTCMExtractURLsFromURLModel(id urlModel) {
    if (!urlModel) return @[];
    NSMutableArray<NSString *> *out = [NSMutableArray array];
    for (NSString *selName in @[@"URLList", @"originURLList"]) {
        id list = TTCMGetObj(urlModel, NSSelectorFromString(selName));
        if ([list isKindOfClass:[NSArray class]]) {
            for (id item in (NSArray *)list) {
                if ([item isKindOfClass:[NSString class]] &&
                    ([(NSString *)item hasPrefix:@"https://"] || [(NSString *)item hasPrefix:@"http://"])) {
                    if (![out containsObject:item]) {
                        [out addObject:(NSString *)item];
                    }
                }
            }
        }
    }
    return out;
}

static BOOL TTCMURLModelHasValidURLs(id urlModel) {
    return TTCMExtractURLsFromURLModel(urlModel).count > 0;
}

// Selects the highest-bitrate iOS-compatible (non-VVC/H.266) clean AWEURLModel from AWEVideoModel.
static id TTCMBestCleanVideoURLModel(id videoModel) {
    if (!videoModel) return nil;

    id bestModel = nil;
    long long bestBitrate = -1;

    id bitrateModels = TTCMGetObj(videoModel, NSSelectorFromString(@"bitrateModels"));
    if ([bitrateModels isKindOfClass:[NSArray class]]) {
        SEL playAddrSel = NSSelectorFromString(@"playAddr");
        SEL bitrateSel = NSSelectorFromString(@"bitrate");
        SEL codecSel = NSSelectorFromString(@"codec");
        SEL gearSel = NSSelectorFromString(@"gearName");

        for (id bs in (NSArray *)bitrateModels) {
            // Skip H.266 / VVC streams that iOS Photos cannot play natively
            id codec = TTCMGetObj(bs, codecSel);
            if ([codec isKindOfClass:[NSString class]]) {
                NSString *lc = [(NSString *)codec lowercaseString];
                if ([lc containsString:@"266"] || [lc containsString:@"vvc"]) continue;
            }
            id gear = TTCMGetObj(bs, gearSel);
            if ([gear isKindOfClass:[NSString class]]) {
                NSString *lg = [(NSString *)gear lowercaseString];
                if ([lg containsString:@"266"] || [lg containsString:@"vvc"]) continue;
            }

            id addr = TTCMGetObj(bs, playAddrSel);
            if (!TTCMURLModelHasValidURLs(addr)) continue;

            long long br = 0;
            id brObj = TTCMGetObj(bs, bitrateSel);
            if ([brObj respondsToSelector:@selector(longLongValue)]) {
                br = [(NSNumber *)brObj longLongValue];
            }

            if (!bestModel || br > bestBitrate) {
                bestModel = addr;
                bestBitrate = br;
            }
        }
    }

    if (bestModel) return bestModel;

    id playURL = TTCMGetObj(videoModel, NSSelectorFromString(@"playURL"));
    if (TTCMURLModelHasValidURLs(playURL)) return playURL;

    id h264URL = TTCMGetObj(videoModel, NSSelectorFromString(@"h264URL"));
    if (TTCMURLModelHasValidURLs(h264URL)) return h264URL;

    return nil;
}

#pragma mark - 1. Author Restriction & ACL Hooks

static IMP orig_aweme_preventDownload = NULL;
static BOOL hook_aweme_preventDownload(id self, SEL _cmd) {
    BOOL orig = ((BOOL (*)(id, SEL))orig_aweme_preventDownload)(self, _cmd);
    return TTCMDownloadActive() ? NO : orig;
}

static IMP orig_aweme_disableDownload = NULL;
static BOOL hook_aweme_disableDownload(id self, SEL _cmd) {
    BOOL orig = ((BOOL (*)(id, SEL))orig_aweme_disableDownload)(self, _cmd);
    return TTCMDownloadActive() ? NO : orig;
}

static IMP orig_vc_allowDownload = NULL;
static BOOL hook_vc_allowDownload(id self, SEL _cmd) {
    BOOL orig = ((BOOL (*)(id, SEL))orig_vc_allowDownload)(self, _cmd);
    return TTCMDownloadActive() ? YES : orig;
}

static IMP orig_vc_preventDownloadType = NULL;
static NSInteger hook_vc_preventDownloadType(id self, SEL _cmd) {
    NSInteger orig = ((NSInteger (*)(id, SEL))orig_vc_preventDownloadType)(self, _cmd);
    return TTCMDownloadActive() ? 0 : orig;
}

static IMP orig_acl_status = NULL;
static NSUInteger hook_acl_status(id self, SEL _cmd) {
    NSUInteger orig = ((NSUInteger (*)(id, SEL))orig_acl_status)(self, _cmd);
    return TTCMDownloadActive() ? 0 : orig;
}

static IMP orig_acl_showType = NULL;
static NSUInteger hook_acl_showType(id self, SEL _cmd) {
    NSUInteger orig = ((NSUInteger (*)(id, SEL))orig_acl_showType)(self, _cmd);
    if (TTCMDownloadActive() && orig < 2) {
        return 2; // 2 = visible & enabled in TikTok ACL
    }
    return orig;
}

static IMP orig_acl_watermarkType = NULL;
static NSUInteger hook_acl_watermarkType(id self, SEL _cmd) {
    NSUInteger orig = ((NSUInteger (*)(id, SEL))orig_acl_watermarkType)(self, _cmd);
    return TTCMDownloadActive() ? 0 : orig;
}

static IMP orig_acl_shouldMute = NULL;
static BOOL hook_acl_shouldMute(id self, SEL _cmd) {
    BOOL orig = ((BOOL (*)(id, SEL))orig_acl_shouldMute)(self, _cmd);
    return TTCMDownloadActive() ? NO : orig;
}

static IMP orig_opt_allowNoWM = NULL;
static BOOL hook_opt_allowNoWM(id self, SEL _cmd) {
    BOOL orig = ((BOOL (*)(id, SEL))orig_opt_allowNoWM)(self, _cmd);
    return TTCMDownloadActive() ? YES : orig;
}

static IMP orig_opt_shouldMute = NULL;
static BOOL hook_opt_shouldMute(id self, SEL _cmd) {
    BOOL orig = ((BOOL (*)(id, SEL))orig_opt_shouldMute)(self, _cmd);
    return TTCMDownloadActive() ? NO : orig;
}

#pragma mark - 2. Video & Photo Model Clean URL Hooks

static IMP orig_video_downloadURL = NULL;
static id hook_video_downloadURL(id self, SEL _cmd) {
    id orig = ((id (*)(id, SEL))orig_video_downloadURL)(self, _cmd);
    if (!TTCMDownloadActive()) return orig;
    id clean = TTCMBestCleanVideoURLModel(self);
    return clean ?: orig;
}

static IMP orig_video_downloadNoWMURL = NULL;
static id hook_video_downloadNoWMURL(id self, SEL _cmd) {
    id orig = ((id (*)(id, SEL))orig_video_downloadNoWMURL)(self, _cmd);
    if (!TTCMDownloadActive()) return orig;
    id clean = TTCMBestCleanVideoURLModel(self);
    return clean ?: orig;
}

static IMP orig_photo_ownerWMURL = NULL;
static id hook_photo_ownerWMURL(id self, SEL _cmd) {
    id orig = ((id (*)(id, SEL))orig_photo_ownerWMURL)(self, _cmd);
    if (!TTCMDownloadActive()) return orig;
    id clean = TTCMGetObj(self, NSSelectorFromString(@"originPhotoURL"));
    return TTCMURLModelHasValidURLs(clean) ? clean : orig;
}

static IMP orig_photo_userWMURL = NULL;
static id hook_photo_userWMURL(id self, SEL _cmd) {
    id orig = ((id (*)(id, SEL))orig_photo_userWMURL)(self, _cmd);
    if (!TTCMDownloadActive()) return orig;
    id clean = TTCMGetObj(self, NSSelectorFromString(@"originPhotoURL"));
    return TTCMURLModelHasValidURLs(clean) ? clean : orig;
}

#pragma mark - 3. AWEMediaDownload Pipeline Hooks

static IMP orig_cfg_isForbid = NULL;
static BOOL hook_cfg_isForbid(id self, SEL _cmd) {
    BOOL orig = ((BOOL (*)(id, SEL))orig_cfg_isForbid)(self, _cmd);
    return TTCMDownloadActive() ? NO : orig;
}

static IMP orig_cfg_forbidUnreviewed = NULL;
static BOOL hook_cfg_forbidUnreviewed(id self, SEL _cmd) {
    BOOL orig = ((BOOL (*)(id, SEL))orig_cfg_forbidUnreviewed)(self, _cmd);
    return TTCMDownloadActive() ? NO : orig;
}

static IMP orig_cfg_needClientWM = NULL;
static BOOL hook_cfg_needClientWM(id self, SEL _cmd) {
    BOOL orig = ((BOOL (*)(id, SEL))orig_cfg_needClientWM)(self, _cmd);
    return TTCMDownloadActive() ? NO : orig;
}

static IMP orig_cfg_serverCaptionWM = NULL;
static BOOL hook_cfg_serverCaptionWM(id self, SEL _cmd) {
    BOOL orig = ((BOOL (*)(id, SEL))orig_cfg_serverCaptionWM)(self, _cmd);
    return TTCMDownloadActive() ? NO : orig;
}

static IMP orig_cfg_shouldMute = NULL;
static BOOL hook_cfg_shouldMute(id self, SEL _cmd) {
    BOOL orig = ((BOOL (*)(id, SEL))orig_cfg_shouldMute)(self, _cmd);
    return TTCMDownloadActive() ? NO : orig;
}

static id TTCMCleanDownloadURLForConfig(id configObj, id origURL) {
    id aweme = TTCMGetObj(configObj, NSSelectorFromString(@"awemeModel"));
    if (!aweme) {
        id opts = TTCMGetObj(configObj, NSSelectorFromString(@"downloadOptions"));
        aweme = TTCMGetObj(opts, NSSelectorFromString(@"awemeModel"));
    }
    id video = TTCMGetObj(aweme, NSSelectorFromString(@"video"));
    id clean = TTCMBestCleanVideoURLModel(video);
    if (!clean) return origURL;

    // Match return type of origURL (AWEURLModel vs NSURL vs NSString) safely
    if ([origURL isKindOfClass:[NSURL class]]) {
        NSString *first = TTCMExtractURLsFromURLModel(clean).firstObject;
        return first ? ([NSURL URLWithString:first] ?: origURL) : origURL;
    }
    if ([origURL isKindOfClass:[NSString class]]) {
        return TTCMExtractURLsFromURLModel(clean).firstObject ?: origURL;
    }
    return clean;
}

static IMP orig_cfg_downloadURL = NULL;
static id hook_cfg_downloadURL(id self, SEL _cmd) {
    id orig = ((id (*)(id, SEL))orig_cfg_downloadURL)(self, _cmd);
    if (!TTCMDownloadActive()) return orig;
    return TTCMCleanDownloadURLForConfig(self, orig);
}

static IMP orig_cfg_serverWMURL = NULL;
static id hook_cfg_serverWMURL(id self, SEL _cmd) {
    id orig = ((id (*)(id, SEL))orig_cfg_serverWMURL)(self, _cmd);
    if (!TTCMDownloadActive()) return orig;
    return TTCMCleanDownloadURLForConfig(self, orig);
}

static IMP orig_cfg_clientNoWMURL = NULL;
static id hook_cfg_clientNoWMURL(id self, SEL _cmd) {
    id orig = ((id (*)(id, SEL))orig_cfg_clientNoWMURL)(self, _cmd);
    if (!TTCMDownloadActive()) return orig;
    return TTCMCleanDownloadURLForConfig(self, orig);
}

static IMP orig_cfg_liveServerWM = NULL;
static id hook_cfg_liveServerWM(id self, SEL _cmd, id photoArg) {
    if (TTCMDownloadActive()) {
        SEL noWMSel = NSSelectorFromString(@"p_liveNoWatermarkURLFrom:");
        if ([self respondsToSelector:noWMSel]) {
            id clean = ((id (*)(id, SEL, id))objc_msgSend)(self, noWMSel, photoArg);
            if (clean) return clean;
        }
    }
    return ((id (*)(id, SEL, id))orig_cfg_liveServerWM)(self, _cmd, photoArg);
}

// Base AWEMediaDownloadConfig hooks (in case a subclass doesn't override Common)
static IMP orig_baseCfg_isForbid = NULL;
static BOOL hook_baseCfg_isForbid(id self, SEL _cmd) {
    BOOL orig = ((BOOL (*)(id, SEL))orig_baseCfg_isForbid)(self, _cmd);
    return TTCMDownloadActive() ? NO : orig;
}

static IMP orig_baseCfg_needClientWM = NULL;
static BOOL hook_baseCfg_needClientWM(id self, SEL _cmd) {
    BOOL orig = ((BOOL (*)(id, SEL))orig_baseCfg_needClientWM)(self, _cmd);
    return TTCMDownloadActive() ? NO : orig;
}

static IMP orig_wmStage_shouldRun = NULL;
static BOOL hook_wmStage_shouldRun(id self, SEL _cmd) {
    BOOL orig = ((BOOL (*)(id, SEL))orig_wmStage_shouldRun)(self, _cmd);
    if (TTCMDownloadActive()) {
        TTCMLog(@"DL", @"Skipped AWEMediaDownloadWatermarkStage");
        return NO;
    }
    return orig;
}

static IMP orig_awemeStage_photoWM = NULL;
static BOOL hook_awemeStage_photoWM(id self, SEL _cmd) {
    BOOL orig = ((BOOL (*)(id, SEL))orig_awemeStage_photoWM)(self, _cmd);
    return TTCMDownloadActive() ? NO : orig;
}

static IMP orig_downloader_canDL = NULL;
static BOOL hook_downloader_canDL(id self, SEL _cmd, id options) {
    BOOL orig = ((BOOL (*)(id, SEL, id))orig_downloader_canDL)(self, _cmd, options);
    return TTCMDownloadActive() ? YES : orig;
}

static IMP orig_downloader_shouldMute = NULL;
static BOOL hook_downloader_shouldMute(id self, SEL _cmd, id arg) {
    BOOL orig = ((BOOL (*)(id, SEL, id))orig_downloader_shouldMute)(self, _cmd, arg);
    return TTCMDownloadActive() ? NO : orig;
}

static IMP orig_helper_canDL = NULL;
static BOOL hook_helper_canDL(id self, SEL _cmd, id options) {
    BOOL orig = ((BOOL (*)(id, SEL, id))orig_helper_canDL)(self, _cmd, options);
    return TTCMDownloadActive() ? YES : orig;
}

static IMP orig_saveStage_saveVideo = NULL;
static void hook_saveStage_saveVideo(id self, SEL _cmd) {
    if (TTCMDownloadActive()) {
        TTCMLog(@"DL", @"AWEMediaDownloadSaveStage -saveVideoToAlbum (no watermark)");
    }
    ((void (*)(id, SEL))orig_saveStage_saveVideo)(self, _cmd);
}

static IMP orig_saveStage_savePhotoAlbum = NULL;
static void hook_saveStage_savePhotoAlbum(id self, SEL _cmd) {
    if (TTCMDownloadActive()) {
        TTCMLog(@"DL", @"AWEMediaDownloadSaveStage -savePhotoAlbumToAlbum (originals)");
    }
    ((void (*)(id, SEL))orig_saveStage_savePhotoAlbum)(self, _cmd);
}

#pragma mark - 4. Direct PHPhotoLibrary Saver (Video + Photo Carousel)

static void TTCMRequestPhotoAddPermission(void (^callback)(BOOL granted)) {
    PHAuthorizationStatus status = [PHPhotoLibrary authorizationStatusForAccessLevel:PHAccessLevelAddOnly];
    if (status == PHAuthorizationStatusAuthorized || status == PHAuthorizationStatusLimited) {
        callback(YES);
        return;
    }
    [PHPhotoLibrary requestAuthorizationForAccessLevel:PHAccessLevelAddOnly handler:^(PHAuthorizationStatus newStatus) {
        BOOL ok = (newStatus == PHAuthorizationStatusAuthorized || newStatus == PHAuthorizationStatusLimited);
        callback(ok);
    }];
}

static NSURLSession *TTCMDirectDownloadSession(void) {
    static NSURLSession *session = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        NSURLSessionConfiguration *cfg = [NSURLSessionConfiguration ephemeralSessionConfiguration];
        cfg.timeoutIntervalForRequest = 15.0;
        cfg.timeoutIntervalForResource = 90.0;
        cfg.URLCache = nil;
        session = [NSURLSession sessionWithConfiguration:cfg];
    });
    return session;
}

@implementation TTCMDownloadModule

+ (void)setLastActiveAwemeModel:(nullable id)awemeModel {
    os_unfair_lock_lock(&sActiveAwemeLock);
    sLastActiveAwemeModel = awemeModel;
    os_unfair_lock_unlock(&sActiveAwemeLock);
}

+ (nullable id)lastActiveAwemeModel {
    os_unfair_lock_lock(&sActiveAwemeLock);
    id m = sLastActiveAwemeModel;
    os_unfair_lock_unlock(&sActiveAwemeLock);
    return m;
}

+ (void)saveAwemeModelToPhotos:(id)awemeModel
                    completion:(nullable void (^)(BOOL success, NSString *message))completion {
    if (!awemeModel) {
        if (completion) {
            dispatch_async(dispatch_get_main_queue(), ^{
                completion(NO, @"Нет активного ролика");
            });
        }
        return;
    }

    // Check if this post is a photo carousel first
    id photoAlbum = TTCMGetObj(awemeModel, NSSelectorFromString(@"photoAlbum"));
    id photos = TTCMGetObj(photoAlbum, NSSelectorFromString(@"photos"));
    if ([photos isKindOfClass:[NSArray class]] && [(NSArray *)photos count] > 0) {
        NSMutableArray<NSArray<NSString *> *> *photoURLGroups = [NSMutableArray array];
        for (id photo in (NSArray *)photos) {
            id origin = TTCMGetObj(photo, NSSelectorFromString(@"originPhotoURL"));
            NSArray<NSString *> *urls = TTCMExtractURLsFromURLModel(origin);
            if (urls.count > 0) {
                [photoURLGroups addObject:urls];
            }
        }
        if (photoURLGroups.count > 0) {
            [self downloadAndSavePhotoGroups:photoURLGroups completion:completion];
            return;
        }
    }

    // Video post: pick highest-quality clean playAddr / playURL
    id video = TTCMGetObj(awemeModel, NSSelectorFromString(@"video"));
    id cleanModel = TTCMBestCleanVideoURLModel(video);
    NSArray<NSString *> *videoURLs = TTCMExtractURLsFromURLModel(cleanModel);
    if (videoURLs.count == 0) {
        if (completion) {
            dispatch_async(dispatch_get_main_queue(), ^{
                completion(NO, @"Не найдена чистая ссылка на видео");
            });
        }
        return;
    }

    [self downloadAndSaveVideoURLs:videoURLs completion:completion];
}

+ (void)downloadAndSaveVideoURLs:(NSArray<NSString *> *)urls
                      completion:(nullable void (^)(BOOL success, NSString *message))completion {
    [TTCMToast showText:@"Скачивание без водяного знака..." duration:1.5];
    TTCMRequestPhotoAddPermission(^(BOOL granted) {
        if (!granted) {
            NSString *msg = @"Нет доступа к Галерее";
            [TTCMToast showText:msg duration:1.8];
            if (completion) dispatch_async(dispatch_get_main_queue(), ^{ completion(NO, msg); });
            return;
        }

        dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
            NSURLSession *session = TTCMDirectDownloadSession();
            NSString *savedTmpPath = nil;

            for (NSString *urlStr in urls) {
                NSURL *u = [NSURL URLWithString:urlStr];
                if (!u) continue;

                dispatch_semaphore_t sem = dispatch_semaphore_create(0);
                __block NSString *dlPath = nil;

                NSURLSessionDownloadTask *task =
                    [session downloadTaskWithURL:u completionHandler:^(NSURL *location, NSURLResponse *response, NSError *error) {
                        NSInteger code = [response isKindOfClass:[NSHTTPURLResponse class]] ? ((NSHTTPURLResponse *)response).statusCode : 0;
                        if (!error && location && (code == 200 || code == 206)) {
                            NSString *dst = [NSTemporaryDirectory() stringByAppendingPathComponent:
                                             [NSString stringWithFormat:@"ttcm_save_%@.mp4", [NSUUID UUID].UUIDString]];
                            if ([[NSFileManager defaultManager] moveItemAtPath:location.path toPath:dst error:nil]) {
                                dlPath = dst;
                            }
                        }
                        dispatch_semaphore_signal(sem);
                    }];
                [task resume];
                if (dispatch_semaphore_wait(sem, dispatch_time(DISPATCH_TIME_NOW, (int64_t)(90 * NSEC_PER_SEC))) != 0) {
                    [task cancel];
                }

                if (dlPath) {
                    savedTmpPath = dlPath;
                    break;
                }
            }

            if (!savedTmpPath) {
                NSString *msg = @"Ошибка загрузки видео";
                TTCMLog(@"DL", @"Direct video download failed for all %lu URLs", (unsigned long)urls.count);
                [TTCMToast showText:msg duration:1.8];
                if (completion) dispatch_async(dispatch_get_main_queue(), ^{ completion(NO, msg); });
                return;
            }

            NSURL *fileURL = [NSURL fileURLWithPath:savedTmpPath];
            [[PHPhotoLibrary sharedPhotoLibrary] performChanges:^{
                [PHAssetChangeRequest creationRequestForAssetFromVideoAtFileURL:fileURL];
            } completionHandler:^(BOOL success, NSError *error) {
                [[NSFileManager defaultManager] removeItemAtPath:savedTmpPath error:nil];
                NSString *msg = success ? @"Видео сохранено (без WM)" :
                    [NSString stringWithFormat:@"Ошибка Галереи: %@", error.localizedDescription ?: @"?"];
                TTCMLog(@"DL", @"Direct PHPhotoLibrary video save: ok=%d err=%@", success ? 1 : 0, error.localizedDescription ?: @"none");
                [TTCMToast showText:msg duration:1.8];
                if (completion) {
                    dispatch_async(dispatch_get_main_queue(), ^{ completion(success, msg); });
                }
            }];
        });
    });
}

+ (void)downloadAndSavePhotoGroups:(NSArray<NSArray<NSString *> *> *)photoGroups
                        completion:(nullable void (^)(BOOL success, NSString *message))completion {
    [TTCMToast showText:[NSString stringWithFormat:@"Сохранение %lu фото...", (unsigned long)photoGroups.count] duration:1.5];
    TTCMRequestPhotoAddPermission(^(BOOL granted) {
        if (!granted) {
            NSString *msg = @"Нет доступа к Галерее";
            [TTCMToast showText:msg duration:1.8];
            if (completion) dispatch_async(dispatch_get_main_queue(), ^{ completion(NO, msg); });
            return;
        }

        dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
            NSURLSession *session = TTCMDirectDownloadSession();
            NSMutableArray<NSData *> *imageDatas = [NSMutableArray array];

            for (NSArray<NSString *> *group in photoGroups) {
                NSData *fetched = nil;
                for (NSString *urlStr in group) {
                    NSURL *u = [NSURL URLWithString:urlStr];
                    if (!u) continue;
                    dispatch_semaphore_t sem = dispatch_semaphore_create(0);
                    __block NSData *d = nil;
                    NSURLSessionDataTask *task =
                        [session dataTaskWithURL:u completionHandler:^(NSData *data, NSURLResponse *response, NSError *error) {
                            NSInteger code = [response isKindOfClass:[NSHTTPURLResponse class]] ? ((NSHTTPURLResponse *)response).statusCode : 0;
                            if (!error && code == 200 && data.length > 256) {
                                d = data;
                            }
                            dispatch_semaphore_signal(sem);
                        }];
                    [task resume];
                    if (dispatch_semaphore_wait(sem, dispatch_time(DISPATCH_TIME_NOW, (int64_t)(30 * NSEC_PER_SEC))) != 0) {
                        [task cancel];
                    }
                    if (d) {
                        fetched = d;
                        break;
                    }
                }
                if (fetched) [imageDatas addObject:fetched];
            }

            if (imageDatas.count == 0) {
                NSString *msg = @"Не удалось загрузить фото";
                [TTCMToast showText:msg duration:1.8];
                if (completion) dispatch_async(dispatch_get_main_queue(), ^{ completion(NO, msg); });
                return;
            }

            [[PHPhotoLibrary sharedPhotoLibrary] performChanges:^{
                for (NSData *imgData in imageDatas) {
                    PHAssetCreationRequest *req = [PHAssetCreationRequest creationRequestForAsset];
                    [req addResourceWithType:PHAssetResourceTypePhoto data:imgData options:nil];
                }
            } completionHandler:^(BOOL success, NSError *error) {
                NSString *msg = success
                    ? [NSString stringWithFormat:@"Сохранено фото: %lu/%lu", (unsigned long)imageDatas.count, (unsigned long)photoGroups.count]
                    : [NSString stringWithFormat:@"Ошибка Галереи: %@", error.localizedDescription ?: @"?"];
                TTCMLog(@"DL", @"Direct PHPhotoLibrary photo carousel save: %lu/%lu ok=%d",
                        (unsigned long)imageDatas.count, (unsigned long)photoGroups.count, success ? 1 : 0);
                [TTCMToast showText:msg duration:1.8];
                if (completion) {
                    dispatch_async(dispatch_get_main_queue(), ^{ completion(success, msg); });
                }
            }];
        });
    });
}

#pragma mark - Module Install

+ (void)install {
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        int hooked = 0;

        // Author restriction & ACL bypass
        if (TTCMSwizzleInstanceNamed(@"AWEAwemeModel", NSSelectorFromString(@"preventDownload"), (IMP)hook_aweme_preventDownload, &orig_aweme_preventDownload)) hooked++;
        if (TTCMSwizzleInstanceNamed(@"AWEAwemeModel", NSSelectorFromString(@"disableDownload"), (IMP)hook_aweme_disableDownload, &orig_aweme_disableDownload)) hooked++;
        if (TTCMSwizzleInstanceNamed(@"AWELongVideoControlModel", NSSelectorFromString(@"allowDownload"), (IMP)hook_vc_allowDownload, &orig_vc_allowDownload)) hooked++;
        if (TTCMSwizzleInstanceNamed(@"AWELongVideoControlModel", NSSelectorFromString(@"preventDownloadType"), (IMP)hook_vc_preventDownloadType, &orig_vc_preventDownloadType)) hooked++;

        if (TTCMSwizzleInstanceNamed(@"AWEAwemeACLItem", NSSelectorFromString(@"status"), (IMP)hook_acl_status, &orig_acl_status)) hooked++;
        if (TTCMSwizzleInstanceNamed(@"AWEAwemeACLItem", NSSelectorFromString(@"showType"), (IMP)hook_acl_showType, &orig_acl_showType)) hooked++;
        if (TTCMSwizzleInstanceNamed(@"AWEAwemeACLItem", NSSelectorFromString(@"watermarkType"), (IMP)hook_acl_watermarkType, &orig_acl_watermarkType)) hooked++;
        if (TTCMSwizzleInstanceNamed(@"AWEAwemeACLItem", NSSelectorFromString(@"shouldMute"), (IMP)hook_acl_shouldMute, &orig_acl_shouldMute)) hooked++;

        if (TTCMSwizzleInstanceNamed(@"AWEMediaDownloadOptions", NSSelectorFromString(@"allowDownloadWithoutWatermark"), (IMP)hook_opt_allowNoWM, &orig_opt_allowNoWM)) hooked++;
        if (TTCMSwizzleInstanceNamed(@"AWEMediaDownloadOptions", NSSelectorFromString(@"shouldMuteVideo"), (IMP)hook_opt_shouldMute, &orig_opt_shouldMute)) hooked++;

        // Clean max-quality video & photo URLs
        if (TTCMSwizzleInstanceNamed(@"AWEVideoModel", NSSelectorFromString(@"downloadURL"), (IMP)hook_video_downloadURL, &orig_video_downloadURL)) hooked++;
        if (TTCMSwizzleInstanceNamed(@"AWEVideoModel", NSSelectorFromString(@"downloadNoWatermarkURL"), (IMP)hook_video_downloadNoWMURL, &orig_video_downloadNoWMURL)) hooked++;
        if (TTCMSwizzleInstanceNamed(@"AWEPhotoAlbumPhoto", NSSelectorFromString(@"ownerWatermarkedPhotoURL"), (IMP)hook_photo_ownerWMURL, &orig_photo_ownerWMURL)) hooked++;
        if (TTCMSwizzleInstanceNamed(@"AWEPhotoAlbumPhoto", NSSelectorFromString(@"userWatermarkedPhotoURL"), (IMP)hook_photo_userWMURL, &orig_photo_userWMURL)) hooked++;

        // Native download pipeline (no client/server watermark)
        if (TTCMSwizzleInstanceNamed(@"AWEMediaDownloadConfig", NSSelectorFromString(@"isForbidDownload"), (IMP)hook_baseCfg_isForbid, &orig_baseCfg_isForbid)) hooked++;
        if (TTCMSwizzleInstanceNamed(@"AWEMediaDownloadConfig", NSSelectorFromString(@"needClientWaterMark"), (IMP)hook_baseCfg_needClientWM, &orig_baseCfg_needClientWM)) hooked++;

        if (TTCMSwizzleInstanceNamed(@"AWEMediaDownloadConfigCommon", NSSelectorFromString(@"isForbidDownload"), (IMP)hook_cfg_isForbid, &orig_cfg_isForbid)) hooked++;
        if (TTCMSwizzleInstanceNamed(@"AWEMediaDownloadConfigCommon", NSSelectorFromString(@"checkShouldForbidDownloadUnreviewedVideo"), (IMP)hook_cfg_forbidUnreviewed, &orig_cfg_forbidUnreviewed)) hooked++;
        if (TTCMSwizzleInstanceNamed(@"AWEMediaDownloadConfigCommon", NSSelectorFromString(@"needClientWaterMark"), (IMP)hook_cfg_needClientWM, &orig_cfg_needClientWM)) hooked++;
        if (TTCMSwizzleInstanceNamed(@"AWEMediaDownloadConfigCommon", NSSelectorFromString(@"serverCaptionWatermark"), (IMP)hook_cfg_serverCaptionWM, &orig_cfg_serverCaptionWM)) hooked++;
        if (TTCMSwizzleInstanceNamed(@"AWEMediaDownloadConfigCommon", NSSelectorFromString(@"shouldMuteVideo"), (IMP)hook_cfg_shouldMute, &orig_cfg_shouldMute)) hooked++;
        if (TTCMSwizzleInstanceNamed(@"AWEMediaDownloadConfigCommon", NSSelectorFromString(@"downloadURL"), (IMP)hook_cfg_downloadURL, &orig_cfg_downloadURL)) hooked++;
        if (TTCMSwizzleInstanceNamed(@"AWEMediaDownloadConfigCommon", NSSelectorFromString(@"serverWaterMarkURL"), (IMP)hook_cfg_serverWMURL, &orig_cfg_serverWMURL)) hooked++;
        if (TTCMSwizzleInstanceNamed(@"AWEMediaDownloadConfigCommon", NSSelectorFromString(@"p_clientOrNoWatermarkDownloadURL"), (IMP)hook_cfg_clientNoWMURL, &orig_cfg_clientNoWMURL)) hooked++;
        if (TTCMSwizzleInstanceNamed(@"AWEMediaDownloadConfigCommon", NSSelectorFromString(@"p_liveServerWatermarkURLFrom:"), (IMP)hook_cfg_liveServerWM, &orig_cfg_liveServerWM)) hooked++;

        if (TTCMSwizzleInstanceNamed(@"AWEMediaDownloadWatermarkStage", NSSelectorFromString(@"shouldRun"), (IMP)hook_wmStage_shouldRun, &orig_wmStage_shouldRun)) hooked++;
        if (TTCMSwizzleInstanceNamed(@"AWEMediaDownloadAwemeStage", NSSelectorFromString(@"needAddPhotoAlbumWatermarkByMobile"), (IMP)hook_awemeStage_photoWM, &orig_awemeStage_photoWM)) hooked++;
        if (TTCMSwizzleInstanceNamed(@"AWEMediaDownloadSaveStage", NSSelectorFromString(@"saveVideoToAlbum"), (IMP)hook_saveStage_saveVideo, &orig_saveStage_saveVideo)) hooked++;
        if (TTCMSwizzleInstanceNamed(@"AWEMediaDownloadSaveStage", NSSelectorFromString(@"savePhotoAlbumToAlbum"), (IMP)hook_saveStage_savePhotoAlbum, &orig_saveStage_savePhotoAlbum)) hooked++;

        if (TTCMSwizzleClassNamed(@"AWEMediaDownloader", NSSelectorFromString(@"checkIfCanDownloadWithOptions:"), (IMP)hook_downloader_canDL, &orig_downloader_canDL)) hooked++;
        if (TTCMSwizzleClassNamed(@"AWEMediaDownloader", NSSelectorFromString(@"shouldMuteDownloadWithMusic:"), (IMP)hook_downloader_shouldMute, &orig_downloader_shouldMute)) hooked++;
        if (TTCMSwizzleClassNamed(@"AWEMediaDownloadHelper", NSSelectorFromString(@"checkIfCanDownloadWithOptions:"), (IMP)hook_helper_canDL, &orig_helper_canDL)) hooked++;

        TTCMLog(@"DL", @"Module 4 installed (%d hooks active)", hooked);
    });
}

@end
