// SPDX-License-Identifier: MIT
/*
 * modern_vpod.m -- Pluggable Virtual iPod File & Developer Ecosystem Manager.
 * MRC (-fno-objc-arc).
 */
#import "modern_vpod.h"
#import "modern_disk.h"
#import "nano6_disk.h"
#import "nano_boot.h"
#if defined(__aarch64__)
#import "se_bridge.h"
#import <UniformTypeIdentifiers/UniformTypeIdentifiers.h>
#endif

#import <Foundation/Foundation.h>
#import <sys/stat.h>

enum {
    VPOD_MODEL_NANO7 = 1u << 0,
    VPOD_MODEL_NANO6 = 1u << 1,
    VPOD_MODEL_BOTH  = VPOD_MODEL_NANO7 | VPOD_MODEL_NANO6,
};

/* Declarative ecosystem registry — add new projects or drop a JSON descriptor
 * into <modelDir>/plugins/ without changing UI code. */
static const NanoEcosystemSlot kBuiltinSlots[] = {
    {
        "nanoapps",
        "NanoApps / napps.store",
        "apps",
        VPOD_MODEL_NANO7,
        "Apps",
        "Apps",
        "https://napps.store/#featured",
        "放置 .nanoapp 至 Apps/，或 resident.hbapp 至 Library/，支援即時熱載入"
    },
    {
        "themer",
        "Themer 主題與介面資源",
        "theme",
        VPOD_MODEL_BOTH,
        "Themes",
        "Themes",
        "https://github.com/ZanuZoss/Themer",
        "管理自訂主題資料夾、SilverDB 與圖示資源，套用前自動保留原始磁碟"
    },
    {
        "ios-on-nano",
        "iOSOniPodNano",
        "os",
        VPOD_MODEL_NANO7,
        "iOS",
        "iOS/xnu_ios.bin",
        "https://github.com/nfzerox/iOSOniPodNano",
        "放入 iOS/xnu_ios.bin 與 *.img，可一鍵切換 iOS/.autoboot"
    },
    {
        "watchos-on-nano",
        "watchOS on iPod nano",
        "os",
        VPOD_MODEL_NANO7,
        "watchOS",
        "watchOS",
        "https://github.com/surfine/watchOS-but-on-iPod-nano",
        "管理 watchOS 映像與啟動設定，或與 iOS/ 啟動鏈共用磁碟"
    },
    {
        "os-on-nano",
        "OSoniPodNano (Android / Linux / 其它系統)",
        "os",
        VPOD_MODEL_NANO7,
        "Android",
        "Android",
        "https://github.com/Shimku/OSoniPodNano",
        "支援 Android/apps/*.apk、FirefoxOS、Sailfish、webOS、Nura、TempleOS、MacOSX、Linux"
    },
};

const NanoEcosystemSlot *nano_vpod_builtin_slots(size_t *outCount)
{
    if (outCount) *outCount = sizeof(kBuiltinSlots) / sizeof(kBuiltinSlots[0]);
    return kBuiltinSlots;
}

static BOOL vpodExists(NSString *path)
{
    struct stat st;
    return path.length && stat(path.fileSystemRepresentation, &st) == 0;
}

static BOOL vpodIsDir(NSString *path)
{
    struct stat st;
    return path.length && stat(path.fileSystemRepresentation, &st) == 0 && S_ISDIR(st.st_mode);
}

static NSString *vpodStageRoot(NSString *modelDir, BOOL isNano6)
{
    return [modelDir stringByAppendingPathComponent:(isNano6 ? @"Disk" : @"disk")];
}

static NSString *vpodAppsRoot(NSString *modelDir)
{
    return [modelDir stringByAppendingPathComponent:@"apps"];
}

/* Load optional user-defined plugin descriptors from <modelDir>/plugins/.
 * Schema: {"id":"...", "title":"...", "subpath":"...", "homepage":"...", "hint":"..."} */
