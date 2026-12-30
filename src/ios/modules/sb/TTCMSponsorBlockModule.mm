#import "TTCMSponsorBlockModule.h"
#import "TTCMSBDatabaseManager.h"
#import "TTCMSBSkipController.h"
#import "TTCMSBSubtitleAnalyzer.h"
#import "TTCMSBTypes.h"
#import "../download/TTCMDownloadModule.h"
#import "../../TTCMConfig.h"
#import "../../TTCMLogger.h"
#import "../../TTCMSwizzle.h"

#import <objc/message.h>
#import <objc/runtime.h>

static const void *kTTCMSBEngineMetaKey = &kTTCMSBEngineMetaKey;
static const void *kTTCMSBOwnerAwemeIdKey = &kTTCMSBOwnerAwemeIdKey;

// Thread-local coordination so synchronous TTVideoEngine -play inside
// TTKMediaVideoPlayerController -play does not kick off a duplicate extraction.
static __thread int sInsideVCPlayDepth = 0;
static __thread __unsafe_unretained id sCapturedEngineInVCPlay = nil;

#pragma mark - Safe Runtime Extraction Helpers

static inline id TTCMCallObj(id target, SEL sel) {
    if (!target || !sel || ![target respondsToSelector:sel]) return nil;
    return ((id (*)(id, SEL))objc_msgSend)(target, sel);
}

static void TTCMAppendStringsFromURLModel(id urlModel,
                                          NSMutableArray<NSString *> *urlOut,
                                          NSMutableArray<NSString *> *keyOut) {
    if (!urlModel) return;

    SEL urlListSel = NSSelectorFromString(@"URLList");
    SEL origListSel = NSSelectorFromString(@"originURLList");
    SEL urlKeySel = NSSelectorFromString(@"URLKey");
    SEL fileHashSel = NSSelectorFromString(@"fileHash");

    id list = TTCMCallObj(urlModel, urlListSel);
    if (![list isKindOfClass:[NSArray class]] || [(NSArray *)list count] == 0) {
        list = TTCMCallObj(urlModel, origListSel);
    }
    if ([list isKindOfClass:[NSArray class]]) {
        for (id item in (NSArray *)list) {
            if ([item isKindOfClass:[NSString class]] && [(NSString *)item length] > 0) {
                [urlOut addObject:(NSString *)item];
            }
        }
    }

    id key = TTCMCallObj(urlModel, urlKeySel);
    if ([key isKindOfClass:[NSString class]] && [(NSString *)key length] > 0) {
        [keyOut addObject:(NSString *)key];
    }
    id fhash = TTCMCallObj(urlModel, fileHashSel);
    if ([fhash isKindOfClass:[NSString class]] && [(NSString *)fhash length] > 0) {
        [keyOut addObject:(NSString *)fhash];
    }
}

