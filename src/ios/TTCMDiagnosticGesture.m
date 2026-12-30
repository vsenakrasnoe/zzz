#import "TTCMDiagnosticGesture.h"
#import "TTCMLogger.h"
#import "TTCMToast.h"
#import "TTCMSwizzle.h"
#import <UIKit/UIKit.h>

static void (*sOrigWindowMakeKeyAndVisible)(id, SEL) = NULL;

@interface TTCMDiagnosticRecognizerTarget : NSObject <UIGestureRecognizerDelegate>
+ (instancetype)shared;
- (void)attachToWindowIfNeeded:(UIWindow *)window;
@end

@implementation TTCMDiagnosticRecognizerTarget

+ (instancetype)shared {
    static TTCMDiagnosticRecognizerTarget *instance = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        instance = [[TTCMDiagnosticRecognizerTarget alloc] init];
    });
    return instance;
}

- (void)attachToWindowIfNeeded:(UIWindow *)window {
    if (!window) return;
    for (UIGestureRecognizer *gr in window.gestureRecognizers) {
        if ([gr.name isEqualToString:@"TTCMDiagnosticTripleTap"]) {
            return;
        }
    }
    UITapGestureRecognizer *tap = [[UITapGestureRecognizer alloc] initWithTarget:self action:@selector(handleTripleTap:)];
    tap.numberOfTapsRequired = 3;
    tap.numberOfTouchesRequired = 1;
    tap.cancelsTouchesInView = NO;
    tap.delaysTouchesBegan = NO;
    tap.delaysTouchesEnded = NO;
    tap.name = @"TTCMDiagnosticTripleTap";
    tap.delegate = self;
    [window addGestureRecognizer:tap];
}

- (BOOL)gestureRecognizer:(UIGestureRecognizer *)gestureRecognizer shouldReceiveTouch:(UITouch *)touch {
    UIWindow *win = (UIWindow *)gestureRecognizer.view;
    if (![win isKindOfClass:[UIWindow class]]) return NO;
    CGPoint pt = [touch locationInView:win];
    CGFloat topLimit = win.safeAreaInsets.top + 110.0;
    // Active only in top-left corner (x <= 110, y <= safeTop + 110) so normal UI is untouched
    return (pt.x <= 110.0 && pt.y <= topLimit);
}

- (BOOL)gestureRecognizer:(UIGestureRecognizer *)gestureRecognizer
shouldRecognizeSimultaneouslyWithGestureRecognizer:(UIGestureRecognizer *)otherGestureRecognizer {
    (void)gestureRecognizer;
    (void)otherGestureRecognizer;
    return YES;
}

- (void)handleTripleTap:(UITapGestureRecognizer *)gr {
    if (gr.state != UIGestureRecognizerStateRecognized) return;
    NSString *logText = [[TTCMLogger shared] exportLogText];
    [UIPasteboard generalPasteboard].string = logText;
    TTCMLog(@"DIAG", @"Diagnostic log copied to pasteboard (%lu chars)", (unsigned long)logText.length);
    [TTCMToast showText:@"Лог скопирован" duration:1.5];
}

@end

static void TTCMWindowMakeKeyAndVisible(UIWindow *self, SEL _cmd) {
    if (sOrigWindowMakeKeyAndVisible) {
        sOrigWindowMakeKeyAndVisible(self, _cmd);
    }
    [[TTCMDiagnosticRecognizerTarget shared] attachToWindowIfNeeded:self];
}

@implementation TTCMDiagnosticGesture

+ (void)install {
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        TTCMSwizzleInstanceMethod([UIWindow class],
                                  @selector(makeKeyAndVisible),
                                  (IMP)TTCMWindowMakeKeyAndVisible,
                                  (IMP *)&sOrigWindowMakeKeyAndVisible);
        dispatch_async(dispatch_get_main_queue(), ^{
            for (UIScene *scene in UIApplication.sharedApplication.connectedScenes) {
                if (![scene isKindOfClass:[UIWindowScene class]]) continue;
                for (UIWindow *w in ((UIWindowScene *)scene).windows) {
                    [[TTCMDiagnosticRecognizerTarget shared] attachToWindowIfNeeded:w];
                }
            }
        });
    });
}

@end
