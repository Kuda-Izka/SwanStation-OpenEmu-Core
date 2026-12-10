// SwanStation for OpenEmu
// Copyright (C) 2026 The SwanStation-OpenEmu-Core contributors
// SPDX-License-Identifier: GPL-3.0-or-later
//
// OpenEmu game core for SwanStation. SwanStation itself is the unmodified
// libretro core (swanstation_libretro.dylib, bundled in Contents/Frameworks);
// this class drives it through SwanBridge::LibretroCore and translates between
// OpenEmu's OEGameCore API and libretro.

#import "SwanStationGameCore.h"
#import "OEPSXSystemResponderClient.h"
#import "PlayStationGameHacks.h"

#import <OpenEmuBase/OpenEmuBase.h>
#import <OpenEmuBase/OEGameCoreDisplayModes.h>
#import <OpenGL/OpenGL.h>
#import <OpenGL/gl3.h>
#include <dlfcn.h>
#include <os/log.h>

#include "LibretroCore.hpp"

#include <algorithm>
#include <cmath>
#include <map>
#include <memory>
#include <string>
#include <vector>

using SwanBridge::LibretroCore;
using SwanBridge::Option;

static os_log_t SwanLog(void)
{
  static os_log_t log;
  static dispatch_once_t once;
  dispatch_once(&once, ^{
    log = os_log_create("io.github.kuda-izka.SwanStation", "core");
  });
  return log;
}

// Software frames are copied into a fixed buffer this large (SwanStation's
// software renderer never outputs more than 1024x512).
static const unsigned kSoftwareMaxWidth = 1024;
static const unsigned kSoftwareMaxHeight = 512;

// Players OpenEmu can send input for.
static const unsigned kMaxPlayers = 8;

// Option keys used by the plug-in itself.
static NSString *const kRendererKey = @"swanstation_GPU_Renderer";

// SwanStation's libretro device subclasses (libretro_host_interface.cpp).
#define SWAN_DEVICE_DUALSHOCK RETRO_DEVICE_SUBCLASS(RETRO_DEVICE_ANALOG, 0)
#define SWAN_DEVICE_GUNCON RETRO_DEVICE_SUBCLASS(RETRO_DEVICE_LIGHTGUN, 0)
#define SWAN_DEVICE_MOUSE RETRO_DEVICE_SUBCLASS(RETRO_DEVICE_MOUSE, 0)

// Option values SwanStation uses for on/off switches.
static bool IsBooleanOption(const Option &opt, std::string *onValue, std::string *offValue)
{
  if (opt.values.size() != 2)
    return false;
  const std::string a = opt.values[0].value, b = opt.values[1].value;
  auto pair = [&](const char *on, const char *off) {
    if ((a == on && b == off) || (a == off && b == on)) {
      if (onValue) *onValue = on;
      if (offValue) *offValue = off;
      return true;
    }
    return false;
  };
  return pair("true", "false") || pair("enabled", "disabled") || pair("Enabled", "Disabled") || pair("ON", "OFF");
}

@interface SwanStationGameCore () <OEPSXSystemResponderClient>
- (void)bridgeVideoFrame:(const uint32_t *)data width:(unsigned)width height:(unsigned)height pitch:(size_t)pitch;
- (void)bridgeAudio:(const int16_t *)data frames:(size_t)frames;
- (void)bridgePollInput;
- (int16_t)bridgeInputForPort:(unsigned)port device:(unsigned)device index:(unsigned)index id:(unsigned)ident;
- (uintptr_t)bridgeCurrentFramebuffer;
- (void)bridgeAVInfoChanged;
@property (nonatomic, readonly) BOOL bridgeUsesHardware;
@end

#pragma mark - Bridge host

class OpenEmuHost final : public SwanBridge::Host
{
public:
  explicit OpenEmuHost(SwanStationGameCore *core) : m_core(core) {}

  std::string systemDirectory() override { return Path(m_core.biosDirectoryPath); }
  std::string saveDirectory() override { return Path(m_core.batterySavesDirectoryPath); }
  std::string assetsDirectory() override { return Path(m_core.supportDirectoryPath); }

  void videoFrame(const uint32_t *data, unsigned width, unsigned height, size_t pitch) override
  {
    [m_core bridgeVideoFrame:data width:width height:height pitch:pitch];
  }
  void audioSamples(const int16_t *data, size_t frames) override { [m_core bridgeAudio:data frames:frames]; }
  void pollInput() override { [m_core bridgePollInput]; }
  int16_t inputState(unsigned port, unsigned device, unsigned index, unsigned ident) override
  {
    return [m_core bridgeInputForPort:port device:device index:index id:ident];
  }