static void TTCMAppendAudioBitrateURLs(id audioBitrateModels,
                                       NSMutableArray<NSString *> *audioOut,
                                       NSMutableArray<NSString *> *keyOut) {
    if (![audioBitrateModels isKindOfClass:[NSArray class]]) return;

    SEL audioMetaSel = NSSelectorFromString(@"audioMeta");
    SEL urlMapSel = NSSelectorFromString(@"urlMap");
    SEL fileHashSel = NSSelectorFromString(@"fileHash");
    SEL fileIDSel = NSSelectorFromString(@"fileID");
    SEL audioFileIDSel = NSSelectorFromString(@"audioFileID");

    // Preferred key lookup order inside AWEAudioMetaModel.urlMap
    NSArray<NSString *> *preferredKeys = @[
        @"main_url", @"MainUrl", @"backup_url", @"backup_url_1", @"fallback_url", @"url"
    ];

    for (id bsModel in (NSArray *)audioBitrateModels) {
        id fh = TTCMCallObj(bsModel, fileHashSel);
        if ([fh isKindOfClass:[NSString class]] && [(NSString *)fh length] > 0) {
            [keyOut addObject:(NSString *)fh];
        }
        id afid = TTCMCallObj(bsModel, audioFileIDSel);
        if ([afid isKindOfClass:[NSString class]] && [(NSString *)afid length] > 0) {
            [keyOut addObject:(NSString *)afid];
        }

        id meta = TTCMCallObj(bsModel, audioMetaSel);
        if (!meta) continue;

        id mfh = TTCMCallObj(meta, fileHashSel);
        if ([mfh isKindOfClass:[NSString class]] && [(NSString *)mfh length] > 0) {
            [keyOut addObject:(NSString *)mfh];
        }
        id mfid = TTCMCallObj(meta, fileIDSel);
        if ([mfid isKindOfClass:[NSString class]] && [(NSString *)mfid length] > 0) {
            [keyOut addObject:(NSString *)mfid];
        }

        id urlMap = TTCMCallObj(meta, urlMapSel);
        if (![urlMap isKindOfClass:[NSDictionary class]]) continue;
        NSDictionary *dict = (NSDictionary *)urlMap;

        for (NSString *pk in preferredKeys) {
            id val = dict[pk];
            if ([val isKindOfClass:[NSString class]] && [(NSString *)val hasPrefix:@"http"]) {
                [audioOut addObject:(NSString *)val];
            } else if ([val isKindOfClass:[NSArray class]]) {
                for (id sub in (NSArray *)val) {
                    if ([sub isKindOfClass:[NSString class]] && [(NSString *)sub hasPrefix:@"http"]) {
                        [audioOut addObject:(NSString *)sub];
                    }
                }
            }
        }

        for (id key in dict) {
            id val = dict[key];
            if ([val isKindOfClass:[NSString class]] && [(NSString *)val hasPrefix:@"http"]) {
                [audioOut addObject:(NSString *)val];
            } else if ([val isKindOfClass:[NSArray class]]) {
                for (id sub in (NSArray *)val) {
                    if ([sub isKindOfClass:[NSString class]] && [(NSString *)sub hasPrefix:@"http"]) {
                        [audioOut addObject:(NSString *)sub];
                    }
                }
            }
        }
    }
}

static id TTCMResolveEngineFromPlayerController(id playerVC) {
    id mediaPlayer = TTCMCallObj(playerVC, NSSelectorFromString(@"playerController"));
    if (!mediaPlayer) return nil;

    id engineComp = TTCMCallObj(mediaPlayer, NSSelectorFromString(@"engineComponent"));
    if (engineComp) {
        id engine = TTCMCallObj(engineComp, NSSelectorFromString(@"engine"));
        if (engine) return engine;
    }

    id directEngine = TTCMCallObj(mediaPlayer, NSSelectorFromString(@"currentEngine"));
    if (directEngine) return directEngine;

    return nil;
}

