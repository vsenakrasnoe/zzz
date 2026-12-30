#import "TTCMLogger.h"
#import <os/lock.h>
#import <stdarg.h>

static const NSUInteger TTCMMaxLogEntries = 300;

@implementation TTCMLogger {
    os_unfair_lock _lock;
    NSMutableArray<NSString *> *_ring;
    NSDateFormatter *_formatter;
}

+ (instancetype)shared {
    static TTCMLogger *instance = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        instance = [[TTCMLogger alloc] init];
    });
    return instance;
}

- (instancetype)init {
    self = [super init];
    if (self) {
        _lock = OS_UNFAIR_LOCK_INIT;
        _ring = [NSMutableArray arrayWithCapacity:TTCMMaxLogEntries];
        _formatter = [[NSDateFormatter alloc] init];
        _formatter.locale = [NSLocale localeWithLocaleIdentifier:@"en_US_POSIX"];
        _formatter.dateFormat = @"HH:mm:ss.SSS";
    }
    return self;
}

- (void)logTag:(NSString *)tag format:(NSString *)format, ... {
    if (!format) return;
    va_list args;
    va_start(args, format);
    NSString *msg = [[NSString alloc] initWithFormat:format arguments:args];
    va_end(args);

    os_unfair_lock_lock(&_lock);
    NSString *ts = [_formatter stringFromDate:[NSDate date]];
    NSString *line = [NSString stringWithFormat:@"[%@][%@] %@", ts ?: @"--:--:--", tag ?: @"MOD", msg];
    if (_ring.count >= TTCMMaxLogEntries) {
        [_ring removeObjectAtIndex:0];
    }
    [_ring addObject:line];
    os_unfair_lock_unlock(&_lock);
}

- (NSString *)exportLogText {
    os_unfair_lock_lock(&_lock);
    NSArray<NSString *> *copy = [_ring copy];
    os_unfair_lock_unlock(&_lock);

    NSMutableString *out = [NSMutableString stringWithFormat:@"=== TTCustomMod Diagnostic Log (%lu entries) ===\n",
                            (unsigned long)copy.count];
    for (NSString *line in copy) {
        [out appendString:line];
        [out appendString:@"\n"];
    }
    return out;
}

- (void)clear {
    os_unfair_lock_lock(&_lock);
    [_ring removeAllObjects];
    os_unfair_lock_unlock(&_lock);
}

@end
