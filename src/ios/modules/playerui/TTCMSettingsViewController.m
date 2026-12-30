#import "TTCMSettingsViewController.h"
#import "../../TTCMConfig.h"
#import "../../TTCMLogger.h"
#import "../../TTCMToast.h"
#import "../download/TTCMDownloadModule.h"
#import "../sb/TTCMSBDatabaseManager.h"
#import "../sb/TTCMSBSkipController.h"
#import "../version/TTCMVersionSpoofModule.h"

#import <UniformTypeIdentifiers/UniformTypeIdentifiers.h>

#pragma mark - Stopwords Editor Screen

@interface TTCMStopwordsEditorViewController : UIViewController
@property (nonatomic, copy, nullable) void (^onSaved)(void);
@end

@implementation TTCMStopwordsEditorViewController {
    UITextView *_textView;
}

- (void)viewDidLoad {
    [super viewDidLoad];
    self.title = @"Стоп-слова субтитров";
    self.view.backgroundColor = [UIColor systemGroupedBackgroundColor];

    self.navigationItem.rightBarButtonItem =
        [[UIBarButtonItem alloc] initWithTitle:@"Сохранить"
                                         style:UIBarButtonItemStyleDone
                                        target:self
                                        action:@selector(saveTapped)];

    UILabel *hint = [[UILabel alloc] init];
    hint.text = @"По одному слову или фразе на строку (регистр не важен):";
    hint.font = [UIFont systemFontOfSize:13.0];
    hint.textColor = [UIColor secondaryLabelColor];
    hint.numberOfLines = 0;
    hint.translatesAutoresizingMaskIntoConstraints = NO;

    _textView = [[UITextView alloc] init];
    _textView.font = [UIFont monospacedSystemFontOfSize:14.0 weight:UIFontWeightRegular];
    _textView.backgroundColor = [UIColor secondarySystemGroupedBackgroundColor];
    _textView.textColor = [UIColor labelColor];
    _textView.layer.cornerRadius = 12.0;
    _textView.textContainerInset = UIEdgeInsetsMake(12.0, 10.0, 12.0, 10.0);
    _textView.autocapitalizationType = UITextAutocapitalizationTypeNone;
    _textView.autocorrectionType = UITextAutocorrectionTypeNo;
    _textView.translatesAutoresizingMaskIntoConstraints = NO;
    _textView.text = [[[TTCMConfig shared] sponsorBlockStopwords] componentsJoinedByString:@"\n"];

    UIButton *resetBtn = [UIButton buttonWithType:UIButtonTypeSystem];
    [resetBtn setTitle:@"Сбросить стоп-слова по умолчанию" forState:UIControlStateNormal];
    [resetBtn setTitleColor:[UIColor systemRedColor] forState:UIControlStateNormal];
    resetBtn.titleLabel.font = [UIFont systemFontOfSize:15.0 weight:UIFontWeightMedium];
    resetBtn.translatesAutoresizingMaskIntoConstraints = NO;
    [resetBtn addTarget:self action:@selector(resetTapped) forControlEvents:UIControlEventTouchUpInside];

    [self.view addSubview:hint];
    [self.view addSubview:_textView];
    [self.view addSubview:resetBtn];

    UILayoutGuide *safe = self.view.safeAreaLayoutGuide;
    [NSLayoutConstraint activateConstraints:@[
        [hint.topAnchor constraintEqualToAnchor:safe.topAnchor constant:12.0],
        [hint.leadingAnchor constraintEqualToAnchor:safe.leadingAnchor constant:16.0],
        [hint.trailingAnchor constraintEqualToAnchor:safe.trailingAnchor constant:-16.0],

        [_textView.topAnchor constraintEqualToAnchor:hint.bottomAnchor constant:8.0],
        [_textView.leadingAnchor constraintEqualToAnchor:safe.leadingAnchor constant:16.0],
        [_textView.trailingAnchor constraintEqualToAnchor:safe.trailingAnchor constant:-16.0],
        [_textView.bottomAnchor constraintEqualToAnchor:resetBtn.topAnchor constant:-12.0],

        [resetBtn.leadingAnchor constraintEqualToAnchor:safe.leadingAnchor constant:16.0],
        [resetBtn.trailingAnchor constraintEqualToAnchor:safe.trailingAnchor constant:-16.0],
        [resetBtn.bottomAnchor constraintEqualToAnchor:safe.bottomAnchor constant:-16.0],
        [resetBtn.heightAnchor constraintEqualToConstant:40.0],
    ]];
}

