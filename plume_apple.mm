//
// plume
//
// Copyright (c) 2024 renderbag and contributors. All rights reserved.
// Licensed under the MIT license. See LICENSE file for details.
//

#include "plume_apple.h"

#include <atomic>
#include <cstdio>
#include <mutex>

#import <AppKit/AppKit.h>
#import <Foundation/Foundation.h>
#import <IOKit/IOKitLib.h>
#import <QuartzCore/CAMetalLayer.h>
#import <QuartzCore/CAEDRMetadata.h>

static uint32_t plumeGetEntryProperty(io_registry_entry_t entry, CFStringRef propertyName) {
    uint32_t value = 0;
    CFTypeRef cfProp = IORegistryEntrySearchCFProperty(entry, kIOServicePlane, propertyName, kCFAllocatorDefault, kIORegistryIterateRecursively | kIORegistryIterateParents);

    if (cfProp) {
        if (CFGetTypeID(cfProp) == CFDataGetTypeID()) {
            const uint32_t* pValue = reinterpret_cast<const uint32_t*>(CFDataGetBytePtr((CFDataRef)cfProp));
            if (pValue) {
                value = *pValue;
            }
        }
        CFRelease(cfProp);
    }

    return value;
}

namespace plume {
    RenderDeviceVendor getRenderDeviceVendor(uint64_t registryID) {
        io_service_t entry = IOServiceGetMatchingService(MACH_PORT_NULL, IORegistryEntryIDMatching(registryID));

        if (entry) {
            io_registry_entry_t parent;
            if (IORegistryEntryGetParentEntry(entry, kIOServicePlane, &parent) == kIOReturnSuccess) {
                uint32_t vendorId = plumeGetEntryProperty(parent, CFSTR("vendor-id"));
                IOObjectRelease(parent); // Release the parent
                IOObjectRelease(entry); // Release the entry
                return RenderDeviceVendor(vendorId);
            }
            IOObjectRelease(entry); // Release the entry if we couldn't get parent
        }
        
        return RenderDeviceVendor::UNKNOWN;
    }

    bool configureMetalLayerColorSpace(void *caMetalLayer, RenderSwapChainColorSpace colorSpace) {
        if (caMetalLayer == nullptr) {
            return false;
        }
        @autoreleasepool {
            CAMetalLayer *layer = (__bridge CAMetalLayer *)caMetalLayer;
            if (colorSpace == RenderSwapChainColorSpace::HDR10_ST2084) {
                CGColorSpaceRef cs = CGColorSpaceCreateWithName(kCGColorSpaceITUR_2100_PQ);
                if (cs == nullptr) {
                    fprintf(stderr, "Metal HDR10: kCGColorSpaceITUR_2100_PQ is unavailable.\n");
                    return false;
                }
                layer.wantsExtendedDynamicRangeContent = YES;
                layer.colorspace = cs;
                CGColorSpaceRelease(cs);
                if (@available(macOS 10.15, *)) {
                    layer.EDRMetadata = [CAEDRMetadata HDR10MetadataWithMinLuminance:0.0f
                                                                        maxLuminance:1000.0f
                                                                  opticalOutputScale:10000.0f];
                }
                return true;
            }
            layer.wantsExtendedDynamicRangeContent = NO;
            if (@available(macOS 10.15, *)) {
                layer.EDRMetadata = nil;
            }
            // No colour space is what a layer starts with: SDR stays as it was before HDR was ever on.
            layer.colorspace = nil;
            return true;
        }
    }

    bool setMetalLayerHdrMetadata(void *caMetalLayer, const RenderHdrMetadata &metadata) {
        if (caMetalLayer == nullptr) {
            return false;
        }
        @autoreleasepool {
            if (@available(macOS 10.15, *)) {
                CAMetalLayer *layer = (__bridge CAMetalLayer *)caMetalLayer;
                const float minLum = metadata.minMasteringLuminance >= 0.0f ? metadata.minMasteringLuminance : 0.0f;
                const float maxLum = metadata.maxMasteringLuminance > 0.0f ? metadata.maxMasteringLuminance : 1000.0f;
                layer.EDRMetadata = [CAEDRMetadata HDR10MetadataWithMinLuminance:minLum
                                                                    maxLuminance:maxLum
                                                              opticalOutputScale:10000.0f];
                return true;
            }
            return false;
        }
    }

