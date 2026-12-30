#import "TTCMPlayerUIModule.h"
#import "TTCMSettingsViewController.h"
#import "../../TTCMConfig.h"
#import "../../TTCMLogger.h"
#import "../../TTCMSwizzle.h"

#import <UIKit/UIKit.h>
#import <objc/message.h>
#import <objc/runtime.h>

static inline BOOL TTCMProgressBarForced(void) {
    return [TTCMConfig shared].playerUIEnabled;
}

#pragma mark - 1. Force Progress Bar on All Videos (AWELongVideoControlModel)

static IMP orig_lvc_showProgressBar = NULL;
static BOOL hook_lvc_showProgressBar(id self, SEL _cmd) {
    BOOL orig = ((BOOL (*)(id, SEL))orig_lvc_showProgressBar)(self, _cmd);
    return TTCMProgressBarForced() ? YES : orig;
}

static IMP orig_lvc_setShowProgressBar = NULL;
static void hook_lvc_setShowProgressBar(id self, SEL _cmd, BOOL show) {
    ((void (*)(id, SEL, BOOL))orig_lvc_setShowProgressBar)(self, _cmd, TTCMProgressBarForced() ? YES : show);
}

static IMP orig_lvc_canDrag = NULL;
static BOOL hook_lvc_canDrag(id self, SEL _cmd) {
    BOOL orig = ((BOOL (*)(id, SEL))orig_lvc_canDrag)(self, _cmd);
    return TTCMProgressBarForced() ? YES : orig;
}

static IMP orig_lvc_setCanDrag = NULL;
static void hook_lvc_setCanDrag(id self, SEL _cmd, BOOL canDrag) {
    ((void (*)(id, SEL, BOOL))orig_lvc_setCanDrag)(self, _cmd, TTCMProgressBarForced() ? YES : canDrag);
}

#pragma mark - 2. AWEPlayInteractionProgressManager

static IMP orig_pm_allowsDraggable = NULL;
static BOOL hook_pm_allowsDraggable(id self, SEL _cmd) {
    BOOL orig = ((BOOL (*)(id, SEL))orig_pm_allowsDraggable)(self, _cmd);
    return TTCMProgressBarForced() ? YES : orig;
}

static IMP orig_pm_isShowStable = NULL;
static BOOL hook_pm_isShowStable(id self, SEL _cmd) {
    BOOL orig = ((BOOL (*)(id, SEL))orig_pm_isShowStable)(self, _cmd);
    return TTCMProgressBarForced() ? YES : orig;
}

static IMP orig_pm_isForceHide = NULL;
static BOOL hook_pm_isForceHide(id self, SEL _cmd) {
    BOOL orig = ((BOOL (*)(id, SEL))orig_pm_isForceHide)(self, _cmd);
    return TTCMProgressBarForced() ? NO : orig;
}

static IMP orig_pm_disableShow = NULL;
static BOOL hook_pm_disableShow(id self, SEL _cmd) {
    BOOL orig = ((BOOL (*)(id, SEL))orig_pm_disableShow)(self, _cmd);
    return TTCMProgressBarForced() ? NO : orig;
}

static IMP orig_pm_setDisableShow = NULL;
static void hook_pm_setDisableShow(id self, SEL _cmd, BOOL disable) {
    ((void (*)(id, SEL, BOOL))orig_pm_setDisableShow)(self, _cmd, TTCMProgressBarForced() ? NO : disable);
}

static IMP orig_pm_shouldHidden = NULL;
static BOOL hook_pm_shouldHidden(id self, SEL _cmd) {
    BOOL orig = ((BOOL (*)(id, SEL))orig_pm_shouldHidden)(self, _cmd);
    return TTCMProgressBarForced() ? NO : orig;
}

static IMP orig_pm_setShouldHidden = NULL;
static void hook_pm_setShouldHidden(id self, SEL _cmd, BOOL hide) {
    ((void (*)(id, SEL, BOOL))orig_pm_setShouldHidden)(self, _cmd, TTCMProgressBarForced() ? NO : hide);
}

static IMP orig_pm_setForceHideIvar = NULL;
static void hook_pm_setForceHideIvar(id self, SEL _cmd, BOOL hide) {
    ((void (*)(id, SEL, BOOL))orig_pm_setForceHideIvar)(self, _cmd, TTCMProgressBarForced() ? NO : hide);
}

