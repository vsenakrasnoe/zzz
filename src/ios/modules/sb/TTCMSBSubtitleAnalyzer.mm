#import "TTCMSBSubtitleAnalyzer.h"
#import "../../TTCMConfig.h"
#import "../../TTCMLogger.h"

#import <os/lock.h>
#include <algorithm>
#include <atomic>
#include <vector>

static const NSTimeInterval kSubtitleTimeoutSec = 5.0;
static const NSUInteger kMaxSubtitleBytes = 1024 * 1024; // 1 MB
static const double kSubtitleMergeGapSec = 2.2;

namespace {

struct SubtitleCue {
    double startSec = 0.0;
    double endSec = 0.0;
    NSString *text = nil;
};

static NSString *TTCMStripTagsAndNormalize(NSString *raw) {
    if (!raw || raw.length == 0) return @"";
    NSMutableString *clean = [NSMutableString stringWithCapacity:raw.length];
    BOOL inTag = NO;
    for (NSUInteger i = 0; i < raw.length; i++) {
        unichar c = [raw characterAtIndex:i];
        if (c == '<') {
            inTag = YES;
            continue;
        }
        if (c == '>') {
            inTag = NO;
            [clean appendString:@" "];
            continue;
        }
        if (!inTag) {
            [clean appendFormat:@"%C", c];
        }
    }
    return [[clean stringByReplacingOccurrencesOfString:@"\n" withString:@" "] lowercaseString];
}

static BOOL TTCMParseTimestampToken(NSString *token, double *outSec) {
    if (!token || token.length == 0) return NO;
    NSString *t = [token stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
    // Strip trailing WebVTT cue settings if present
    NSRange spaceRange = [t rangeOfString:@" "];
    if (spaceRange.location != NSNotFound) {
        t = [t substringToIndex:spaceRange.location];
    }
    t = [t stringByReplacingOccurrencesOfString:@"," withString:@"."];
    NSArray<NSString *> *parts = [t componentsSeparatedByString:@":"];
    double sec = 0.0;
    if (parts.count == 3) {
        sec = parts[0].doubleValue * 3600.0 + parts[1].doubleValue * 60.0 + parts[2].doubleValue;
    } else if (parts.count == 2) {
        sec = parts[0].doubleValue * 60.0 + parts[1].doubleValue;
    } else {
        return NO;
    }
    if (sec < 0.0 || sec > 86400.0) return NO;
    if (outSec) *outSec = sec;
    return YES;
}

static std::vector<SubtitleCue> TTCMParseWebVTTorSRT(NSString *content) {
    std::vector<SubtitleCue> cues;
    if (content.length == 0) return cues;

    NSString *normalized = [content stringByReplacingOccurrencesOfString:@"\r\n" withString:@"\n"];
    normalized = [normalized stringByReplacingOccurrencesOfString:@"\r" withString:@"\n"];
    NSArray<NSString *> *lines = [normalized componentsSeparatedByString:@"\n"];

    NSUInteger i = 0;
    while (i < lines.count) {
        NSString *line = lines[i];
        NSRange arrow = [line rangeOfString:@"-->"];
        if (arrow.location != NSNotFound) {
            NSString *left = [line substringToIndex:arrow.location];
            NSString *right = [line substringFromIndex:NSMaxRange(arrow)];
            double s = 0.0, e = 0.0;
            if (TTCMParseTimestampToken(left, &s) && TTCMParseTimestampToken(right, &e) && e > s) {
                NSMutableString *cueText = [NSMutableString string];
                i++;
                while (i < lines.count) {
                    NSString *tline = [lines[i] stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceCharacterSet]];
                    if (tline.length == 0) break;
                    if ([tline rangeOfString:@"-->"].location != NSNotFound) {
                        i--;
                        break;
                    }
                    if (cueText.length > 0) [cueText appendString:@" "];
                    [cueText appendString:tline];
                    i++;
                }
                if (cueText.length > 0) {
                    SubtitleCue cue;
                    cue.startSec = s;
                    cue.endSec = e;
                    cue.text = [cueText copy];
                    cues.push_back(cue);
                }
            }
        }
        i++;
    }
    return cues;
}

static std::vector<SubtitleCue> TTCMParseJSONCaptions(NSData *data) {
    std::vector<SubtitleCue> cues;
    id root = [NSJSONSerialization JSONObjectWithData:data options:0 error:nil];
    if (!root) return cues;

    NSArray *items = nil;
    if ([root isKindOfClass:[NSArray class]]) {
        items = (NSArray *)root;
    } else if ([root isKindOfClass:[NSDictionary class]]) {
        NSDictionary *dict = (NSDictionary *)root;
        for (NSString *key in @[@"utterances", @"body", @"captions", @"subtitles", @"events"]) {
            if ([dict[key] isKindOfClass:[NSArray class]]) {
                items = dict[key];
                break;
            }
        }
    }
    if (!items) return cues;

    double maxRawEnd = 0.0;
    for (id obj in items) {
        if (![obj isKindOfClass:[NSDictionary class]]) continue;
        NSDictionary *d = (NSDictionary *)obj;
        NSNumber *eNum = d[@"end_time"] ?: d[@"endTime"] ?: d[@"end"] ?: d[@"to"];
        if ([eNum respondsToSelector:@selector(doubleValue)]) {
            double ev = eNum.doubleValue;
            if (ev > maxRawEnd) maxRawEnd = ev;
        }
    }
    BOOL isMilliseconds = (maxRawEnd > 600.0);

    for (id obj in items) {
        if (![obj isKindOfClass:[NSDictionary class]]) continue;
        NSDictionary *d = (NSDictionary *)obj;
        NSString *text = nil;
        for (NSString *tk in @[@"text", @"content", @"transcript"]) {
            if ([d[tk] isKindOfClass:[NSString class]]) {
                text = d[tk];
                break;
            }
        }
        if (text.length == 0) continue;

        NSNumber *sNum = d[@"start_time"] ?: d[@"startTime"] ?: d[@"start"] ?: d[@"from"];
        NSNumber *eNum = d[@"end_time"] ?: d[@"endTime"] ?: d[@"end"] ?: d[@"to"];
        if (![sNum respondsToSelector:@selector(doubleValue)] || ![eNum respondsToSelector:@selector(doubleValue)]) {
            continue;
        }
        double s = sNum.doubleValue;
        double e = eNum.doubleValue;
        if (isMilliseconds) {
            s /= 1000.0;
            e /= 1000.0;
        }
        if (e > s && s >= 0.0) {
            SubtitleCue cue;
            cue.startSec = s;
            cue.endSec = e;
            cue.text = text;
            cues.push_back(cue);
        }
    }
    return cues;
}

} // namespace

