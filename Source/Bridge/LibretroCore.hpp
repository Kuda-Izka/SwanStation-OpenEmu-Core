// SwanStation for OpenEmu
// Copyright (C) 2026 The SwanStation-OpenEmu-Core contributors
// SPDX-License-Identifier: GPL-3.0-or-later
//
// LibretroCore: a minimal, portable libretro *frontend*.
//
// It loads a libretro core (here: swanstation_libretro) with dlopen() and
// answers every environment call SwanStation makes. It knows nothing about
// OpenEmu: the OpenEmu game core (SwanStationGameCore.mm) and the Linux test
// harness both drive it through the Host interface below.
//
// libretro callbacks carry no user pointer, so only one LibretroCore may be
// loaded per process. OpenEmu runs every game in its own helper process, so
// that is never a limitation in practice.

#pragma once

#include "libretro.h"

#include <cstddef>
#include <cstdint>
#include <functional>
#include <map>
#include <string>
#include <vector>

namespace SwanBridge {

/// One selectable value of a core option.
struct OptionValue
{
  std::string value; ///< Value string passed back to the core.
  std::string label; ///< Human readable label (falls back to value).
};

/// A core option as declared by the core (RETRO_ENVIRONMENT_SET_CORE_OPTIONS_V2).
struct Option
{
  std::string key;
  std::string desc;          ///< Short label (desc_categorized when categories are used).
  std::string info;          ///< Longer help text.
  std::string category;      ///< Category key, may be empty.
  std::vector<OptionValue> values;
  std::string defaultValue;
  bool visible = true;       ///< Updated by RETRO_ENVIRONMENT_SET_CORE_OPTIONS_DISPLAY.
};

struct OptionCategory
{
  std::string key;
  std::string desc;
  std::string info;
};

/// Everything the frontend side must provide.
class Host
{
public:
  virtual ~Host() = default;

  /// Directory searched for BIOS images (libretro "system" directory).
  virtual std::string systemDirectory() = 0;
  /// Directory for memory cards (libretro "save" directory).
  virtual std::string saveDirectory() = 0;
  /// Directory for caches such as the shader cache (libretro "core assets").
  virtual std::string assetsDirectory() = 0;

  /// A video frame. For hardware rendered frames, data == RETRO_HW_FRAME_BUFFER_VALID.
  /// For duplicated frames data == nullptr. Software frames are always XRGB8888
  /// (the bridge converts other pixel formats).
  virtual void videoFrame(const uint32_t* data, unsigned width, unsigned height, size_t pitchBytes) = 0;
  /// Interleaved stereo int16 samples.
  virtual void audioSamples(const int16_t* data, size_t frames) = 0;
  /// Called once per retro_run before the core reads input.
  virtual void pollInput() {}
  /// libretro input_state callback.
  virtual int16_t inputState(unsigned port, unsigned device, unsigned index, unsigned id) = 0;

  /// Log line from the core (already formatted, no trailing newline).
  virtual void log(retro_log_level level, const std::string& message) = 0;
  /// On screen message request.
  virtual void showMessage(const std::string& message, unsigned durationMs) { (void)message; (void)durationMs; }
  /// Rumble request.
  virtual bool setRumble(unsigned port, retro_rumble_effect effect, uint16_t strength)
  {
    (void)port; (void)effect; (void)strength;
    return false;
  }

  /// Hardware rendering: whether the host can give the core an OpenGL 3.2 core context.
  virtual bool supportsOpenGLCore() { return false; }
  /// Hardware rendering: the GL framebuffer object the core must draw into.
  virtual uintptr_t currentFramebuffer() { return 0; }
  /// Hardware rendering: GL function lookup.
  virtual retro_proc_address_t procAddress(const char* symbol) { (void)symbol; return nullptr; }

  /// Timing or geometry changed (fps, sample rate, base size, aspect ratio).
  virtual void avInfoChanged(const retro_system_av_info& info, bool timingChanged) { (void)info; (void)timingChanged; }

  /// Language reported to the core.
  virtual retro_language language() { return RETRO_LANGUAGE_ENGLISH; }
};

class LibretroCore
{
public:
  explicit LibretroCore(Host& host);
  ~LibretroCore();

  LibretroCore(const LibretroCore&) = delete;
  LibretroCore& operator=(const LibretroCore&) = delete;

  /// dlopen()s the core, resolves the API and calls retro_init().
  bool open(const std::string& libraryPath, std::string* error);

  /// Values to use for option keys *before* the core declares its options.
  /// Also used for "hidden" settings SwanStation reads with GET_VARIABLE but
  /// does not list as core options (e.g. swanstation_MemoryCards_Card1Type).
  void setOverride(const std::string& key, const std::string& value);

  bool loadGame(const std::string& path, std::string* error);
  void unloadGame();
  void close();

  void runFrame();
  void reset();

  // Save states.
  size_t serializeSize();
  bool serialize(std::vector<uint8_t>* out);
  bool unserialize(const void* data, size_t size);

  // Cheats.
  void cheatReset();
  void cheatSet(unsigned index, bool enabled, const std::string& code);

  // Controllers.
  void setControllerPortDevice(unsigned port, unsigned device);

  // Options.
  const std::vector<Option>& options() const { return m_options; }
  const std::vector<OptionCategory>& categories() const { return m_categories; }
  const Option* findOption(const std::string& key) const;
  std::string optionValue(const std::string& key) const;
  /// Changes an option; the core picks it up on the next frame.
  bool setOptionValue(const std::string& key, const std::string& value);

