// SPDX-License-Identifier: MIT
/* usb_reset.m -- reset a USB device by VID/PID on modern macOS.
 *
 * The iPod nano 6 DFU state gets hijacked by the s5late exploit, so a
 * second Prepare() in the same DFU window always fails. Resetting the device
 * makes it re-enumerate, which restarts its DFU handler and gives a fresh
 * session -- no button pressing needed.
 *
 * build: clang -framework IOKit -framework CoreFoundation -framework IOUSBHost -o usb_reset usb_reset.m
 * usage: ./usb_reset 0x05ac 0x1232
 */
#import <Foundation/Foundation.h>
#import <IOKit/IOKitLib.h>
#import <IOUSBHost/IOUSBHostDevice.h>

static BOOL matchingService(io_service_t service, int32_t vid, int32_t pid) {
    int32_t vendor = 0, product = 0;
    CFTypeRef ref;

    ref = IORegistryEntryCreateCFProperty(service, CFSTR("idVendor"),
                                           kCFAllocatorDefault, 0);
    if (ref) {
        CFNumberGetValue((CFNumberRef)ref, kCFNumberIntType, &vendor);
        CFRelease(ref);
    }
    ref = IORegistryEntryCreateCFProperty(service, CFSTR("idProduct"),
                                           kCFAllocatorDefault, 0);
    if (ref) {
        CFNumberGetValue((CFNumberRef)ref, kCFNumberIntType, &product);
        CFRelease(ref);
    }
    return (vendor == vid && product == pid) ? YES : NO;
}

int main(int argc, const char *argv[]) {
    @autoreleasepool {
        if (argc < 3) {
            fprintf(stderr, "usage: %s VID PID  (e.g. %s 0x05ac 0x1232)\n",
                    argv[0], argv[0]);
            return 2;
        }
        int32_t vid = (int32_t)strtol(argv[1], NULL, 0);
        int32_t pid = (int32_t)strtol(argv[2], NULL, 0);

        CFMutableDictionaryRef matching = IOServiceMatching("IOUSBHostDevice");
        if (!matching) {
            fprintf(stderr, "cannot build matching dictionary\n");
            return 1;
        }
        io_iterator_t iter = IO_OBJECT_NULL;
        if (IOServiceGetMatchingServices(kIOMainPortDefault, matching, &iter)
                != KERN_SUCCESS) {
            fprintf(stderr, "cannot enumerate USB devices\n");
            return 1;
        }

        io_service_t service = IOIteratorNext(iter);
        BOOL found = NO;
        while (service) {
            if (matchingService(service, vid, pid)) {
                found = YES;
                break;
            }
            IOObjectRelease(service);
            service = IOIteratorNext(iter);
        }
        IOObjectRelease(iter);

        if (!found) {
            fprintf(stderr, "no USB device %04x:%04x\n", vid, pid);
            return 1;
        }

        NSError *err = nil;
        IOUSBHostDevice *dev = [[IOUSBHostDevice alloc]
            initWithIOService:service
                      options:0
                        queue:nil
                        error:&err
              interestHandler:nil];
        IOObjectRelease(service);
        if (!dev) {
            fprintf(stderr, "cannot get IOUSBHostDevice: %s\n",
                    err ? [[err localizedDescription] UTF8String] : "unknown");
            return 1;
        }

        printf("resetting %04x:%04x\n", vid, pid);
        BOOL ok = [dev resetWithError:&err];
        if (ok) {
            printf("reset ok\n");
            return 0;
        }
        fprintf(stderr, "reset failed: %s\n",
                err ? [[err localizedDescription] UTF8String] : "unknown");
        return 1;
    }
}
