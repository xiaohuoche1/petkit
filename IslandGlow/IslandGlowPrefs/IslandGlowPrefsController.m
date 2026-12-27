#import "IslandGlowPrefsController.h"
#import "Preferences/PSSpecifier.h"
#import <UIKit/UIKit.h>

static NSString * const kIGPrefDomain = @"com.jiboteng.islandglow";
static NSString * const kIGPrefNotification = @"com.jiboteng.islandglow/preferences.changed";
static NSString * const kIGPrefVersion = @"1.0.0";
static NSString * const kIGPrefSeenVersionKey = @"seenVersion";
static NSString * const kCPRepoURLString = @"https://xiaohuoche1.github.io/jibo-repo/";

@interface IslandGlowPrefsController ()
@end

@implementation IslandGlowPrefsController

- (NSArray *)specifiers {
    if (!_specifiers) {
        _specifiers = [self loadSpecifiersFromPlistName:@"Root" target:self];
    }
    return _specifiers;
}

- (void)postPreferencesChanged {
    CFNotificationCenterPostNotification(CFNotificationCenterGetDarwinNotifyCenter(),
                                         (__bridge CFStringRef)kIGPrefNotification,
                                         NULL, NULL, YES);
}

- (void)setPreferenceValue:(id)value forKey:(NSString *)key {
    CFPreferencesSetAppValue((__bridge CFStringRef)key,
                             (__bridge CFPropertyListRef)value,
                             (__bridge CFStringRef)kIGPrefDomain);
    CFPreferencesAppSynchronize((__bridge CFStringRef)kIGPrefDomain);
    [self postPreferencesChanged];
    [self reloadSpecifiers];
}

#pragma mark - 更新提示

- (NSArray<NSString *> *)changelogForVersion:(NSString *)version {
    if ([version isEqualToString:@"1.0.0"]) {
        return @[                   @"放音乐时沿灵动岛边框跑一圈流光，暂停自动熄灭",
                  @"另有波形条样式，可以流光、波形、两种同时",
                  @"岛被来电/录屏/导航撑大时，边框跟着变大",
                  @"可调光晕宽度、强度和流动速度" ];
    }
    return @[ @"修复与优化若干细节" ];
}

- (void)showUpdateNoticeIfNeeded {
    CFPropertyListRef copied = CFPreferencesCopyAppValue(
        (__bridge CFStringRef)kIGPrefSeenVersionKey, (__bridge CFStringRef)kIGPrefDomain);
    NSString *seen = copied ? (__bridge_transfer NSString *)copied : nil;
    if (![seen isKindOfClass:[NSString class]]) seen = nil;

    // 第一次装上不弹「更新内容」，只记下版本号
    if (!seen) {
        CFPreferencesSetAppValue((__bridge CFStringRef)kIGPrefSeenVersionKey,
                                 (__bridge CFStringRef)kIGPrefVersion,
                                 (__bridge CFStringRef)kIGPrefDomain);
        CFPreferencesAppSynchronize((__bridge CFStringRef)kIGPrefDomain);
        return;
    }
    if ([seen isEqualToString:kIGPrefVersion]) return;

    CFPreferencesSetAppValue((__bridge CFStringRef)kIGPrefSeenVersionKey,
                             (__bridge CFStringRef)kIGPrefVersion,
                             (__bridge CFStringRef)kIGPrefDomain);
    CFPreferencesAppSynchronize((__bridge CFStringRef)kIGPrefDomain);

    NSArray<NSString *> *lines = [self changelogForVersion:kIGPrefVersion];
    NSMutableArray<NSString *> *bullets = [NSMutableArray array];
    for (NSString *line in lines) {
        [bullets addObject:[@"• " stringByAppendingString:line]];
    }
    UIAlertController *alert = [UIAlertController
        alertControllerWithTitle:[NSString stringWithFormat:@"灵动岛律动 %@ 更新内容", kIGPrefVersion]
                         message:[bullets componentsJoinedByString:@"\n"]
                  preferredStyle:UIAlertControllerStyleAlert];
    [alert addAction:[UIAlertAction actionWithTitle:@"知道了"
                                              style:UIAlertActionStyleDefault
                                            handler:nil]];
    [self presentViewController:alert animated:YES completion:nil];
}

- (void)viewDidAppear:(BOOL)animated {
    [super viewDidAppear:animated];
    [self showUpdateNoticeIfNeeded];
}

- (void)showMessage:(NSString *)message title:(NSString *)title {
    UIAlertController *alert = [UIAlertController
        alertControllerWithTitle:title
                         message:message
                  preferredStyle:UIAlertControllerStyleAlert];
    [alert addAction:[UIAlertAction actionWithTitle:@"好"
                                              style:UIAlertActionStyleDefault
                                            handler:nil]];
    [self presentViewController:alert animated:YES completion:nil];
}