static NSArray *vpodLoadSlots(NSString *modelDir, BOOL isNano6)
{
    NSMutableArray *list = [NSMutableArray array];
    unsigned mask = isNano6 ? VPOD_MODEL_NANO6 : VPOD_MODEL_NANO7;
    size_t count = 0;
    const NanoEcosystemSlot *slots = nano_vpod_builtin_slots(&count);

    for (size_t i = 0; i < count; i++) {
        if (!(slots[i].modelMask & mask)) continue;
        NSString *sub = [NSString stringWithUTF8String:slots[i].rootSubpath];
        BOOL useLiveApps = (!isNano6 && strcmp(slots[i].pluginId, "nanoapps") == 0);
        NSString *base = useLiveApps ? vpodAppsRoot(modelDir) : vpodStageRoot(modelDir, isNano6);
        NSString *target = [base stringByAppendingPathComponent:sub];
        [list addObject:[NSDictionary dictionaryWithObjectsAndKeys:
            [NSString stringWithUTF8String:slots[i].pluginId], @"id",
            [NSString stringWithUTF8String:slots[i].title], @"title",
            [NSString stringWithUTF8String:slots[i].category], @"category",
            sub, @"subpath",
            target, @"path",
            [NSNumber numberWithBool:useLiveApps], @"liveApps",
            [NSString stringWithUTF8String:slots[i].homepage], @"homepage",
            [NSString stringWithUTF8String:slots[i].hint], @"hint",
            nil]];
    }

    NSString *plugDir = [modelDir stringByAppendingPathComponent:@"plugins"];
    NSFileManager *fm = [NSFileManager defaultManager];
    NSArray *files = [fm contentsOfDirectoryAtPath:plugDir error:NULL];
    for (NSString *name in files) {
        if (![[name lowercaseString] hasSuffix:@".json"]) continue;
        NSData *raw = [NSData dataWithContentsOfFile:[plugDir stringByAppendingPathComponent:name]];
        if (!raw) continue;
        id obj = [NSJSONSerialization JSONObjectWithData:raw options:0 error:NULL];
        if (![obj isKindOfClass:[NSDictionary class]]) continue;
        NSString *pid = [obj objectForKey:@"id"];
        NSString *title = [obj objectForKey:@"title"];
        NSString *sub = [obj objectForKey:@"subpath"];
        if (![pid isKindOfClass:[NSString class]] || ![title isKindOfClass:[NSString class]] ||
            ![sub isKindOfClass:[NSString class]] || !sub.length ||
            sub.isAbsolutePath || [[sub pathComponents] containsObject:@".."]) {
            continue;
        }
        NSString *hint = [[obj objectForKey:@"hint"] isKindOfClass:[NSString class]]
            ? [obj objectForKey:@"hint"] : @"自訂外掛資料夾";
        NSString *home = [[obj objectForKey:@"homepage"] isKindOfClass:[NSString class]]
            ? [obj objectForKey:@"homepage"] : @"";
        NSString *target = [vpodStageRoot(modelDir, isNano6) stringByAppendingPathComponent:sub];
        [list addObject:[NSDictionary dictionaryWithObjectsAndKeys:
            pid, @"id", title, @"title", @"custom", @"category", sub, @"subpath",
            target, @"path", [NSNumber numberWithBool:NO], @"liveApps",
            home, @"homepage", hint, @"hint", nil]];
    }
    return list;
}