static void TTCMAppendEngineHints(id engine,
                                  NSMutableArray<NSString *> *localOut,
                                  NSMutableArray<NSString *> *keyOut,
                                  NSMutableArray<NSString *> *urlOut,
                                  NSString * __autoreleasing *outVideoId) {
    if (!engine) return;

    NSDictionary *assoc = objc_getAssociatedObject(engine, kTTCMSBEngineMetaKey);
    if ([assoc isKindOfClass:[NSDictionary class]]) {
        if ([assoc[@"filePath"] isKindOfClass:[NSString class]] && [assoc[@"filePath"] length] > 0) {
            [localOut addObject:assoc[@"filePath"]];
        }
        if ([assoc[@"key"] isKindOfClass:[NSString class]] && [assoc[@"key"] length] > 0) {
            [keyOut addObject:assoc[@"key"]];
        }
        if ([assoc[@"urls"] isKindOfClass:[NSArray class]]) {
            for (id u in (NSArray *)assoc[@"urls"]) {
                if ([u isKindOfClass:[NSString class]] && [(NSString *)u length] > 0) {
                    [urlOut addObject:(NSString *)u];
                }
            }
        }
        if (outVideoId && !*outVideoId && [assoc[@"videoId"] isKindOfClass:[NSString class]] && [assoc[@"videoId"] length] > 0) {
            *outVideoId = assoc[@"videoId"];
        }
    }

    id directCache = TTCMCallObj(engine, NSSelectorFromString(@"cacheFilePathWhenUsingDirectURL"));
    if ([directCache isKindOfClass:[NSString class]] && [(NSString *)directCache length] > 0) {
        [localOut addObject:(NSString *)directCache];
    }

    id taskKeys = TTCMCallObj(engine, NSSelectorFromString(@"localServerTaskKeys"));
    if ([taskKeys isKindOfClass:[NSArray class]]) {
        for (id k in (NSArray *)taskKeys) {
            if ([k isKindOfClass:[NSString class]] && [(NSString *)k length] > 0) {
                [keyOut addObject:(NSString *)k];
            }
        }
    }

    id playSource = TTCMCallObj(engine, NSSelectorFromString(@"playSource"));
    if (playSource) {
        id mfk = TTCMCallObj(playSource, NSSelectorFromString(@"mediaFileKey"));
        if ([mfk isKindOfClass:[NSString class]] && [(NSString *)mfk length] > 0) {
            [keyOut addObject:(NSString *)mfk];
        }
        id curUrl = TTCMCallObj(playSource, NSSelectorFromString(@"currentUrl"));
        if ([curUrl isKindOfClass:[NSString class]] && [(NSString *)curUrl length] > 0) {
            [urlOut addObject:(NSString *)curUrl];
        }
        if (outVideoId && !*outVideoId) {
            id vid = TTCMCallObj(playSource, NSSelectorFromString(@"videoId"));
            if ([vid isKindOfClass:[NSString class]] && [(NSString *)vid length] > 0) {
                *outVideoId = vid;
            }
        }
    }

    id urlInfo = TTCMCallObj(engine, NSSelectorFromString(@"currentVideoInfo"));
    if (urlInfo) {
        id fh = TTCMCallObj(urlInfo, NSSelectorFromString(@"fileHash"));
        if ([fh isKindOfClass:[NSString class]] && [(NSString *)fh length] > 0) {
            [keyOut addObject:(NSString *)fh];
        }
        for (NSString *selName in @[@"mainURLStr", @"backupURL1", @"backupURL2", @"backupURL3"]) {
            id u = TTCMCallObj(urlInfo, NSSelectorFromString(selName));
            if ([u isKindOfClass:[NSString class]] && [(NSString *)u length] > 0) {
                [urlOut addObject:(NSString *)u];
            }
        }
    }

    id initUrls = TTCMCallObj(engine, NSSelectorFromString(@"initialUrls"));
    if ([initUrls isKindOfClass:[NSArray class]]) {
        for (id u in (NSArray *)initUrls) {
            if ([u isKindOfClass:[NSString class]] && [(NSString *)u length] > 0) {
                [urlOut addObject:(NSString *)u];
            }
        }
    }

    id playUrl = TTCMCallObj(engine, NSSelectorFromString(@"playUrl"));
    if ([playUrl isKindOfClass:[NSString class]] && [(NSString *)playUrl length] > 0) {
        [urlOut addObject:(NSString *)playUrl];
    }
}

static void TTCMAppendSubtitleURLsFromVideo(id video, NSMutableArray<NSString *> *subURLsOut) {
    if (!video) return;
    id cla = TTCMCallObj(video, NSSelectorFromString(@"cla"));
    if (!cla) return;
    id captionList = TTCMCallObj(cla, NSSelectorFromString(@"captionList"));
    if (![captionList isKindOfClass:[NSArray class]] || [(NSArray *)captionList count] == 0) return;

    SEL isOrigSel = NSSelectorFromString(@"isOriginalCaption");
    SEL langCodeSel = NSSelectorFromString(@"languageCode");
    SEL urlSel = NSSelectorFromString(@"url");
    SEL urlListSel = NSSelectorFromString(@"urlList");

    NSMutableArray<NSString *> *primary = [NSMutableArray array];
    NSMutableArray<NSString *> *secondary = [NSMutableArray array];

    for (id cap in (NSArray *)captionList) {
        BOOL isOrig = NO;
        if ([cap respondsToSelector:isOrigSel]) {
            isOrig = ((BOOL (*)(id, SEL))objc_msgSend)(cap, isOrigSel);
        }
        id lang = TTCMCallObj(cap, langCodeSel);
        BOOL isRuOrEn = ([lang isKindOfClass:[NSString class]] &&
                         ([(NSString *)lang hasPrefix:@"ru"] || [(NSString *)lang hasPrefix:@"en"]));
        NSMutableArray<NSString *> *bucket = (isOrig || isRuOrEn) ? primary : secondary;

        id u = TTCMCallObj(cap, urlSel);
        if ([u isKindOfClass:[NSString class]] && [(NSString *)u hasPrefix:@"http"] && ![bucket containsObject:u]) {
            [bucket addObject:(NSString *)u];
        }
        id uList = TTCMCallObj(cap, urlListSel);
        if ([uList isKindOfClass:[NSArray class]]) {
            for (id item in (NSArray *)uList) {
                if ([item isKindOfClass:[NSString class]] && [(NSString *)item hasPrefix:@"http"] && ![bucket containsObject:item]) {
                    [bucket addObject:(NSString *)item];
                }
            }
        }
    }

    [subURLsOut addObjectsFromArray:primary];
    for (NSString *s in secondary) {
        if (![subURLsOut containsObject:s]) [subURLsOut addObject:s];
    }
}

