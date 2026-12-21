// camera-helper: tethered camera control for OpenLens through libgphoto2
// (LGPL, gphoto.org — Canon EOS, Nikon DSLRs, Sony and hundreds more over
// PTP/USB). A process of its own so a hang or crash inside camera I/O can
// never freeze OpenLens; the app restarts it. Architecture and protocol
// follow open-photo-booth's camera-helper (MIT,
// github.com/robert-schmidt/open-photo-booth); this implementation is
// OpenLens's own — notably, shoot() fetches EVERY file a capture produces
// (the RAW matters here, not just a booth JPEG).
//
// Commands come in on stdin, one per line: "<id> <op> [arg]".
//   list              cameras plugged in: {"cameras":[{"id","name"}]}
//   open <id>         start a session (id is "gphoto:<model>")
//   close             end the session
//   live 1|0          live view on/off; frames stream out as they arrive
//   focus             drive autofocus once (Canon/Nikon "autofocusdrive")
//   props             settings: {"props":[{"key","value","writable","options":[…]}]}
//   set <key> <idx>   change a setting to options[idx]
//   shoot             fire the shutter: {"files":["…"]} — every file, saved in --dir
// Replies carry the command's id with "ok":true/false (+ "error", "message").
// Output framing (stdout): 4-byte big-endian length, a kind byte
// (0 = JSON, 1 = a live-view JPEG), then the payload. Events without an id:
// {"event":"lost"} when the open camera goes away.
//
// Usage: camera-helper [--dir <folder for photos>]
//        camera-helper probe     plain-text self-test of the first camera found
//
// macOS's own camera service (ptpcamerad) grabs every camera that is plugged
// in; open() ends it when the camera can't be had otherwise (the approach
// gphoto2's documentation gives). macOS restarts the service when needed.

#define Camera GPCamera
#include <gphoto2/gphoto2.h>
#undef Camera

#include <algorithm>
#include <cctype>
#include <chrono>
#include <cstdint>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <deque>
#include <filesystem>
#include <iostream>
#include <mutex>
#include <sstream>
#include <string>
#include <thread>
#include <vector>

#include <mach-o/dyld.h>
#include <unistd.h>

namespace fs = std::filesystem;
using Clock = std::chrono::steady_clock;

// ---------------------------------------------------------------- output ---
static FILE* out = stdout;
static bool probing = false;

static void emit(uint8_t kind, const void* data, size_t n) {
  const uint8_t head[5] = {uint8_t(n >> 24), uint8_t(n >> 16), uint8_t(n >> 8), uint8_t(n), kind};
  fwrite(head, 1, 5, out);
  fwrite(data, 1, n, out);
  fflush(out);
}
static std::string quote(const std::string& s) {
  std::string q = "\"";
  for (unsigned char c : s) {
    if (c == '"' || c == '\\') { q += '\\'; q += char(c); }
    else if (c < 0x20) { char u[8]; snprintf(u, sizeof u, "\\u%04x", c); q += u; }
    else q += char(c);
  }
  return q + "\"";
}
static void json(const std::string& s) { if (!probing) emit(0, s.data(), s.size()); }
static int frames = 0;
static void frame(const void* jpeg, size_t n) { frames++; if (!probing) emit(1, jpeg, n); }

struct Error : std::runtime_error {
  std::string code;
  Error(std::string c, const std::string& m) : std::runtime_error(m), code(std::move(c)) {}
};
static void check(int r, const std::string& code, const std::string& what) {
  if (r < GP_OK) throw Error(code, what + " (" + gp_result_as_string(r) + ")");
}
static std::string lower(std::string s) {
  std::transform(s.begin(), s.end(), s.begin(), [](unsigned char c) { return char(std::tolower(c)); });
  return s;
}

