// SwanStation for OpenEmu
// Copyright (C) 2026 The SwanStation-OpenEmu-Core contributors
// SPDX-License-Identifier: GPL-3.0-or-later

#include "LibretroCore.hpp"

#include <dlfcn.h>

#include <algorithm>
#include <cstdarg>
#include <cstdio>
#include <cstring>

namespace SwanBridge {

static LibretroCore* s_instance = nullptr;

static std::string SafeString(const char* s)
{
  return s ? std::string(s) : std::string();
}

LibretroCore::LibretroCore(Host& host) : m_host(host) {}

LibretroCore::~LibretroCore()
{
  close();
}

void* LibretroCore::resolve(const char* name, std::string* error)
{
  void* sym = dlsym(m_library, name);
  if (!sym && error && error->empty())
    *error = std::string("Missing symbol in libretro core: ") + name;
  return sym;
}

bool LibretroCore::open(const std::string& libraryPath, std::string* error)
{
  if (s_instance && s_instance != this)
  {
    if (error)
      *error = "Another libretro core is already loaded in this process.";
    return false;
  }

  m_library = dlopen(libraryPath.c_str(), RTLD_NOW | RTLD_LOCAL);
  if (!m_library)
  {
    if (error)
      *error = std::string("Could not load libretro core: ") + SafeString(dlerror());
    return false;
  }

  std::string err;
#define RESOLVE(name) m_##name = reinterpret_cast<decltype(m_##name)>(resolve(#name, &err))
  RESOLVE(retro_init);
  RESOLVE(retro_deinit);
  RESOLVE(retro_api_version);
  RESOLVE(retro_get_system_info);
  RESOLVE(retro_get_system_av_info);
  RESOLVE(retro_set_environment);
  RESOLVE(retro_set_video_refresh);
  RESOLVE(retro_set_audio_sample);
  RESOLVE(retro_set_audio_sample_batch);
  RESOLVE(retro_set_input_poll);
  RESOLVE(retro_set_input_state);
  RESOLVE(retro_set_controller_port_device);
  RESOLVE(retro_reset);
  RESOLVE(retro_run);
  RESOLVE(retro_serialize_size);
  RESOLVE(retro_serialize);
  RESOLVE(retro_unserialize);
  RESOLVE(retro_cheat_reset);
  RESOLVE(retro_cheat_set);
  RESOLVE(retro_load_game);
  RESOLVE(retro_unload_game);
#undef RESOLVE

  if (!err.empty())
  {
    if (error)
      *error = err;
    dlclose(m_library);
    m_library = nullptr;
    return false;
  }

  if (m_retro_api_version() != RETRO_API_VERSION)
  {
    if (error)
      *error = "Unsupported libretro API version.";
    dlclose(m_library);
    m_library = nullptr;
    return false;
  }

  s_instance = this;

  m_systemDirectory = m_host.systemDirectory();
  m_saveDirectory = m_host.saveDirectory();
  m_assetsDirectory = m_host.assetsDirectory();

  m_retro_get_system_info(&m_systemInfo);

  // The core declares its options from retro_set_environment().
  m_retro_set_environment(&EnvironmentCallback);
  m_retro_set_video_refresh(&VideoRefreshCallback);
  m_retro_set_audio_sample(&AudioSampleCallback);
  m_retro_set_audio_sample_batch(&AudioSampleBatchCallback);
  m_retro_set_input_poll(&InputPollCallback);
  m_retro_set_input_state(&InputStateCallback);

  m_retro_init();
  m_initialized = true;
  return true;
}

void LibretroCore::setOverride(const std::string& key, const std::string& value)
{
  m_overrides[key] = value;
  m_values[key] = value;
  m_optionsDirty = true;
}

bool LibretroCore::loadGame(const std::string& path, std::string* error)
{
  if (!m_initialized)
  {
    if (error)
      *error = "Core is not initialized.";
    return false;
  }

  m_gamePath = path;
  retro_game_info info = {};
  info.path = m_gamePath.c_str();
  // SwanStation sets need_fullpath, so no data is passed.
  // An empty path boots the console without a disc (BIOS menu).

  if (!m_retro_load_game(m_gamePath.empty() ? nullptr : &info))
  {
    if (error)
      *error = "The libretro core could not load the game.";
    return false;
  }

  m_gameLoaded = true;
  m_retro_get_system_av_info(&m_avInfo);
  return true;
}

void LibretroCore::unloadGame()
{
  if (m_gameLoaded)
  {
    m_retro_unload_game();
    m_gameLoaded = false;
  }
}

void LibretroCore::close()
{
  unloadGame();
  if (m_initialized)
  {
    m_retro_deinit();
    m_initialized = false;
  }
  if (m_library)
  {
    dlclose(m_library);
    m_library = nullptr;
  }
  if (s_instance == this)
    s_instance = nullptr;
}

void LibretroCore::runFrame()
{
  if (m_gameLoaded)
    m_retro_run();
}

void LibretroCore::reset()
{
  if (m_gameLoaded)
    m_retro_reset();
}

size_t LibretroCore::serializeSize()
{
  return m_gameLoaded ? m_retro_serialize_size() : 0;
}

bool LibretroCore::serialize(std::vector<uint8_t>* out)
{
  const size_t size = serializeSize();
  if (size == 0)
    return false;
  out->resize(size);
  return m_retro_serialize(out->data(), out->size());
}

bool LibretroCore::unserialize(const void* data, size_t size)
{
  return m_gameLoaded && m_retro_unserialize(data, size);
}

void LibretroCore::cheatReset()
{
  if (m_gameLoaded)
    m_retro_cheat_reset();
}

void LibretroCore::cheatSet(unsigned index, bool enabled, const std::string& code)
{
  if (m_gameLoaded)
    m_retro_cheat_set(index, enabled, code.c_str());
}

void LibretroCore::setControllerPortDevice(unsigned port, unsigned device)
{
  if (m_initialized)
    m_retro_set_controller_port_device(port, device);
}

const Option* LibretroCore::findOption(const std::string& key) const
{
  for (const Option& opt : m_options)
  {
    if (opt.key == key)
      return &opt;
  }
  return nullptr;
}

std::string LibretroCore::optionValue(const std::string& key) const
{
  auto it = m_values.find(key);
  return (it != m_values.end()) ? it->second : std::string();
}

bool LibretroCore::setOptionValue(const std::string& key, const std::string& value)
{
  const Option* opt = findOption(key);
  if (opt)
  {
    const bool valid = std::any_of(opt->values.begin(), opt->values.end(),
                                   [&value](const OptionValue& v) { return v.value == value; });
    if (!valid)
      return false;
  }

  m_overrides[key] = value;
  if (m_values[key] != value)
  {
    m_values[key] = value;
    m_optionsDirty = true;
  }
  updateOptionsDisplay();
  return true;
}

unsigned LibretroCore::diskCount() const
{
  return m_diskControl.get_num_images ? m_diskControl.get_num_images() : 0;
}

unsigned LibretroCore::diskIndex() const
{
  return m_diskControl.get_image_index ? m_diskControl.get_image_index() : 0;
}

bool LibretroCore::setDiskIndex(unsigned index)
{
  if (!m_diskControl.set_eject_state || !m_diskControl.set_image_index)
    return false;
  if (index >= diskCount())
    return false;
  // libretro protocol: open the tray, swap, close the tray.
  if (!m_diskControl.set_eject_state(true))
    return false;
  const bool ok = m_diskControl.set_image_index(index);
  m_diskControl.set_eject_state(false);
  return ok;
}

void LibretroCore::hardwareContextReady()
{
  if (m_hwRenderEnabled && !m_hwContextLive && m_hwRender.context_reset)
  {
    m_hwContextLive = true;
    m_hwRender.context_reset();
  }
}

void LibretroCore::hardwareContextDestroyed()
{
  if (m_hwRenderEnabled && m_hwContextLive && m_hwRender.context_destroy)
  {
    m_hwRender.context_destroy();
    m_hwContextLive = false;
  }
}

//------------------------------------------------------------------------------
// Options
//------------------------------------------------------------------------------

void LibretroCore::addOption(Option option)
{
  if (option.defaultValue.empty() && !option.values.empty())
    option.defaultValue = option.values.front().value;

  // A value chosen before the core declared the option wins, if it is valid.
  std::string current = option.defaultValue;
  auto ov = m_overrides.find(option.key);
  if (ov != m_overrides.end())
  {
    const bool valid = std::any_of(option.values.begin(), option.values.end(),
                                   [&ov](const OptionValue& v) { return v.value == ov->second; });
    if (valid)
      current = ov->second;
  }
  m_values[option.key] = current;

  for (Option& existing : m_options)
  {
    if (existing.key == option.key)
    {
      existing = std::move(option);
      return;
    }
  }
  m_options.push_back(std::move(option));
}

void LibretroCore::setOptionsV2(const retro_core_options_v2* us, const retro_core_options_v2* local)
{
  m_options.clear();
  m_categories.clear();
  if (!us)
    return;

  auto localCategory = [local](const char* key) -> const retro_core_option_v2_category* {
    if (!local || !local->categories)
      return nullptr;
    for (const retro_core_option_v2_category* c = local->categories; c->key; c++)
    {
      if (std::strcmp(c->key, key) == 0)
        return c;
    }
    return nullptr;
  };
  auto localDefinition = [local](const char* key) -> const retro_core_option_v2_definition* {
    if (!local || !local->definitions)
      return nullptr;
    for (const retro_core_option_v2_definition* d = local->definitions; d->key; d++)
    {
      if (std::strcmp(d->key, key) == 0)
        return d;
    }
    return nullptr;
  };

  if (us->categories)
  {
    for (const retro_core_option_v2_category* c = us->categories; c->key; c++)
    {
      const retro_core_option_v2_category* lc = localCategory(c->key);
      OptionCategory cat;
      cat.key = c->key;
      cat.desc = SafeString((lc && lc->desc) ? lc->desc : c->desc);
      cat.info = SafeString((lc && lc->info) ? lc->info : c->info);
      m_categories.push_back(std::move(cat));
    }
  }

  for (const retro_core_option_v2_definition* d = us->definitions; d && d->key; d++)
  {
    const retro_core_option_v2_definition* ld = localDefinition(d->key);
    Option opt;
    opt.key = d->key;
    opt.category = SafeString(d->category_key);
    const char* desc = (!opt.category.empty() && d->desc_categorized) ? d->desc_categorized : d->desc;
    const char* info = (!opt.category.empty() && d->info_categorized) ? d->info_categorized : d->info;
    if (ld)
    {
      const char* ldesc = (!opt.category.empty() && ld->desc_categorized) ? ld->desc_categorized : ld->desc;
      const char* linfo = (!opt.category.empty() && ld->info_categorized) ? ld->info_categorized : ld->info;
      if (ldesc)
        desc = ldesc;
      if (linfo)
        info = linfo;
    }
    opt.desc = SafeString(desc);
    opt.info = SafeString(info);
    for (size_t i = 0; i < RETRO_NUM_CORE_OPTION_VALUES_MAX && d->values[i].value; i++)
    {
      OptionValue v;
      v.value = d->values[i].value;
      const char* label = d->values[i].label;
      if (ld)
      {
        for (size_t j = 0; j < RETRO_NUM_CORE_OPTION_VALUES_MAX && ld->values[j].value; j++)
        {
          if (std::strcmp(ld->values[j].value, d->values[i].value) == 0 && ld->values[j].label)
          {
            label = ld->values[j].label;
            break;
          }
        }
      }
      v.label = label ? label : v.value;
      opt.values.push_back(std::move(v));
    }
    opt.defaultValue = SafeString(d->default_value);
    addOption(std::move(opt));
  }
  m_optionsDirty = true;
}

void LibretroCore::setOptionsV1(const retro_core_option_definition* us, const retro_core_option_definition* local)
{
  m_options.clear();
  m_categories.clear();
  for (const retro_core_option_definition* d = us; d && d->key; d++)
  {
    const retro_core_option_definition* ld = nullptr;
    for (const retro_core_option_definition* l = local; l && l->key; l++)
    {
      if (std::strcmp(l->key, d->key) == 0)
      {
        ld = l;
        break;
      }
    }
    Option opt;
    opt.key = d->key;
    opt.desc = SafeString((ld && ld->desc) ? ld->desc : d->desc);
    opt.info = SafeString((ld && ld->info) ? ld->info : d->info);
    for (size_t i = 0; i < RETRO_NUM_CORE_OPTION_VALUES_MAX && d->values[i].value; i++)
      opt.values.push_back({d->values[i].value, d->values[i].label ? d->values[i].label : d->values[i].value});
    opt.defaultValue = SafeString(d->default_value);
    addOption(std::move(opt));
  }
  m_optionsDirty = true;
}

void LibretroCore::setOptionsV0(const retro_variable* vars)
{
  // Legacy format: "Description; value1|value2|value3", first value is the default.
  m_options.clear();
  m_categories.clear();
  for (const retro_variable* v = vars; v && v->key; v++)
  {
    Option opt;
    opt.key = v->key;
    std::string spec = SafeString(v->value);
    const size_t semi = spec.find("; ");
    if (semi != std::string::npos)
    {
      opt.desc = spec.substr(0, semi);
      std::string list = spec.substr(semi + 2);
      size_t start = 0;
      while (start <= list.size())
      {
        const size_t bar = list.find('|', start);
        std::string val = list.substr(start, bar == std::string::npos ? std::string::npos : bar - start);
        opt.values.push_back({val, val});
        if (bar == std::string::npos)
          break;
        start = bar + 1;
      }
    }
    addOption(std::move(opt));
  }
  m_optionsDirty = true;
}

void LibretroCore::updateOptionsDisplay()
{
  if (m_updateDisplayCallback)
    m_updateDisplayCallback();
}

//------------------------------------------------------------------------------
// Environment
//------------------------------------------------------------------------------

bool LibretroCore::environment(unsigned cmd, void* data)
{
  // Strip the experimental/private flags.
  const unsigned base = cmd & ~(RETRO_ENVIRONMENT_EXPERIMENTAL | RETRO_ENVIRONMENT_PRIVATE);

  switch (base)
  {
    case RETRO_ENVIRONMENT_GET_SYSTEM_DIRECTORY:
      *static_cast<const char**>(data) = m_systemDirectory.empty() ? nullptr : m_systemDirectory.c_str();
      return !m_systemDirectory.empty();

    case RETRO_ENVIRONMENT_GET_SAVE_DIRECTORY:
      *static_cast<const char**>(data) = m_saveDirectory.empty() ? nullptr : m_saveDirectory.c_str();
      return !m_saveDirectory.empty();

    case RETRO_ENVIRONMENT_GET_CORE_ASSETS_DIRECTORY:
      *static_cast<const char**>(data) = m_assetsDirectory.empty() ? nullptr : m_assetsDirectory.c_str();
      return !m_assetsDirectory.empty();

    case RETRO_ENVIRONMENT_SET_PIXEL_FORMAT:
    {
      const retro_pixel_format fmt = *static_cast<const retro_pixel_format*>(data);
      if (fmt != RETRO_PIXEL_FORMAT_0RGB1555 && fmt != RETRO_PIXEL_FORMAT_RGB565 && fmt != RETRO_PIXEL_FORMAT_XRGB8888)
        return false;
      m_pixelFormat = fmt;
      return true;
    }

    case RETRO_ENVIRONMENT_GET_LOG_INTERFACE:
      static_cast<retro_log_callback*>(data)->log = &LogCallback;
      return true;

    case RETRO_ENVIRONMENT_GET_LANGUAGE:
      *static_cast<unsigned*>(data) = m_host.language();
      return true;

    case RETRO_ENVIRONMENT_GET_CORE_OPTIONS_VERSION:
      *static_cast<unsigned*>(data) = 2;
      return true;

    case RETRO_ENVIRONMENT_SET_CORE_OPTIONS_V2:
      setOptionsV2(static_cast<const retro_core_options_v2*>(data), nullptr);
      return true;

    case RETRO_ENVIRONMENT_SET_CORE_OPTIONS_V2_INTL:
    {
      const auto* intl = static_cast<const retro_core_options_v2_intl*>(data);
      setOptionsV2(intl->us, intl->local);
      return true;
    }

    case RETRO_ENVIRONMENT_SET_CORE_OPTIONS:
      setOptionsV1(static_cast<const retro_core_option_definition*>(data), nullptr);
      return true;

    case RETRO_ENVIRONMENT_SET_CORE_OPTIONS_INTL:
    {
      const auto* intl = static_cast<const retro_core_options_intl*>(data);
      setOptionsV1(intl->us, intl->local);
      return true;
    }

    case RETRO_ENVIRONMENT_SET_VARIABLES:
      setOptionsV0(static_cast<const retro_variable*>(data));
      return true;

    case RETRO_ENVIRONMENT_GET_VARIABLE:
    {
      retro_variable* var = static_cast<retro_variable*>(data);
      if (!var || !var->key)
        return false;
      auto it = m_values.find(var->key);
      if (it == m_values.end())
      {
        var->value = nullptr;
        return false;
      }
      var->value = it->second.c_str();
      return true;
    }

    case RETRO_ENVIRONMENT_GET_VARIABLE_UPDATE:
      *static_cast<bool*>(data) = m_optionsDirty;
      m_optionsDirty = false;
      return true;

    case RETRO_ENVIRONMENT_SET_CORE_OPTIONS_DISPLAY:
    {
      const auto* display = static_cast<const retro_core_option_display*>(data);
      if (!display || !display->key)
        return false;
      for (Option& opt : m_options)
      {
        if (opt.key == display->key)
        {
          opt.visible = display->visible;
          return true;
        }
      }
      return false;
    }

    case RETRO_ENVIRONMENT_SET_CORE_OPTIONS_UPDATE_DISPLAY_CALLBACK:
    {
      const auto* cb = static_cast<const retro_core_options_update_display_callback*>(data);
      m_updateDisplayCallback = cb ? cb->callback : nullptr;
      return true;
    }

    case RETRO_ENVIRONMENT_SET_SUPPORT_NO_GAME:
    case RETRO_ENVIRONMENT_SET_INPUT_DESCRIPTORS:
    case RETRO_ENVIRONMENT_SET_CONTROLLER_INFO:
      return true;

    case RETRO_ENVIRONMENT_GET_INPUT_BITMASKS:
      return true;

    case RETRO_ENVIRONMENT_GET_RUMBLE_INTERFACE:
      static_cast<retro_rumble_interface*>(data)->set_rumble_state = &RumbleCallback;
      return true;

    case RETRO_ENVIRONMENT_SET_MESSAGE:
    {
      const auto* msg = static_cast<const retro_message*>(data);
      if (msg && msg->msg)
        m_host.showMessage(msg->msg, static_cast<unsigned>(msg->frames * 1000 / 60));
      return true;
    }

    case RETRO_ENVIRONMENT_SET_MESSAGE_EXT:
    {
      const auto* msg = static_cast<const retro_message_ext*>(data);
      if (!msg || !msg->msg)
        return true;
      if (msg->target == RETRO_MESSAGE_TARGET_LOG)
        m_host.log(static_cast<retro_log_level>(msg->level), msg->msg);
      else
        m_host.showMessage(msg->msg, msg->duration);
      return true;
    }

    case RETRO_ENVIRONMENT_GET_MESSAGE_INTERFACE_VERSION:
      *static_cast<unsigned*>(data) = 1;
      return true;

    case RETRO_ENVIRONMENT_GET_AUDIO_VIDEO_ENABLE:
      // bit 0: video, bit 1: audio
      *static_cast<int*>(data) = 3;
      return true;

    case RETRO_ENVIRONMENT_GET_SAVESTATE_CONTEXT:
      *static_cast<int*>(data) = RETRO_SAVESTATE_CONTEXT_NORMAL;
      return true;

    case RETRO_ENVIRONMENT_GET_CURRENT_SOFTWARE_FRAMEBUFFER:
      return false;

    case RETRO_ENVIRONMENT_SET_SYSTEM_AV_INFO:
    {
      const auto* info = static_cast<const retro_system_av_info*>(data);
      const bool timingChanged = info->timing.fps != m_avInfo.timing.fps ||
                                 info->timing.sample_rate != m_avInfo.timing.sample_rate;
      m_avInfo = *info;
      m_host.avInfoChanged(m_avInfo, timingChanged);
      return true;
    }

    case RETRO_ENVIRONMENT_SET_GEOMETRY:
    {
      const auto* geom = static_cast<const retro_game_geometry*>(data);
      m_avInfo.geometry.base_width = geom->base_width;
      m_avInfo.geometry.base_height = geom->base_height;
      m_avInfo.geometry.aspect_ratio = geom->aspect_ratio;
      m_host.avInfoChanged(m_avInfo, false);
      return true;
    }

    case RETRO_ENVIRONMENT_GET_PREFERRED_HW_RENDER:
      *static_cast<unsigned*>(data) = m_host.supportsOpenGLCore() ? RETRO_HW_CONTEXT_OPENGL_CORE : RETRO_HW_CONTEXT_NONE;
      return m_host.supportsOpenGLCore();

    case RETRO_ENVIRONMENT_SET_HW_RENDER:
    {
      auto* cb = static_cast<retro_hw_render_callback*>(data);
      const bool isGL = cb->context_type == RETRO_HW_CONTEXT_OPENGL_CORE || cb->context_type == RETRO_HW_CONTEXT_OPENGL;
      if (!isGL || !m_host.supportsOpenGLCore())
        return false;
      cb->get_current_framebuffer = &GetCurrentFramebufferCallback;
      cb->get_proc_address = &GetProcAddressCallback;
      m_hwRender = *cb;
      m_hwRenderEnabled = true;
      return true;
    }

    case RETRO_ENVIRONMENT_GET_HW_RENDER_INTERFACE:
    case RETRO_ENVIRONMENT_SET_HW_RENDER_CONTEXT_NEGOTIATION_INTERFACE:
    case RETRO_ENVIRONMENT_GET_HW_RENDER_CONTEXT_NEGOTIATION_INTERFACE_SUPPORT:
      return false;

    case RETRO_ENVIRONMENT_GET_DISK_CONTROL_INTERFACE_VERSION:
      *static_cast<unsigned*>(data) = 1;
      return true;

    case RETRO_ENVIRONMENT_SET_DISK_CONTROL_INTERFACE:
      m_diskControl = {};
      std::memcpy(&m_diskControl, data, sizeof(retro_disk_control_callback));
      return true;

    case RETRO_ENVIRONMENT_SET_DISK_CONTROL_EXT_INTERFACE:
      m_diskControl = *static_cast<const retro_disk_control_ext_callback*>(data);
      return true;

    default:
      return false;
  }
}

void LibretroCore::videoRefresh(const void* data, unsigned width, unsigned height, size_t pitch)
{
  if (!data || data == RETRO_HW_FRAME_BUFFER_VALID)
  {
    m_host.videoFrame(static_cast<const uint32_t*>(data), width, height, pitch);
    return;
  }

  if (m_pixelFormat == RETRO_PIXEL_FORMAT_XRGB8888)
  {
    m_host.videoFrame(static_cast<const uint32_t*>(data), width, height, pitch);
    return;
  }

  // Convert 16-bit formats to XRGB8888 so the host only handles one format.
  m_convertBuffer.resize(static_cast<size_t>(width) * height);
  for (unsigned y = 0; y < height; y++)
  {
    const uint16_t* src = reinterpret_cast<const uint16_t*>(static_cast<const uint8_t*>(data) + y * pitch);
    uint32_t* dst = m_convertBuffer.data() + static_cast<size_t>(y) * width;
    if (m_pixelFormat == RETRO_PIXEL_FORMAT_RGB565)
    {
      for (unsigned x = 0; x < width; x++)
      {
        const uint32_t p = src[x];
        const uint32_t r = (p >> 11) & 0x1F, g = (p >> 5) & 0x3F, b = p & 0x1F;
        dst[x] = 0xFF000000u | (((r << 3) | (r >> 2)) << 16) | (((g << 2) | (g >> 4)) << 8) | ((b << 3) | (b >> 2));
      }
    }
    else
    {
      for (unsigned x = 0; x < width; x++)
      {
        const uint32_t p = src[x];
        const uint32_t r = (p >> 10) & 0x1F, g = (p >> 5) & 0x1F, b = p & 0x1F;
        dst[x] = 0xFF000000u | (((r << 3) | (r >> 2)) << 16) | (((g << 3) | (g >> 2)) << 8) | ((b << 3) | (b >> 2));
      }
    }
  }
  m_host.videoFrame(m_convertBuffer.data(), width, height, static_cast<size_t>(width) * 4);
}

//------------------------------------------------------------------------------
// Trampolines
//------------------------------------------------------------------------------

bool RETRO_CALLCONV LibretroCore::EnvironmentCallback(unsigned cmd, void* data)
{
  return s_instance ? s_instance->environment(cmd, data) : false;
}

void RETRO_CALLCONV LibretroCore::VideoRefreshCallback(const void* data, unsigned width, unsigned height, size_t pitch)
{
  if (s_instance)
    s_instance->videoRefresh(data, width, height, pitch);
}

void RETRO_CALLCONV LibretroCore::AudioSampleCallback(int16_t left, int16_t right)
{
  if (s_instance)
  {
    const int16_t frame[2] = {left, right};
    s_instance->m_host.audioSamples(frame, 1);
  }
}

size_t RETRO_CALLCONV LibretroCore::AudioSampleBatchCallback(const int16_t* data, size_t frames)
{
  if (s_instance)
    s_instance->m_host.audioSamples(data, frames);
  return frames;
}

void RETRO_CALLCONV LibretroCore::InputPollCallback()
{
  if (s_instance)
    s_instance->m_host.pollInput();
}

int16_t RETRO_CALLCONV LibretroCore::InputStateCallback(unsigned port, unsigned device, unsigned index, unsigned id)
{
  return s_instance ? s_instance->m_host.inputState(port, device, index, id) : 0;
}

void RETRO_CALLCONV LibretroCore::LogCallback(enum retro_log_level level, const char* fmt, ...)
{
  if (!s_instance || !fmt)
    return;
  char buffer[2048];
  va_list ap;
  va_start(ap, fmt);
  std::vsnprintf(buffer, sizeof(buffer), fmt, ap);
  va_end(ap);
  std::string line(buffer);
  while (!line.empty() && (line.back() == '\n' || line.back() == '\r'))
    line.pop_back();
  s_instance->m_host.log(level, line);
}

bool RETRO_CALLCONV LibretroCore::RumbleCallback(unsigned port, enum retro_rumble_effect effect, uint16_t strength)
{
  return s_instance ? s_instance->m_host.setRumble(port, effect, strength) : false;
}

uintptr_t RETRO_CALLCONV LibretroCore::GetCurrentFramebufferCallback()
{
  return s_instance ? s_instance->m_host.currentFramebuffer() : 0;
}

retro_proc_address_t RETRO_CALLCONV LibretroCore::GetProcAddressCallback(const char* sym)
{
  return s_instance ? s_instance->m_host.procAddress(sym) : nullptr;
}

} // namespace SwanBridge