  void log(retro_log_level level, const std::string &message) override
  {
    switch (level) {
      case RETRO_LOG_ERROR: os_log_error(SwanLog(), "%{public}s", message.c_str()); break;
      case RETRO_LOG_WARN: os_log(SwanLog(), "%{public}s", message.c_str()); break;
      case RETRO_LOG_INFO: os_log_info(SwanLog(), "%{public}s", message.c_str()); break;
      default: os_log_debug(SwanLog(), "%{public}s", message.c_str()); break;
    }
  }

  void showMessage(const std::string &message, unsigned durationMs) override
  {
    (void)durationMs;
    os_log(SwanLog(), "OSD: %{public}s", message.c_str());
  }

  bool supportsOpenGLCore() override { return m_core.bridgeUsesHardware; }
  uintptr_t currentFramebuffer() override { return [m_core bridgeCurrentFramebuffer]; }

  retro_proc_address_t procAddress(const char *symbol) override
  {
    static void *gl = dlopen("/System/Library/Frameworks/OpenGL.framework/OpenGL", RTLD_LAZY | RTLD_LOCAL);
    return gl ? reinterpret_cast<retro_proc_address_t>(dlsym(gl, symbol)) : nullptr;
  }

  void avInfoChanged(const retro_system_av_info &info, bool timingChanged) override
  {
    (void)info;
    if (timingChanged)
      os_log_info(SwanLog(), "Timing changed: %.4f fps, %.1f Hz", info.timing.fps, info.timing.sample_rate);
    [m_core bridgeAVInfoChanged];
  }

private:
  static std::string Path(NSString *path)
  {
    if (path.length == 0)
      return std::string();
    [[NSFileManager defaultManager] createDirectoryAtPath:path withIntermediateDirectories:YES attributes:nil error:nil];
    return std::string(path.fileSystemRepresentation);
  }

  __unsafe_unretained SwanStationGameCore *m_core;
};

#pragma mark - Game core

/// What a display mode menu item does.
struct ModeAction
{
  std::string key;
  std::string value;   ///< value to set, or empty for a toggle
  bool toggle = false;
};

@implementation SwanStationGameCore
{
  std::unique_ptr<OpenEmuHost> _host;
  std::unique_ptr<LibretroCore> _core;

  BOOL _useHardware;
  BOOL _contextReady;

  // Video
  uint32_t *_videoBuffer;
  std::vector<uint32_t> _ownedVideoBuffer;
  OEIntRect _screenRect;
  OEIntSize _hardwareSize;
  double _aspectRatio;

  // Input
  uint16_t _buttons[kMaxPlayers];
  float _stick[kMaxPlayers][8]; // per direction: LU LD LL LR RU RD RL RR, 0..1
  unsigned _portDevice[kMaxPlayers];
  int16_t _gunX, _gunY;
  bool _gunOffscreen, _gunTrigger, _gunReload, _gunA, _gunB;
  OEIntPoint _lastMousePoint;
  bool _haveMousePoint;
  int32_t _mouseAccumX, _mouseAccumY, _mouseFrameX, _mouseFrameY;
  bool _mouseLeft, _mouseRight;

  // Options chosen in OpenEmu's menu, keyed by option key.
  NSMutableDictionary<NSString *, id> *_displayModeInfo;
  std::map<std::string, ModeAction> _modeActions;

  // Cheats: code -> enabled
  NSMutableDictionary<NSString *, NSNumber *> *_cheats;
}

- (instancetype)init
{
  if ((self = [super init])) {
    _host = std::make_unique<OpenEmuHost>(self);
    _core = std::make_unique<LibretroCore>(*_host);
    _displayModeInfo = [NSMutableDictionary dictionary];
    _cheats = [NSMutableDictionary dictionary];
    _aspectRatio = 4.0 / 3.0;
    _screenRect = OEIntRectMake(0, 0, 640, 480);
    _hardwareSize = OEIntSizeMake(640, 480);
    for (unsigned i = 0; i < kMaxPlayers; i++)
      _portDevice[i] = (i < 2) ? SWAN_DEVICE_DUALSHOCK : RETRO_DEVICE_NONE;
  }
  return self;
}

- (void)dealloc
{
  _core.reset();
  _host.reset();
}

#pragma mark Loading

- (NSString *)libraryPath
{
  NSBundle *bundle = [NSBundle bundleForClass:[self class]];
  NSString *path = [bundle.privateFrameworksPath stringByAppendingPathComponent:@"swanstation_libretro.dylib"];
  if (![[NSFileManager defaultManager] fileExistsAtPath:path])
    path = [bundle pathForResource:@"swanstation_libretro" ofType:@"dylib"];
  return path;
}

- (NSError *)errorWithCode:(NSInteger)code description:(NSString *)description reason:(NSString *)reason
{
  NSBundle *bundle = [NSBundle bundleForClass:[self class]];
  return [NSError errorWithDomain:OEGameCoreErrorDomain
                             code:code
                         userInfo:@{
                           NSLocalizedDescriptionKey : NSLocalizedStringFromTableInBundle(description, nil, bundle, nil),
                           NSLocalizedFailureReasonErrorKey : NSLocalizedStringFromTableInBundle(reason, nil, bundle, nil),
                         }];
}