- (void)saveTapped {
    NSArray<NSString *> *lines = [_textView.text componentsSeparatedByCharactersInSet:[NSCharacterSet newlineCharacterSet]];
    TTCMConfig *cfg = [TTCMConfig shared];
    cfg.sponsorBlockStopwords = lines;
    cfg.sponsorBlockStopwordsCustomized = YES;
    [[TTCMSBSkipController shared] clearIntervalCache];
    TTCMLog(@"SB-SUB", @"Saved %lu custom stopwords", (unsigned long)cfg.sponsorBlockStopwords.count);
    [TTCMToast showText:@"Стоп-слова сохранены" duration:1.3];
    if (self.onSaved) self.onSaved();
    [self.navigationController popViewControllerAnimated:YES];
}

- (void)resetTapped {
    [[TTCMConfig shared] resetStopwordsToDefault];
    _textView.text = [[[TTCMConfig shared] sponsorBlockStopwords] componentsJoinedByString:@"\n"];
    [[TTCMSBSkipController shared] clearIntervalCache];
    [TTCMToast showText:@"Сброшено по умолчанию" duration:1.3];
    if (self.onSaved) self.onSaved();
}

@end

#pragma mark - Settings Table Sections & Tags

typedef NS_ENUM(NSInteger, TTCMSettingsSection) {
    TTCMSettingsSectionModules = 0,
    TTCMSettingsSectionRegion,
    TTCMSettingsSectionVersionSpoof,
    TTCMSettingsSectionFeedFilter,
    TTCMSettingsSectionSponsorBlock,
    TTCMSettingsSectionTools,
    TTCMSettingsSectionCount
};

typedef NS_ENUM(NSInteger, TTCMSwitchTag) {
    TTCMSwitchTagSB = 1001,
    TTCMSwitchTagSBSubtitles,
    TTCMSwitchTagRegion,
    TTCMSwitchTagFeed,
    TTCMSwitchTagDownload,
    TTCMSwitchTagPlayerUI,
    TTCMSwitchTagVersionSpoof,
    TTCMSwitchTagFilterAds,
    TTCMSwitchTagFilterLive,
    TTCMSwitchTagFilterShop,
    TTCMSwitchTagSBRetimed,
    TTCMSwitchTagSBToast,
};

@interface TTCMSettingsViewController () <UIDocumentPickerDelegate>
@property (nonatomic, assign) BOOL syncingDB;
@end

@implementation TTCMSettingsViewController

#pragma mark - Presentation Helper

+ (UIViewController *)findTopMostViewController {
    UIWindow *keyWindow = nil;
    for (UIScene *scene in UIApplication.sharedApplication.connectedScenes) {
        if (scene.activationState != UISceneActivationStateForegroundActive) continue;
        if (![scene isKindOfClass:[UIWindowScene class]]) continue;
        UIWindowScene *ws = (UIWindowScene *)scene;
        for (UIWindow *w in ws.windows) {
            if (w.isKeyWindow && !w.isHidden) {
                keyWindow = w;
                break;
            }
        }
        if (keyWindow) break;
        for (UIWindow *w in ws.windows) {
            if (!w.isHidden) {
                keyWindow = w;
                break;
            }
        }
        if (keyWindow) break;
    }

    UIViewController *top = keyWindow.rootViewController;
    while (top.presentedViewController && !top.presentedViewController.isBeingDismissed) {
        top = top.presentedViewController;
    }
    return top;
}

+ (void)presentFromTopMostViewController {
    dispatch_async(dispatch_get_main_queue(), ^{
        UIViewController *top = [self findTopMostViewController];
        if (!top) return;

        // Avoid double-presenting if already open
        if ([top isKindOfClass:[UINavigationController class]]) {
            UIViewController *root = ((UINavigationController *)top).viewControllers.firstObject;
            if ([root isKindOfClass:[TTCMSettingsViewController class]]) {
                return;
            }
        } else if ([top isKindOfClass:[TTCMSettingsViewController class]]) {
            return;
        }

        TTCMSettingsViewController *vc = [[TTCMSettingsViewController alloc] initWithStyle:UITableViewStyleInsetGrouped];
        UINavigationController *nav = [[UINavigationController alloc] initWithRootViewController:vc];
        nav.modalPresentationStyle = UIModalPresentationPageSheet;
        [top presentViewController:nav animated:YES completion:nil];
    });
}

#pragma mark - Lifecycle

- (void)viewDidLoad {
    [super viewDidLoad];
    self.title = @"TTCustomMod";
    self.tableView.backgroundColor = [UIColor systemGroupedBackgroundColor];
    self.navigationItem.rightBarButtonItem =
        [[UIBarButtonItem alloc] initWithBarButtonSystemItem:UIBarButtonSystemItemDone
                                                      target:self
                                                      action:@selector(closeTapped)];
}

- (void)viewWillAppear:(BOOL)animated {
    [super viewWillAppear:animated];
    [self.tableView reloadData];
}