  // Discs (libretro disk control).
  bool hasDiskControl() const { return m_diskControl.get_num_images != nullptr; }
  unsigned diskCount() const;
  unsigned diskIndex() const;
  bool setDiskIndex(unsigned index);

  // Information.
  const retro_system_info& systemInfo() const { return m_systemInfo; }
  const retro_system_av_info& avInfo() const { return m_avInfo; }
  bool usesHardwareRendering() const { return m_hwRenderEnabled; }
  const retro_hw_render_callback& hwRender() const { return m_hwRender; }
  bool isGameLoaded() const { return m_gameLoaded; }

  /// Calls the core's context_reset once the host's GL context is current.
  void hardwareContextReady();
  /// Calls the core's context_destroy (GL context must be current).
  void hardwareContextDestroyed();

private:
  // libretro C callbacks (static trampolines to s_instance).
  static bool RETRO_CALLCONV EnvironmentCallback(unsigned cmd, void* data);
  static void RETRO_CALLCONV VideoRefreshCallback(const void* data, unsigned width, unsigned height, size_t pitch);
  static void RETRO_CALLCONV AudioSampleCallback(int16_t left, int16_t right);
  static size_t RETRO_CALLCONV AudioSampleBatchCallback(const int16_t* data, size_t frames);
  static void RETRO_CALLCONV InputPollCallback();
  static int16_t RETRO_CALLCONV InputStateCallback(unsigned port, unsigned device, unsigned index, unsigned id);
  static void RETRO_CALLCONV LogCallback(enum retro_log_level level, const char* fmt, ...);
  static bool RETRO_CALLCONV RumbleCallback(unsigned port, enum retro_rumble_effect effect, uint16_t strength);
  static uintptr_t RETRO_CALLCONV GetCurrentFramebufferCallback();
  static retro_proc_address_t RETRO_CALLCONV GetProcAddressCallback(const char* sym);

  bool environment(unsigned cmd, void* data);
  void videoRefresh(const void* data, unsigned width, unsigned height, size_t pitch);

  void setOptionsV2(const retro_core_options_v2* us, const retro_core_options_v2* local);
  void setOptionsV1(const retro_core_option_definition* us, const retro_core_option_definition* local);
  void setOptionsV0(const retro_variable* vars);
  void addOption(Option option);
  void updateOptionsDisplay();

  void* resolve(const char* name, std::string* error);

  Host& m_host;
  void* m_library = nullptr;
  bool m_initialized = false;
  bool m_gameLoaded = false;

  // Resolved core API.
  void (*m_retro_init)(void) = nullptr;
  void (*m_retro_deinit)(void) = nullptr;
  unsigned (*m_retro_api_version)(void) = nullptr;
  void (*m_retro_get_system_info)(retro_system_info*) = nullptr;
  void (*m_retro_get_system_av_info)(retro_system_av_info*) = nullptr;
  void (*m_retro_set_environment)(retro_environment_t) = nullptr;
  void (*m_retro_set_video_refresh)(retro_video_refresh_t) = nullptr;
  void (*m_retro_set_audio_sample)(retro_audio_sample_t) = nullptr;
  void (*m_retro_set_audio_sample_batch)(retro_audio_sample_batch_t) = nullptr;
  void (*m_retro_set_input_poll)(retro_input_poll_t) = nullptr;
  void (*m_retro_set_input_state)(retro_input_state_t) = nullptr;
  void (*m_retro_set_controller_port_device)(unsigned, unsigned) = nullptr;
  void (*m_retro_reset)(void) = nullptr;
  void (*m_retro_run)(void) = nullptr;
  size_t (*m_retro_serialize_size)(void) = nullptr;
  bool (*m_retro_serialize)(void*, size_t) = nullptr;
  bool (*m_retro_unserialize)(const void*, size_t) = nullptr;
  void (*m_retro_cheat_reset)(void) = nullptr;
  void (*m_retro_cheat_set)(unsigned, bool, const char*) = nullptr;
  bool (*m_retro_load_game)(const retro_game_info*) = nullptr;
  void (*m_retro_unload_game)(void) = nullptr;

  retro_system_info m_systemInfo = {};
  retro_system_av_info m_avInfo = {};
  retro_pixel_format m_pixelFormat = RETRO_PIXEL_FORMAT_0RGB1555;

  // Options.
  std::vector<Option> m_options;
  std::vector<OptionCategory> m_categories;
  std::map<std::string, std::string> m_values;     ///< key -> current value (options + overrides)
  std::map<std::string, std::string> m_overrides;  ///< user/host chosen values
  bool m_optionsDirty = true;
  retro_core_options_update_display_callback_t m_updateDisplayCallback = nullptr;

  // Directories; kept alive because the core may hold on to the pointers.
  std::string m_systemDirectory;
  std::string m_saveDirectory;
  std::string m_assetsDirectory;
  std::string m_gamePath;

  // Hardware rendering.
  retro_hw_render_callback m_hwRender = {};
  bool m_hwRenderEnabled = false;
  bool m_hwContextLive = false;

  // Disk control.
  retro_disk_control_ext_callback m_diskControl = {};

  // Scratch buffer for pixel format conversion.
  std::vector<uint32_t> m_convertBuffer;
};

} // namespace SwanBridge
