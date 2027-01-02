//
// plume
//
// Copyright (c) 2024 renderbag and contributors. All rights reserved.
// Licensed under the MIT license. See LICENSE file for details.
//

#pragma once

#include <atomic>
#include <memory>
#include <mutex>
#include "plume_render_interface_types.h"

namespace plume {
    RenderDeviceVendor getRenderDeviceVendor(uint64_t registryID);

    bool configureMetalLayerColorSpace(void *caMetalLayer, RenderSwapChainColorSpace colorSpace);
    bool setMetalLayerHdrMetadata(void *caMetalLayer, const RenderHdrMetadata &metadata);

    struct AppleDisplayHdrInfo {
        bool known = false;
        bool hdrEnabled = false;
        float peakNits = 0.0f;
        float fullFrameNits = 0.0f;
        float minNits = 0.0f;
        float sdrWhiteNits = 0.0f;
        uintptr_t displayId = 0;
        // maximumPotentialExtendedDynamicRangeColorComponentValue: 1 without extended range.
        float headroom = 1.0f;
    };
    AppleDisplayHdrInfo queryAppleDisplayHdrInfo(void *nsWindow);
    // The primary screen's potential headroom, for a caller without a window. Main thread only; 0 elsewhere or
    // without a screen.
    float queryApplePrimaryScreenHeadroom();

    struct AppleDisplayRefreshInfo {
        uintptr_t displayId = 0;
        uint32_t hz = 0;
    };
    AppleDisplayRefreshInfo queryAppleDisplayRefreshRate(void *nsWindow);

    struct CocoaWindowAttributes {
        int x, y;
        int width, height;
    };

    // What a CocoaWindow shares with the blocks it queues on the main queue (defined in plume_apple.mm). The
    // blocks outlive the CocoaWindow when they are still queued as it is destroyed, so they hold the state, not
    // the CocoaWindow, and leave the window alone once the CocoaWindow is gone. The state also retains the window
    // it wraps, so a window its owner has closed and released is still a valid object for those blocks.
    struct CocoaWindowState;

    class CocoaWindow {
        std::shared_ptr<CocoaWindowState> state;

        void updateWindowAttributesInternal(bool forceSync = false);
        void updateRefreshRateInternal(bool forceSync = false);
    public:
        CocoaWindow(void* window);
        ~CocoaWindow();

        CocoaWindow(const CocoaWindow&) = delete;
        CocoaWindow& operator=(const CocoaWindow&) = delete;

        // Get cached window attributes, may trigger async update
        void getWindowAttributes(CocoaWindowAttributes* attributes) const;

        // Get cached refresh rate, may trigger async update
        int getRefreshRate() const;

        // Toggle fullscreen
        void toggleFullscreen();
    };
}
