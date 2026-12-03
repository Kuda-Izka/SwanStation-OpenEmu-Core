// SwanStation for OpenEmu
// Copyright (C) 2026 The SwanStation-OpenEmu-Core contributors
// SPDX-License-Identifier: GPL-3.0-or-later

#import <Cocoa/Cocoa.h>
#import <OpenEmuBase/OEGameCore.h>

NS_ASSUME_NONNULL_BEGIN

/// OpenEmu game core that runs SwanStation (libretro) through the bundled
/// libretro bridge. The SwanStation core itself ships inside the plug-in as
/// Contents/Frameworks/swanstation_libretro.dylib.
OE_EXPORTED_CLASS
@interface SwanStationGameCore : OEGameCore

@end

NS_ASSUME_NONNULL_END
