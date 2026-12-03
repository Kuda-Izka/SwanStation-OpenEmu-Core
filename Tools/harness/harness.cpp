// SwanStation for OpenEmu - headless test harness
// SPDX-License-Identifier: GPL-3.0-or-later
//
// Drives LibretroCore exactly like the OpenEmu game core does, without
// OpenEmu. Used to test the bridge on Linux/macOS from the command line.
//
// Usage: harness <core library> <work dir> [game path|-] [frames] [option=value ...]
//   Writes <work dir>/frame.ppm with the last video frame and prints a report.

#include "LibretroCore.hpp"

#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <string>
#include <sys/stat.h>
#include <vector>

using namespace SwanBridge;

class HarnessHost final : public Host
{
public:
  explicit HarnessHost(std::string dir) : m_dir(std::move(dir))
  {
    mkdir((m_dir + "/bios").c_str(), 0755);
    mkdir((m_dir + "/saves").c_str(), 0755);
    mkdir((m_dir + "/cache").c_str(), 0755);
  }

  std::string systemDirectory() override { return m_dir + "/bios"; }
  std::string saveDirectory() override { return m_dir + "/saves"; }
  std::string assetsDirectory() override { return m_dir + "/cache"; }

  void videoFrame(const uint32_t* data, unsigned width, unsigned height, size_t pitch) override
  {
    videoCalls++;
    if (!data)
    {
      dupFrames++;
      return;
    }
    if (data == RETRO_HW_FRAME_BUFFER_VALID)
      return;
    m_width = width;
    m_height = height;
    m_pixels.resize(static_cast<size_t>(width) * height);
    for (unsigned y = 0; y < height; y++)
      std::memcpy(&m_pixels[static_cast<size_t>(y) * width], reinterpret_cast<const uint8_t*>(data) + y * pitch,
                  width * 4);
  }

  void audioSamples(const int16_t* data, size_t frames) override
  {
    audioFrames += frames;
    for (size_t i = 0; i < frames * 2; i++)
    {
      if (data[i] != 0)
        nonSilentSamples++;
    }
  }

  int16_t inputState(unsigned port, unsigned device, unsigned index, unsigned id) override
  {
    (void)index;
    inputQueries++;
    if (port == 0 && device == RETRO_DEVICE_JOYPAD && id == RETRO_DEVICE_ID_JOYPAD_MASK)
      return static_cast<int16_t>(buttons);
    if (port == 0 && device == RETRO_DEVICE_JOYPAD && id < 16)
      return (buttons >> id) & 1;
    return 0;
  }

  void log(retro_log_level level, const std::string& message) override
  {
    if (level >= RETRO_LOG_WARN || verbose)
      std::fprintf(stderr, "[core %d] %s\n", static_cast<int>(level), message.c_str());
  }

  void showMessage(const std::string& message, unsigned durationMs) override
  {
    std::fprintf(stderr, "[osd %ums] %s\n", durationMs, message.c_str());
  }

  void avInfoChanged(const retro_system_av_info& info, bool timingChanged) override
  {
    std::fprintf(stderr, "[av] %ux%u aspect %.4f fps %.4f rate %.1f%s\n", info.geometry.base_width,
                 info.geometry.base_height, info.geometry.aspect_ratio, info.timing.fps, info.timing.sample_rate,
                 timingChanged ? " (timing changed)" : "");
  }

  bool writePPM(const std::string& path) const
  {
    if (m_pixels.empty())
      return false;
    FILE* f = std::fopen(path.c_str(), "wb");
    if (!f)
      return false;
    std::fprintf(f, "P6\n%u %u\n255\n", m_width, m_height);
    for (uint32_t p : m_pixels)
    {
      const unsigned char rgb[3] = {static_cast<unsigned char>(p >> 16), static_cast<unsigned char>(p >> 8),
                                    static_cast<unsigned char>(p)};
      std::fwrite(rgb, 1, 3, f);
    }
    std::fclose(f);
    return true;
  }

  size_t nonBlackPixels() const
  {
    size_t n = 0;
    for (uint32_t p : m_pixels)
      n += (p & 0xFFFFFF) != 0;
    return n;
  }

  unsigned width() const { return m_width; }
  unsigned height() const { return m_height; }

  uint64_t videoCalls = 0, dupFrames = 0, audioFrames = 0, nonSilentSamples = 0, inputQueries = 0;
  uint16_t buttons = 0;
  bool verbose = std::getenv("HARNESS_VERBOSE") != nullptr;

private:
  std::string m_dir;
  std::vector<uint32_t> m_pixels;
  unsigned m_width = 0, m_height = 0;
};

static int Fail(const char* what, const std::string& detail)
{
  std::fprintf(stderr, "FAIL: %s: %s\n", what, detail.c_str());
  return 1;
}