@implementation TTCMSBSubtitleAnalyzer {
    dispatch_queue_t _workQueue;
    NSURLSession *_session;
    os_unfair_lock _taskLock;
    NSURLSessionDataTask *_activeTask;
    std::atomic<uint64_t> _generation;
}

+ (instancetype)shared {
    static TTCMSBSubtitleAnalyzer *instance = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        instance = [[TTCMSBSubtitleAnalyzer alloc] init];
    });
    return instance;
}

- (instancetype)init {
    self = [super init];
    if (self) {
        dispatch_queue_attr_t attr = dispatch_queue_attr_make_with_qos_class(
            DISPATCH_QUEUE_SERIAL, QOS_CLASS_UTILITY, 0);
        _workQueue = dispatch_queue_create("com.ttcustommod.sb.subtitles", attr);
        _taskLock = OS_UNFAIR_LOCK_INIT;
        _generation.store(0, std::memory_order_relaxed);

        NSURLSessionConfiguration *cfg = [NSURLSessionConfiguration ephemeralSessionConfiguration];
        cfg.timeoutIntervalForRequest = kSubtitleTimeoutSec;
        cfg.timeoutIntervalForResource = kSubtitleTimeoutSec;
        cfg.URLCache = nil;
        cfg.waitsForConnectivity = NO;
        _session = [NSURLSession sessionWithConfiguration:cfg];
    }
    return self;
}

