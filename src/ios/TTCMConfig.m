#import "TTCMConfig.h"

@interface TTCMRegionProfile ()
@property (nonatomic, copy, readwrite) NSString *regionCode;
@property (nonatomic, copy, readwrite) NSString *isoLower;
@property (nonatomic, copy, readwrite) NSString *mcc;
@property (nonatomic, copy, readwrite) NSString *mnc;
@property (nonatomic, copy, readwrite) NSString *mccMnc;
@property (nonatomic, copy, readwrite) NSString *carrierName;
@end

@implementation TTCMRegionProfile
+ (instancetype)profileWithCode:(NSString *)code mcc:(NSString *)mcc mnc:(NSString *)mnc carrier:(NSString *)carrier {
    TTCMRegionProfile *p = [[TTCMRegionProfile alloc] init];
    p.regionCode = code.uppercaseString;
    p.isoLower = code.lowercaseString;
    p.mcc = mcc;
    p.mnc = mnc;
    p.mccMnc = [mcc stringByAppendingString:mnc];
    p.carrierName = carrier;
    return p;
}
@end

@implementation TTCMConfig

+ (instancetype)shared {
    static TTCMConfig *instance = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        instance = [[TTCMConfig alloc] init];
    });
    return instance;
}

- (instancetype)init {
    self = [super init];
    if (self) {
        [[NSUserDefaults standardUserDefaults] registerDefaults:@{
            TTCMKeyModuleSponsorBlockEnabled: @YES,
            TTCMKeyModuleRegionBypassEnabled: @YES,
            TTCMKeyModuleFeedFilterEnabled:   @YES,
            TTCMKeyModuleDownloadNoWMEnabled: @YES,
            TTCMKeyModulePlayerUIEnabled:     @YES,

            TTCMKeySBMirrorBaseURL:           TTCMDefaultMirrorBaseURL,
            TTCMKeySBStrictness:              @"normal",
            TTCMKeySBRetimedEnabled:          @YES,
            TTCMKeySBShowSkipToast:           @YES,

            TTCMKeyRegionCode:                @"US",

            TTCMKeyFilterAdsEnabled:          @YES,
            TTCMKeyFilterLiveEnabled:         @NO,
            TTCMKeyFilterShopEnabled:         @NO,
        }];
    }
    return self;
}

- (NSUserDefaults *)ud {
    return [NSUserDefaults standardUserDefaults];
}

- (BOOL)sponsorBlockEnabled { return [[self ud] boolForKey:TTCMKeyModuleSponsorBlockEnabled]; }
- (void)setSponsorBlockEnabled:(BOOL)v { [[self ud] setBool:v forKey:TTCMKeyModuleSponsorBlockEnabled]; }

- (BOOL)regionBypassEnabled { return [[self ud] boolForKey:TTCMKeyModuleRegionBypassEnabled]; }
- (void)setRegionBypassEnabled:(BOOL)v { [[self ud] setBool:v forKey:TTCMKeyModuleRegionBypassEnabled]; }

- (BOOL)feedFilterEnabled { return [[self ud] boolForKey:TTCMKeyModuleFeedFilterEnabled]; }
- (void)setFeedFilterEnabled:(BOOL)v { [[self ud] setBool:v forKey:TTCMKeyModuleFeedFilterEnabled]; }

- (BOOL)downloadNoWMEnabled { return [[self ud] boolForKey:TTCMKeyModuleDownloadNoWMEnabled]; }
- (void)setDownloadNoWMEnabled:(BOOL)v { [[self ud] setBool:v forKey:TTCMKeyModuleDownloadNoWMEnabled]; }

- (BOOL)playerUIEnabled { return [[self ud] boolForKey:TTCMKeyModulePlayerUIEnabled]; }
- (void)setPlayerUIEnabled:(BOOL)v { [[self ud] setBool:v forKey:TTCMKeyModulePlayerUIEnabled]; }