#pragma mark - 底部入口

- (void)addSource:(PSSpecifier *)specifier {
    NSString *encoded = [kCPRepoURLString stringByAddingPercentEncodingWithAllowedCharacters:
                         [NSCharacterSet URLQueryAllowedCharacterSet]];
    NSURL *sileo = [NSURL URLWithString:[@"sileo://source/" stringByAppendingString:encoded]];
    UIPasteboard *pasteboard = [UIPasteboard generalPasteboard];
    pasteboard.string = kCPRepoURLString;

    [[UIApplication sharedApplication] openURL:sileo options:@{} completionHandler:^(BOOL ok) {
        if (ok) return;
        [self showMessage:[kCPRepoURLString stringByAppendingString:@"\n\n已复制到剪贴板，可在 Sileo 里添加。"]
                    title:@"季伯源地址"];
    }];
}

- (void)joinQQGroup:(PSSpecifier *)specifier {
    NSURL *qq = [NSURL URLWithString:@"mqqapi://card/show_pslcard?src_type=internal"
                                    @"&version=1&uin=934601686&card_type=group&source=qrcode"];
    [[UIApplication sharedApplication] openURL:qq options:@{} completionHandler:^(BOOL ok) {
        if (ok) return;
        NSURL *web = [NSURL URLWithString:@"https://qun.qq.com/"];
        [[UIApplication sharedApplication] openURL:web options:@{} completionHandler:nil];
    }];
}

- (void)showSponsor:(PSSpecifier *)specifier {
    UIImage *qr = [UIImage imageNamed:@"SponsorQR"
                             inBundle:[NSBundle bundleForClass:[self class]]
        compatibleWithTraitCollection:nil];
    if (!qr) {
        [self showMessage:@"二维码图片丢了，重新装一次插件试试。" title:@"打不开"];
        return;
    }

    UIViewController *vc = [[UIViewController alloc] init];
    vc.modalPresentationStyle = UIModalPresentationOverFullScreen;
    vc.view.backgroundColor = [UIColor colorWithWhite:0 alpha:0.55];

    UIControl *backdrop = [[UIControl alloc] initWithFrame:vc.view.bounds];
    backdrop.backgroundColor = [UIColor clearColor];
    [backdrop addTarget:self action:@selector(closeSponsorPanel)
       forControlEvents:UIControlEventTouchUpInside];
    backdrop.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    [vc.view addSubview:backdrop];

    UIView *card = [[UIView alloc] init];
    card.backgroundColor = [UIColor secondarySystemBackgroundColor];
    card.layer.cornerRadius = 16.0;
    card.layer.masksToBounds = YES;
    card.translatesAutoresizingMaskIntoConstraints = NO;
    [vc.view addSubview:card];

    UIImageView *imageView = [[UIImageView alloc] initWithImage:qr];
    imageView.contentMode = UIViewContentModeScaleAspectFit;
    imageView.translatesAutoresizingMaskIntoConstraints = NO;
    [card addSubview:imageView];

    UILabel *tip = [[UILabel alloc] init];
    tip.text = @"扫码请我喝杯饮料，谢谢支持";
    tip.font = [UIFont systemFontOfSize:13.0];
    tip.textColor = [UIColor secondaryLabelColor];
    tip.textAlignment = NSTextAlignmentCenter;
    tip.translatesAutoresizingMaskIntoConstraints = NO;
    [card addSubview:tip];

    [NSLayoutConstraint activateConstraints:@[
        [card.centerXAnchor constraintEqualToAnchor:vc.view.centerXAnchor],
        [card.centerYAnchor constraintEqualToAnchor:vc.view.centerYAnchor],
        [card.widthAnchor constraintEqualToConstant:260.0],
        [imageView.topAnchor constraintEqualToAnchor:card.topAnchor constant:16.0],
        [imageView.leadingAnchor constraintEqualToAnchor:card.leadingAnchor constant:16.0],
        [imageView.trailingAnchor constraintEqualToAnchor:card.trailingAnchor constant:-16.0],
        [imageView.heightAnchor constraintEqualToConstant:220.0],
        [tip.topAnchor constraintEqualToAnchor:imageView.bottomAnchor constant:10.0],
        [tip.leadingAnchor constraintEqualToAnchor:card.leadingAnchor constant:12.0],
        [tip.trailingAnchor constraintEqualToAnchor:card.trailingAnchor constant:-12.0],
        [tip.bottomAnchor constraintEqualToAnchor:card.bottomAnchor constant:-14.0],
    ]];

    [self presentViewController:vc animated:YES completion:nil];
}

- (void)closeSponsorPanel {
    [self dismissViewControllerAnimated:YES completion:nil];
}

@end