static NSString *vpodSlotStatus(NSDictionary *slot, NSString *modelDir, BOOL isNano6)
{
    NSFileManager *fm = [NSFileManager defaultManager];
    NSString *pid = [slot objectForKey:@"id"];
    NSString *path = [slot objectForKey:@"path"];

    if ([pid isEqualToString:@"nanoapps"]) {
        NSArray *items = [fm contentsOfDirectoryAtPath:path error:NULL];
        NSUInteger active = 0, disabled = 0;
        for (NSString *n in items) {
            if ([n hasSuffix:@".nanoapp"]) active++;
            else if ([n hasSuffix:@".nanoapp.disabled"]) disabled++;
        }
        BOOL hasRes = vpodExists([[vpodAppsRoot(modelDir) stringByAppendingPathComponent:@"Library"]
                                  stringByAppendingPathComponent:@"resident.hbapp"]);
        return [NSString stringWithFormat:@"%lu 個啟用%s%s",
            (unsigned long)active,
            disabled ? [[NSString stringWithFormat:@"／%lu 個停用", (unsigned long)disabled] UTF8String] : "",
            hasRes ? "・含 resident.hbapp" : ""];
    }
    if ([pid isEqualToString:@"ios-on-nano"]) {
        BOOL hasKernel = vpodExists([path stringByAppendingPathComponent:@"xnu_ios.bin"]);
        BOOL autoBoot = vpodExists([path stringByAppendingPathComponent:@".autoboot"]);
        NSUInteger imgs = 0;
        for (NSString *n in [fm contentsOfDirectoryAtPath:path error:NULL])
            if ([[n lowercaseString] hasSuffix:@".img"]) imgs++;
        if (!hasKernel && !imgs) return @"尚未放入映像";
        return [NSString stringWithFormat:@"%@xnu_ios.bin・%lu 個 .img%@",
            hasKernel ? @"✓ " : @"缺 ", (unsigned long)imgs,
            autoBoot ? @"・自動啟動" : @""];
    }
    if ([pid isEqualToString:@"os-on-nano"]) {
        NSString *stage = vpodStageRoot(modelDir, isNano6);
        NSArray *known = [NSArray arrayWithObjects:
            @"Android", @"FirefoxOS", @"Sailfish", @"webOS", @"Nura",
            @"TempleOS", @"MacOSX", @"Linux", nil];
        NSMutableArray *found = [NSMutableArray array];
        for (NSString *k in known) {
            if (vpodIsDir([stage stringByAppendingPathComponent:k])) [found addObject:k];
        }
        if (!found.count) return @"尚未偵測到客體系統資料夾";
        return [NSString stringWithFormat:@"已偵測：%@", [found componentsJoinedByString:@"、"]];
    }
    if (!vpodIsDir(path)) return @"尚未建立（點擊建立並管理）";
    NSUInteger n = [[fm contentsOfDirectoryAtPath:path error:NULL] count];
    return [NSString stringWithFormat:@"%lu 個項目", (unsigned long)n];
}

NSString *nano_vpod_ecosystem_summary(NSString *modelDir, BOOL isNano6)
{
    NSArray *slots = vpodLoadSlots(modelDir, isNano6);
    NSMutableArray *lines = [NSMutableArray array];
    for (NSDictionary *slot in slots) {
        [lines addObject:[NSString stringWithFormat:@"• %@：%@",
            [slot objectForKey:@"title"], vpodSlotStatus(slot, modelDir, isNano6)]];
    }
    return [lines componentsJoinedByString:@"\n"];
}

/* ----------------------------------------------------- iOS 15+ full UI --- */
#if defined(__aarch64__)

@interface NanoVPodBrowserVC : UITableViewController <UIDocumentPickerDelegate> {
@public
    NSString *_modelDir;
    NSString *_currentDir;
    NSString *_rootDir;
    BOOL _isNano6;
    BOOL _isRoot;
    NSArray *_slots;
    NSArray *_entries;
}
- (instancetype)initWithModelDir:(NSString *)modelDir
                         rootDir:(NSString *)rootDir
                      currentDir:(NSString *)currentDir
                         isNano6:(BOOL)isNano6
                          isRoot:(BOOL)isRoot;
@end

@implementation NanoVPodBrowserVC

- (instancetype)initWithModelDir:(NSString *)modelDir
                         rootDir:(NSString *)rootDir
                      currentDir:(NSString *)currentDir
                         isNano6:(BOOL)isNano6
                          isRoot:(BOOL)isRoot
{
    self = [super initWithStyle:UITableViewStyleInsetGrouped];
    if (self) {
        _modelDir = [modelDir copy];
        _rootDir = [rootDir copy];
        _currentDir = [currentDir copy];
        _isNano6 = isNano6;
        _isRoot = isRoot;
        self.title = isRoot ? (isNano6 ? @"nano 6 虛擬磁碟" : @"nano 7 虛擬磁碟")
                            : [currentDir lastPathComponent];
    }
    return self;
}