static IMP orig_pm_setHide = NULL;
static void hook_pm_setHide(id self, SEL _cmd, BOOL hide) {
    ((void (*)(id, SEL, BOOL))orig_pm_setHide)(self, _cmd, TTCMProgressBarForced() ? NO : hide);
}

static IMP orig_pm_updateWithModel = NULL;
static void hook_pm_updateWithModel(id self, SEL _cmd, id model) {
    ((void (*)(id, SEL, id))orig_pm_updateWithModel)(self, _cmd, model);
    if (!TTCMProgressBarForced()) return;

    SEL addSel = NSSelectorFromString(@"addProgressViewIfNeed");
    SEL showSel = NSSelectorFromString(@"showProgressSliderIfNeeded");
    if ([self respondsToSelector:addSel]) {
        ((void (*)(id, SEL))objc_msgSend)(self, addSel);
    }
    if ([self respondsToSelector:showSel]) {
        ((void (*)(id, SEL))objc_msgSend)(self, showSel);
    }
}

#pragma mark - 3. AWEFeedPlayerBottomProgressBar

static IMP orig_bar_setHidden = NULL;
static void hook_bar_setHidden(id self, SEL _cmd, BOOL hidden) {
    BOOL effective = TTCMProgressBarForced() ? NO : hidden;
    ((void (*)(id, SEL, BOOL))orig_bar_setHidden)(self, _cmd, effective);
}

#pragma mark - 4. Native TikTok Settings Entry Point (TTKSettingsViewController)

@interface TTCMSettingsButtonTarget : NSObject
+ (instancetype)shared;
- (void)openModSettings;
@end

@implementation TTCMSettingsButtonTarget

+ (instancetype)shared {
    static TTCMSettingsButtonTarget *instance = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        instance = [[TTCMSettingsButtonTarget alloc] init];
    });
    return instance;
}

- (void)openModSettings {
    [TTCMSettingsViewController presentFromTopMostViewController];
}

@end

static void TTCMInjectSettingsButtonIfNeeded(UIViewController *vc) {
    if (![vc isKindOfClass:[UIViewController class]]) return;

    // 1. Standard UINavigationItem right bar button (when navigation bar is visible)
    if (!vc.navigationItem.rightBarButtonItem) {
        vc.navigationItem.rightBarButtonItem =
            [[UIBarButtonItem alloc] initWithTitle:@"TTMod"
                                             style:UIBarButtonItemStylePlain
                                            target:[TTCMSettingsButtonTarget shared]
                                            action:@selector(openModSettings)];
    }

    // 2. Subtle top-right pill inside vc.view (works even when TikTok draws a custom nav header)
    static const NSInteger kModBtnTag = 0x77C05E7;
    if ([vc.view viewWithTag:kModBtnTag]) return;

    UIButton *btn = [UIButton buttonWithType:UIButtonTypeSystem];
    btn.tag = kModBtnTag;
    [btn setTitle:@"TTMod" forState:UIControlStateNormal];
    [btn setTitleColor:[UIColor whiteColor] forState:UIControlStateNormal];
    btn.titleLabel.font = [UIFont systemFontOfSize:13.0 weight:UIFontWeightSemibold];
    btn.backgroundColor = [UIColor colorWithRed:0.99 green:0.17 blue:0.33 alpha:0.92];
    btn.layer.cornerRadius = 14.0;
    btn.layer.masksToBounds = YES;
    btn.translatesAutoresizingMaskIntoConstraints = NO;
    [btn addTarget:[TTCMSettingsButtonTarget shared]
            action:@selector(openModSettings)
  forControlEvents:UIControlEventTouchUpInside];

    [vc.view addSubview:btn];
    UILayoutGuide *safe = vc.view.safeAreaLayoutGuide;
    [NSLayoutConstraint activateConstraints:@[
        [btn.topAnchor constraintEqualToAnchor:safe.topAnchor constant:8.0],
        [btn.trailingAnchor constraintEqualToAnchor:safe.trailingAnchor constant:-16.0],
        [btn.heightAnchor constraintEqualToConstant:28.0],
        [btn.widthAnchor constraintGreaterThanOrEqualToConstant:64.0],
    ]];
}

static IMP orig_settingsVC_viewDidLoad = NULL;
static void hook_settingsVC_viewDidLoad(id self, SEL _cmd) {
    ((void (*)(id, SEL))orig_settingsVC_viewDidLoad)(self, _cmd);
    dispatch_async(dispatch_get_main_queue(), ^{
        TTCMInjectSettingsButtonIfNeeded((UIViewController *)self);
    });
}