// ------------------------------------------------------------- the camera ---
// The settings OpenLens shows, and libgphoto2's names for each on the
// different makers' bodies (the first name the camera has counts).
struct Setting { const char* key; std::vector<const char*> names; };
static const std::vector<Setting> SETTINGS = {
    {"mode", {"autoexposuremode", "expprogram"}},
    {"iso", {"iso"}},
    {"shutter", {"shutterspeed2", "shutterspeed"}},
    {"aperture", {"aperture", "f-number"}},
    {"ev", {"exposurecompensation"}},
    {"wb", {"whitebalance"}},
};

struct Tether {
  GPContext* ctx = gp_context_new();
  CameraAbilitiesList* models = nullptr;
  GPPortInfoList* ports = nullptr;
  GPCamera* cam = nullptr;
  bool liveOn = false, ram = false, seenFrame = false;
  int misses = 0, shots = 0;
  fs::path dir = fs::temp_directory_path();

  ~Tether() {
    close();
    if (models) gp_abilities_list_free(models);
    gp_context_unref(ctx);
  }

  struct Seen { std::string model, port; CameraAbilities abilities; };
  std::vector<Seen> detect() {
    if (!models) {
      gp_abilities_list_new(&models);
      gp_abilities_list_load(models, ctx);
      if (gp_abilities_list_count(models) <= 0)
        fprintf(stderr, "camera-helper: no camera driver in %s\n", getenv("CAMLIBS") ? getenv("CAMLIBS") : "?");
    }
    std::vector<Seen> found;
    CameraList* l = nullptr;
    gp_list_new(&l);
    if (gp_camera_autodetect(l, ctx) >= GP_OK)
      for (int i = 0; i < gp_list_count(l); i++) {
        const char *model = "", *port = "";
        gp_list_get_name(l, i, &model);
        gp_list_get_value(l, i, &port);
        Seen s{model, port, {}};
        const int m = gp_abilities_list_lookup_model(models, model);
        if (m >= 0 && gp_abilities_list_get_abilities(models, m, &s.abilities) >= GP_OK &&
            (s.abilities.operations & GP_OPERATION_CAPTURE_IMAGE))
          found.push_back(s);
      }
    gp_list_free(l);
    return found;
  }

  void open(const std::string& id) {
    close();
    for (auto& s : detect()) {
      if ("gphoto:" + s.model != id) continue;
      GPPortInfo info;
      gp_port_info_list_new(&ports);
      gp_port_info_list_load(ports);
      const int p = gp_port_info_list_lookup_path(ports, s.port.c_str());
      if (p < 0 || gp_port_info_list_get_info(ports, p, &info) < GP_OK) break;
      int r = GP_ERROR;
      for (int tries = 0; tries < 4; tries++) {
        gp_camera_new(&cam);
        gp_camera_set_abilities(cam, s.abilities);
        gp_camera_set_port_info(cam, info);
        if ((r = gp_camera_init(cam, ctx)) >= GP_OK) break;
        gp_camera_unref(cam);
        cam = nullptr;
        if (r != GP_ERROR_IO_USB_CLAIM) break;
        // macOS's camera service holds the camera: see the top of this file.
        if (system("/usr/bin/killall ptpcamerad 2>/dev/null")) {}
        std::this_thread::sleep_for(std::chrono::milliseconds(300));
      }
      if (r < GP_OK) {
        close();
        check(r, r == GP_ERROR_IO_USB_CLAIM ? "busy" : "open_failed",
              r == GP_ERROR_IO_USB_CLAIM
                  ? "another program is using the camera: quit it, or replug the camera"
                  : "couldn't open the camera");
      }
      toComputer();
      return;
    }
    close();
    throw Error("not_found", "camera not found: " + id);
  }

  void close() {
    if (cam) {
      toggle("viewfinder", 0);
      gp_camera_exit(cam, ctx);
      gp_camera_unref(cam);
    }
    if (ports) gp_port_info_list_free(ports);
    cam = nullptr;
    ports = nullptr;
    liveOn = ram = seenFrame = false;
    misses = 0;
  }
  GPCamera* need() {
    if (!cam) throw Error("not_connected", "camera not connected");
    return cam;
  }