- (void)dealloc
{
    [_modelDir release];
    [_rootDir release];
    [_currentDir release];
    [_slots release];
    [_entries release];
    [super dealloc];
}

- (void)reloadEntries
{
    NSFileManager *fm = [NSFileManager defaultManager];
    [fm createDirectoryAtPath:_currentDir withIntermediateDirectories:YES attributes:nil error:NULL];
    [_slots release];
    _slots = _isRoot ? [vpodLoadSlots(_modelDir, _isNano6) retain] : nil;

    NSArray *raw = [fm contentsOfDirectoryAtPath:_currentDir error:NULL] ?: @[];
    NSMutableArray *filtered = [NSMutableArray array];
    for (NSString *n in raw) {
        if ([n isEqualToString:@".DS_Store"]) continue;
        [filtered addObject:n];
    }
    [filtered sortUsingComparator:^NSComparisonResult(NSString *a, NSString *b) {
        BOOL da = vpodIsDir([_currentDir stringByAppendingPathComponent:a]);
        BOOL db = vpodIsDir([_currentDir stringByAppendingPathComponent:b]);
        if (da != db) return da ? NSOrderedAscending : NSOrderedDescending;
        return [a localizedCaseInsensitiveCompare:b];
    }];
    [_entries release];
    _entries = [filtered retain];
    [self.tableView reloadData];
}

- (void)viewDidLoad
{
    [super viewDidLoad];
    if (_isRoot) {
        self.navigationItem.leftBarButtonItem = [[[UIBarButtonItem alloc]
            initWithBarButtonSystemItem:UIBarButtonSystemItemDone
                                 target:self action:@selector(closeSelf)] autorelease];
    }
    UIBarButtonItem *importBtn = [[[UIBarButtonItem alloc]
        initWithBarButtonSystemItem:UIBarButtonSystemItemAdd
                             target:self action:@selector(addMenu)] autorelease];
    UIBarButtonItem *applyBtn = [[[UIBarButtonItem alloc]
        initWithTitle:@"套用" style:UIBarButtonItemStyleDone
               target:self action:@selector(applyDisk)] autorelease];
    self.navigationItem.rightBarButtonItems = _isRoot ? @[applyBtn, importBtn] : @[importBtn];
    [self reloadEntries];
}

- (void)viewWillAppear:(BOOL)animated
{
    [super viewWillAppear:animated];
    [self reloadEntries];
}

- (void)closeSelf
{
    [self dismissViewControllerAnimated:YES completion:nil];
}

- (void)showMessage:(NSString *)title text:(NSString *)text
{
    UIAlertController *ac = [UIAlertController alertControllerWithTitle:title
        message:text preferredStyle:UIAlertControllerStyleAlert];
    [ac addAction:[UIAlertAction actionWithTitle:@"好" style:UIAlertActionStyleDefault handler:nil]];
    [self presentViewController:ac animated:YES completion:nil];
}

