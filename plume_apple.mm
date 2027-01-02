//
// plume
//
// Copyright (c) 2024 renderbag and contributors. All rights reserved.
// Licensed under the MIT license. See LICENSE file for details.
//

#include "plume_apple.h"

#include <algorithm>
#include <cstdio>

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
            CGColorSpaceRef cs = CGColorSpaceCreateWithName(kCGColorSpaceSRGB);
            if (cs != nullptr) {
                layer.colorspace = cs;
                CGColorSpaceRelease(cs);
            }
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

    AppleDisplayHdrInfo queryAppleDisplayHdrInfo(void *nsWindow) {
        __block AppleDisplayHdrInfo out;
        auto readOnMain = ^{
            @autoreleasepool {
                NSScreen *screen = nil;
                if (nsWindow != nullptr) {
                    NSWindow *win = (__bridge NSWindow *)nsWindow;
                    screen = [win screen];
                }
                if (screen == nil) {
                    screen = [NSScreen mainScreen];
                }
                if (screen == nil) {
                    return;
                }
                out.known = true;
                NSDictionary *desc = [screen deviceDescription];
                NSNumber *num = desc[@"NSScreenNumber"];
                if (num != nil) {
                    out.displayId = (uintptr_t)[num unsignedLongLongValue];
                }
                CGFloat maxPotential = 1.0;
                CGFloat maxCurrent = 1.0;
                CGFloat maxReference = 0.0;
                if (@available(macOS 10.15, *)) {
                    maxPotential = [screen maximumPotentialExtendedDynamicRangeColorComponentValue];
                    maxCurrent = [screen maximumExtendedDynamicRangeColorComponentValue];
                }
                if (@available(macOS 10.15, *)) {
                    maxReference = [screen maximumReferenceExtendedDynamicRangeColorComponentValue];
                }
                out.hdrEnabled = maxPotential > 1.01;
                const CGFloat headroom = maxReference > 1.0 ? maxReference : (maxPotential > 1.0 ? maxPotential : maxCurrent);
                if (out.hdrEnabled) {
                    // macOS EDR headroom is relative to SDR white (~100 nits reference; MacBook XDR reaches ~16x = 1600 nits).
                    out.peakNits = float(headroom * 100.0);
                    out.fullFrameNits = float(std::min<double>(headroom * 100.0, 1000.0));
                    out.minNits = 0.0f;
                    out.sdrWhiteNits = 200.0f;
                }
            }
        };
        if ([NSThread isMainThread]) {
            readOnMain();
        } else {
            dispatch_sync(dispatch_get_main_queue(), readOnMain);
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