  CameraWidget* widget(const char* name) {
    CameraWidget* w = nullptr;
    return cam && gp_camera_get_single_config(cam, name, &w, ctx) >= GP_OK ? w : nullptr;
  }
  std::string text(CameraWidget* w) {
    CameraWidgetType t;
    const char* v = nullptr;
    gp_widget_get_type(w, &t);
    return (t == GP_WIDGET_RADIO || t == GP_WIDGET_MENU || t == GP_WIDGET_TEXT) &&
                   gp_widget_get_value(w, &v) >= GP_OK && v
               ? v : "";
  }
  void toggle(const char* name, int v) {
    CameraWidget* w = widget(name);
    if (!w) return;
    CameraWidgetType t;
    gp_widget_get_type(w, &t);
    if (t == GP_WIDGET_TOGGLE && gp_widget_set_value(w, &v) >= GP_OK)
      gp_camera_set_single_config(cam, name, w, ctx);
    gp_widget_free(w);
  }
  // Photos go to the computer's memory when the camera offers it ("Internal
  // RAM", "sdram"): no card needed, and the files land here fastest.
  void toComputer() {
    CameraWidget* w = widget("capturetarget");
    if (!w) return;
    for (int i = 0; i < gp_widget_count_choices(w) && !ram; i++) {
      const char* c = nullptr;
      if (gp_widget_get_choice(w, i, &c) >= GP_OK && c &&
          lower(c).find("ram") != std::string::npos && gp_widget_set_value(w, c) >= GP_OK)
        ram = gp_camera_set_single_config(cam, "capturetarget", w, ctx) >= GP_OK;
    }
    gp_widget_free(w);
  }

  void live(bool v) {
    need();
    liveOn = v;
    misses = 0;
    if (!v) toggle("viewfinder", 0);   // DSLR mirror comes back down
  }
  void focus() {
    need();
    toggle("autofocusdrive", 1);
  }

  std::string propsJSON() {
    need();
    std::string all;
    for (auto& s : SETTINGS)
      for (auto name : s.names) {
        CameraWidget* w = widget(name);
        if (!w) continue;
        const std::string now = text(w);
        int readonly = 0;
        gp_widget_get_readonly(w, &readonly);
        std::string options;
        int value = -1, count = 0;
        for (int i = 0; i < gp_widget_count_choices(w) && i < 200; i++) {
          const char* c = nullptr;
          if (gp_widget_get_choice(w, i, &c) < GP_OK || !c) continue;
          if (now == c) value = count;
          options += (options.empty() ? "" : ",") + quote(c);
          count++;
        }
        if (value < 0 && !now.empty()) {   // current value outside the list
          options += (options.empty() ? "" : ",") + quote(now);
          value = count++;
        }
        gp_widget_free(w);
        if (count > 0)
          all += (all.empty() ? "" : ",") + ("{\"key\":" + quote(s.key) +
                 ",\"value\":" + std::to_string(value) +
                 ",\"writable\":" + (!readonly && count > 1 ? "true" : "false") +
                 ",\"options\":[" + options + "]}");
        break;
      }
    return "[" + all + "]";
  }

  void setProp(const std::string& key, int index) {
    need();
    for (auto& s : SETTINGS) {
      if (key != s.key) continue;
      for (auto name : s.names) {
        CameraWidget* w = widget(name);
        if (!w) continue;
        const char* c = nullptr;
        int r = index >= 0 && index < gp_widget_count_choices(w)
                    ? gp_widget_get_choice(w, index, &c)
                    : GP_ERROR_BAD_PARAMETERS;
        if (r >= GP_OK) r = gp_widget_set_value(w, c);
        if (r >= GP_OK) r = gp_camera_set_single_config(cam, name, w, ctx);
        gp_widget_free(w);
        check(r, r == GP_ERROR_BAD_PARAMETERS ? "bad_value" : "locked",
              r == GP_ERROR_BAD_PARAMETERS
                  ? "not one of the camera's values"
                  : "the camera didn't take it: its mode dial may decide this setting");
        return;
      }
    }
    throw Error("unsupported", "the camera has no such setting");
  }