- (void)addMenu
{
    UIAlertController *sheet = [UIAlertController alertControllerWithTitle:@"管理此資料夾"
        message:_currentDir.lastPathComponent preferredStyle:UIAlertControllerStyleActionSheet];
    [sheet addAction:[UIAlertAction actionWithTitle:@"從「檔案」匯入檔案…"
        style:UIAlertActionStyleDefault handler:^(UIAlertAction *a) {
            (void)a;
            [self openDocumentPicker];
        }]];
    [sheet addAction:[UIAlertAction actionWithTitle:@"新增資料夾"
        style:UIAlertActionStyleDefault handler:^(UIAlertAction *a) {
            (void)a;
            [self promptNewFolder];
        }]];
    if ([_currentDir.lastPathComponent isEqualToString:@"iOS"] ||
        [_currentDir.lastPathComponent isEqualToString:@"watchOS"]) {
        NSString *flag = [_currentDir stringByAppendingPathComponent:@".autoboot"];
        BOOL on = vpodExists(flag);
        [sheet addAction:[UIAlertAction actionWithTitle:(on ? @"關閉 .autoboot" : @"啟用 .autoboot")
            style:UIAlertActionStyleDefault handler:^(UIAlertAction *a) {
                (void)a;
                NSFileManager *fm = [NSFileManager defaultManager];
                if (on) [fm removeItemAtPath:flag error:NULL];
                else [@"1\n" writeToFile:flag atomically:YES encoding:NSUTF8StringEncoding error:NULL];
                [self reloadEntries];
            }]];
    }
    [sheet addAction:[UIAlertAction actionWithTitle:@"取消" style:UIAlertActionStyleCancel handler:nil]];
    sheet.popoverPresentationController.barButtonItem = self.navigationItem.rightBarButtonItems.lastObject;
    [self presentViewController:sheet animated:YES completion:nil];
}

- (void)openDocumentPicker
{
    UIDocumentPickerViewController *picker = [[UIDocumentPickerViewController alloc]
        initForOpeningContentTypes:@[UTTypeItem, UTTypeFolder] asCopy:YES];
    picker.allowsMultipleSelection = YES;
    picker.delegate = self;
    [self presentViewController:picker animated:YES completion:nil];
    [picker release];
}

- (void)documentPicker:(UIDocumentPickerViewController *)controller
didPickDocumentsAtURLs:(NSArray<NSURL *> *)urls
{
    (void)controller;
    NSFileManager *fm = [NSFileManager defaultManager];
    NSUInteger okCount = 0;
    for (NSURL *url in urls) {
        BOOL sec = [url startAccessingSecurityScopedResource];
        NSString *name = [url lastPathComponent];
        NSString *dest = [_currentDir stringByAppendingPathComponent:name];
        if ([fm fileExistsAtPath:dest]) [fm removeItemAtPath:dest error:NULL];
        if ([fm copyItemAtPath:url.path toPath:dest error:NULL]) okCount++;
        if (sec) [url stopAccessingSecurityScopedResource];
    }
    [self reloadEntries];
    [self showMessage:@"已匯入"
                 text:[NSString stringWithFormat:@"已放入 %lu 個項目至 %@。",
                       (unsigned long)okCount, _currentDir.lastPathComponent]];
}