- (void)cancelCurrentTask {
    _generation.fetch_add(1, std::memory_order_acq_rel);

    os_unfair_lock_lock(&_taskLock);
    NSURLSessionDataTask *task = _activeTask;
    _activeTask = nil;
    os_unfair_lock_unlock(&_taskLock);

    if (task) [task cancel];
}

- (BOOL)isCancelledForGeneration:(uint64_t)gen {
    return _generation.load(std::memory_order_acquire) != gen;
}

+ (nullable NSString *)matchedStopwordInText:(NSString *)text {
    if (!text || text.length == 0) return nil;
    NSArray<NSString *> *words = [TTCMConfig shared].sponsorBlockStopwords;
    if (words.count == 0) return nil;

    NSString *norm = TTCMStripTagsAndNormalize(text);
    if (norm.length == 0) return nil;

    for (NSString *kw in words) {
        if (kw.length < 2) continue;
        if ([norm rangeOfString:kw options:NSCaseInsensitiveSearch].location != NSNotFound) {
            return kw;
        }
    }
    return nil;
}

- (nullable NSData *)fetchDataFromURL:(NSURL *)url generation:(uint64_t)gen {
    if (!url || [self isCancelledForGeneration:gen]) return nil;

    NSMutableURLRequest *req = [NSMutableURLRequest requestWithURL:url
                                                       cachePolicy:NSURLRequestReloadIgnoringLocalCacheData
                                                   timeoutInterval:kSubtitleTimeoutSec];
    [req setValue:@"*/*" forHTTPHeaderField:@"Accept"];

    __block NSData *result = nil;
    dispatch_semaphore_t sem = dispatch_semaphore_create(0);

    NSURLSessionDataTask *task =
        [_session dataTaskWithRequest:req
                    completionHandler:^(NSData *data, NSURLResponse *response, NSError *error) {
            NSInteger code = [response isKindOfClass:[NSHTTPURLResponse class]] ? ((NSHTTPURLResponse *)response).statusCode : 0;
            if (!error && code == 200 && data.length > 0 && data.length <= kMaxSubtitleBytes &&
                ![self isCancelledForGeneration:gen]) {
                result = data;
            }
            dispatch_semaphore_signal(sem);
        }];

    os_unfair_lock_lock(&_taskLock);
    if ([self isCancelledForGeneration:gen]) {
        os_unfair_lock_unlock(&_taskLock);
        [task cancel];
        return nil;
    }
    _activeTask = task;
    os_unfair_lock_unlock(&_taskLock);

    [task resume];

    dispatch_time_t waitTime = dispatch_time(DISPATCH_TIME_NOW, (int64_t)((kSubtitleTimeoutSec + 0.5) * NSEC_PER_SEC));
    if (dispatch_semaphore_wait(sem, waitTime) != 0) {
        [task cancel];
    }

    os_unfair_lock_lock(&_taskLock);
    if (_activeTask == task) _activeTask = nil;
    os_unfair_lock_unlock(&_taskLock);

    return result;
}