  // The shutter, then EVERY file the capture produces (RAW+JPEG arrive as two
  // files, the second announced a moment later), each fetched into dir.
  std::vector<std::string> shoot() {
    need();
    CameraFilePath first;
    check(gp_camera_capture(cam, GP_CAPTURE_IMAGE, &first, ctx), "shot_failed",
          "the camera didn't take the photo");
    std::vector<CameraFilePath> files = {first};
    for (auto end = Clock::now() + std::chrono::milliseconds(2500); Clock::now() < end;) {
      CameraEventType type;
      void* data = nullptr;
      if (gp_camera_wait_for_event(cam, 200, &type, &data, ctx) < GP_OK) break;
      if (type == GP_EVENT_FILE_ADDED && data) files.push_back(*static_cast<CameraFilePath*>(data));
      free(data);
      if (type == GP_EVENT_CAPTURE_COMPLETE && files.size() > 1) break;
    }
    std::vector<std::string> saved;
    for (auto& p : files) {
      CameraFile* f = nullptr;
      gp_file_new(&f);
      fs::path to = dir / p.name;
      for (int n = 1; fs::exists(to); n++)
        to = dir / (std::to_string(n) + "-" + std::string(p.name));
      if (gp_camera_file_get(cam, p.folder, p.name, GP_FILE_TYPE_NORMAL, f, ctx) >= GP_OK &&
          gp_file_save(f, to.string().c_str()) >= GP_OK)
        saved.push_back(to.u8string());
      gp_file_unref(f);
      if (ram) gp_camera_file_delete(cam, p.folder, p.name, ctx);
    }
    shots++;
    if (saved.empty()) throw Error("shot_failed", "the photo couldn't be fetched from the camera");
    return saved;
  }

  // One live-view frame per main-loop turn. A camera that stops sending them
  // (about a second of misses after having sent some) has gone away.
  void tick() {
    if (!cam || !liveOn || (!seenFrame && misses > 60)) return;
    CameraFile* f = nullptr;
    gp_file_new(&f);
    const char* data = nullptr;
    unsigned long n = 0;
    const bool ok = gp_camera_capture_preview(cam, f, ctx) >= GP_OK &&
                    gp_file_get_data_and_size(f, &data, &n) >= GP_OK && n > 2 &&
                    static_cast<unsigned char>(data[0]) == 0xFF &&
                    static_cast<unsigned char>(data[1]) == 0xD8;
    if (ok) { seenFrame = true; misses = 0; frame(data, n); }
    gp_file_unref(f);
    if (!ok && ++misses > 60 && seenFrame) {
      close();
      json("{\"event\":\"lost\"}");
    }
  }
};

// ------------------------------------------------------------- main loop ---
static Tether tether;

static void handle(const std::string& line) {
  std::istringstream in(line);
  long id = 0;
  std::string op, arg;
  in >> id >> op;
  std::getline(in >> std::ws, arg);
  std::string extra;
  try {
    if (op == "list") {
      std::string cams;
      for (auto& s : tether.detect())
        cams += (cams.empty() ? "" : ",") +
                ("{\"id\":" + quote("gphoto:" + s.model) + ",\"name\":" + quote(s.model) + "}");
      extra = ",\"cameras\":[" + cams + "]";
    } else if (op == "open") tether.open(arg);
    else if (op == "close") tether.close();
    else if (op == "live") tether.live(arg == "1");
    else if (op == "focus") tether.focus();
    else if (op == "props") extra = ",\"props\":" + tether.propsJSON();
    else if (op == "set") {
      std::istringstream a(arg);
      std::string key;
      int index = -1;
      a >> key >> index;
      tether.setProp(key, index);
    } else if (op == "shoot") {
      std::string files;
      for (auto& f : tether.shoot()) files += (files.empty() ? "" : ",") + quote(f);
      extra = ",\"files\":[" + files + "]";
    } else throw Error("bad_op", "unknown command: " + op);
    json("{\"id\":" + std::to_string(id) + ",\"ok\":true" + extra + "}");
  } catch (const Error& e) {
    json("{\"id\":" + std::to_string(id) + ",\"ok\":false,\"error\":" + quote(e.code) +
         ",\"message\":" + quote(e.what()) + "}");
  } catch (const std::exception& e) {
    json("{\"id\":" + std::to_string(id) + ",\"ok\":false,\"error\":\"failed\",\"message\":" +
         quote(e.what()) + "}");
  }
}

