// SPDX-License-Identifier: MIT
/*
 * modern_disk.h -- iPod 磁碟模式：把 nano 的資料卷展開成 nanoDir/disk 資料夾，
 * 用「檔案」App 放入檔案（例如 iOSOniPodNano 的 iOS/xnu_ios.bin 與 iOS 4.img），
 * 再由同一個資料夾重建新的 NAND（nand.next.n7pg）。下次開啟 App 時換上。
 *
 * iOS 15+（arm64 SE / iOS 27）用 UIAlertController；touch 4（armv7 iOS 5.1）
 * 用 UIActionSheet / UIAlertView。兩邊共用 nanolib_nand.c。
 */
#ifndef NANO_MODERN_DISK_H
#define NANO_MODERN_DISK_H

#import <UIKit/UIKit.h>

#ifdef __cplusplus
extern "C" {
#endif

/* Call at launch, before QEMU reads the NAND: if nanoDir/nand.next.n7pg is
 * waiting, swap it in as the active NAND and keep the old one and the device
 * state aside as *.previous. Returns 1 when a new NAND was put in place. */
int nano_disk_activate_pending(NSString *nanoDir);

/* Show the 磁碟選單 for nanoDir (展開磁碟資料夾 / 套用並重建 NAND). */
void nano_disk_present(UIViewController *host, NSString *nanoDir, UIView *anchor);

#ifdef __cplusplus
}
#endif

#endif