- (void)closeTapped {
    [self dismissViewControllerAnimated:YES completion:nil];
}

#pragma mark - UITableViewDataSource

- (NSInteger)numberOfSectionsInTableView:(UITableView *)tableView {
    (void)tableView;
    return TTCMSettingsSectionCount;
}

- (NSInteger)tableView:(UITableView *)tableView numberOfRowsInSection:(NSInteger)section {
    (void)tableView;
    switch ((TTCMSettingsSection)section) {
        case TTCMSettingsSectionModules:      return 7;
        case TTCMSettingsSectionRegion:       return 1;
        case TTCMSettingsSectionVersionSpoof: return 2;
        case TTCMSettingsSectionFeedFilter:   return 3;
        case TTCMSettingsSectionSponsorBlock: return 7;
        case TTCMSettingsSectionTools:        return 4;
        default:                              return 0;
    }
}

- (NSString *)tableView:(UITableView *)tableView titleForHeaderInSection:(NSInteger)section {
    (void)tableView;
    switch ((TTCMSettingsSection)section) {
        case TTCMSettingsSectionModules:      return @"Модули (независимое включение)";
        case TTCMSettingsSectionRegion:       return @"Обход РФ / Регион";
        case TTCMSettingsSectionVersionSpoof: return @"Подмена версии TikTok";
        case TTCMSettingsSectionFeedFilter:   return @"Фильтрация ленты";
        case TTCMSettingsSectionSponsorBlock: return @"SponsorBlock — База и Субтитры";
        case TTCMSettingsSectionTools:        return @"Инструменты и Диагностика";
        default:                              return nil;
    }
}

- (NSString *)tableView:(UITableView *)tableView titleForFooterInSection:(NSInteger)section {
    (void)tableView;
    if (section == TTCMSettingsSectionRegion) {
        return @"Для полной смены региона в стартовых запросах перезапустите TikTok.";
    }
    if (section == TTCMSettingsSectionVersionSpoof) {
        return @"Подменяет app_version/version_code/User-Agent в запросах и подавляет окно принудительного обновления.";
    }
    if (section == TTCMSettingsSectionTools) {
        return @"Меню открывается тройным тапом в левом верхнем углу экрана или кнопкой TTMod в настройках TikTok.";
    }
    return nil;
}

- (UITableViewCell *)switchCellWithTitle:(NSString *)title
                                subtitle:(nullable NSString *)subtitle
                                      on:(BOOL)isOn
                                     tag:(TTCMSwitchTag)tag {
    UITableViewCell *cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleSubtitle reuseIdentifier:nil];
    cell.selectionStyle = UITableViewCellSelectionStyleNone;
    cell.textLabel.text = title;
    cell.textLabel.font = [UIFont systemFontOfSize:15.0];
    cell.detailTextLabel.text = subtitle;
    cell.detailTextLabel.textColor = [UIColor secondaryLabelColor];
    cell.detailTextLabel.numberOfLines = 2;

    UISwitch *sw = [[UISwitch alloc] init];
    sw.on = isOn;
    sw.tag = tag;
    [sw addTarget:self action:@selector(switchChanged:) forControlEvents:UIControlEventValueChanged];
    cell.accessoryView = sw;
    return cell;
}

- (UITableViewCell *)valueCellWithTitle:(NSString *)title
                                  value:(NSString *)value
                             disclosure:(BOOL)disclosure {
    UITableViewCell *cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleValue1 reuseIdentifier:nil];
    cell.textLabel.text = title;
    cell.textLabel.font = [UIFont systemFontOfSize:15.0];
    cell.detailTextLabel.text = value;
    cell.detailTextLabel.textColor = [UIColor secondaryLabelColor];
    cell.accessoryType = disclosure ? UITableViewCellAccessoryDisclosureIndicator : UITableViewCellAccessoryNone;
    return cell;
}

- (UITableViewCell *)actionCellWithTitle:(NSString *)title
                                subtitle:(nullable NSString *)subtitle
                                   color:(UIColor *)color {
    UITableViewCell *cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleSubtitle reuseIdentifier:nil];
    cell.textLabel.text = title;
    cell.textLabel.font = [UIFont systemFontOfSize:15.0 weight:UIFontWeightMedium];
    cell.textLabel.textColor = color;
    cell.detailTextLabel.text = subtitle;
    cell.detailTextLabel.textColor = [UIColor secondaryLabelColor];
    cell.detailTextLabel.numberOfLines = 2;
    return cell;
}