/// Per-game settings from OEOverrides.ini (taken from the DuckStation core).
- (NSDictionary<NSString *, NSString *> *)overridesForSerial:(NSString *)serial
{
  if (serial.length == 0)
    return @{};
  NSString *path = [[NSBundle bundleForClass:[self class]] pathForResource:@"OEOverrides" ofType:@"ini"];
  NSString *text = path ? [NSString stringWithContentsOfFile:path encoding:NSUTF8StringEncoding error:nil] : nil;
  NSMutableDictionary *result = [NSMutableDictionary dictionary];
  BOOL inSection = NO;
  for (NSString *rawLine in [text componentsSeparatedByCharactersInSet:NSCharacterSet.newlineCharacterSet]) {
    NSString *line = [rawLine stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceCharacterSet];
    if (line.length == 0 || [line hasPrefix:@"#"] || [line hasPrefix:@";"])
      continue;
    if ([line hasPrefix:@"["]) {
      NSString *name = [line stringByTrimmingCharactersInSet:[NSCharacterSet characterSetWithCharactersInString:@"[]"]];
      inSection = [name caseInsensitiveCompare:serial] == NSOrderedSame;
      continue;
    }
    if (!inSection)
      continue;
    NSRange eq = [line rangeOfString:@"="];
    if (eq.location == NSNotFound)
      continue;
    NSString *k = [[line substringToIndex:eq.location] stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceCharacterSet];
    NSString *v = [[line substringFromIndex:eq.location + 1] stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceCharacterSet];
    result[k] = v;
  }
  return result;
}

- (void)applyGameSpecificSettings
{
  NSString *serial = self.ROMSerial;
  NSDictionary<NSString *, NSString *> *ini = [self overridesForSerial:serial];
  OEPSXHacks hacks = serial.length ? OEGetPSXHacksNeededForGame(serial) : OEPSXHacksNone;

  if ([ini[@"Controller1Type"] isEqualToString:@"NamcoGunCon"] || (hacks & OEPSXHacksCustomControllers) == OEPSXHacksGunCon)
    _portDevice[0] = SWAN_DEVICE_GUNCON;
  else if ([ini[@"Controller1Type"] isEqualToString:@"PlayStationMouse"] || (hacks & OEPSXHacksCustomControllers) == OEPSXHacksMouse)
    _portDevice[0] = SWAN_DEVICE_MOUSE;
  if ([ini[@"Controller2Type"] isEqualToString:@"PlayStationMouse"])
    _portDevice[1] = SWAN_DEVICE_MOUSE;

  if ([ini[@"MemoryCard2Type"] isEqualToString:@"None"] || (hacks & OEPSXHacksOnlyOneMemcard))
    _core->setOverride("swanstation_MemoryCards_Card2Type", "None");
}

- (BOOL)loadFileAtPath:(NSString *)path error:(NSError **)error
{
  NSString *library = [self libraryPath];
  std::string message;

  // Settings OpenEmu needs that SwanStation does not expose as core options:
  // memory cards are files named after the game, next to OpenEmu's saves.
  _core->setOverride("swanstation_MemoryCards_Card1Type", "PerGameTitle");
  _core->setOverride("swanstation_MemoryCards_Card2Type", "PerGameTitle");
  // OpenEmu defaults that differ from SwanStation's own.
  _core->setOverride("swanstation_GPU_Renderer", "Software");
  _core->setOverride("swanstation_Display_ShowOSDMessages", "false");

  if (!library || !_core->open(library.fileSystemRepresentation, &message)) {
    os_log_error(SwanLog(), "Could not open the SwanStation core: %{public}s", message.c_str());
    if (error)
      *error = [self errorWithCode:OEGameCoreCouldNotStartCoreError
                       description:@"SwanStation could not start."
                            reason:@"The SwanStation emulator inside the plug-in could not be loaded. Reinstall the plug-in."];
    return NO;
  }

  // The user's saved choices from the Display Modes menu.
  [self applySavedDisplayModes];
  [self applyGameSpecificSettings];

  const std::string renderer = _core->optionValue(kRendererKey.UTF8String);
  _useHardware = (renderer != "Software");

  for (unsigned port = 0; port < 2; port++)
    _core->setControllerPortDevice(port, _portDevice[port]);

  if (!_core->loadGame(path.fileSystemRepresentation, &message)) {
    os_log_error(SwanLog(), "Could not load %{public}@: %{public}s", path.lastPathComponent, message.c_str());
    if (error)
      *error = [self errorWithCode:OEGameCoreCouldNotLoadROMError
                       description:@"The game could not be started."
                            reason:@"SwanStation could not open this disc image. Check that the .cue file and its .bin files are in the same folder."];
    return NO;
  }

  if (_useHardware && !_core->usesHardwareRendering()) {
    os_log(SwanLog(), "Hardware rendering was not set up, using the software renderer.");
    _useHardware = NO;
  }

  for (unsigned port = 0; port < 2; port++)
    _core->setControllerPortDevice(port, _portDevice[port]);

  [self bridgeAVInfoChanged];
  const retro_game_geometry &geom = _core->avInfo().geometry;
  _hardwareSize = OEIntSizeMake((int)std::max(geom.base_width, 1u), (int)std::max(geom.base_height, 1u));
  _screenRect = OEIntRectMake(0, 0, (int)std::min(geom.base_width, kSoftwareMaxWidth),
                              (int)std::min(geom.base_height, kSoftwareMaxHeight));
  if (_useHardware)
    _screenRect = OEIntRectMake(0, 0, _hardwareSize.width, _hardwareSize.height);

  os_log_info(SwanLog(), "Loaded %{public}@ (%{public}s renderer, %u disc(s))", path.lastPathComponent,
              _useHardware ? "OpenGL" : "software", _core->diskCount());
  return YES;
}

