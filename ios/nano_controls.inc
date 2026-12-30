// SPDX-License-Identifier: MIT
/* Shared by the in-process SE/Lab builds and the iOS 5 RFB client. */
- (void)showToast:(NSString *)text
{
    if (!text.length) return;
#if defined(__aarch64__)
    if (!_toast) {
        _toast = [[UILabel alloc] initWithFrame:CGRectZero];
        _toast.font = [UIFont systemFontOfSize:13 weight:UIFontWeightMedium];
        _toast.textColor = [UIColor whiteColor];
        _toast.backgroundColor = [UIColor colorWithWhite:0.14 alpha:0.94];
        _toast.textAlignment = NSTextAlignmentCenter;
        _toast.numberOfLines = 2;
        _toast.layer.cornerRadius = 16;
        _toast.layer.masksToBounds = YES;
        _toast.layer.borderColor = [UIColor colorWithWhite:1 alpha:0.16].CGColor;
        _toast.layer.borderWidth = 0.5;
        _toast.userInteractionEnabled = NO;
        _toast.alpha = 0;
        [self.view addSubview:_toast];
    }
    _toast.text = text;
    CGRect b = UIEdgeInsetsInsetRect(self.view.bounds, self.view.safeAreaInsets);
    CGSize maxSz = CGSizeMake(MAX(120, b.size.width - 48), 64);
    CGSize sz = [_toast sizeThatFits:maxSz];
    CGFloat w = MIN(maxSz.width, sz.width + 32);
    CGFloat h = MAX(32, sz.height + 16);
    _toast.frame = CGRectMake(CGRectGetMidX(b) - w / 2, CGRectGetMaxY(b) - h - 22, w, h);
    [self.view bringSubviewToFront:_toast];
    NSUInteger gen = ++_toastGen;
    [UIView animateWithDuration:0.18 animations:^{ _toast.alpha = 1; }];
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(2.2 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        if (_toastGen == gen) {
            [UIView animateWithDuration:0.2 animations:^{ _toast.alpha = 0; }];
        }
    });
#else
    [self showAlert:@"" text:text];
#endif
}

- (void)controlSheet:(NSInteger)tag title:(NSString *)title options:(NSArray *)labels
{
#if defined(__aarch64__)
    UIAlertController *sheet = [UIAlertController alertControllerWithTitle:title message:nil
        preferredStyle:UIAlertControllerStyleActionSheet];
    [labels enumerateObjectsUsingBlock:^(NSString *name, NSUInteger i, BOOL *stop) {
        (void)stop;
        BOOL destructive = (tag == 111 || tag == 112);
        [sheet addAction:[UIAlertAction actionWithTitle:name
            style:(destructive ? UIAlertActionStyleDestructive : UIAlertActionStyleDefault)
            handler:^(UIAlertAction *action) { (void)action; [self chooseControl:tag index:i]; }]];
    }];
    [sheet addAction:[UIAlertAction actionWithTitle:@"取消" style:UIAlertActionStyleCancel handler:nil]];
    sheet.popoverPresentationController.sourceView = _controls;
    sheet.popoverPresentationController.sourceRect = _controls.bounds;
    [self presentViewController:sheet animated:YES completion:nil];
#else
    UIActionSheet *sheet = [[UIActionSheet alloc] initWithTitle:title delegate:self
        cancelButtonTitle:nil destructiveButtonTitle:nil otherButtonTitles:nil];
    sheet.tag = tag;
    for (NSString *label in labels) [sheet addButtonWithTitle:label];
    sheet.cancelButtonIndex = [sheet addButtonWithTitle:@"取消"];
    [sheet showInView:self.view];
    [sheet release];
#endif
}