static TTCMSBVideoSource *TTCMBuildSourceFromPlayerController(id playerVC, id *outEngine) {
    NSMutableArray<NSString *> *localPaths = [NSMutableArray array];
    NSMutableArray<NSString *> *cacheKeys = [NSMutableArray array];
    NSMutableArray<NSString *> *audioURLs = [NSMutableArray array];
    NSMutableArray<NSString *> *videoURLs = [NSMutableArray array];
    NSMutableArray<NSString *> *subtitleURLs = [NSMutableArray array];

    NSString *awemeId = nil;
    id model = TTCMCallObj(playerVC, NSSelectorFromString(@"model"));
    if (model) {
        [TTCMDownloadModule setLastActiveAwemeModel:model];
        id itemID = TTCMCallObj(model, NSSelectorFromString(@"itemID"));
        if ([itemID isKindOfClass:[NSString class]] && [(NSString *)itemID length] > 0) {
            awemeId = (NSString *)itemID;
        }

        id video = TTCMCallObj(model, NSSelectorFromString(@"video"));
        if (video) {
            // Timed captions for subtitle fallback (TTKCLAModel -> TTKCaptionModel)
            TTCMAppendSubtitleURLsFromVideo(video, subtitleURLs);

            // Lightweight audio-only streams first
            id audioBitrateModels = TTCMCallObj(video, NSSelectorFromString(@"audioBitrateModels"));
            TTCMAppendAudioBitrateURLs(audioBitrateModels, audioURLs, cacheKeys);

            id playingKey = TTCMCallObj(video, NSSelectorFromString(@"currentPlayingURLKey"));
            if ([playingKey isKindOfClass:[NSString class]] && [(NSString *)playingKey length] > 0) {
                [cacheKeys addObject:(NSString *)playingKey];
            }

            // Prefer lower-bitrate video fallback before full-resolution playURL
            TTCMAppendStringsFromURLModel(TTCMCallObj(video, NSSelectorFromString(@"playLowBitURL")), videoURLs, cacheKeys);
            TTCMAppendStringsFromURLModel(TTCMCallObj(video, NSSelectorFromString(@"playURL")), videoURLs, cacheKeys);
            TTCMAppendStringsFromURLModel(TTCMCallObj(video, NSSelectorFromString(@"h264URL")), videoURLs, cacheKeys);

            id bitrateModels = TTCMCallObj(video, NSSelectorFromString(@"bitrateModels"));
            if ([bitrateModels isKindOfClass:[NSArray class]]) {
                for (id bs in (NSArray *)bitrateModels) {
                    TTCMAppendStringsFromURLModel(TTCMCallObj(bs, NSSelectorFromString(@"playAddr")), videoURLs, cacheKeys);
                    id playURLList = TTCMCallObj(bs, NSSelectorFromString(@"playURLList"));
                    if ([playURLList isKindOfClass:[NSArray class]]) {
                        for (id u in (NSArray *)playURLList) {
                            if ([u isKindOfClass:[NSString class]] && [(NSString *)u length] > 0) {
                                [videoURLs addObject:(NSString *)u];
                            }
                        }
                    }
                    id fh = TTCMCallObj(bs, NSSelectorFromString(@"fileHash"));
                    if ([fh isKindOfClass:[NSString class]] && [(NSString *)fh length] > 0) {
                        [cacheKeys addObject:(NSString *)fh];
                    }
                }
            }
        }
    }

    // Active selected BSModel on player controller
    id activeBS = TTCMCallObj(playerVC, NSSelectorFromString(@"bsModel"));
    if (activeBS) {
        id fh = TTCMCallObj(activeBS, NSSelectorFromString(@"fileHash"));
        if ([fh isKindOfClass:[NSString class]] && [(NSString *)fh length] > 0) {
            [cacheKeys insertObject:(NSString *)fh atIndex:0];
        }
        TTCMAppendStringsFromURLModel(TTCMCallObj(activeBS, NSSelectorFromString(@"playAddr")), videoURLs, cacheKeys);
    }

    // Local & direct URL properties on TTKMediaVideoPlayerController
    id localVideoURL = TTCMCallObj(playerVC, NSSelectorFromString(@"localVideoURL"));
    if ([localVideoURL isKindOfClass:[NSURL class]] && [(NSURL *)localVideoURL isFileURL]) {
        NSString *p = [(NSURL *)localVideoURL path];
        if (p.length > 0) [localPaths addObject:p];
    } else if ([localVideoURL isKindOfClass:[NSString class]] && [(NSString *)localVideoURL length] > 0) {
        [localPaths addObject:(NSString *)localVideoURL];
    }

    id curPlayURL = TTCMCallObj(playerVC, NSSelectorFromString(@"currentPlayURL"));
    if ([curPlayURL isKindOfClass:[NSString class]] && [(NSString *)curPlayURL length] > 0) {
        [videoURLs addObject:(NSString *)curPlayURL];
    }
    id playURLs = TTCMCallObj(playerVC, NSSelectorFromString(@"playURLs"));
    if ([playURLs isKindOfClass:[NSArray class]]) {
        for (id u in (NSArray *)playURLs) {
            if ([u isKindOfClass:[NSString class]] && [(NSString *)u length] > 0) {
                [videoURLs addObject:(NSString *)u];
            }
        }
    }

    id engine = TTCMResolveEngineFromPlayerController(playerVC);
    if (outEngine) *outEngine = engine;
    NSString *engineVid = nil;
    TTCMAppendEngineHints(engine, localPaths, cacheKeys, videoURLs, &engineVid);

    if (awemeId.length == 0) {
        id mediaPlayer = TTCMCallObj(playerVC, NSSelectorFromString(@"playerController"));
        id mpId = TTCMCallObj(mediaPlayer, NSSelectorFromString(@"awemeId"));
        if ([mpId isKindOfClass:[NSString class]] && [(NSString *)mpId length] > 0) {
            awemeId = (NSString *)mpId;
        } else if (engineVid.length > 0) {
            awemeId = engineVid;
        }
    }

    if (awemeId.length == 0) return nil;

    TTCMSBVideoSource *src = [[TTCMSBVideoSource alloc] init];
    src.awemeId = awemeId;
    src.localFilePaths = localPaths;
    src.cacheKeys = cacheKeys;
    src.audioOnlyURLs = audioURLs;
    src.videoURLs = videoURLs;
    src.subtitleURLs = subtitleURLs;
    return src;
}