- (NSString *)sponsorBlockMirrorBaseURL {
    NSString *s = [[self ud] stringForKey:TTCMKeySBMirrorBaseURL];
    return (s.length > 0) ? s : TTCMDefaultMirrorBaseURL;
}
- (void)setSponsorBlockMirrorBaseURL:(NSString *)v {
    NSString *trimmed = [v stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
    while ([trimmed hasSuffix:@"/"]) trimmed = [trimmed substringToIndex:trimmed.length - 1];
    [[self ud] setObject:(trimmed.length > 0 ? trimmed : TTCMDefaultMirrorBaseURL) forKey:TTCMKeySBMirrorBaseURL];
}

- (NSString *)sponsorBlockStrictness {
    NSString *s = [[self ud] stringForKey:TTCMKeySBStrictness];
    return (s.length > 0) ? s : @"normal";
}
- (void)setSponsorBlockStrictness:(NSString *)v {
    [[self ud] setObject:(v ?: @"normal") forKey:TTCMKeySBStrictness];
}

- (BOOL)sponsorBlockRetimedEnabled { return [[self ud] boolForKey:TTCMKeySBRetimedEnabled]; }
- (void)setSponsorBlockRetimedEnabled:(BOOL)v { [[self ud] setBool:v forKey:TTCMKeySBRetimedEnabled]; }

- (BOOL)sponsorBlockShowSkipToast { return [[self ud] boolForKey:TTCMKeySBShowSkipToast]; }
- (void)setSponsorBlockShowSkipToast:(BOOL)v { [[self ud] setBool:v forKey:TTCMKeySBShowSkipToast]; }

- (NSTimeInterval)lastDBSyncTimestamp { return [[self ud] doubleForKey:TTCMKeySBLastSyncTimestamp]; }
- (void)setLastDBSyncTimestamp:(NSTimeInterval)v { [[self ud] setDouble:v forKey:TTCMKeySBLastSyncTimestamp]; }

- (NSString *)lastDBSyncedSHA256 { return [[self ud] stringForKey:TTCMKeySBLastSyncedSHA256]; }
- (void)setLastDBSyncedSHA256:(NSString *)v {
    if (v) [[self ud] setObject:v forKey:TTCMKeySBLastSyncedSHA256];
    else [[self ud] removeObjectForKey:TTCMKeySBLastSyncedSHA256];
}

- (NSString *)lastDBSyncDateString { return [[self ud] stringForKey:TTCMKeySBLastSyncDateString]; }
- (void)setLastDBSyncDateString:(NSString *)v {
    if (v) [[self ud] setObject:v forKey:TTCMKeySBLastSyncDateString];
    else [[self ud] removeObjectForKey:TTCMKeySBLastSyncDateString];
}

- (NSString *)targetRegionCode {
    NSString *code = [[self ud] stringForKey:TTCMKeyRegionCode];
    return (code.length == 2) ? code.uppercaseString : @"US";
}
- (void)setTargetRegionCode:(NSString *)v {
    if (v.length == 2) [[self ud] setObject:v.uppercaseString forKey:TTCMKeyRegionCode];
}

+ (NSArray<NSString *> *)supportedRegionCodes {
    return @[@"US", @"DE", @"KZ", @"BY", @"GB", @"FR", @"PL", @"NL", @"TR", @"UA", @"JP", @"KR", @"CA"];
}

- (TTCMRegionProfile *)activeRegionProfile {
    static NSDictionary<NSString *, TTCMRegionProfile *> *profiles = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        profiles = @{
            @"US": [TTCMRegionProfile profileWithCode:@"US" mcc:@"310" mnc:@"260" carrier:@"T-Mobile"],
            @"DE": [TTCMRegionProfile profileWithCode:@"DE" mcc:@"262" mnc:@"01"  carrier:@"Telekom.de"],
            @"KZ": [TTCMRegionProfile profileWithCode:@"KZ" mcc:@"401" mnc:@"01"  carrier:@"Beeline KZ"],
            @"BY": [TTCMRegionProfile profileWithCode:@"BY" mcc:@"257" mnc:@"02"  carrier:@"MTS BY"],
            @"GB": [TTCMRegionProfile profileWithCode:@"GB" mcc:@"234" mnc:@"15"  carrier:@"Vodafone UK"],
            @"FR": [TTCMRegionProfile profileWithCode:@"FR" mcc:@"208" mnc:@"01"  carrier:@"Orange F"],
            @"PL": [TTCMRegionProfile profileWithCode:@"PL" mcc:@"260" mnc:@"01"  carrier:@"Plus"],
            @"NL": [TTCMRegionProfile profileWithCode:@"NL" mcc:@"204" mnc:@"08"  carrier:@"KPN"],
            @"TR": [TTCMRegionProfile profileWithCode:@"TR" mcc:@"286" mnc:@"01"  carrier:@"Turkcell"],
            @"UA": [TTCMRegionProfile profileWithCode:@"UA" mcc:@"255" mnc:@"03"  carrier:@"Kyivstar"],
            @"JP": [TTCMRegionProfile profileWithCode:@"JP" mcc:@"440" mnc:@"10"  carrier:@"NTT DOCOMO"],
            @"KR": [TTCMRegionProfile profileWithCode:@"KR" mcc:@"450" mnc:@"05"  carrier:@"SKTelecom"],
            @"CA": [TTCMRegionProfile profileWithCode:@"CA" mcc:@"302" mnc:@"720" carrier:@"Rogers"],
        };
    });
    NSString *code = self.targetRegionCode;
    return profiles[code] ?: profiles[@"US"];
}

- (BOOL)filterAdsEnabled { return [[self ud] boolForKey:TTCMKeyFilterAdsEnabled]; }
- (void)setFilterAdsEnabled:(BOOL)v { [[self ud] setBool:v forKey:TTCMKeyFilterAdsEnabled]; }

- (BOOL)filterLiveEnabled { return [[self ud] boolForKey:TTCMKeyFilterLiveEnabled]; }
- (void)setFilterLiveEnabled:(BOOL)v { [[self ud] setBool:v forKey:TTCMKeyFilterLiveEnabled]; }

- (BOOL)filterShopEnabled { return [[self ud] boolForKey:TTCMKeyFilterShopEnabled]; }
- (void)setFilterShopEnabled:(BOOL)v { [[self ud] setBool:v forKey:TTCMKeyFilterShopEnabled]; }

@end