int main(int argc, char** argv)
{
  if (argc < 3)
  {
    std::fprintf(stderr, "usage: %s <core> <workdir> [game|-] [frames] [key=value ...]\n", argv[0]);
    return 2;
  }
  const std::string corePath = argv[1];
  const std::string workDir = argv[2];
  const std::string game = (argc > 3 && std::strcmp(argv[3], "-") != 0) ? argv[3] : "";
  const int frames = argc > 4 ? std::atoi(argv[4]) : 300;

  mkdir(workDir.c_str(), 0755);
  HarnessHost host(workDir);
  LibretroCore core(host);

  // Same defaults the OpenEmu plugin uses.
  core.setOverride("swanstation_GPU_Renderer", "Software");
  core.setOverride("swanstation_MemoryCards_Card1Type", "PerGameTitle");
  core.setOverride("swanstation_MemoryCards_Card2Type", "PerGameTitle");
  for (int i = 5; i < argc; i++)
  {
    std::string kv = argv[i];
    const size_t eq = kv.find('=');
    if (eq != std::string::npos)
      core.setOverride(kv.substr(0, eq), kv.substr(eq + 1));
  }

  std::string error;
  if (!core.open(corePath, &error))
    return Fail("open", error);

  std::printf("core: %s %s\n", core.systemInfo().library_name, core.systemInfo().library_version);
  std::printf("options: %zu in %zu categories\n", core.options().size(), core.categories().size());
  std::printf("renderer option: %s\n", core.optionValue("swanstation_GPU_Renderer").c_str());

  // Same controller setup as the plug-in: DualShock in ports 1 and 2.
  const unsigned dualshock = RETRO_DEVICE_SUBCLASS(RETRO_DEVICE_ANALOG, 0);
  core.setControllerPortDevice(0, dualshock);
  core.setControllerPortDevice(1, dualshock);

  if (!core.loadGame(game, &error))
    return Fail("loadGame", error);

  const retro_system_av_info& av = core.avInfo();
  std::printf("av: %ux%u (max %ux%u) aspect %.4f fps %.4f rate %.1f\n", av.geometry.base_width,
              av.geometry.base_height, av.geometry.max_width, av.geometry.max_height, av.geometry.aspect_ratio,
              av.timing.fps, av.timing.sample_rate);
  std::printf("disk control: %s, %u disc(s)\n", core.hasDiskControl() ? "yes" : "no", core.diskCount());

  for (int i = 0; i < frames; i++)
  {
    // Tap START for a few frames in the middle, to exercise input.
    host.buttons = (i > frames / 2 && i < frames / 2 + 5) ? (1u << RETRO_DEVICE_ID_JOYPAD_START) : 0;
    core.runFrame();
  }

  std::printf("frames run: %d, video calls: %llu (dup %llu), last frame %ux%u, non-black pixels %zu\n", frames,
              static_cast<unsigned long long>(host.videoCalls), static_cast<unsigned long long>(host.dupFrames),
              host.width(), host.height(), host.nonBlackPixels());
  std::printf("audio frames: %llu (expected ~%.0f), non-silent samples %llu, input queries %llu\n",
              static_cast<unsigned long long>(host.audioFrames), frames * av.timing.sample_rate / av.timing.fps,
              static_cast<unsigned long long>(host.nonSilentSamples),
              static_cast<unsigned long long>(host.inputQueries));

  // Save state round trip.
  std::vector<uint8_t> state;
  if (!core.serialize(&state))
    return Fail("serialize", "returned false");
  for (int i = 0; i < 30; i++)
    core.runFrame();
  if (!core.unserialize(state.data(), state.size()))
    return Fail("unserialize", "returned false");
  std::vector<uint8_t> state2;
  core.serialize(&state2);
  std::printf("save state: %zu bytes, round trip %s\n", state.size(),
              (state.size() == state2.size()) ? "ok" : "size mismatch");

  // Option change at runtime.
  if (!core.setOptionValue("swanstation_CPU_Overclock", "200"))
    std::printf("option change: swanstation_CPU_Overclock=200 rejected\n");
  for (int i = 0; i < 10; i++)
    core.runFrame();

  core.reset();
  for (int i = 0; i < 10; i++)
    core.runFrame();

  if (core.diskCount() > 1)
  {
    const bool switched = core.setDiskIndex(1);
    for (int i = 0; i < 10; i++)
      core.runFrame();
    std::printf("disc switch to 2: %s (now disc %u of %u)\n", switched ? "ok" : "failed", core.diskIndex() + 1,
                core.diskCount());
  }

  const std::string ppm = workDir + "/frame.ppm";
  std::printf("screenshot: %s\n", host.writePPM(ppm) ? ppm.c_str() : "(no frame)");

  core.close();
  std::printf("OK\n");
  return 0;
}