- (UITableViewCell *)tableView:(UITableView *)tableView cellForRowAtIndexPath:(NSIndexPath *)indexPath {
    (void)tableView;
    TTCMConfig *cfg = [TTCMConfig shared];

    switch ((TTCMSettingsSection)indexPath.section) {
        case TTCMSettingsSectionModules: {
            switch (indexPath.row) {
                case 0: return [self switchCellWithTitle:@"SponsorBlock (аудио)"
                                                subtitle:@"Локальный матчинг по базе MidTano"
                                                      on:cfg.sponsorBlockEnabled
                                                     tag:TTCMSwitchTagSB];
                case 1: return [self switchCellWithTitle:@"SponsorBlock по субтитрам"
                                                subtitle:@"Резервный пропуск по стоп-словам"
                                                      on:cfg.sponsorBlockSubtitlesEnabled
                                                     tag:TTCMSwitchTagSBSubtitles];
                case 2: return [self switchCellWithTitle:@"Обход блокировки РФ (без VPN)"
                                                subtitle:@"Подмена региона, оператора и параметров сети"
                                                      on:cfg.regionBypassEnabled
                                                     tag:TTCMSwitchTagRegion];
                case 3: return [self switchCellWithTitle:@"Вырезка рекламы и чистка ленты"
                                                subtitle:@"Фильтр официальных рекламных постов"
                                                      on:cfg.feedFilterEnabled
                                                     tag:TTCMSwitchTagFeed];
                case 4: return [self switchCellWithTitle:@"Скачивание без водяных знаков"
                                                subtitle:@"Снятие запретов автора, оригинал видео и фото"
                                                      on:cfg.downloadNoWMEnabled
                                                     tag:TTCMSwitchTagDownload];
                case 5: return [self switchCellWithTitle:@"Полоса перемотки на всех видео"
                                                subtitle:@"Принудительный progress bar на коротких роликах"
                                                      on:cfg.playerUIEnabled
                                                     tag:TTCMSwitchTagPlayerUI];
                case 6: return [self switchCellWithTitle:@"Подмена версии TikTok"
                                                subtitle:@"Спуфинг версии в сети и защита от force-update"
                                                      on:cfg.versionSpoofEnabled
                                                     tag:TTCMSwitchTagVersionSpoof];
            }
            break;
        }

        case TTCMSettingsSectionRegion: {
            TTCMRegionProfile *p = [cfg activeRegionProfile];
            NSString *val = [NSString stringWithFormat:@"%@ (%@ / %@)", p.regionCode, p.mccMnc, p.carrierName];
            return [self valueCellWithTitle:@"Целевой регион" value:val disclosure:YES];
        }

        case TTCMSettingsSectionVersionSpoof: {
            if (indexPath.row == 0) {
                NSString *ver = cfg.spoofedAppVersion;
                NSString *code = [TTCMVersionSpoofModule computedSpoofedVersionCodeForVersion:ver];
                return [self valueCellWithTitle:@"Целевая версия (X.Y.Z)"
                                          value:[NSString stringWithFormat:@"%@ (%@)", ver, code]
                                     disclosure:YES];
            } else {
                NSString *sub = [NSString stringWithFormat:@"Реальная: %@ (%@) • Статус: %@\nПодменено запросов: %llu",
                                 [TTCMVersionSpoofModule realShortVersion],
                                 [TTCMVersionSpoofModule realBundleVersion],
                                 cfg.versionSpoofEnabled ? @"ВКЛ" : @"ВЫКЛ",
                                 (unsigned long long)[TTCMVersionSpoofModule spoofedRequestCount]];
                UITableViewCell *cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleSubtitle reuseIdentifier:nil];
                cell.selectionStyle = UITableViewCellSelectionStyleNone;
                cell.textLabel.text = @"Состояние подмены версии";
                cell.textLabel.font = [UIFont systemFontOfSize:14.0 weight:UIFontWeightMedium];
                cell.detailTextLabel.text = sub;
                cell.detailTextLabel.textColor = [UIColor secondaryLabelColor];
                cell.detailTextLabel.numberOfLines = 2;
                return cell;
            }
        }

        case TTCMSettingsSectionFeedFilter: {
            switch (indexPath.row) {
                case 0: return [self switchCellWithTitle:@"Скрывать официальную рекламу" subtitle:nil on:cfg.filterAdsEnabled tag:TTCMSwitchTagFilterAds];
                case 1: return [self switchCellWithTitle:@"Скрывать прямые эфиры (Live)" subtitle:nil on:cfg.filterLiveEnabled tag:TTCMSwitchTagFilterLive];
                case 2: return [self switchCellWithTitle:@"Скрывать TikTok Shop / товары" subtitle:nil on:cfg.filterShopEnabled tag:TTCMSwitchTagFilterShop];
            }
            break;
        }

        case TTCMSettingsSectionSponsorBlock: {
            switch (indexPath.row) {
                case 0: {
                    TTCMSBDatabaseStatus *st = [[TTCMSBDatabaseManager shared] currentStatus];
                    NSString *shaShort = (st.sha256.length >= 10) ? [st.sha256 substringToIndex:10] : @"—";
                    NSString *dateStr = st.updatedDateString.length > 0 ? st.updatedDateString : @"вшитая";
                    NSString *sub = [NSString stringWithFormat:@"Источник: %@ • Сегментов: %lu • Хэшей: %lu\nДата: %@ • SHA: %@",
                                     st.source ?: @"none",
                                     (unsigned long)st.segmentCount,
                                     (unsigned long)st.hashCount,
                                     dateStr,
                                     shaShort];
                    UITableViewCell *cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleSubtitle reuseIdentifier:nil];
                    cell.selectionStyle = UITableViewCellSelectionStyleNone;
                    cell.textLabel.text = st.loaded ? @"Статус базы: загружена" : @"Статус базы: не загружена";
                    cell.textLabel.font = [UIFont systemFontOfSize:15.0 weight:UIFontWeightSemibold];
                    cell.detailTextLabel.text = sub;
                    cell.detailTextLabel.textColor = [UIColor secondaryLabelColor];
                    cell.detailTextLabel.numberOfLines = 3;
                    return cell;
                }
                case 1: return [self valueCellWithTitle:@"Строгость матчинга"
                                                  value:cfg.sponsorBlockStrictness
                                             disclosure:YES];
                case 2: return [self switchCellWithTitle:@"Ускоренные/замедленные вставки"
                                                subtitle:@"Матчинг при изменении скорости (retimed)"
                                                      on:cfg.sponsorBlockRetimedEnabled
                                                     tag:TTCMSwitchTagSBRetimed];
                case 3: return [self switchCellWithTitle:@"Тост при пропуске рекламы"
                                                subtitle:nil
                                                      on:cfg.sponsorBlockShowSkipToast
                                                     tag:TTCMSwitchTagSBToast];
                case 4: {
                    UITableViewCell *cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleSubtitle reuseIdentifier:nil];
                    cell.textLabel.text = @"URL зеркала базы";
                    cell.textLabel.font = [UIFont systemFontOfSize:15.0];
                    cell.detailTextLabel.text = cfg.sponsorBlockMirrorBaseURL;
                    cell.detailTextLabel.textColor = [UIColor secondaryLabelColor];
                    cell.detailTextLabel.lineBreakMode = NSLineBreakByTruncatingMiddle;
                    cell.accessoryType = UITableViewCellAccessoryDisclosureIndicator;
                    return cell;
                }
                case 5: {
                    NSString *title = self.syncingDB ? @"Обновление базы..." : @"Обновить базу сейчас";
                    return [self actionCellWithTitle:title
                                            subtitle:@"Проверка GitHub-зеркала (таймаут ≤ 5с) + фоллбэк"
                                               color:self.syncingDB ? [UIColor secondaryLabelColor] : [UIColor systemBlueColor]];
                }
                case 6: {
                    NSUInteger kwCount = cfg.sponsorBlockStopwords.count;
                    return [self valueCellWithTitle:@"Редактор стоп-слов"
                                              value:[NSString stringWithFormat:@"%lu шт.", (unsigned long)kwCount]
                                         disclosure:YES];
                }
            }
            break;
        }

        case TTCMSettingsSectionTools: {
            switch (indexPath.row) {
                case 0: return [self actionCellWithTitle:@"Импортировать файл базы (.bin)"
                                                subtitle:@"Оффлайн-импорт MADB через Файлы (UIDocumentPicker)"
                                                   color:[UIColor systemBlueColor]];
                case 1: {
                    BOOL hasModel = ([TTCMDownloadModule lastActiveAwemeModel] != nil);
                    return [self actionCellWithTitle:@"Скачать текущий пост (без WM)"
                                            subtitle:hasModel ? @"Сохранить текущее видео / фото-карусель в Галерею"
                                                              : @"Откройте ролик в ленте, чтобы сохранить"
                                               color:hasModel ? [UIColor systemGreenColor] : [UIColor secondaryLabelColor]];
                }
                case 2: return [self actionCellWithTitle:@"Скопировать диагностический лог"
                                                subtitle:@"Кольцевой буфер событий/хуков в буфер обмена"
                                                   color:[UIColor systemBlueColor]];
                case 3: return [self actionCellWithTitle:@"Очистить кэш анализа и лог"
                                                subtitle:@"Пересчитать интервалы SponsorBlock заново"
                                                   color:[UIColor systemRedColor]];
            }
            break;
        }

        default: break;
    }

    return [[UITableViewCell alloc] init];
}