#pragma mark - Module Install

@implementation TTCMPlayerUIModule

+ (void)install {
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        int hooked = 0;

        // AWELongVideoControlModel
        if (TTCMSwizzleInstanceNamed(@"AWELongVideoControlModel", NSSelectorFromString(@"showProgressBar"), (IMP)hook_lvc_showProgressBar, &orig_lvc_showProgressBar)) hooked++;
        if (TTCMSwizzleInstanceNamed(@"AWELongVideoControlModel", NSSelectorFromString(@"setShowProgressBar:"), (IMP)hook_lvc_setShowProgressBar, &orig_lvc_setShowProgressBar)) hooked++;
        if (TTCMSwizzleInstanceNamed(@"AWELongVideoControlModel", NSSelectorFromString(@"canDragProgressBar"), (IMP)hook_lvc_canDrag, &orig_lvc_canDrag)) hooked++;
        if (TTCMSwizzleInstanceNamed(@"AWELongVideoControlModel", NSSelectorFromString(@"setCanDragProgressBar:"), (IMP)hook_lvc_setCanDrag, &orig_lvc_setCanDrag)) hooked++;

        // AWEPlayInteractionProgressManager
        if (TTCMSwizzleInstanceNamed(@"AWEPlayInteractionProgressManager", NSSelectorFromString(@"allowsDraggableProgressbar"), (IMP)hook_pm_allowsDraggable, &orig_pm_allowsDraggable)) hooked++;
        if (TTCMSwizzleInstanceNamed(@"AWEPlayInteractionProgressManager", NSSelectorFromString(@"isShowStableProgressSlider"), (IMP)hook_pm_isShowStable, &orig_pm_isShowStable)) hooked++;
        if (TTCMSwizzleInstanceNamed(@"AWEPlayInteractionProgressManager", NSSelectorFromString(@"isForceHideProgressSlider"), (IMP)hook_pm_isForceHide, &orig_pm_isForceHide)) hooked++;
        if (TTCMSwizzleInstanceNamed(@"AWEPlayInteractionProgressManager", NSSelectorFromString(@"disableShowProgressView"), (IMP)hook_pm_disableShow, &orig_pm_disableShow)) hooked++;
        if (TTCMSwizzleInstanceNamed(@"AWEPlayInteractionProgressManager", NSSelectorFromString(@"setDisableShowProgressView:"), (IMP)hook_pm_setDisableShow, &orig_pm_setDisableShow)) hooked++;
        if (TTCMSwizzleInstanceNamed(@"AWEPlayInteractionProgressManager", NSSelectorFromString(@"shouldHiddenProgressBar"), (IMP)hook_pm_shouldHidden, &orig_pm_shouldHidden)) hooked++;
        if (TTCMSwizzleInstanceNamed(@"AWEPlayInteractionProgressManager", NSSelectorFromString(@"setShouldHiddenProgressBar:"), (IMP)hook_pm_setShouldHidden, &orig_pm_setShouldHidden)) hooked++;
        if (TTCMSwizzleInstanceNamed(@"AWEPlayInteractionProgressManager", NSSelectorFromString(@"setForceHideProgressSliderIvar:"), (IMP)hook_pm_setForceHideIvar, &orig_pm_setForceHideIvar)) hooked++;
        if (TTCMSwizzleInstanceNamed(@"AWEPlayInteractionProgressManager", NSSelectorFromString(@"setHide:"), (IMP)hook_pm_setHide, &orig_pm_setHide)) hooked++;
        if (TTCMSwizzleInstanceNamed(@"AWEPlayInteractionProgressManager", NSSelectorFromString(@"updateWithModel:"), (IMP)hook_pm_updateWithModel, &orig_pm_updateWithModel)) hooked++;

        // AWEFeedPlayerBottomProgressBar
        if (TTCMSwizzleInstanceNamed(@"AWEFeedPlayerBottomProgressBar", @selector(setHidden:), (IMP)hook_bar_setHidden, &orig_bar_setHidden)) hooked++;

        // Native TikTok Settings Entry
        if (TTCMSwizzleInstanceNamed(@"TTKSettingsViewController", @selector(viewDidLoad), (IMP)hook_settingsVC_viewDidLoad, &orig_settingsVC_viewDidLoad)) hooked++;

        TTCMLog(@"UI", @"Module 5 installed (%d hooks active)", hooked);
    });
}

@end