static TTCMSBVideoSource *TTCMBuildSourceFromEngine(id engine) {
    NSMutableArray<NSString *> *localPaths = [NSMutableArray array];
    NSMutableArray<NSString *> *cacheKeys = [NSMutableArray array];
    NSMutableArray<NSString *> *videoURLs = [NSMutableArray array];
    NSString *videoId = objc_getAssociatedObject(engine, kTTCMSBOwnerAwemeIdKey);

    TTCMAppendEngineHints(engine, localPaths, cacheKeys, videoURLs, &videoId);

    if (videoId.length == 0 && cacheKeys.count > 0) {
        videoId = cacheKeys.firstObject;
    }
    if (videoId.length == 0) return nil;

    TTCMSBVideoSource *src = [[TTCMSBVideoSource alloc] init];
    src.awemeId = videoId;
    src.localFilePaths = localPaths;
    src.cacheKeys = cacheKeys;
    src.audioOnlyURLs = @[];
    src.videoURLs = videoURLs;
    src.subtitleURLs = @[];
    return src;
}

#pragma mark - Hook Implementations: TTKMediaVideoPlayerController

static IMP orig_vc_play = NULL;
static BOOL hook_vc_play(id self, SEL _cmd) {
    sInsideVCPlayDepth++;
    sCapturedEngineInVCPlay = nil;
    BOOL ret = ((BOOL (*)(id, SEL))orig_vc_play)(self, _cmd);
    id capturedEngine = sCapturedEngineInVCPlay;
    sCapturedEngineInVCPlay = nil;
    sInsideVCPlayDepth--;

    // Always record active AwemeModel for Module 4 direct saving even if SponsorBlock is toggled off
    id model = TTCMCallObj(self, NSSelectorFromString(@"model"));
    if (model) {
        [TTCMDownloadModule setLastActiveAwemeModel:model];
    }

    if ([TTCMConfig shared].sponsorBlockEnabled) {
        id resolvedEngine = nil;
        TTCMSBVideoSource *src = TTCMBuildSourceFromPlayerController(self, &resolvedEngine);
        id engine = resolvedEngine ?: capturedEngine;
        if (src) {
            if (engine) {
                objc_setAssociatedObject(engine, kTTCMSBOwnerAwemeIdKey, src.awemeId, OBJC_ASSOCIATION_COPY_NONATOMIC);
            }
            [[TTCMSBSkipController shared] handlePlaybackStartWithSource:src
                                                        playerController:self
                                                                  engine:engine];
        }
    }
    return ret;
}