    static std::mutex g_hdrInfoMutex;
    static AppleDisplayHdrInfo g_hdrInfo;
    static std::atomic<bool> g_hdrQueryQueued{false};

    // Main thread only: NSScreen is AppKit's.
    static void readAppleDisplayHdrInfo(NSWindow *window) {
        @autoreleasepool {
            NSScreen *screen = window != nil ? [window screen] : nil;
            if (screen == nil) {
                screen = [NSScreen mainScreen];
            }
            if (screen == nil) {
                return;
            }
            AppleDisplayHdrInfo out;
            out.known = true;
            NSNumber *number = [screen deviceDescription][@"NSScreenNumber"];
            if (number != nil) {
                out.displayId = (uintptr_t)[number unsignedLongLongValue];
            }
            CGFloat potential = 1.0;
            CGFloat reference = 0.0;
            if (@available(macOS 10.15, *)) {
                potential = [screen maximumPotentialExtendedDynamicRangeColorComponentValue];
                reference = [screen maximumReferenceExtendedDynamicRangeColorComponentValue];
            }
            out.headroom = float(potential);
            out.hdrEnabled = potential > 1.01;
            if (out.hdrEnabled) {
                // macOS gives headroom over SDR white, not nits. The peak here is an estimate that takes
                // SDR white as 100 nits; the full frame level and SDR white are not reported.
                out.peakNits = float((reference > 1.0 ? reference : potential) * 100.0);
            }
            std::lock_guard<std::mutex> lock(g_hdrInfoMutex);
            g_hdrInfo = out;
        }
    }

    float queryApplePrimaryScreenHeadroom() {
        if (![NSThread isMainThread]) {
            return 0.0f;
        }
        @autoreleasepool {
            NSScreen *screen = [[NSScreen screens] firstObject];
            if (screen == nil) {
                return 0.0f;
            }
            if (@available(macOS 10.15, *)) {
                return float([screen maximumPotentialExtendedDynamicRangeColorComponentValue]);
            }
            return 1.0f;
        }
    }

    // Any thread, and never waits for the main one: a caller on another thread gets the last answer
    // (unknown at first) and asks the main thread to look again. Waiting could deadlock against a main
    // thread that is joining the caller.
    AppleDisplayHdrInfo queryAppleDisplayHdrInfo(void *nsWindow) {
        NSWindow *window = (__bridge NSWindow *)nsWindow;
        if ([NSThread isMainThread]) {
            readAppleDisplayHdrInfo(window);
        } else if (!g_hdrQueryQueued.exchange(true)) {
            // The block holds the window until it has run.
            dispatch_async(dispatch_get_main_queue(), ^{
                readAppleDisplayHdrInfo(window);
                g_hdrQueryQueued.store(false);
            });
        }
        std::lock_guard<std::mutex> lock(g_hdrInfoMutex);
        return g_hdrInfo;
    }

    static std::atomic<uint64_t> g_cachedRefreshDisplayId{0};
    static std::atomic<uint32_t> g_cachedRefreshHz{0};
    static std::atomic<bool> g_refreshQueryQueued{false};