- (void)showControls
{
    if (_busy || _contact) return;
#if defined(__aarch64__)
    BOOL six = usingSix();
    BOOL boost = [[NSUserDefaults standardUserDefaults] boolForKey:@"NanoBoost"];
    NSString *switchLabel = six ? @"切換至 iPod nano 7" : @"切換至 iPod nano 6";
    NSString *boostLabel = boost ? @"效能加速：已開啟（點一下關閉）" : @"效能加速：已關閉（點一下開啟）";
    NSMutableArray *opts = [NSMutableArray array];
    [opts addObject:switchLabel];
    if (six) [opts addObject:@"開機模式（正常／磁碟／診斷）"];
    [opts addObject:boostLabel];
    [opts addObject:@"向右旋轉 90°"];
    [opts addObject:@"截圖"];
    [opts addObject:@"快照與重新開機"];
    [opts addObject:@"檔案"];
    [self controlSheet:100 title:(six ? @"iPod nano 6" : @"iPod nano 7") options:opts];
#else
    BOOL six = usingSix();
    [self controlSheet:100 title:(six ? @"iPod nano 6" : @"iPod nano 7")
        options:[NSArray arrayWithObjects:
            six ? @"切換至 iPod nano 7" : @"切換至 iPod nano 6",
            @"切換效能加速",
            @"向右旋轉 90°",
            @"截圖",
            @"快照與重新開機",
            six ? @"磁碟與音樂" : nil,
            @"檔案",
            nil]];
#endif
}

- (void)runControl:(int)command value:(int)value
{
    if (!_running || _busy) return;
#if defined(__aarch64__)
    _busy = YES;
    dispatch_async(dispatch_get_global_queue(0,0), ^{
        BOOL ok = nano_se_control(command, value) != 0;
        dispatch_async(dispatch_get_main_queue(), ^{
            _busy = NO;
            if (!ok) {
                [self showAlert:@"操作未完成"
                           text:(command == 2 ? @"找不到這個模式的快照，請先儲存快照。"
                                              : @"請等開機完成後再試。")];
            } else if (command == 1) {
                [self showToast:@"快照已儲存"];
            } else if (command == 2) {
                [self showToast:@"已還原快照"];
            } else if (command == 3) {
                [self showToast:@"正在重新開機"];
            } else if (command == 4) {
                [self showToast:(value ? @"已開啟效能加速" : @"已關閉效能加速")];
            }
        });
    });
#else
    if (!_rfbReady) return;
    const uint32_t keys[] = {0xffc2,0xffca,0xffcb,0xffbe,0xffc8};
    [self sendKey:keys[command] down:YES];
    [self sendKey:keys[command] down:NO];
#endif
}

- (void)runNano6DiskAction:(int)action
{
    if (_busy) return;
    _busy = YES;
    dispatch_async(dispatch_get_global_queue(0,0), ^{
        @autoreleasepool {
            NSString *dir = docPath(@"nano6");
            NSString *msg = n6DiskAction(dir, _diskState, action);
            BOOL failed = [msg rangeOfString:@"請先"].location != NSNotFound ||
                          [msg rangeOfString:@"無法"].location != NSNotFound ||
                          [msg rangeOfString:@"未更換"].location != NSNotFound ||
                          [msg rangeOfString:@"未完整"].location != NSNotFound;
#if defined(__aarch64__)
            BOOL reloaded = NO;
            if (!failed && (action == 0 || action == 2) && _running) {
                reloaded = nano_se_reload_nano6_disk(dir) != 0;
            }
#endif
            dispatch_async(dispatch_get_main_queue(), ^{
                _busy = NO;
                if (action == 0 || action == 2) {
                    [_diskState release];
                    _diskState = [[n6ActiveRoot(docPath(@"nano6")) stringByAppendingPathComponent:nano6State()] copy];
                }
#if defined(__aarch64__)
                if (failed) {
                    [self showAlert:@"磁碟" text:msg];
                } else if (reloaded) {
                    [self showToast:(action == 0 ? @"已載入 Disk 磁碟，正在重新開機" : @"已切回原始磁碟，正在重新開機")];
                } else if (action == 1) {
                    [self showToast:msg];
                } else {
                    [self showToast:(action == 0 ? @"Disk 磁碟已就緒" : @"已切回原始磁碟")];
                }
#else
                [self showAlert:@"nano 6 磁碟" text:msg];
#endif
            });
        }
    });
}