static IMP orig_vc_pause = NULL;
static BOOL hook_vc_pause(id self, SEL _cmd) {
    BOOL ret = ((BOOL (*)(id, SEL))orig_vc_pause)(self, _cmd);
    [[TTCMSBSkipController shared] handlePlaybackStopForObject:self];
    return ret;
}

static IMP orig_vc_stop = NULL;
static BOOL hook_vc_stop(id self, SEL _cmd) {
    BOOL ret = ((BOOL (*)(id, SEL))orig_vc_stop)(self, _cmd);
    [[TTCMSBSkipController shared] handlePlaybackStopForObject:self];
    return ret;
}

static IMP orig_vc_endDisplay = NULL;
static void hook_vc_endDisplay(id self, SEL _cmd) {
    ((void (*)(id, SEL))orig_vc_endDisplay)(self, _cmd);
    [[TTCMSBSkipController shared] handlePlaybackStopForObject:self];
}

#pragma mark - Hook Implementations: TTVideoEngine

static void TTCMSaveEngineMeta(id engine, id urls, id key, id videoId, id filePath) {
    // Clear previous VC ownership tag when a pooled TTVideoEngine is reloaded for a new video
    objc_setAssociatedObject(engine, kTTCMSBOwnerAwemeIdKey, nil, OBJC_ASSOCIATION_ASSIGN);

    NSMutableDictionary *meta = [NSMutableDictionary dictionary];
    if ([urls isKindOfClass:[NSArray class]]) {
        meta[@"urls"] = urls;
    } else if ([urls isKindOfClass:[NSString class]]) {
        meta[@"urls"] = @[ urls ];
    }
    if ([key isKindOfClass:[NSString class]]) meta[@"key"] = key;
    if ([videoId isKindOfClass:[NSString class]]) meta[@"videoId"] = videoId;
    if ([filePath isKindOfClass:[NSString class]]) meta[@"filePath"] = filePath;
    objc_setAssociatedObject(engine, kTTCMSBEngineMetaKey, meta, OBJC_ASSOCIATION_COPY_NONATOMIC);
}

static IMP orig_eng_lsSetDirect = NULL;
static void hook_eng_lsSetDirect(id self, SEL _cmd, id urls, id key, id videoId, id filePath) {
    TTCMSaveEngineMeta(self, urls, key, videoId, filePath);
    ((void (*)(id, SEL, id, id, id, id))orig_eng_lsSetDirect)(self, _cmd, urls, key, videoId, filePath);
}

static IMP orig_eng_lsSetDirectSkip = NULL;
static void hook_eng_lsSetDirectSkip(id self, SEL _cmd, id urls, id key, id videoId, id filePath, BOOL skipVoD) {
    TTCMSaveEngineMeta(self, urls, key, videoId, filePath);
    ((void (*)(id, SEL, id, id, id, id, BOOL))orig_eng_lsSetDirectSkip)(self, _cmd, urls, key, videoId, filePath, skipVoD);
}

static IMP orig_eng_setDirectURL = NULL;
static void hook_eng_setDirectURL(id self, SEL _cmd, id url, id key, id videoId) {
    TTCMSaveEngineMeta(self, url, key, videoId, nil);
    ((void (*)(id, SEL, id, id, id))orig_eng_setDirectURL)(self, _cmd, url, key, videoId);
}