#pragma mark - Switch Handling

- (void)switchChanged:(UISwitch *)sw {
    TTCMConfig *cfg = [TTCMConfig shared];
    BOOL on = sw.isOn;
    switch ((TTCMSwitchTag)sw.tag) {
        case TTCMSwitchTagSB:          cfg.sponsorBlockEnabled = on; break;
        case TTCMSwitchTagSBSubtitles:
            cfg.sponsorBlockSubtitlesEnabled = on;
            [[TTCMSBSkipController shared] clearIntervalCache];
            break;
        case TTCMSwitchTagRegion:      cfg.regionBypassEnabled = on; break;
        case TTCMSwitchTagFeed:        cfg.feedFilterEnabled = on; break;
        case TTCMSwitchTagDownload:    cfg.downloadNoWMEnabled = on; break;
        case TTCMSwitchTagPlayerUI:    cfg.playerUIEnabled = on; break;
        case TTCMSwitchTagVersionSpoof:
            cfg.versionSpoofEnabled = on;
            [TTCMVersionSpoofModule logCurrentStatusWithReason:@"toggle"];
            [self.tableView reloadSections:[NSIndexSet indexSetWithIndex:TTCMSettingsSectionVersionSpoof]
                          withRowAnimation:UITableViewRowAnimationNone];
            break;
        case TTCMSwitchTagFilterAds:   cfg.filterAdsEnabled = on; break;
        case TTCMSwitchTagFilterLive:  cfg.filterLiveEnabled = on; break;
        case TTCMSwitchTagFilterShop:  cfg.filterShopEnabled = on; break;
        case TTCMSwitchTagSBRetimed:
            cfg.sponsorBlockRetimedEnabled = on;
            [[TTCMSBSkipController shared] clearIntervalCache];
            break;
        case TTCMSwitchTagSBToast:     cfg.sponsorBlockShowSkipToast = on; break;
    }
    TTCMLog(@"UI", @"Setting tag=%ld changed -> %d", (long)sw.tag, on ? 1 : 0);
}