#pragma mark Execution

- (void)executeFrame
{
  if (_useHardware && !_contextReady) {
    _core->hardwareContextReady();
    _contextReady = YES;
  }
  _core->runFrame();
}

- (void)resetEmulation
{
  _core->reset();
}

- (void)stopEmulation
{
  if (_useHardware && _contextReady)
    _core->hardwareContextDestroyed();
  _core->close();
  [super stopEmulation];
}

- (NSTimeInterval)frameInterval
{
  const double fps = _core->avInfo().timing.fps;
  return fps > 0 ? fps : 59.94;
}

#pragma mark Video

- (OEGameCoreRendering)gameCoreRendering
{
  return _useHardware ? OEGameCoreRenderingOpenGL3 : OEGameCoreRenderingBitmap;
}

- (BOOL)bridgeUsesHardware
{
  return _useHardware;
}

- (const void *)getVideoBufferWithHint:(void *)hint
{
  if (hint) {
    _videoBuffer = static_cast<uint32_t *>(hint);
  } else if (!_videoBuffer) {
    _ownedVideoBuffer.assign(kSoftwareMaxWidth * kSoftwareMaxHeight, 0);
    _videoBuffer = _ownedVideoBuffer.data();
  }
  return _videoBuffer;
}

- (OEIntSize)bufferSize
{
  return _useHardware ? _hardwareSize : OEIntSizeMake(kSoftwareMaxWidth, kSoftwareMaxHeight);
}

- (OEIntRect)screenRect
{
  return _screenRect;
}

- (OEIntSize)aspectSize
{
  const double ar = _aspectRatio > 0 ? _aspectRatio : 4.0 / 3.0;
  return OEIntSizeMake((int)std::lround(ar * 1000.0), 1000);
}

- (uint32_t)pixelFormat
{
  return OEPixelFormat_BGRA;
}

- (uint32_t)pixelType
{
  return OEPixelType_UNSIGNED_INT_8_8_8_8_REV;
}

- (NSInteger)bytesPerRow
{
  return kSoftwareMaxWidth * 4;
}

- (BOOL)tryToResizeVideoTo:(OEIntSize)size
{
  // SwanStation picks its own output size from the internal resolution option.
  return NO;
}

- (void)bridgeVideoFrame:(const uint32_t *)data width:(unsigned)width height:(unsigned)height pitch:(size_t)pitch
{
  if (!data || width == 0 || height == 0)
    return; // duplicated frame: keep showing the previous one

  if (data == RETRO_HW_FRAME_BUFFER_VALID) {
    // The frame is already in OpenEmu's framebuffer. Keep the buffer exactly
    // the size of the picture so no offset or flip correction is needed.
    _hardwareSize = OEIntSizeMake((int)width, (int)height);
    _screenRect = OEIntRectMake(0, 0, (int)width, (int)height);
    return;
  }

  if (!_videoBuffer) {
    _ownedVideoBuffer.assign(kSoftwareMaxWidth * kSoftwareMaxHeight, 0);
    _videoBuffer = _ownedVideoBuffer.data();
  }

  width = std::min(width, kSoftwareMaxWidth);
  height = std::min(height, kSoftwareMaxHeight);
  const uint8_t *src = reinterpret_cast<const uint8_t *>(data);
  for (unsigned y = 0; y < height; y++)
    memcpy(_videoBuffer + y * kSoftwareMaxWidth, src + y * pitch, width * 4);
  _screenRect = OEIntRectMake(0, 0, (int)width, (int)height);
}