static IMP orig_eng_play = NULL;
static void hook_eng_play(id self, SEL _cmd) {
    if (sInsideVCPlayDepth > 0) {
        sCapturedEngineInVCPlay = self;
        ((void (*)(id, SEL))orig_eng_play)(self, _cmd);
        return;
    }
    ((void (*)(id, SEL))orig_eng_play)(self, _cmd);
    // Always record active AwemeModel for Module 4 direct saving even if SponsorBlock is toggled off
    id model = TTCMCallObj(self, NSSelectorFromString(@"model"));
    if (model) {
        [TTCMDownloadModule setLastActiveAwemeModel:model];
    }

    if ([TTCMConfig shared].sponsorBlockEnabled) {
        TTCMSBVideoSource *src = TTCMBuildSourceFromEngine(self);
        if (src) {
            [[TTCMSBSkipController shared] handlePlaybackStartWithSource:src
                                                        playerController:nil
                                                                  engine:self];
        }
    }
}

static IMP orig_eng_pause = NULL;
static void hook_eng_pause(id self, SEL _cmd) {
    ((void (*)(id, SEL))orig_eng_pause)(self, _cmd);
    [[TTCMSBSkipController shared] handlePlaybackStopForObject:self];
}

static IMP orig_eng_pauseBool = NULL;
static void hook_eng_pauseBool(id self, SEL _cmd, BOOL async) {
    ((void (*)(id, SEL, BOOL))orig_eng_pauseBool)(self, _cmd, async);
    [[TTCMSBSkipController shared] handlePlaybackStopForObject:self];
}

static IMP orig_eng_stop = NULL;
static void hook_eng_stop(id self, SEL _cmd) {
    ((void (*)(id, SEL))orig_eng_stop)(self, _cmd);
    [[TTCMSBSkipController shared] handlePlaybackStopForObject:self];
}

#pragma mark - Hook Implementations: TTKMediaSubtitleController (Live Subtitle Backup)

static void TTCMInspectLiveSubtitleObject(id engine, id subInfo) {
    if (![TTCMConfig shared].sponsorBlockEnabled || ![TTCMConfig shared].sponsorBlockSubtitlesEnabled) return;
    if (!subInfo) return;

    NSString *content = nil;
    int64_t ptsMs = 0;
    int64_t durMs = 0;

    if ([subInfo isKindOfClass:[NSString class]]) {
        content = (NSString *)subInfo;
    } else if ([subInfo isKindOfClass:[NSDictionary class]]) {
        NSDictionary *d = (NSDictionary *)subInfo;
        if ([d[@"info"] isKindOfClass:[NSString class]]) content = d[@"info"];
        else if ([d[@"content"] isKindOfClass:[NSString class]]) content = d[@"content"];
        else if ([d[@"text"] isKindOfClass:[NSString class]]) content = d[@"text"];
        if ([d[@"pts"] respondsToSelector:@selector(longLongValue)]) ptsMs = [d[@"pts"] longLongValue];
        if ([d[@"duration"] respondsToSelector:@selector(longLongValue)]) durMs = [d[@"duration"] longLongValue];
    } else {
        id c = TTCMCallObj(subInfo, NSSelectorFromString(@"content"));
        if ([c isKindOfClass:[NSString class]]) content = (NSString *)c;
        SEL ptsSel = NSSelectorFromString(@"pts");
        SEL durSel = NSSelectorFromString(@"duration");
        if ([subInfo respondsToSelector:ptsSel]) {
            ptsMs = ((int64_t (*)(id, SEL))objc_msgSend)(subInfo, ptsSel);
        }
        if ([subInfo respondsToSelector:durSel]) {
            durMs = ((int64_t (*)(id, SEL))objc_msgSend)(subInfo, durSel);
        }
    }

    if (content.length == 0) return;
    NSString *matchedKw = [TTCMSBSubtitleAnalyzer matchedStopwordInText:content];
    if (matchedKw.length > 0) {
        [[TTCMSBSkipController shared] handleLiveSubtitleMatchAtPtsMs:ptsMs
                                                           durationMs:durMs
                                                       matchedKeyword:matchedKw
                                                               engine:engine];
    }
}