#pragma mark - Row Actions

- (void)tableView:(UITableView *)tableView didSelectRowAtIndexPath:(NSIndexPath *)indexPath {
    [tableView deselectRowAtIndexPath:indexPath animated:YES];

    if (indexPath.section == TTCMSettingsSectionRegion && indexPath.row == 0) {
        [self showRegionPicker];
        return;
    }

    if (indexPath.section == TTCMSettingsSectionVersionSpoof && indexPath.row == 0) {
        [self showSpoofedVersionEditor];
        return;
    }

    if (indexPath.section == TTCMSettingsSectionSponsorBlock) {
        if (indexPath.row == 1) {
            [self showStrictnessPicker];
        } else if (indexPath.row == 4) {
            [self showMirrorURLEditor];
        } else if (indexPath.row == 5 && !self.syncingDB) {
            [self triggerManualDBSync];
        } else if (indexPath.row == 6) {
            TTCMStopwordsEditorViewController *ed = [[TTCMStopwordsEditorViewController alloc] init];
            __weak __typeof__(self) weakSelf = self;
            ed.onSaved = ^{
                [weakSelf.tableView reloadData];
            };
            [self.navigationController pushViewController:ed animated:YES];
        }
        return;
    }

    if (indexPath.section == TTCMSettingsSectionTools) {
        if (indexPath.row == 0) {
            [self openDatabaseDocumentPicker];
        } else if (indexPath.row == 1) {
            id activeModel = [TTCMDownloadModule lastActiveAwemeModel];
            if (!activeModel) {
                [TTCMToast showText:@"Нет активного ролика" duration:1.4];
                return;
            }
            [TTCMDownloadModule saveAwemeModelToPhotos:activeModel completion:nil];
        } else if (indexPath.row == 2) {
            [TTCMVersionSpoofModule logCurrentStatusWithReason:@"export"];
            NSString *logText = [[TTCMLogger shared] exportLogText];
            [UIPasteboard generalPasteboard].string = logText;
            TTCMLog(@"DIAG", @"Log copied from Settings (%lu chars)", (unsigned long)logText.length);
            [TTCMToast showText:@"Лог скопирован" duration:1.5];
        } else if (indexPath.row == 3) {
            [[TTCMSBSkipController shared] clearIntervalCache];
            [[TTCMLogger shared] clear];
            [TTCMToast showText:@"Кэш и лог очищены" duration:1.3];
        }
    }
}