- (uintptr_t)bridgeCurrentFramebuffer
{
  id fbo = self.renderDelegate.presentationFramebuffer;
  if ([fbo isKindOfClass:[NSNumber class]])
    return [(NSNumber *)fbo unsignedIntegerValue];
  GLint bound = 0;
  glGetIntegerv(GL_DRAW_FRAMEBUFFER_BINDING, &bound);
  return (uintptr_t)bound;
}

- (void)bridgeAVInfoChanged
{
  const retro_system_av_info &av = _core->avInfo();
  if (av.geometry.aspect_ratio > 0)
    _aspectRatio = av.geometry.aspect_ratio;
  else if (av.geometry.base_height > 0)
    _aspectRatio = (double)av.geometry.base_width / av.geometry.base_height;
}

#pragma mark Audio

- (NSUInteger)channelCount
{
  return 2;
}

- (NSUInteger)audioBitDepth
{
  return 16;
}

- (double)audioSampleRate
{
  const double rate = _core->avInfo().timing.sample_rate;
  return rate > 0 ? rate : 44100.0;
}

- (void)bridgeAudio:(const int16_t *)data frames:(size_t)frames
{
  [[self audioBufferAtIndex:0] write:data maxLength:frames * 2 * sizeof(int16_t)];
}

#pragma mark Save states

- (NSData *)serializeStateWithError:(NSError **)outError
{
  std::vector<uint8_t> state;
  if (!_core->serialize(&state)) {
    if (outError)
      *outError = [NSError errorWithDomain:OEGameCoreErrorDomain code:OEGameCoreCouldNotSaveStateError userInfo:nil];
    return nil;
  }
  return [NSData dataWithBytes:state.data() length:state.size()];
}

- (BOOL)deserializeState:(NSData *)state withError:(NSError **)outError
{
  if (!_core->unserialize(state.bytes, state.length)) {
    if (outError)
      *outError = [NSError errorWithDomain:OEGameCoreErrorDomain code:OEGameCoreCouldNotLoadStateError userInfo:nil];
    return NO;
  }
  return YES;
}

- (void)saveStateToFileAtPath:(NSString *)fileName completionHandler:(void (^)(BOOL, NSError *))block
{
  NSError *error = nil;
  NSData *data = [self serializeStateWithError:&error];
  BOOL ok = data && [data writeToFile:fileName options:NSDataWritingAtomic error:&error];
  block(ok, ok ? nil : error);
}

- (void)loadStateFromFileAtPath:(NSString *)fileName completionHandler:(void (^)(BOOL, NSError *))block
{
  NSError *error = nil;
  NSData *data = [NSData dataWithContentsOfFile:fileName options:0 error:&error];
  BOOL ok = data && [self deserializeState:data withError:&error];
  block(ok, ok ? nil : error);
}

#pragma mark Discs

- (NSUInteger)discCount
{
  return std::max(1u, _core->diskCount());
}

- (void)setDisc:(NSUInteger)discNumber
{
  if (discNumber >= 1 && !_core->setDiskIndex((unsigned)(discNumber - 1)))
    os_log_error(SwanLog(), "Could not switch to disc %lu", (unsigned long)discNumber);
}

#pragma mark Cheats

- (void)setCheat:(NSString *)code setType:(NSString *)type setEnabled:(BOOL)enabled
{
  _cheats[code] = @(enabled);
  _core->cheatReset();
  unsigned index = 0;
  for (NSString *cheat in _cheats) {
    if (!_cheats[cheat].boolValue)
      continue;
    // OpenEmu separates multi-line codes with '+'; SwanStation accepts that too.
    NSString *normalized = [[cheat componentsSeparatedByCharactersInSet:NSCharacterSet.newlineCharacterSet]
      componentsJoinedByString:@"+"];
    _core->cheatSet(index++, true, normalized.UTF8String);
  }
}

#pragma mark Input