static IMP orig_sub_callback = NULL;
static void hook_sub_callback(id self, SEL _cmd, id engine, id subInfo) {
    ((void (*)(id, SEL, id, id))orig_sub_callback)(self, _cmd, engine, subInfo);
    TTCMInspectLiveSubtitleObject(engine, subInfo);
}

static IMP orig_sub_callbackRet = NULL;
static int hook_sub_callbackRet(id self, SEL _cmd, id engine, id subInfo) {
    int ret = ((int (*)(id, SEL, id, id))orig_sub_callbackRet)(self, _cmd, engine, subInfo);
    TTCMInspectLiveSubtitleObject(engine, subInfo);
    return ret;
}

#pragma mark - Module Install

@implementation TTCMSponsorBlockModule

+ (void)install {
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        [[TTCMSBDatabaseManager shared] bootstrapAndAutoSyncIfNeeded];

        int hooked = 0;
        if (TTCMSwizzleInstanceNamed(@"TTKMediaVideoPlayerController",
                                     NSSelectorFromString(@"play"),
                                     (IMP)hook_vc_play, &orig_vc_play)) hooked++;
        if (TTCMSwizzleInstanceNamed(@"TTKMediaVideoPlayerController",
                                     NSSelectorFromString(@"pause"),
                                     (IMP)hook_vc_pause, &orig_vc_pause)) hooked++;
        if (TTCMSwizzleInstanceNamed(@"TTKMediaVideoPlayerController",
                                     NSSelectorFromString(@"stop"),
                                     (IMP)hook_vc_stop, &orig_vc_stop)) hooked++;
        if (TTCMSwizzleInstanceNamed(@"TTKMediaVideoPlayerController",
                                     NSSelectorFromString(@"containerDidEndDisplaying"),
                                     (IMP)hook_vc_endDisplay, &orig_vc_endDisplay)) hooked++;

        if (TTCMSwizzleInstanceNamed(@"TTVideoEngine",
                                     NSSelectorFromString(@"ls_setDirectURLs:key:videoId:filePath:"),
                                     (IMP)hook_eng_lsSetDirect, &orig_eng_lsSetDirect)) hooked++;
        if (TTCMSwizzleInstanceNamed(@"TTVideoEngine",
                                     NSSelectorFromString(@"ls_setDirectURLs:key:videoId:filePath:skipVoDStrategyCenter:"),
                                     (IMP)hook_eng_lsSetDirectSkip, &orig_eng_lsSetDirectSkip)) hooked++;
        if (TTCMSwizzleInstanceNamed(@"TTVideoEngine",
                                     NSSelectorFromString(@"setDirectPlayURL:key:videoId:"),
                                     (IMP)hook_eng_setDirectURL, &orig_eng_setDirectURL)) hooked++;
        if (TTCMSwizzleInstanceNamed(@"TTVideoEngine",
                                     NSSelectorFromString(@"play"),
                                     (IMP)hook_eng_play, &orig_eng_play)) hooked++;
        if (TTCMSwizzleInstanceNamed(@"TTVideoEngine",
                                     NSSelectorFromString(@"pause"),
                                     (IMP)hook_eng_pause, &orig_eng_pause)) hooked++;
        if (TTCMSwizzleInstanceNamed(@"TTVideoEngine",
                                     NSSelectorFromString(@"pause:"),
                                     (IMP)hook_eng_pauseBool, &orig_eng_pauseBool)) hooked++;
        if (TTCMSwizzleInstanceNamed(@"TTVideoEngine",
                                     NSSelectorFromString(@"stop"),
                                     (IMP)hook_eng_stop, &orig_eng_stop)) hooked++;

        if (TTCMSwizzleInstanceNamed(@"TTKMediaSubtitleController",
                                     NSSelectorFromString(@"videoEngine:onSubtitleInfoCallBack:"),
                                     (IMP)hook_sub_callback, &orig_sub_callback)) hooked++;
        if (TTCMSwizzleInstanceNamed(@"TTKMediaSubtitleController",
                                     NSSelectorFromString(@"videoEngine:onSubtitleInfoCallBackWithRet:"),
                                     (IMP)hook_sub_callbackRet, &orig_sub_callbackRet)) hooked++;

        TTCMLog(@"SB", @"Module 1 installed (%d hooks active)", hooked);
    });
}

@end