    AppleDisplayRefreshInfo queryAppleDisplayRefreshRate(void *nsWindow) {
        // Non-blocking on the render thread: trigger an async AppKit query to keep ProMotion
        // maximumFramesPerSecond fresh, and fall back to CoreGraphics if the cache is not populated yet.
        if ([NSThread isMainThread]) {
            @autoreleasepool {
                NSScreen *screen = nsWindow ? [(__bridge NSWindow *)nsWindow screen] : nil;
                if (screen == nil) screen = [NSScreen mainScreen];
                if (screen != nil) {
                    NSNumber *num = [screen deviceDescription][@"NSScreenNumber"];
                    if (num != nil) {
                        g_cachedRefreshDisplayId.store((uint64_t)[num unsignedLongLongValue], std::memory_order_relaxed);
                    }
                    if (@available(macOS 12.0, *)) {
                        const NSInteger fps = [screen maximumFramesPerSecond];
                        if (fps > 0) {
                            g_cachedRefreshHz.store(uint32_t(fps), std::memory_order_relaxed);
                        }
                    }
                }
            }
        } else if (!g_refreshQueryQueued.exchange(true, std::memory_order_acq_rel)) {
            if (nsWindow != nullptr) CFRetain(nsWindow);
            dispatch_async(dispatch_get_main_queue(), ^{
                g_refreshQueryQueued.store(false, std::memory_order_release);
                @autoreleasepool {
                    NSScreen *screen = nsWindow ? [(__bridge NSWindow *)nsWindow screen] : nil;
                    if (screen == nil) screen = [NSScreen mainScreen];
                    if (screen != nil) {
                        NSNumber *num = [screen deviceDescription][@"NSScreenNumber"];
                        if (num != nil) {
                            g_cachedRefreshDisplayId.store((uint64_t)[num unsignedLongLongValue], std::memory_order_relaxed);
                        }
                        if (@available(macOS 12.0, *)) {
                            const NSInteger fps = [screen maximumFramesPerSecond];
                            if (fps > 0) {
                                g_cachedRefreshHz.store(uint32_t(fps), std::memory_order_relaxed);
                            }
                        }
                    }
                }
                if (nsWindow != nullptr) CFRelease(nsWindow);
            });
        }

        AppleDisplayRefreshInfo out;
        out.displayId = uintptr_t(g_cachedRefreshDisplayId.load(std::memory_order_relaxed));
        out.hz = g_cachedRefreshHz.load(std::memory_order_relaxed);
        if (out.hz == 0) {
            CGDirectDisplayID did = CGMainDisplayID();
            out.displayId = uintptr_t(did);
            CGDisplayModeRef mode = CGDisplayCopyDisplayMode(did);
            if (mode != nullptr) {
                double rate = CGDisplayModeGetRefreshRate(mode);
                CGDisplayModeRelease(mode);
                if (rate > 1.0) {
                    out.hz = uint32_t(rate + 0.5);
                }
            }
        }
        return out;
    }

    CGFloat getScaleFactor(NSWindow *nsWindow) {
#ifdef PLUME_APPLE_RETINA_ENABLED
        return [nsWindow backingScaleFactor];
#else
        return 1.0f;
#endif
    }

    // MARK: - CocoaWindow

    struct CocoaWindowState {
        // Held while the NSWindow is used, so a CocoaWindow destroyed on another thread waits for a block that
        // is running and no block starts after it. Not recursive: every function takes it once, and nothing it
        // calls takes it again.
        std::mutex mutex;
        // The NSWindow, retained for as long as the state lives. The window's owner closes it, and may free it,
        // without waiting for this wrapper or for the blocks still queued on the main queue, so a pointer
        // without a reference could point at a freed object.
        void* windowHandle = nullptr;
        bool alive = true;
        CocoaWindowAttributes cachedAttributes = {0, 0, 0, 0};
        std::atomic<int> cachedRefreshRate{0};
        // One queued update of each kind at most: the render thread asks every frame.
        std::atomic<bool> attributesUpdateQueued{false};
        std::atomic<bool> refreshRateUpdateQueued{false};

        explicit CocoaWindowState(void* window)
            : windowHandle(window != nullptr ? const_cast<void*>(CFRetain(window)) : nullptr) {}

        CocoaWindowState(const CocoaWindowState&) = delete;
        CocoaWindowState& operator=(const CocoaWindowState&) = delete;

        ~CocoaWindowState() {
            if (windowHandle == nullptr) {
                return;
            }

            // The last owner is the wrapper or a block, on any thread. AppKit objects are deallocated on the main
            // thread, so another thread hands the release to the main queue. A release still pending when the
            // process exits is dropped with it.
            void* window = windowHandle;
            if ([NSThread isMainThread]) {
                CFRelease(window);
            } else {
                dispatch_async(dispatch_get_main_queue(), ^{
                    CFRelease(window);
                });
            }
        }
    };