static uint16_t RetroButtonForPSX(OEPSXButton button)
{
  switch (button) {
    case OEPSXButtonUp: return 1u << RETRO_DEVICE_ID_JOYPAD_UP;
    case OEPSXButtonDown: return 1u << RETRO_DEVICE_ID_JOYPAD_DOWN;
    case OEPSXButtonLeft: return 1u << RETRO_DEVICE_ID_JOYPAD_LEFT;
    case OEPSXButtonRight: return 1u << RETRO_DEVICE_ID_JOYPAD_RIGHT;
    case OEPSXButtonTriangle: return 1u << RETRO_DEVICE_ID_JOYPAD_X;
    case OEPSXButtonCircle: return 1u << RETRO_DEVICE_ID_JOYPAD_A;
    case OEPSXButtonCross: return 1u << RETRO_DEVICE_ID_JOYPAD_B;
    case OEPSXButtonSquare: return 1u << RETRO_DEVICE_ID_JOYPAD_Y;
    case OEPSXButtonL1: return 1u << RETRO_DEVICE_ID_JOYPAD_L;
    case OEPSXButtonL2: return 1u << RETRO_DEVICE_ID_JOYPAD_L2;
    case OEPSXButtonL3: return 1u << RETRO_DEVICE_ID_JOYPAD_L3;
    case OEPSXButtonR1: return 1u << RETRO_DEVICE_ID_JOYPAD_R;
    case OEPSXButtonR2: return 1u << RETRO_DEVICE_ID_JOYPAD_R2;
    case OEPSXButtonR3: return 1u << RETRO_DEVICE_ID_JOYPAD_R3;
    case OEPSXButtonStart: return 1u << RETRO_DEVICE_ID_JOYPAD_START;
    case OEPSXButtonSelect: return 1u << RETRO_DEVICE_ID_JOYPAD_SELECT;
    case OEPSXButtonAnalogMode:
      // SwanStation toggles DualShock analog mode with a button combination
      // (default L1+R1+L3+R3); the Analog button presses all four.
      return (1u << RETRO_DEVICE_ID_JOYPAD_L) | (1u << RETRO_DEVICE_ID_JOYPAD_R) |
             (1u << RETRO_DEVICE_ID_JOYPAD_L3) | (1u << RETRO_DEVICE_ID_JOYPAD_R3);
    default: return 0;
  }
}

- (void)setGunButton:(OEPSXButton)button pressed:(bool)pressed
{
  switch (button) {
    case OEPSXButtonCircle:
    case OEPSXButtonSquare: _gunA = pressed; break;
    case OEPSXButtonCross:
    case OEPSXButtonTriangle:
    case OEPSXButtonStart: _gunB = pressed; break;
    default: break;
  }
}

- (oneway void)didPushPSXButton:(OEPSXButton)button forPlayer:(NSUInteger)player
{
  if (player < 1 || player > kMaxPlayers)
    return;
  const unsigned p = (unsigned)player - 1;
  if (_portDevice[p] == SWAN_DEVICE_GUNCON)
    [self setGunButton:button pressed:true];
  _buttons[p] |= RetroButtonForPSX(button);
}

- (oneway void)didReleasePSXButton:(OEPSXButton)button forPlayer:(NSUInteger)player
{
  if (player < 1 || player > kMaxPlayers)
    return;
  const unsigned p = (unsigned)player - 1;
  if (_portDevice[p] == SWAN_DEVICE_GUNCON)
    [self setGunButton:button pressed:false];
  _buttons[p] &= ~RetroButtonForPSX(button);
}

- (oneway void)didMovePSXJoystickDirection:(OEPSXButton)button withValue:(CGFloat)value forPlayer:(NSUInteger)player
{
  if (player < 1 || player > kMaxPlayers)
    return;
  const unsigned p = (unsigned)player - 1;
  if (button < OEPSXLeftAnalogUp || button > OEPSXRightAnalogRight)
    return;
  _stick[p][button - OEPSXLeftAnalogUp] = (float)std::clamp<CGFloat>(value, 0.0, 1.0);
}

- (int16_t)axisForPlayer:(unsigned)p stick:(unsigned)stickIndex axis:(unsigned)axis
{
  // _stick layout: up, down, left, right for the left stick, then the right stick.
  const float *s = &_stick[p][stickIndex * 4];
  const float v = (axis == RETRO_DEVICE_ID_ANALOG_X) ? (s[3] - s[2]) : (s[1] - s[0]);
  return (int16_t)std::lround(std::clamp(v, -1.0f, 1.0f) * 32767.0f);
}

- (void)gunMovedToPoint:(OEIntPoint)point
{
  const OEIntRect r = _screenRect;
  if (r.size.width <= 0 || r.size.height <= 0)
    return;
  const double nx = (double)point.x / r.size.width;
  const double ny = (double)point.y / r.size.height;
  _gunOffscreen = (nx < 0.0 || nx > 1.0 || ny < 0.0 || ny > 1.0);
  _gunX = (int16_t)std::lround(std::clamp(nx * 2.0 - 1.0, -1.0, 1.0) * 32767.0);
  _gunY = (int16_t)std::lround(std::clamp(ny * 2.0 - 1.0, -1.0, 1.0) * 32767.0);
}

- (oneway void)mouseMovedAtPoint:(OEIntPoint)point
{
  [self gunMovedToPoint:point];
  if (_haveMousePoint) {
    _mouseAccumX += point.x - _lastMousePoint.x;
    _mouseAccumY += point.y - _lastMousePoint.y;
  }
  _lastMousePoint = point;
  _haveMousePoint = true;
}

- (oneway void)leftMouseDownAtPoint:(OEIntPoint)point
{
  [self mouseMovedAtPoint:point];
  _gunTrigger = true;
  _mouseLeft = true;
}