- (void)showRegionPicker {
    TTCMConfig *cfg = [TTCMConfig shared];
    NSString *current = cfg.targetRegionCode;
    UIAlertController *sheet = [UIAlertController alertControllerWithTitle:@"Выберите регион"
                                                                   message:@"Подмена оператора, локали и сетевых параметров"
                                                            preferredStyle:UIAlertControllerStyleActionSheet];
    for (NSString *code in [TTCMConfig supportedRegionCodes]) {
        NSString *label = [code isEqualToString:current] ? [NSString stringWithFormat:@"✓ %@", code] : code;
        __weak __typeof__(self) weakSelf = self;
        [sheet addAction:[UIAlertAction actionWithTitle:label
                                                  style:UIAlertActionStyleDefault
                                                handler:^(UIAlertAction *action) {
            (void)action;
            cfg.targetRegionCode = code;
            TTCMLog(@"REGION", @"Target region switched to %@", code);
            [weakSelf.tableView reloadData];
            [TTCMToast showText:[NSString stringWithFormat:@"Регион: %@ (перезапустите TikTok)", code] duration:1.8];
        }]];
    }
    [sheet addAction:[UIAlertAction actionWithTitle:@"Отмена" style:UIAlertActionStyleCancel handler:nil]];
    sheet.popoverPresentationController.sourceView = self.view;
    sheet.popoverPresentationController.sourceRect = CGRectMake(CGRectGetMidX(self.view.bounds), CGRectGetMidY(self.view.bounds), 1, 1);
    [self presentViewController:sheet animated:YES completion:nil];
}

- (void)showStrictnessPicker {
    TTCMConfig *cfg = [TTCMConfig shared];
    UIAlertController *sheet = [UIAlertController alertControllerWithTitle:@"Строгость SponsorBlock"
                                                                   message:nil
                                                            preferredStyle:UIAlertControllerStyleActionSheet];
    for (NSString *mode in @[@"loose", @"normal", @"strict"]) {
        NSString *label = [mode isEqualToString:cfg.sponsorBlockStrictness]
            ? [NSString stringWithFormat:@"✓ %@", mode] : mode;
        __weak __typeof__(self) weakSelf = self;
        [sheet addAction:[UIAlertAction actionWithTitle:label
                                                  style:UIAlertActionStyleDefault
                                                handler:^(UIAlertAction *action) {
            (void)action;
            cfg.sponsorBlockStrictness = mode;
            [[TTCMSBSkipController shared] clearIntervalCache];
            [weakSelf.tableView reloadData];
        }]];
    }
    [sheet addAction:[UIAlertAction actionWithTitle:@"Отмена" style:UIAlertActionStyleCancel handler:nil]];
    sheet.popoverPresentationController.sourceView = self.view;
    sheet.popoverPresentationController.sourceRect = CGRectMake(CGRectGetMidX(self.view.bounds), CGRectGetMidY(self.view.bounds), 1, 1);
    [self presentViewController:sheet animated:YES completion:nil];
}