    // Main thread only, with state.mutex held and state.alive true.
    static void readWindowAttributes(CocoaWindowState &state) {
        NSWindow *nsWindow = (__bridge NSWindow *)state.windowHandle;
        NSRect contentFrame = [[nsWindow contentView] frame];
        CGFloat scaleFactor = getScaleFactor(nsWindow);

        state.cachedAttributes.x = (int)round(contentFrame.origin.x);
        state.cachedAttributes.y = (int)round(contentFrame.origin.y);
        state.cachedAttributes.width = (int)round(contentFrame.size.width * scaleFactor);
        state.cachedAttributes.height = (int)round(contentFrame.size.height * scaleFactor);
    }

    // Main thread only, with state.mutex held and state.alive true.
    static void readRefreshRate(CocoaWindowState &state) {
        NSWindow *nsWindow = (__bridge NSWindow *)state.windowHandle;
        NSScreen *screen = [nsWindow screen];
        if (@available(macOS 12.0, *)) {
            state.cachedRefreshRate.store((int)[screen maximumFramesPerSecond]);
        }
    }

    CocoaWindow::CocoaWindow(void* window)
        : state(std::make_shared<CocoaWindowState>(window)) {
        if ([NSThread isMainThread]) {
            std::lock_guard<std::mutex> lock(state->mutex);
            readWindowAttributes(*state);
            readRefreshRate(*state);
        } else {
            updateWindowAttributesInternal(true);
            updateRefreshRateInternal(true);
        }
    }

    CocoaWindow::~CocoaWindow() {
        // Blocks still queued find alive false and leave the window alone: it is closed once this is gone. The
        // state keeps the window, so a block that is already running has a valid object either way.
        std::lock_guard<std::mutex> lock(state->mutex);
        state->alive = false;
    }

    void CocoaWindow::updateWindowAttributesInternal(bool forceSync) {
        auto state = this->state;
        auto updateBlock = ^{
            state->attributesUpdateQueued.store(false);

            std::lock_guard<std::mutex> lock(state->mutex);
            if (!state->alive) {
                return;
            }

            readWindowAttributes(*state);
        };

        if (forceSync) {
            dispatch_sync(dispatch_get_main_queue(), updateBlock);
        } else if (!state->attributesUpdateQueued.exchange(true)) {
            dispatch_async(dispatch_get_main_queue(), updateBlock);
        }
    }

    void CocoaWindow::updateRefreshRateInternal(bool forceSync) {
        auto state = this->state;
        auto updateBlock = ^{
            state->refreshRateUpdateQueued.store(false);

            std::lock_guard<std::mutex> lock(state->mutex);
            if (!state->alive) {
                return;
            }

            readRefreshRate(*state);
        };

        if (forceSync) {
            dispatch_sync(dispatch_get_main_queue(), updateBlock);
        } else if (!state->refreshRateUpdateQueued.exchange(true)) {
            dispatch_async(dispatch_get_main_queue(), updateBlock);
        }
    }

    void CocoaWindow::getWindowAttributes(CocoaWindowAttributes* attributes) const {
        if ([NSThread isMainThread]) {
            std::lock_guard<std::mutex> lock(state->mutex);
            readWindowAttributes(*state);
            *attributes = state->cachedAttributes;
        } else {
            {
                std::lock_guard<std::mutex> lock(state->mutex);
                *attributes = state->cachedAttributes;
            }

            const_cast<CocoaWindow*>(this)->updateWindowAttributesInternal(false);
        }
    }

    int CocoaWindow::getRefreshRate() const {
        if ([NSThread isMainThread]) {
            std::lock_guard<std::mutex> lock(state->mutex);
            readRefreshRate(*state);
            return state->cachedRefreshRate.load();
        } else {
            int rate = state->cachedRefreshRate.load();

            const_cast<CocoaWindow*>(this)->updateRefreshRateInternal(false);

            return rate;
        }
    }

    void CocoaWindow::toggleFullscreen() {
        if ([NSThread isMainThread]) {
            NSWindow *nsWindow = (__bridge NSWindow *)state->windowHandle;
            [nsWindow toggleFullScreen:NULL];
        } else {
            auto state = this->state;
            dispatch_async(dispatch_get_main_queue(), ^{
                std::lock_guard<std::mutex> lock(state->mutex);
                if (!state->alive) {
                    return;
                }

                NSWindow *nsWindow = (__bridge NSWindow *)state->windowHandle;
                [nsWindow toggleFullScreen:NULL];
            });
        }
    }
}
