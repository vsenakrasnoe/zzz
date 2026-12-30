#import "TTCMToast.h"

static UIWindow *TTCMKeyWindow(void) {
    for (UIScene *scene in UIApplication.sharedApplication.connectedScenes) {
        if (scene.activationState != UISceneActivationStateForegroundActive) continue;
        if (![scene isKindOfClass:[UIWindowScene class]]) continue;
        UIWindowScene *ws = (UIWindowScene *)scene;
        for (UIWindow *w in ws.windows) {
            if (w.isKeyWindow && !w.isHidden && w.alpha > 0.01) return w;
        }
        for (UIWindow *w in ws.windows) {
            if (!w.isHidden && w.alpha > 0.01) return w;
        }
    }
    return nil;
}

@implementation TTCMToast

+ (void)showText:(NSString *)text {
    [self showText:text duration:1.3];
}

+ (void)showText:(NSString *)text duration:(NSTimeInterval)duration {
    if (text.length == 0) return;
    dispatch_async(dispatch_get_main_queue(), ^{
        UIWindow *window = TTCMKeyWindow();
        if (!window) return;

        static const NSInteger kToastTag = 0x77C0A57;
        UIView *existing = [window viewWithTag:kToastTag];
        if (existing) {
            [existing removeFromSuperview];
        }

        UIView *pill = [[UIView alloc] init];
        pill.tag = kToastTag;
        pill.userInteractionEnabled = NO;
        pill.backgroundColor = [UIColor colorWithWhite:0.08 alpha:0.82];
        pill.layer.cornerRadius = 16.0;
        pill.layer.masksToBounds = YES;
        pill.layer.borderColor = [UIColor colorWithWhite:1.0 alpha:0.16].CGColor;
        pill.layer.borderWidth = 0.5;
        pill.alpha = 0.0;
        pill.translatesAutoresizingMaskIntoConstraints = NO;

        UILabel *label = [[UILabel alloc] init];
        label.text = text;
        label.textColor = [UIColor whiteColor];
        label.font = [UIFont systemFontOfSize:13.0 weight:UIFontWeightSemibold];
        label.textAlignment = NSTextAlignmentCenter;
        label.numberOfLines = 2;
        label.translatesAutoresizingMaskIntoConstraints = NO;

        [pill addSubview:label];
        [window addSubview:pill];

        CGFloat topInset = window.safeAreaInsets.top + 52.0;
        [NSLayoutConstraint activateConstraints:@[
            [label.topAnchor constraintEqualToAnchor:pill.topAnchor constant:7.0],
            [label.bottomAnchor constraintEqualToAnchor:pill.bottomAnchor constant:-7.0],
            [label.leadingAnchor constraintEqualToAnchor:pill.leadingAnchor constant:14.0],
            [label.trailingAnchor constraintEqualToAnchor:pill.trailingAnchor constant:-14.0],
            [pill.centerXAnchor constraintEqualToAnchor:window.centerXAnchor],
            [pill.topAnchor constraintEqualToAnchor:window.topAnchor constant:topInset],
            [pill.widthAnchor constraintLessThanOrEqualToAnchor:window.widthAnchor constant:-40.0],
        ]];

        [UIView animateWithDuration:0.18 animations:^{
            pill.alpha = 1.0;
        } completion:^(BOOL finished) {
            (void)finished;
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(MAX(0.5, duration) * NSEC_PER_SEC)),
                           dispatch_get_main_queue(), ^{
                if (pill.superview == nil) return;
                [UIView animateWithDuration:0.22 animations:^{
                    pill.alpha = 0.0;
                } completion:^(BOOL done) {
                    (void)done;
                    [pill removeFromSuperview];
                }];
            });
        }];
    });
}

@end