- (void)showSpoofedVersionEditor {
    TTCMConfig *cfg = [TTCMConfig shared];
    NSString *realVer = [TTCMVersionSpoofModule realShortVersion];
    UIAlertController *alert = [UIAlertController alertControllerWithTitle:@"Целевая версия TikTok"
                                                                   message:[NSString stringWithFormat:@"Формат X.Y.Z (реальная версия: %@)", realVer]
                                                            preferredStyle:UIAlertControllerStyleAlert];
    [alert addTextFieldWithConfigurationHandler:^(UITextField *tf) {
        tf.text = cfg.spoofedAppVersion;
        tf.placeholder = TTCMDefaultSpoofedAppVersion;
        tf.keyboardType = UIKeyboardTypeNumbersAndPunctuation;
        tf.autocapitalizationType = UITextAutocapitalizationTypeNone;
        tf.autocorrectionType = UITextAutocorrectionTypeNo;
        tf.clearButtonMode = UITextFieldViewModeWhileEditing;
    }];

    __weak __typeof__(self) weakSelf = self;
    __weak UIAlertController *weakAlert = alert;
    [alert addAction:[UIAlertAction actionWithTitle:@"Сохранить" style:UIAlertActionStyleDefault handler:^(UIAlertAction *action) {
        (void)action;
        NSString *raw = weakAlert.textFields.firstObject.text ?: @"";
        NSString *trimmed = [raw stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
        if (![TTCMConfig isValidAppVersionString:trimmed]) {
            [TTCMToast showText:@"Неверный формат (нужно X.Y.Z, напр. 49.0.0)" duration:2.0];
            return;
        }
        cfg.spoofedAppVersion = trimmed;
        [TTCMVersionSpoofModule logCurrentStatusWithReason:@"edit"];
        [weakSelf.tableView reloadData];
        NSString *code = [TTCMVersionSpoofModule computedSpoofedVersionCodeForVersion:trimmed];
        [TTCMToast showText:[NSString stringWithFormat:@"Версия: %@ (код %@)", trimmed, code] duration:1.6];
    }]];
    [alert addAction:[UIAlertAction actionWithTitle:@"Сбросить (48.3.0)" style:UIAlertActionStyleDestructive handler:^(UIAlertAction *action) {
        (void)action;
        cfg.spoofedAppVersion = TTCMDefaultSpoofedAppVersion;
        [TTCMVersionSpoofModule logCurrentStatusWithReason:@"reset"];
        [weakSelf.tableView reloadData];
        [TTCMToast showText:@"Сброшено на 48.3.0" duration:1.3];
    }]];
    [alert addAction:[UIAlertAction actionWithTitle:@"Отмена" style:UIAlertActionStyleCancel handler:nil]];
    [self presentViewController:alert animated:YES completion:nil];
}

- (void)showMirrorURLEditor {
    TTCMConfig *cfg = [TTCMConfig shared];
    UIAlertController *alert = [UIAlertController alertControllerWithTitle:@"URL зеркала базы"
                                                                   message:@"Базовый raw-URL ветки db-mirror (без /db.bin)"
                                                            preferredStyle:UIAlertControllerStyleAlert];
    [alert addTextFieldWithConfigurationHandler:^(UITextField *tf) {
        tf.text = cfg.sponsorBlockMirrorBaseURL;
        tf.placeholder = TTCMDefaultMirrorBaseURL;
        tf.keyboardType = UIKeyboardTypeURL;
        tf.autocapitalizationType = UITextAutocapitalizationTypeNone;
        tf.autocorrectionType = UITextAutocorrectionTypeNo;
        tf.clearButtonMode = UITextFieldViewModeWhileEditing;
    }];

    __weak __typeof__(self) weakSelf = self;
    __weak UIAlertController *weakAlert = alert;
    [alert addAction:[UIAlertAction actionWithTitle:@"Сохранить" style:UIAlertActionStyleDefault handler:^(UIAlertAction *action) {
        (void)action;
        NSString *val = weakAlert.textFields.firstObject.text ?: @"";
        cfg.sponsorBlockMirrorBaseURL = val;
        [weakSelf.tableView reloadData];
        [TTCMToast showText:@"URL зеркала сохранён" duration:1.3];
    }]];
    [alert addAction:[UIAlertAction actionWithTitle:@"По умолчанию" style:UIAlertActionStyleDestructive handler:^(UIAlertAction *action) {
        (void)action;
        cfg.sponsorBlockMirrorBaseURL = TTCMDefaultMirrorBaseURL;
        [weakSelf.tableView reloadData];
    }]];
    [alert addAction:[UIAlertAction actionWithTitle:@"Отмена" style:UIAlertActionStyleCancel handler:nil]];
    [self presentViewController:alert animated:YES completion:nil];
}

- (void)triggerManualDBSync {
    self.syncingDB = YES;
    [self.tableView reloadSections:[NSIndexSet indexSetWithIndex:TTCMSettingsSectionSponsorBlock]
                  withRowAnimation:UITableViewRowAnimationNone];

    __weak __typeof__(self) weakSelf = self;
    [[TTCMSBDatabaseManager shared] syncNowWithCompletion:^(BOOL updated, NSString *statusMessage) {
        (void)updated;
        TTCMSettingsViewController *strongSelf = weakSelf;
        if (!strongSelf) return;
        strongSelf.syncingDB = NO;
        [strongSelf.tableView reloadData];
        [TTCMToast showText:statusMessage duration:1.8];
    }];
}

#pragma mark - Offline DB Import (UIDocumentPickerViewController)

- (void)openDatabaseDocumentPicker {
    NSArray<UTType *> *types = @[ UTTypeData, UTTypeItem ];
    UIDocumentPickerViewController *picker =
        [[UIDocumentPickerViewController alloc] initForOpeningContentTypes:types asCopy:YES];
    picker.delegate = self;
    picker.allowsMultipleSelection = NO;
    [self presentViewController:picker animated:YES completion:nil];
}

- (void)documentPicker:(UIDocumentPickerViewController *)controller didPickDocumentsAtURLs:(NSArray<NSURL *> *)urls {
    (void)controller;
    NSURL *picked = urls.firstObject;
    if (!picked) return;

    NSError *err = nil;
    BOOL ok = [[TTCMSBDatabaseManager shared] importDatabaseFromFileURL:picked error:&err];
    if (ok) {
        [self.tableView reloadData];
        [TTCMToast showText:@"База успешно импортирована" duration:1.8];
    } else {
        NSString *msg = [NSString stringWithFormat:@"Ошибка импорта: %@", err.localizedDescription ?: @"неверный файл"];
        TTCMLog(@"SB-DB", @"Manual import failed: %@", err.localizedDescription ?: @"unknown");
        [TTCMToast showText:msg duration:2.2];
    }
}

@end