static std::mutex mu;
static std::deque<std::string> pending;
static bool eof = false;

static int serve() {
  std::thread([] {
    std::string line;
    while (std::getline(std::cin, line)) {
      std::lock_guard<std::mutex> l(mu);
      pending.push_back(line);
    }
    std::lock_guard<std::mutex> l(mu);
    eof = true;
  }).detach();
  for (;;) {
    std::this_thread::sleep_for(std::chrono::milliseconds(15));
    std::deque<std::string> todo;
    bool done;
    {
      std::lock_guard<std::mutex> l(mu);
      todo.swap(pending);
      done = eof;
    }
    for (auto& line : todo) handle(line);
    if (done) break;
    tether.tick();
  }
  tether.close();   // never leave a camera held
  return 0;
}

// Probe: plain-text self-test, for Terminal. Lists cameras, opens the first,
// shows its settings, counts live-view frames for 2 s, takes a photo.
static int probe() {
  probing = true;
  auto say = [](const std::string& s) { std::cout << s << std::endl; };
  say("Looking for cameras…");
  auto cams = tether.detect();
  if (cams.empty()) {
    say("No camera found. Is it on, plugged in over USB, and not held by "
        "another app (Photos, Image Capture, EOS Utility)?");
    return 1;
  }
  for (auto& s : cams) say("Found: " + s.model + " on " + s.port);
  try {
    tether.open("gphoto:" + cams[0].model);
    say("Opened " + cams[0].model + (tether.ram ? " (photos go to the computer)" : " (photos stay on the card too)"));
    say("Settings: " + tether.propsJSON());
    tether.live(true);
    for (auto end = Clock::now() + std::chrono::seconds(2); Clock::now() < end;) {
      std::this_thread::sleep_for(std::chrono::milliseconds(15));
      tether.tick();
    }
    say("Live view: " + std::to_string(frames) + " frames in 2 s");
    tether.focus();
    auto t = Clock::now();
    auto files = tether.shoot();
    auto ms = std::chrono::duration_cast<std::chrono::milliseconds>(Clock::now() - t).count();
    for (auto& f : files) say("Photo: " + f + " (" + std::to_string(ms) + " ms)");
    tether.live(false);
    tether.close();
    return 0;
  } catch (const std::exception& e) {
    say(std::string("Failed: ") + e.what());
    return 1;
  }
}

static fs::path exeDir() {
  char buf[4096];
  uint32_t n = sizeof buf;
  if (_NSGetExecutablePath(buf, &n) == 0) return fs::canonical(buf).parent_path();
  return fs::current_path();
}

int main(int argc, char** argv) {
  // Binary messages get stdout to themselves; libgphoto2's prints go to stderr.
  out = fdopen(dup(1), "wb");
  dup2(2, 1);
  bool doProbe = false;
  for (int i = 1; i < argc; i++) {
    const std::string a = argv[i];
    if (a == "probe") doProbe = true;
    else if (a == "--dir" && i + 1 < argc) tether.dir = fs::u8path(argv[++i]);
    else { fprintf(stderr, "camera-helper: unknown argument %s\n", a.c_str()); return 2; }
  }
  // libgphoto2 loads its drivers from folders; ours sit next to the program
  // in gphoto/ (a caller may point CAMLIBS/IOLIBS elsewhere, e.g. at vusb).
  const fs::path gphoto = exeDir() / "gphoto";
  setenv("CAMLIBS", (gphoto / "camlibs").string().c_str(), 0);
  setenv("IOLIBS", (gphoto / "iolibs").string().c_str(), 0);
  return doProbe ? probe() : serve();
}