- (oneway void)leftMouseUp
{
  _gunTrigger = false;
  _mouseLeft = false;
}

- (oneway void)rightMouseDownAtPoint:(OEIntPoint)point
{
  [self mouseMovedAtPoint:point];
  _gunReload = true; // GunCon: shoot off-screen to reload
  _mouseRight = true;
}

- (oneway void)rightMouseUp
{
  _gunReload = false;
  _mouseRight = false;
}

- (void)bridgePollInput
{
  _mouseFrameX = _mouseAccumX;
  _mouseFrameY = _mouseAccumY;
  _mouseAccumX = _mouseAccumY = 0;
}

- (int16_t)bridgeInputForPort:(unsigned)port device:(unsigned)device index:(unsigned)index id:(unsigned)ident
{
  if (port >= kMaxPlayers)
    return 0;

  switch (device & RETRO_DEVICE_MASK) {
    case RETRO_DEVICE_JOYPAD:
      if (ident == RETRO_DEVICE_ID_JOYPAD_MASK)
        return (int16_t)_buttons[port];
      return ident < 16 ? ((_buttons[port] >> ident) & 1) : 0;

    case RETRO_DEVICE_ANALOG:
      if (index == RETRO_DEVICE_INDEX_ANALOG_LEFT)
        return [self axisForPlayer:port stick:0 axis:ident];
      if (index == RETRO_DEVICE_INDEX_ANALOG_RIGHT)
        return [self axisForPlayer:port stick:1 axis:ident];
      return 0;

    case RETRO_DEVICE_LIGHTGUN:
      switch (ident) {
        case RETRO_DEVICE_ID_LIGHTGUN_SCREEN_X: return _gunX;
        case RETRO_DEVICE_ID_LIGHTGUN_SCREEN_Y: return _gunY;
        case RETRO_DEVICE_ID_LIGHTGUN_IS_OFFSCREEN: return _gunOffscreen || _gunReload;
        case RETRO_DEVICE_ID_LIGHTGUN_TRIGGER: return _gunTrigger || _gunReload;
        case RETRO_DEVICE_ID_LIGHTGUN_RELOAD: return _gunReload;
        case RETRO_DEVICE_ID_LIGHTGUN_AUX_A: return _gunA;
        case RETRO_DEVICE_ID_LIGHTGUN_AUX_B: return _gunB;
        default: return 0;
      }

    case RETRO_DEVICE_MOUSE:
      switch (ident) {
        case RETRO_DEVICE_ID_MOUSE_X: return (int16_t)std::clamp(_mouseFrameX, -32767, 32767);
        case RETRO_DEVICE_ID_MOUSE_Y: return (int16_t)std::clamp(_mouseFrameY, -32767, 32767);
        case RETRO_DEVICE_ID_MOUSE_LEFT: return _mouseLeft;
        case RETRO_DEVICE_ID_MOUSE_RIGHT: return _mouseRight;
        default: return 0;
      }

    default:
      return 0;
  }
}

#pragma mark Options (Display Modes menu)

// Options that make no sense inside OpenEmu.
static bool IsHiddenOption(const std::string &key)
{
  static const char *const hidden[] = {
    "swanstation_Logging_LogLevel",
    "swanstation_Display_ShowOSDMessages",
  };
  for (const char *h : hidden) {
    if (key == h)
      return true;
  }
  return false;
}

// Values SwanStation offers that do not exist on macOS.
static bool IsHiddenValue(const std::string &key, const std::string &value)
{
  return key == "swanstation_GPU_Renderer" && (value == "Vulkan" || value == "D3D11" || value == "D3D12");
}

- (void)setDisplayModeInfo:(NSDictionary<NSString *, id> *)displayModeInfo
{
  _displayModeInfo = [NSMutableDictionary dictionary];
  for (NSString *key in displayModeInfo) {
    id value = displayModeInfo[key];
    if ([key hasPrefix:@"swanstation_"] && ([value isKindOfClass:[NSString class]] || [value isKindOfClass:[NSNumber class]]))
      _displayModeInfo[key] = value;
  }
}

- (NSDictionary<NSString *, id> *)displayModeInfo
{
  return [_displayModeInfo copy];
}

/// Applies the values OpenEmu saved for this core to the libretro options.
- (void)applySavedDisplayModes
{
  for (NSString *key in _displayModeInfo) {
    const Option *opt = _core->findOption(key.UTF8String);
    if (!opt)
      continue;
    id saved = _displayModeInfo[key];
    std::string value;
    std::string on, off;
    if ([saved isKindOfClass:[NSNumber class]] && IsBooleanOption(*opt, &on, &off))
      value = [saved boolValue] ? on : off;
    else if ([saved isKindOfClass:[NSString class]])
      value = [saved UTF8String];
    else
      continue;
    if (IsHiddenValue(opt->key, value) || !_core->setOptionValue(opt->key, value))
      os_log(SwanLog(), "Ignoring saved value %{public}s for %{public}s", value.c_str(), opt->key.c_str());
  }
}