- (void)analyzeSubtitlesForAwemeId:(NSString *)awemeId
                      subtitleURLs:(NSArray<NSString *> *)subtitleURLs
                        completion:(TTCMSBSubtitleCompletion)completion {
    if (![TTCMConfig shared].sponsorBlockEnabled || ![TTCMConfig shared].sponsorBlockSubtitlesEnabled) {
        return;
    }
    if (awemeId.length == 0 || subtitleURLs.count == 0) return;

    uint64_t myGen = _generation.fetch_add(1, std::memory_order_acq_rel) + 1;

    os_unfair_lock_lock(&_taskLock);
    NSURLSessionDataTask *prev = _activeTask;
    _activeTask = nil;
    os_unfair_lock_unlock(&_taskLock);
    if (prev) [prev cancel];

    NSArray<NSString *> *urlsCopy = [subtitleURLs copy];
    NSString *idCopy = [awemeId copy];

    dispatch_async(_workQueue, ^{
        @autoreleasepool {
            if ([self isCancelledForGeneration:myGen]) return;

            NSData *raw = nil;
            for (NSString *urlStr in urlsCopy) {
                if ([self isCancelledForGeneration:myGen]) return;
                if (![urlStr isKindOfClass:[NSString class]]) continue;
                if (!([urlStr hasPrefix:@"https://"] || [urlStr hasPrefix:@"http://"])) continue;
                NSURL *u = [NSURL URLWithString:urlStr];
                if (!u) continue;
                raw = [self fetchDataFromURL:u generation:myGen];
                if (raw.length > 0) break;
            }

            if (raw.length == 0 || [self isCancelledForGeneration:myGen]) return;

            std::vector<SubtitleCue> cues;
            const char *bytes = (const char *)raw.bytes;
            // Detect JSON vs WebVTT/SRT
            size_t firstNonWs = 0;
            while (firstNonWs < raw.length &&
                   (bytes[firstNonWs] == ' ' || bytes[firstNonWs] == '\t' ||
                    bytes[firstNonWs] == '\r' || bytes[firstNonWs] == '\n')) {
                firstNonWs++;
            }
            if (firstNonWs < raw.length && (bytes[firstNonWs] == '{' || bytes[firstNonWs] == '[')) {
                cues = TTCMParseJSONCaptions(raw);
            } else {
                NSString *str = [[NSString alloc] initWithData:raw encoding:NSUTF8StringEncoding];
                if (!str) str = [[NSString alloc] initWithData:raw encoding:NSISOLatin1StringEncoding];
                cues = TTCMParseWebVTTorSRT(str);
            }

            if (cues.empty() || [self isCancelledForGeneration:myGen]) return;

            std::sort(cues.begin(), cues.end(), [](const SubtitleCue &a, const SubtitleCue &b) {
                return a.startSec < b.startSec;
            });

            NSMutableArray<TTCMSBSkipInterval *> *matched = [NSMutableArray array];
            BOOL haveOpen = NO;
            double openStart = 0.0;
            double openEnd = 0.0;
            NSString *openKw = nil;

            for (const auto &cue : cues) {
                if ([self isCancelledForGeneration:myGen]) return;
                NSString *kw = [TTCMSBSubtitleAnalyzer matchedStopwordInText:cue.text];
                if (!kw) continue;

                double s = cue.startSec;
                double e = cue.endSec + 0.2;
                if (e - s < 1.0) e = s + 1.0;

                if (!haveOpen) {
                    haveOpen = YES;
                    openStart = s;
                    openEnd = e;
                    openKw = kw;
                } else if (s <= openEnd + kSubtitleMergeGapSec) {
                    if (e > openEnd) openEnd = e;
                } else {
                    [matched addObject:[[TTCMSBSkipInterval alloc] initWithStartSec:openStart
                                                                             endSec:openEnd
                                                                          segmentId:@"subtitle"
                                                                        segmentName:[NSString stringWithFormat:@"sub:%@", openKw]
                                                                              votes:1
                                                                            partial:NO]];
                    openStart = s;
                    openEnd = e;
                    openKw = kw;
                }
            }

            if (haveOpen) {
                [matched addObject:[[TTCMSBSkipInterval alloc] initWithStartSec:openStart
                                                                         endSec:openEnd
                                                                      segmentId:@"subtitle"
                                                                    segmentName:[NSString stringWithFormat:@"sub:%@", openKw]
                                                                          votes:1
                                                                        partial:NO]];
            }

            if (matched.count > 0) {
                TTCMLog(@"SB-SUB", @"[%@] Subtitle fallback matched %lu interval(s) from %zu cues",
                        idCopy, (unsigned long)matched.count, cues.size());
            }

            if (completion && ![self isCancelledForGeneration:myGen]) {
                NSArray<TTCMSBSkipInterval *> *finalList = [matched copy];
                dispatch_async(dispatch_get_main_queue(), ^{
                    if (![self isCancelledForGeneration:myGen]) {
                        completion(idCopy, finalList);
                    }
                });
            }
        }
    });
}

@end
