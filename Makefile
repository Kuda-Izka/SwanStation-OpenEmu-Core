# SwanStation for OpenEmu
# SPDX-License-Identifier: GPL-3.0-or-later
#
# Builds SwanStation.oecoreplugin with the Xcode command line tools.
#
#   make            build build/SwanStation.oecoreplugin
#   make install    build and copy it to ~/Library/Application Support/OpenEmu/Cores
#   make harness    build the command line test harness (also works on Linux)
#   make clean
#
# Requirements: macOS 10.14 or newer with Xcode (15.2 on macOS 13), and
# OpenEmu installed (the plug-in links against the OpenEmuBase framework
# that ships inside OpenEmu.app).

VERSION      ?= 0.1.0
BUILD_NUMBER ?= 1
# Architectures of the plug-in. The default is a universal build that runs on
# Intel and Apple Silicon Macs; use ARCHS=x86_64 (or arm64) for a faster build.
ARCHS        ?= x86_64 arm64
OPENEMU_APP  ?= /Applications/OpenEmu.app
MIN_MACOS    ?= 10.14
JOBS         ?= $(shell sysctl -n hw.ncpu 2>/dev/null || nproc 2>/dev/null || echo 4)

SWAN_DIR     := External/swanstation
SDK_DIR      := External/OpenEmu-SDK
BUILD_DIR    := build
OBJ_DIR      := $(BUILD_DIR)/obj
PLUGIN       := $(BUILD_DIR)/SwanStation.oecoreplugin
CORES_DIR    := $(HOME)/Library/Application Support/OpenEmu/Cores

UNAME_S      := $(shell uname -s)

ifeq ($(UNAME_S),Darwin)
  SWAN_LIB   := $(BUILD_DIR)/swanstation_libretro.dylib
  SWAN_MAKE  := platform=osx
  MACOS_SDK  := $(shell xcrun --sdk macosx --show-sdk-path 2>/dev/null)
else
  SWAN_LIB   := $(SWAN_DIR)/swanstation_libretro.so
  SWAN_MAKE  := platform=unix
endif

CXX          ?= clang++
CC           ?= clang

MAC_FLAGS    := $(foreach a,$(ARCHS),-arch $(a)) -mmacosx-version-min=$(MIN_MACOS)
COMMON_FLAGS := -O2 -g -Wall -Wno-unused-parameter -fvisibility=hidden \
                -ISource/Bridge -ISource/OpenEmu -I$(BUILD_DIR)/include \
                -I$(SWAN_DIR)/dep/libretro-common/include \
                -DGL_SILENCE_DEPRECATION

OPENEMUBASE_FW := $(OPENEMU_APP)/Contents/Frameworks/OpenEmuBase.framework
ifneq ($(wildcard $(OPENEMUBASE_FW)),)
  OE_LINK := -F"$(OPENEMU_APP)/Contents/Frameworks" -framework OpenEmuBase
else
  # OpenEmu not found: resolve OpenEmuBase symbols when OpenEmu loads the plug-in.
  OE_LINK := -undefined dynamic_lookup
endif

OBJS := $(OBJ_DIR)/LibretroCore.o \
        $(OBJ_DIR)/SwanStationGameCore.o \
        $(OBJ_DIR)/PlayStationGameHacks.o

.PHONY: all plugin install uninstall dist harness test clean distclean check-submodules

all: plugin

check-submodules:
	@test -f $(SWAN_DIR)/Makefile.libretro || { echo "Run: git submodule update --init --recursive"; exit 1; }
	@test -f $(SDK_DIR)/OpenEmuBase/OEGameCore.h || { echo "Run: git submodule update --init --recursive"; exit 1; }

# --- SwanStation (unchanged libretro core) -----------------------------------

ifeq ($(UNAME_S),Darwin)
# SwanStation builds its objects inside its own tree, so each architecture is
# built in turn (clean, build, keep the dylib) and the results are merged.
# Its Makefile names Intel "intel" and Apple Silicon "arm64".

$(SWAN_LIB): | check-submodules
	@mkdir -p $(BUILD_DIR)/swan
	@set -e; for a in $(ARCHS); do \
	  case $$a in arm64) sa=arm64; tgt=arm64-apple-macos11;; *) sa=intel; tgt=x86_64-apple-macos$(MIN_MACOS);; esac; \
	  echo "=== Building SwanStation for $$a ==="; \
	  $(MAKE) -C $(SWAN_DIR) -f Makefile.libretro platform=osx arch=$$sa clean >/dev/null; \
	  $(MAKE) -C $(SWAN_DIR) -f Makefile.libretro platform=osx arch=$$sa -j$(JOBS) \
	    CROSS_COMPILE=1 LIBRETRO_APPLE_PLATFORM=$$tgt LIBRETRO_APPLE_ISYSROOT=$(MACOS_SDK); \
	  cp $(SWAN_DIR)/swanstation_libretro.dylib $(BUILD_DIR)/swan/swanstation_libretro_$$a.dylib; \
	done
	lipo -create $(foreach a,$(ARCHS),$(BUILD_DIR)/swan/swanstation_libretro_$(a).dylib) -output $@
	lipo -info $@
else
$(SWAN_LIB): | check-submodules
	$(MAKE) -C $(SWAN_DIR) -f Makefile.libretro $(SWAN_MAKE) -j$(JOBS)
endif

# --- OpenEmu SDK headers -----------------------------------------------------
# Sources import <OpenEmuBase/...>, so expose the SDK folder under that name.

$(BUILD_DIR)/include/OpenEmuBase: | check-submodules
	@mkdir -p $(BUILD_DIR)/include
	ln -sfn "$(CURDIR)/$(SDK_DIR)/OpenEmuBase" $@