- (NSArray<NSDictionary<NSString *, id> *> *)displayModes
{
  _modeActions.clear();
  std::map<std::string, int> nameUses;

  // OpenEmu identifies a menu item by its title, so every title must be
  // unique. Repeated titles ("Enabled", "2x", ...) get invisible zero-width
  // spaces appended.
  auto uniqueName = [&nameUses](const std::string &title) -> NSString * {
    const int uses = nameUses[title]++;
    NSMutableString *name = [NSMutableString stringWithUTF8String:title.c_str()];
    for (int i = 0; i < uses; i++)
      [name appendString:@"​"];
    return name;
  };

  auto itemsForOptions = [&](const std::string &category) -> NSMutableArray * {
    NSMutableArray *items = [NSMutableArray array];
    for (const Option &opt : _core->options()) {
      if (opt.category != category || !opt.visible || IsHiddenOption(opt.key) || opt.values.empty())
        continue;
      const std::string current = _core->optionValue(opt.key);
      NSString *key = [NSString stringWithUTF8String:opt.key.c_str()];
      std::string on, off;
      if (IsBooleanOption(opt, &on, &off)) {
        NSString *name = uniqueName(opt.desc);
        _modeActions[name.UTF8String] = ModeAction{opt.key, std::string(), true};
        [items addObject:@{
          OEGameCoreDisplayModeNameKey : name,
          OEGameCoreDisplayModePrefKeyNameKey : key,
          OEGameCoreDisplayModeStateKey : @(current == on),
          OEGameCoreDisplayModeAllowsToggleKey : @YES,
        }];
        continue;
      }

      if (items.count > 0 && ![items.lastObject[OEGameCoreDisplayModeSeparatorItemKey] isKindOfClass:[NSString class]])
        [items addObject:OEDisplayMode_SeparatorItem()];
      [items addObject:OEDisplayMode_Label([NSString stringWithUTF8String:opt.desc.c_str()])];
      for (const auto &v : opt.values) {
        if (IsHiddenValue(opt.key, v.value))
          continue;
        NSString *name = uniqueName(v.label);
        _modeActions[name.UTF8String] = ModeAction{opt.key, v.value, false};
        [items addObject:@{
          OEGameCoreDisplayModeNameKey : name,
          OEGameCoreDisplayModePrefKeyNameKey : key,
          OEGameCoreDisplayModePrefValueNameKey : [NSString stringWithUTF8String:v.value.c_str()],
          OEGameCoreDisplayModeStateKey : @(current == v.value),
          OEGameCoreDisplayModeManualOnlyKey : @YES,
          OEGameCoreDisplayModeIndentationLevelKey : @1,
        }];
      }
      [items addObject:OEDisplayMode_SeparatorItem()];
    }
    // No trailing separator.
    while (items.count > 0 && items.lastObject[OEGameCoreDisplayModeSeparatorItemKey])
      [items removeLastObject];
    return items;
  };

  NSMutableArray *modes = [NSMutableArray array];
  for (const auto &cat : _core->categories()) {
    NSMutableArray *items = itemsForOptions(cat.key);
    if (items.count == 0)
      continue;
    [modes addObject:OEDisplayMode_Submenu([NSString stringWithUTF8String:cat.desc.c_str()], items)];
  }
  NSMutableArray *uncategorized = itemsForOptions(std::string());
  if (uncategorized.count > 0)
    [modes addObject:OEDisplayMode_Submenu(@"Other", uncategorized)];
  return modes;
}

- (void)changeDisplayWithMode:(NSString *)displayMode
{
  auto it = _modeActions.find(displayMode.UTF8String);
  if (it == _modeActions.end()) {
    [self displayModes]; // rebuild the table and try again
    it = _modeActions.find(displayMode.UTF8String);
    if (it == _modeActions.end())
      return;
  }
  const ModeAction action = it->second;
  const Option *opt = _core->findOption(action.key);
  if (!opt)
    return;

  NSString *key = [NSString stringWithUTF8String:action.key.c_str()];
  if (action.toggle) {
    std::string on, off;
    if (!IsBooleanOption(*opt, &on, &off))
      return;
    const bool newState = _core->optionValue(action.key) != on;
    _core->setOptionValue(action.key, newState ? on : off);
    _displayModeInfo[key] = @(newState);
  } else {
    _core->setOptionValue(action.key, action.value);
    _displayModeInfo[key] = [NSString stringWithUTF8String:action.value.c_str()];
  }

  if ([key isEqualToString:kRendererKey])
    os_log(SwanLog(), "Renderer changed; it takes effect the next time the game starts.");
}

@end