- (void)chooseControl:(NSInteger)tag index:(NSInteger)i
{
    NSUserDefaults *prefs = [NSUserDefaults standardUserDefaults];
    BOOL six = usingSix();
#if defined(__aarch64__)
    if (tag == 100) {
        NSInteger slot = i;
        if (slot == 0) {
            [self switchToModel:(six ? NANO_MODEL_NANO7 : NANO_MODEL_NANO6)];
            return;
        }
        if (six) {
            if (slot == 1) {
                NSString *cur = nano6Mode();
                [self controlSheet:101 title:@"iPod nano 6 開機模式（即時切換）" options:@[
                    [cur isEqualToString:@"osos"] ? @"✓ 正常開機" : @"正常開機",
                    [cur isEqualToString:@"disk"] ? @"✓ 磁碟模式" : @"磁碟模式",
                    [cur isEqualToString:@"diag"] ? @"✓ 診斷模式" : @"診斷模式",
                ]];
                return;
            }
            slot -= 1;
        }
        if (slot == 1) {
            BOOL next = ![prefs boolForKey:@"NanoBoost"];
            [prefs setBool:next forKey:@"NanoBoost"];
            [prefs synchronize];
            if (_running) [self runControl:4 value:(next ? 2 : 0)];
            else [self showToast:(next ? @"已開啟效能加速" : @"已關閉效能加速")];
        } else if (slot == 2) {
            _turns = (_turns + 1) % 4;
            [self layout];
        } else if (slot == 3) {
            NSString *name = [NSString stringWithFormat:@"Screenshots/nano%d-%.0f.png", six ? 6 : 7,
                [[NSDate date] timeIntervalSince1970] * 1000];
            NSString *path = docPath(name);
            BOOL ok = nano_se_guest_png(path.fileSystemRepresentation, NULL, NULL, NULL);
            if (ok) [self showToast:@"截圖已儲存至 Screenshots"];
            else [self showAlert:@"截圖失敗" text:@"請等畫面出現後再試。"];
        } else if (slot == 4) {
            [self controlSheet:102 title:@"快照與系統" options:@[@"儲存快照", @"還原快照", @"重新開機"]];
        } else if (slot == 5) {
            nano_vpod_present(self, docPath(six ? @"nano6" : @"nano"), six, _controls);
        }
    } else if (tag == 101) {
        NSString *mode = (i == 1) ? @"disk" : (i == 2 ? @"diag" : @"osos");
        NSString *label = (i == 1) ? @"磁碟模式" : (i == 2 ? @"診斷模式" : @"正常開機");
        if (!_running) {
            [prefs setObject:mode forKey:@"Nano6Mode"];
            [prefs synchronize];
            [self showToast:[NSString stringWithFormat:@"已切換至%@", label]];
            return;
        }
        _busy = YES;
        dispatch_async(dispatch_get_global_queue(0,0), ^{
            BOOL ok = nano_se_reload_nano6_mode(docPath(@"nano6"), mode) != 0;
            dispatch_async(dispatch_get_main_queue(), ^{
                _busy = NO;
                if (ok) {
                    [_diskState release];
                    _diskState = [[n6ActiveRoot(docPath(@"nano6")) stringByAppendingPathComponent:nano6State()] copy];
                    [self showToast:[NSString stringWithFormat:@"已切換至%@", label]];
                } else {
                    [self showAlert:@"切換模式失敗" text:@"請確認 Documents/nano6 已放入該模式的開機檔案。"];
                }
            });
        });
    } else if (tag == 102) {
        if (!i) [self runControl:1 value:0];
        else [self controlSheet:110 + i title:@"目前未儲存的畫面進度會清除"
                        options:@[i == 1 ? @"還原快照" : @"重新開機"]];
    } else if (tag == 111 || tag == 112) {
        [self runControl:(int)tag - 109 value:0];
    }
#else
    if (tag == 100) {
        if (i == 0) {
            [prefs setInteger:(six ? 0 : 1) forKey:@"NanoModel"];
            [prefs synchronize];
            [self showAlert:@"下次開機機型" text:@"重開 App 後會切換機型。"];
        } else if (i == 1) {
            [self runControl:4 value:0];
        } else if (i == 2) {
            _turns = (_turns + 1) % 4;
            [self layout];
        } else if (i == 3) {
            NSString *name = [NSString stringWithFormat:@"Screenshots/nano%d-%.0f.png", six ? 6 : 7,
                [[NSDate date] timeIntervalSince1970] * 1000];
            NSString *path = docPath(name);
            [[NSFileManager defaultManager] createDirectoryAtPath:docPath(@"Screenshots")
                withIntermediateDirectories:YES attributes:nil error:NULL];
            BOOL ok = NO;
            if (_directOn && g_fbShown) {
                uint32_t index = g_fbShown[0];
                if (index < NFB && g_pixels[index]) {
                    CGColorSpaceRef cs = CGColorSpaceCreateDeviceRGB();
                    CGContextRef ctx = CGBitmapContextCreate(g_pixels[index], 240, six ? 240 : 432, 8, 960, cs,
                        (CGBitmapInfo)(kCGBitmapByteOrder32Little | kCGImageAlphaNoneSkipFirst));
                    CGColorSpaceRelease(cs);
                    if (ctx) {
                        CGImageRef img = CGBitmapContextCreateImage(ctx);
                        if (img) {
                            ok = [UIImagePNGRepresentation([UIImage imageWithCGImage:img]) writeToFile:path atomically:YES];
                            CGImageRelease(img);
                        }
                        CGContextRelease(ctx);
                    }
                }
            } else if (_screen.image) {
                ok = [UIImagePNGRepresentation(_screen.image) writeToFile:path atomically:YES];
            }
            [self showAlert:(ok ? @"截圖已儲存" : @"截圖失敗") text:(ok ? name : @"請等畫面出現後再試。")];
        } else if (i == 4) {
            [self controlSheet:102 title:@"快照與系統" options:[NSArray arrayWithObjects:@"儲存快照", @"還原快照", @"重新開機", nil]];
        } else if (i == 5 && six) {
            [self controlSheet:105 title:@"nano 6 磁碟與音樂" options:[NSArray arrayWithObjects:
                @"載入 Disk 資料夾", @"匯出磁碟檔案", @"切回原始磁碟", @"自選本機音樂", @"重建 iTunes 資料庫", @"生態與外掛狀態", nil]];
        } else if ((six && i == 6) || (!six && i == 5)) {
            nano_vpod_present(self, docPath(six ? @"nano6" : @"nano"), six, _controls);
        }
    } else if (tag == 105) {
        if (i == 5) {
            nano_vpod_present(self, docPath(@"nano6"), YES, _controls);
            return;
        }
        if (i == 4) {
            NSInteger pages = MIN(256, MAX(1, [[NSUserDefaults standardUserDefaults] integerForKey:@"N6Pages"]));
            NSMutableArray *options = [NSMutableArray array];
            for (NSInteger j = 1; j <= pages; ++j)
                [options addObject:[NSString stringWithFormat:@"重建第 %ld 批", (long)j]];
            [self controlSheet:106 title:@"每批建立獨立磁碟。首次重建後可選其他批次。" options:options];
            return;
        }
        if (i == 3) { [self pickLocalTracks]; return; }
        [self runNano6DiskAction:(int)i];
    } else if (tag == 106) {
        [self rebuildLibraryPage:(int)i + 1];
    } else if (tag == 102) {
        if (!i) [self runControl:1 value:0];
        else [self controlSheet:110 + i title:@"目前未儲存的進度會消失"
                        options:[NSArray arrayWithObject:(i == 1 ? @"還原快照" : @"重新開機")]];
    } else if (tag == 111 || tag == 112) {
        [self runControl:(int)tag - 109 value:0];
    }
#endif
}