- (void)promptNewFolder
{
    UIAlertController *ac = [UIAlertController alertControllerWithTitle:@"新增資料夾"
        message:nil preferredStyle:UIAlertControllerStyleAlert];
    [ac addTextFieldWithConfigurationHandler:^(UITextField *tf) {
        tf.placeholder = @"例如 Apps、Themes、iOS、Android";
    }];
    [ac addAction:[UIAlertAction actionWithTitle:@"取消" style:UIAlertActionStyleCancel handler:nil]];
    [ac addAction:[UIAlertAction actionWithTitle:@"建立" style:UIAlertActionStyleDefault
        handler:^(UIAlertAction *a) {
            (void)a;
            NSString *name = [ac.textFields.firstObject.text
                stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
            if (!name.length || [name containsString:@"/"] || [name isEqualToString:@".."]) return;
            [[NSFileManager defaultManager] createDirectoryAtPath:[_currentDir stringByAppendingPathComponent:name]
                                      withIntermediateDirectories:YES attributes:nil error:NULL];
            [self reloadEntries];
        }]];
    [self presentViewController:ac animated:YES completion:nil];
}

- (void)applyDisk
{
    if (!_isNano6) {
        nano_disk_present(self, _modelDir, nil);
        return;
    }
    UIAlertController *sheet = [UIAlertController alertControllerWithTitle:@"套用 nano 6 虛擬磁碟"
        message:@"會把 Disk/ 打包成精簡 FAT32 映像並即時重載，原始 NAND 不會被改寫。"
        preferredStyle:UIAlertControllerStyleActionSheet];
    [sheet addAction:[UIAlertAction actionWithTitle:@"建置並即時掛載 Disk/"
        style:UIAlertActionStyleDefault handler:^(UIAlertAction *a) {
            (void)a;
            dispatch_async(dispatch_get_global_queue(0, 0), ^{
                @autoreleasepool {
                    NSString *statePath = [n6ActiveRoot(_modelDir) stringByAppendingPathComponent:nano6State()];
                    NSString *msg = n6DiskAction(_modelDir, statePath, 0);
                    BOOL ok = ([msg rangeOfString:@"請先"].location == NSNotFound &&
                               [msg rangeOfString:@"無法"].location == NSNotFound &&
                               [msg rangeOfString:@"未更換"].location == NSNotFound);
                    if (ok) {
                        nano_se_reload_nano6_disk(_modelDir);
                    }
                    dispatch_async(dispatch_get_main_queue(), ^{
                        [self showMessage:@"nano 6 磁碟" text:ok ? @"已建置並重新掛載虛擬磁碟。" : msg];
                    });
                }
            });
        }]];
    [sheet addAction:[UIAlertAction actionWithTitle:@"匯出目前磁碟變更"
        style:UIAlertActionStyleDefault handler:^(UIAlertAction *a) {
            (void)a;
            dispatch_async(dispatch_get_global_queue(0, 0), ^{
                @autoreleasepool {
                    NSString *statePath = [n6ActiveRoot(_modelDir) stringByAppendingPathComponent:nano6State()];
                    NSString *msg = n6DiskAction(_modelDir, statePath, 1);
                    dispatch_async(dispatch_get_main_queue(), ^{
                        [self showMessage:@"匯出磁碟" text:msg];
                    });
                }
            });
        }]];
    [sheet addAction:[UIAlertAction actionWithTitle:@"切回原始 NAND"
        style:UIAlertActionStyleDestructive handler:^(UIAlertAction *a) {
            (void)a;
            dispatch_async(dispatch_get_global_queue(0, 0), ^{
                @autoreleasepool {
                    NSString *statePath = [n6ActiveRoot(_modelDir) stringByAppendingPathComponent:nano6State()];
                    n6DiskAction(_modelDir, statePath, 2);
                    nano_se_reload_nano6_disk(_modelDir);
                    dispatch_async(dispatch_get_main_queue(), ^{
                        [self showMessage:@"nano 6 磁碟" text:@"已切回原始 NAND 並重新開機。"];
                    });
                }
            });
        }]];
    [sheet addAction:[UIAlertAction actionWithTitle:@"取消" style:UIAlertActionStyleCancel handler:nil]];
    sheet.popoverPresentationController.barButtonItem = self.navigationItem.rightBarButtonItems.firstObject;
    [self presentViewController:sheet animated:YES completion:nil];
}

#pragma mark - UITableViewDataSource

- (NSInteger)numberOfSectionsInTableView:(UITableView *)tableView
{
    (void)tableView;
    return _isRoot ? 2 : 1;
}

- (NSString *)tableView:(UITableView *)tableView titleForHeaderInSection:(NSInteger)section
{
    (void)tableView;
    if (_isRoot && section == 0) return @"生態與開發者外掛（可擴充）";
    return _isRoot ? (_isNano6 ? @"虛擬磁碟內容（Documents/nano6/Disk）"
                               : @"虛擬磁碟內容（Documents/nano/disk）")
                   : _currentDir.lastPathComponent;
}

- (NSInteger)tableView:(UITableView *)tableView numberOfRowsInSection:(NSInteger)section
{
    (void)tableView;
    if (_isRoot && section == 0) return (NSInteger)_slots.count;
    return MAX(1, (NSInteger)_entries.count);
}

- (UITableViewCell *)tableView:(UITableView *)tableView cellForRowAtIndexPath:(NSIndexPath *)indexPath
{
    UITableViewCell *cell = [tableView dequeueReusableCellWithIdentifier:@"vpod"];
    if (!cell) {
        cell = [[[UITableViewCell alloc] initWithStyle:UITableViewCellStyleSubtitle
                                       reuseIdentifier:@"vpod"] autorelease];
    }
    if (_isRoot && indexPath.section == 0) {
        NSDictionary *slot = [_slots objectAtIndex:(NSUInteger)indexPath.row];
        cell.textLabel.text = [slot objectForKey:@"title"];
        cell.detailTextLabel.text = vpodSlotStatus(slot, _modelDir, _isNano6);
        cell.detailTextLabel.textColor = [UIColor secondaryLabelColor];
        cell.accessoryType = UITableViewCellAccessoryDisclosureIndicator;
        return cell;
    }
    if (!_entries.count) {
        cell.textLabel.text = @"（資料夾為空，點右上角 + 匯入檔案）";
        cell.detailTextLabel.text = nil;
        cell.accessoryType = UITableViewCellAccessoryNone;
        return cell;
    }
    NSString *name = [_entries objectAtIndex:(NSUInteger)indexPath.row];
    NSString *full = [_currentDir stringByAppendingPathComponent:name];
    BOOL dir = vpodIsDir(full);
    cell.textLabel.text = dir ? [name stringByAppendingString:@"/"] : name;
    if (dir) {
        NSUInteger cnt = [[[NSFileManager defaultManager] contentsOfDirectoryAtPath:full error:NULL] count];
        cell.detailTextLabel.text = [NSString stringWithFormat:@"%lu 個項目", (unsigned long)cnt];
        cell.accessoryType = UITableViewCellAccessoryDisclosureIndicator;
    } else {
        NSDictionary *a = [[NSFileManager defaultManager] attributesOfItemAtPath:full error:NULL];
        unsigned long long bytes = [[a objectForKey:NSFileSize] unsignedLongLongValue];
        cell.detailTextLabel.text = (bytes >= 1048576ULL)
            ? [NSString stringWithFormat:@"%.2f MB", (double)bytes / 1048576.0]
            : [NSString stringWithFormat:@"%.1f KB", (double)bytes / 1024.0];
        cell.accessoryType = UITableViewCellAccessoryDetailButton;
    }
    cell.detailTextLabel.textColor = [UIColor secondaryLabelColor];
    return cell;
}

- (void)tableView:(UITableView *)tableView didSelectRowAtIndexPath:(NSIndexPath *)indexPath
{
    [tableView deselectRowAtIndexPath:indexPath animated:YES];
    if (_isRoot && indexPath.section == 0) {
        NSDictionary *slot = [_slots objectAtIndex:(NSUInteger)indexPath.row];
        NSString *path = [slot objectForKey:@"path"];
        [[NSFileManager defaultManager] createDirectoryAtPath:path
                                  withIntermediateDirectories:YES attributes:nil error:NULL];
        NanoVPodBrowserVC *child = [[NanoVPodBrowserVC alloc]
            initWithModelDir:_modelDir rootDir:_rootDir currentDir:path
                     isNano6:_isNano6 isRoot:NO];
        child.title = [slot objectForKey:@"title"];
        [self.navigationController pushViewController:child animated:YES];
        [child release];
        return;
    }
    if (!_entries.count) return;
    NSString *name = [_entries objectAtIndex:(NSUInteger)indexPath.row];
    NSString *full = [_currentDir stringByAppendingPathComponent:name];
    if (vpodIsDir(full)) {
        NanoVPodBrowserVC *child = [[NanoVPodBrowserVC alloc]
            initWithModelDir:_modelDir rootDir:_rootDir currentDir:full
                     isNano6:_isNano6 isRoot:NO];
        [self.navigationController pushViewController:child animated:YES];
        [child release];
        return;
    }
    /* File tap: offer quick dev actions (toggle .nanoapp, share/export, delete). */
    UIAlertController *sheet = [UIAlertController alertControllerWithTitle:name
        message:nil preferredStyle:UIAlertControllerStyleActionSheet];
    if ([name hasSuffix:@".nanoapp"] || [name hasSuffix:@".nanoapp.disabled"]) {
        BOOL disabled = [name hasSuffix:@".disabled"];
        NSString *next = disabled
            ? [name substringToIndex:name.length - 9]
            : [name stringByAppendingString:@".disabled"];
        [sheet addAction:[UIAlertAction actionWithTitle:(disabled ? @"啟用這個 NanoApp" : @"暫時停用這個 NanoApp")
            style:UIAlertActionStyleDefault handler:^(UIAlertAction *a) {
                (void)a;
                [[NSFileManager defaultManager] moveItemAtPath:full
                    toPath:[_currentDir stringByAppendingPathComponent:next] error:NULL];
                [self reloadEntries];
            }]];
    }
    [sheet addAction:[UIAlertAction actionWithTitle:@"分享／匯出到「檔案」"
        style:UIAlertActionStyleDefault handler:^(UIAlertAction *a) {
            (void)a;
            NSURL *u = [NSURL fileURLWithPath:full];
            UIActivityViewController *av = [[UIActivityViewController alloc]
                initWithActivityItems:@[u] applicationActivities:nil];
            av.popoverPresentationController.sourceView = self.view;
            [self presentViewController:av animated:YES completion:nil];
            [av release];
        }]];
    [sheet addAction:[UIAlertAction actionWithTitle:@"刪除"
        style:UIAlertActionStyleDestructive handler:^(UIAlertAction *a) {
            (void)a;
            [[NSFileManager defaultManager] removeItemAtPath:full error:NULL];
            [self reloadEntries];
        }]];
    [sheet addAction:[UIAlertAction actionWithTitle:@"取消" style:UIAlertActionStyleCancel handler:nil]];
    sheet.popoverPresentationController.sourceView = self.view;
    [self presentViewController:sheet animated:YES completion:nil];
}

- (BOOL)tableView:(UITableView *)tableView canEditRowAtIndexPath:(NSIndexPath *)indexPath
{
    (void)tableView;
    if (_isRoot && indexPath.section == 0) return NO;
    return _entries.count > 0;
}

- (void)tableView:(UITableView *)tableView commitEditingStyle:(UITableViewCellEditingStyle)style
forRowAtIndexPath:(NSIndexPath *)indexPath
{
    if (style != UITableViewCellEditingStyleDelete || !_entries.count) return;
    NSString *name = [_entries objectAtIndex:(NSUInteger)indexPath.row];
    [[NSFileManager defaultManager] removeItemAtPath:[_currentDir stringByAppendingPathComponent:name]
                                               error:NULL];
    [self reloadEntries];
}

@end

void nano_vpod_present(UIViewController *host, NSString *modelDir,
                       BOOL isNano6, UIView *anchor)
{
    (void)anchor;
    NSString *root = vpodStageRoot(modelDir, isNano6);
    [[NSFileManager defaultManager] createDirectoryAtPath:root
                              withIntermediateDirectories:YES attributes:nil error:NULL];
    NanoVPodBrowserVC *vc = [[NanoVPodBrowserVC alloc]
        initWithModelDir:modelDir rootDir:root currentDir:root
                 isNano6:isNano6 isRoot:YES];
    UINavigationController *nav = [[UINavigationController alloc] initWithRootViewController:vc];
    [vc release];
    [host presentViewController:nav animated:YES completion:nil];
    [nav release];
}

#else /* armv7 iOS 5.1 fallback */

void nano_vpod_present(UIViewController *host, NSString *modelDir,
                       BOOL isNano6, UIView *anchor)
{
    if (!isNano6) {
        nano_disk_present(host, modelDir, anchor);
        return;
    }
    NSString *summary = nano_vpod_ecosystem_summary(modelDir, YES);
    UIAlertView *av = [[UIAlertView alloc] initWithTitle:@"nano 6 生態與磁碟"
                                                 message:summary
                                                delegate:nil
                                       cancelButtonTitle:@"好"
                                       otherButtonTitles:nil];
    [av show];
    [av release];
}

#endif