# --- Plug-in code ------------------------------------------------------------

$(OBJ_DIR)/LibretroCore.o: Source/Bridge/LibretroCore.cpp Source/Bridge/LibretroCore.hpp | check-submodules
	@mkdir -p $(OBJ_DIR)
	$(CXX) $(MAC_FLAGS) $(COMMON_FLAGS) -std=c++17 -c $< -o $@

$(OBJ_DIR)/SwanStationGameCore.o: Source/OpenEmu/SwanStationGameCore.mm Source/OpenEmu/*.h Source/Bridge/LibretroCore.hpp | $(BUILD_DIR)/include/OpenEmuBase
	@mkdir -p $(OBJ_DIR)
	$(CXX) $(MAC_FLAGS) $(COMMON_FLAGS) -std=c++17 -fobjc-arc -c $< -o $@

$(OBJ_DIR)/PlayStationGameHacks.o: Source/OpenEmu/PlayStationGameHacks.m Source/OpenEmu/PlayStationGameHacks.h | $(BUILD_DIR)/include/OpenEmuBase
	@mkdir -p $(OBJ_DIR)
	$(CC) $(MAC_FLAGS) $(COMMON_FLAGS) -fobjc-arc -c $< -o $@

$(BUILD_DIR)/SwanStation: $(OBJS)
	$(CXX) $(MAC_FLAGS) -bundle -o $@ $(OBJS) $(OE_LINK) \
	  -framework Cocoa -framework OpenGL -framework Metal

$(BUILD_DIR)/SwanStation.icns: Resources/Icon.png
	@rm -rf $(BUILD_DIR)/SwanStation.iconset && mkdir -p $(BUILD_DIR)/SwanStation.iconset
	@for s in 16 32 128 256 512; do \
	  sips -z $$s $$s $< --out $(BUILD_DIR)/SwanStation.iconset/icon_$${s}x$${s}.png >/dev/null; \
	  d=$$((s*2)); sips -z $$d $$d $< --out $(BUILD_DIR)/SwanStation.iconset/icon_$${s}x$${s}@2x.png >/dev/null; \
	done
	iconutil -c icns -o $@ $(BUILD_DIR)/SwanStation.iconset

plugin: $(BUILD_DIR)/SwanStation $(SWAN_LIB) $(BUILD_DIR)/SwanStation.icns Resources/Info.plist Resources/OEOverrides.ini
	rm -rf $(PLUGIN)
	mkdir -p $(PLUGIN)/Contents/MacOS $(PLUGIN)/Contents/Frameworks $(PLUGIN)/Contents/Resources
	cp $(BUILD_DIR)/SwanStation $(PLUGIN)/Contents/MacOS/SwanStation
	cp $(SWAN_LIB) $(PLUGIN)/Contents/Frameworks/swanstation_libretro.dylib
	install_name_tool -id @rpath/swanstation_libretro.dylib $(PLUGIN)/Contents/Frameworks/swanstation_libretro.dylib
	sed -e 's/@VERSION@/$(VERSION)/' -e 's/@BUILD@/$(BUILD_NUMBER)/' Resources/Info.plist > $(PLUGIN)/Contents/Info.plist
	plutil -lint $(PLUGIN)/Contents/Info.plist
	cp Resources/OEOverrides.ini $(BUILD_DIR)/SwanStation.icns $(PLUGIN)/Contents/Resources/
	cp -R Resources/en.lproj Resources/es.lproj $(PLUGIN)/Contents/Resources/
	cp LICENSE $(PLUGIN)/Contents/Resources/LICENSE.txt
	lipo -info $(PLUGIN)/Contents/MacOS/SwanStation
	codesign --force --sign - $(PLUGIN)/Contents/Frameworks/swanstation_libretro.dylib
	codesign --force --sign - $(PLUGIN)
	@echo
	@echo "Built $(PLUGIN)"

install: plugin
	mkdir -p "$(CORES_DIR)"
	rm -rf "$(CORES_DIR)/SwanStation.oecoreplugin"
	cp -R $(PLUGIN) "$(CORES_DIR)/"
	@echo "Installed to $(CORES_DIR)/SwanStation.oecoreplugin. Restart OpenEmu."

# ZIP for a GitHub release.
dist: plugin
	rm -f $(BUILD_DIR)/SwanStation-$(VERSION).zip
	cd $(BUILD_DIR) && ditto -c -k --sequesterRsrc --keepParent SwanStation.oecoreplugin SwanStation-$(VERSION).zip
	@echo "Built $(BUILD_DIR)/SwanStation-$(VERSION).zip"

uninstall:
	rm -rf "$(CORES_DIR)/SwanStation.oecoreplugin"

# --- Test harness ------------------------------------------------------------

harness: $(BUILD_DIR)/harness $(SWAN_LIB)

$(BUILD_DIR)/harness: Tools/harness/harness.cpp Source/Bridge/LibretroCore.cpp Source/Bridge/LibretroCore.hpp | check-submodules
	@mkdir -p $(BUILD_DIR)
	$(CXX) -std=c++17 -O1 -g -Wall -ISource/Bridge -I$(SWAN_DIR)/dep/libretro-common/include \
	  Source/Bridge/LibretroCore.cpp Tools/harness/harness.cpp -o $@ $(if $(filter Darwin,$(UNAME_S)),,-ldl)

# Boots SwanStation without a disc through the bridge (uses the built-in OpenBIOS
# unless a BIOS is in build/test/bios).
test: harness
	./$(BUILD_DIR)/harness $(SWAN_LIB) $(BUILD_DIR)/test - 600

clean:
	rm -rf $(BUILD_DIR)

distclean: clean
	-$(MAKE) -C $(SWAN_DIR) -f Makefile.libretro $(SWAN_MAKE) clean
