#include "desktop_host.h"

#include <algorithm>
#include <cwchar>
#include <flutter/standard_method_codec.h>
#include <iterator>
#include <shellapi.h>
#include <vector>

#include "resource.h"

namespace {

constexpr char kChannelName[] = "yinxia/desktop";

// Tray icon callback (legacy NOTIFYICON version: lParam is the mouse
// message). WM_APP + 1 is ours alone: FlutterWindow does not use WM_APP;
// media_session.h takes WM_APP + 2 and + 3.
constexpr UINT kTrayCallback = WM_APP + 1;
constexpr UINT kTrayIconId = 1;

// Menu command ids are Dart ids shifted by this, so 0 ("menu dismissed"
// from TrackPopupMenu) can never collide with a real item.
constexpr UINT kMenuIdBase = 1000;

std::wstring Utf16FromUtf8(const std::string& utf8) {
  if (utf8.empty()) {
    return std::wstring();
  }
  int length = ::MultiByteToWideChar(CP_UTF8, 0, utf8.data(),
                                     static_cast<int>(utf8.size()), nullptr, 0);
  if (length <= 0) {
    return std::wstring();
  }
  std::wstring out(length, L'\0');
  ::MultiByteToWideChar(CP_UTF8, 0, utf8.data(), static_cast<int>(utf8.size()),
                        out.data(), length);
  return out;
}

const flutter::EncodableValue* Field(const flutter::EncodableMap& map,
                                     const char* key) {
  auto it = map.find(flutter::EncodableValue(std::string(key)));
  return it == map.end() ? nullptr : &it->second;
}

std::wstring StringField(const flutter::EncodableMap& map, const char* key) {
  const flutter::EncodableValue* value = Field(map, key);
  if (value == nullptr) {
    return std::wstring();
  }
  const auto* s = std::get_if<std::string>(value);
  return s == nullptr ? std::wstring() : Utf16FromUtf8(*s);
}

// Section 6.5: the Python TUI needs a console. Pass a per-child download
// directory without mutating the app's environment or going through a shell.
bool OpenQqMusicDownloader(const std::wstring& executable,
                           const std::wstring& directory) {
  const auto separator = executable.find_last_of(L"\\/");
  if (separator == std::wstring::npos || executable.find(L'\0') != std::wstring::npos ||
      executable.find(L'"') != std::wstring::npos ||
      directory.empty() || directory.find(L'\0') != std::wstring::npos ||
      ::CompareStringOrdinal(executable.c_str() + separator + 1, -1,
                             L"python.exe", -1, TRUE) != CSTR_EQUAL) {
    return false;
  }

  constexpr wchar_t kDownloadDir[] = L"QQMUSIC_DOWNLOAD_DIR=";
  constexpr wchar_t kCookie[] = L"QQMUSIC_COOKIE=";
  auto* inherited = ::GetEnvironmentStringsW();
  if (inherited == nullptr) return false;
  std::vector<std::wstring> entries;
  for (const auto* entry = inherited; *entry != L'\0';
       entry += std::wcslen(entry) + 1) {
    if (_wcsnicmp(entry, kDownloadDir, std::size(kDownloadDir) - 1) != 0 &&
        _wcsnicmp(entry, kCookie, std::size(kCookie) - 1) != 0) {
      entries.emplace_back(entry);
    }
  }
  ::FreeEnvironmentStringsW(inherited);
  entries.push_back(kDownloadDir + directory);
  std::sort(entries.begin(), entries.end(), [](const auto& a, const auto& b) {
    return ::CompareStringOrdinal(a.c_str(), -1, b.c_str(), -1, TRUE) == CSTR_LESS_THAN;
  });
  std::wstring environment;
  for (const auto& entry : entries) {
    environment.append(entry);
    environment.push_back(L'\0');
  }
  environment.push_back(L'\0');

  auto command = L"\"" + executable + L"\" -I -B run_downloader.py";
  const auto working_directory = executable.substr(0, separator + 1);
  STARTUPINFOW startup{};
  startup.cb = sizeof(startup);
  PROCESS_INFORMATION child{};
  if (!::CreateProcessW(executable.c_str(), command.data(), nullptr, nullptr,
                        FALSE, CREATE_NEW_CONSOLE | CREATE_UNICODE_ENVIRONMENT,
                        environment.data(), working_directory.c_str(), &startup,
                        &child)) {
    return false;
  }
  ::CloseHandle(child.hThread);
  ::CloseHandle(child.hProcess);
  return true;
}

bool BoolField(const flutter::EncodableMap& map, const char* key,
               bool fallback) {
  const flutter::EncodableValue* value = Field(map, key);
  if (value == nullptr) {
    return fallback;
  }
  const auto* b = std::get_if<bool>(value);
  return b == nullptr ? fallback : *b;
}

int64_t Int64Field(const flutter::EncodableMap& map, const char* key) {
  const flutter::EncodableValue* value = Field(map, key);
  if (value == nullptr) {
    return -1;
  }
  if (const auto* i = std::get_if<int32_t>(value)) {
    return *i;
  }
  if (const auto* l = std::get_if<int64_t>(value)) {
    return *l;
  }
  return -1;
}

int IntField(const flutter::EncodableMap& map, const char* key) {
  return static_cast<int>(Int64Field(map, key));
}

MediaSession::Status StatusField(const flutter::EncodableMap& map) {
  const flutter::EncodableValue* value = Field(map, "status");
  const auto* s = value != nullptr ? std::get_if<std::string>(value) : nullptr;
  if (s == nullptr) {
    return MediaSession::Status::kClosed;
  }
  if (*s == "playing") {
    return MediaSession::Status::kPlaying;
  }
  if (*s == "paused") {
    return MediaSession::Status::kPaused;
  }
  if (*s == "stopped") {
    return MediaSession::Status::kStopped;
  }
  return MediaSession::Status::kClosed;
}

// A number that arrives as either a Dart double or an int (a whole number
// in a List<double> is still sent as a double, but be lenient).
double NumberValue(const flutter::EncodableValue& value, double fallback) {
  if (const auto* d = std::get_if<double>(&value)) {
    return *d;
  }
  if (const auto* i = std::get_if<int32_t>(&value)) {
    return static_cast<double>(*i);
  }
  if (const auto* l = std::get_if<int64_t>(&value)) {
    return static_cast<double>(*l);
  }
  return fallback;
}

double DoubleField(const flutter::EncodableMap& map, const char* key,
                   double fallback) {
  const flutter::EncodableValue* value = Field(map, key);
  return value == nullptr ? fallback : NumberValue(*value, fallback);
}

// [[left, top, right, bottom], ...] (logical pixels) -> RECTs.
std::vector<RECT> RectListField(const flutter::EncodableMap& map,
                                const char* key) {
  std::vector<RECT> out;
  const flutter::EncodableValue* value = Field(map, key);
  const auto* list =
      value != nullptr ? std::get_if<flutter::EncodableList>(value) : nullptr;
  if (list == nullptr) {
    return out;
  }
  for (const auto& entry : *list) {
    const auto* coords = std::get_if<flutter::EncodableList>(&entry);
    if (coords == nullptr || coords->size() != 4) {
      continue;
    }
    RECT rect{};
    rect.left = static_cast<LONG>(NumberValue((*coords)[0], 0));
    rect.top = static_cast<LONG>(NumberValue((*coords)[1], 0));
    rect.right = static_cast<LONG>(NumberValue((*coords)[2], 0));
    rect.bottom = static_cast<LONG>(NumberValue((*coords)[3], 0));
    out.push_back(rect);
  }
  return out;
}

FloatingLyricsOptions FloatingOptionsField(const flutter::EncodableMap& map) {
  FloatingLyricsOptions options;
  options.locked = BoolField(map, "locked", false);
  options.dual_line = BoolField(map, "dualLine", true);
  const int size = IntField(map, "fontSize");
  options.font_size = size > 0 ? size : FloatingLyricsOptions().font_size;
  return options;
}

flutter::EncodableValue FloatingOptionsValue(
    const FloatingLyricsOptions& options) {
  return flutter::EncodableValue(flutter::EncodableMap{
      {flutter::EncodableValue("locked"), flutter::EncodableValue(options.locked)},
      {flutter::EncodableValue("dualLine"), flutter::EncodableValue(options.dual_line)},
      {flutter::EncodableValue("fontSize"), flutter::EncodableValue(options.font_size)},
  });
}

// Fills a fixed-size NOTIFYICONDATAW buffer, truncating instead of failing.
template <size_t N>
void CopyTruncated(wchar_t (&dest)[N], const std::wstring& src) {
  wcsncpy_s(dest, N, src.c_str(), _TRUNCATE);
}

NOTIFYICONDATAW BaseIconData(HWND window) {
  NOTIFYICONDATAW nid{};
  nid.cbSize = sizeof(nid);
  nid.hWnd = window;
  nid.uID = kTrayIconId;
  return nid;
}

}  // namespace

DesktopHost::DesktopHost(flutter::BinaryMessenger* messenger, HWND window,
                         WindowFrame* frame)
    : window_(window),
      frame_(frame),
      channel_(std::make_unique<flutter::MethodChannel<flutter::EncodableValue>>(
          messenger, kChannelName,
          &flutter::StandardMethodCodec::GetInstance())),
      taskbar_created_(::RegisterWindowMessageW(L"TaskbarCreated")),
      media_(window),
      audio_devices_(window),
      floating_(FloatingLyrics::Callbacks{
          // The floating lyrics window reports what the user did with it;
          // Dart owns the settings and the window's position.
          [this]() {
            channel_->InvokeMethod(
                "floatingLyricsClosed",
                std::make_unique<flutter::EncodableValue>());
          },
          [this](const FloatingLyricsOptions& options) {
            channel_->InvokeMethod(
                "floatingLyricsOptions",
                std::make_unique<flutter::EncodableValue>(
                    FloatingOptionsValue(options)));
          },
          [this](int x, int y) {
            channel_->InvokeMethod(
                "floatingLyricsMoved",
                std::make_unique<flutter::EncodableValue>(
                    flutter::EncodableMap{
                        {flutter::EncodableValue("x"), flutter::EncodableValue(x)},
                        {flutter::EncodableValue("y"), flutter::EncodableValue(y)},
                    }));
          },
      }) {
  // Headphone-unplug watch (FR-5.6). Failure just means no notifications.
  audio_devices_.Start();
  icon_ = static_cast<HICON>(::LoadImageW(
      ::GetModuleHandle(nullptr), MAKEINTRESOURCEW(IDI_APP_ICON), IMAGE_ICON,
      ::GetSystemMetrics(SM_CXSMICON), ::GetSystemMetrics(SM_CYSMICON),
      LR_DEFAULTCOLOR));
  channel_->SetMethodCallHandler(
      [this](const flutter::MethodCall<flutter::EncodableValue>& call,
             std::unique_ptr<flutter::MethodResult<flutter::EncodableValue>>
                 result) { HandleMethodCall(call, std::move(result)); });
}

DesktopHost::~DesktopHost() {
  channel_->SetMethodCallHandler(nullptr);
  RemoveIcon();
  if (icon_ != nullptr) {
    ::DestroyIcon(icon_);
  }
}

// static
UINT DesktopHost::ActivateMessage() {
  static const UINT message = ::RegisterWindowMessageW(L"Yinxia.Activate");
  return message;
}

// static
void DesktopHost::RestoreWindow(HWND window) {
  ::ShowWindow(window, ::IsIconic(window) ? SW_RESTORE : SW_SHOW);
  ::SetForegroundWindow(window);
}

void DesktopHost::NotifyWindowMaximized(bool maximized) {
  channel_->InvokeMethod(
      "windowMaximized",
      std::make_unique<flutter::EncodableValue>(maximized));
}

std::optional<LRESULT> DesktopHost::HandleMessage(HWND hwnd, UINT message,
                                                  WPARAM wparam,
                                                  LPARAM lparam) {
  if (message == kTrayCallback) {
    switch (LOWORD(lparam)) {
      case WM_LBUTTONUP:
        RestoreWindow(hwnd);
        break;
      case WM_RBUTTONUP:
        ShowMenu();
        break;
    }
    return 0;
  }
  if (message == MediaSession::kButtonMessage) {
    if (const char* name = MediaSession::ButtonName(wparam)) {
      channel_->InvokeMethod(
          "mediaButton",
          std::make_unique<flutter::EncodableValue>(std::string(name)));
    }
    return 0;
  }
  if (message == MediaSession::kSeekMessage) {
    channel_->InvokeMethod("mediaSeek",
                           std::make_unique<flutter::EncodableValue>(
                               static_cast<int64_t>(lparam)));
    return 0;
  }
  if (message == AudioDeviceWatcher::kDeviceChangedMessage) {
    // Default render device changed (unplug / plug / user switch). Dart
    // decides whether to pause; no payload needed.
    channel_->InvokeMethod("audioDeviceChanged",
                           std::make_unique<flutter::EncodableValue>());
    return 0;
  }
  if (message == ActivateMessage()) {
    RestoreWindow(hwnd);
    return 0;
  }
  if (message == taskbar_created_ && taskbar_created_ != 0) {
    // Explorer restarted and took every tray icon with it.
    icon_added_ = false;
    if (icon_wanted_) {
      AddIcon();
    }
    return std::nullopt;  // Let others see it too.
  }
  return std::nullopt;
}

void DesktopHost::HandleMethodCall(
    const flutter::MethodCall<flutter::EncodableValue>& call,
    std::unique_ptr<flutter::MethodResult<flutter::EncodableValue>> result) {
  static const flutter::EncodableMap kEmpty;
  const auto* args = std::get_if<flutter::EncodableMap>(call.arguments());
  const flutter::EncodableMap& map = args != nullptr ? *args : kEmpty;
  const std::string& method = call.method_name();

  if (method == "openGoogleAuthorization" || method == "openUrl") {
    // Both only open a known page in the default browser; the allowlist keeps
    // this channel from becoming "open any URL". openUrl is the generic one:
    // the Baidu device-code page (design.md 19.5.3) and the discover page's
    // "view source" links (design.md 7.2). Keep in sync with the list in
    // android/.../MediaBridge.kt.
    static const wchar_t* kAllowedUrls[] = {
        L"https://accounts.google.com/o/oauth2/v2/auth?",
        L"https://openapi.baidu.com/device",
        L"https://www.jamendo.com/",
        L"https://archive.org/",
    };
    const std::wstring url = StringField(map, "url");
    bool allowed = false;
    for (const wchar_t* prefix : kAllowedUrls) {
      if (url.rfind(prefix, 0) == 0) {
        allowed = true;
        break;
      }
    }
    if (!allowed || url.find_first_of(L"\r\n") != std::wstring::npos ||
        url.find(L'\0') != std::wstring::npos) {
      result->Error("invalid_url");
      return;
    }
    const auto status = reinterpret_cast<INT_PTR>(
        ::ShellExecuteW(window_, L"open", url.c_str(), nullptr, nullptr, SW_SHOWNORMAL));
    if (status <= 32) {
      result->Error("browser_open_failed", std::to_string(status));
    } else {
      result->Success();
    }
  } else if (method == "openQqMusicDownloader") {
    result->Success(flutter::EncodableValue(OpenQqMusicDownloader(
        StringField(map, "executable"), StringField(map, "directory"))));
  } else if (method == "showTray") {
    tooltip_ = StringField(map, "tooltip");
    icon_wanted_ = true;
    result->Success(flutter::EncodableValue(AddIcon()));
  } else if (method == "removeTray") {
    icon_wanted_ = false;
    RemoveIcon();
    result->Success();
  } else if (method == "setTooltip") {
    tooltip_ = StringField(map, "tooltip");
    UpdateTooltip();
    result->Success();
  } else if (method == "setMenu") {
    menu_.clear();
    const flutter::EncodableValue* items = Field(map, "items");
    const auto* list =
        items != nullptr ? std::get_if<flutter::EncodableList>(items) : nullptr;
    if (list != nullptr) {
      for (const auto& entry : *list) {
        const auto* item = std::get_if<flutter::EncodableMap>(&entry);
        if (item == nullptr) {
          continue;
        }
        MenuItem m;
        m.separator = BoolField(*item, "separator", false);
        m.id = IntField(*item, "id");
        m.label = StringField(*item, "label");
        m.enabled = BoolField(*item, "enabled", true);
        menu_.push_back(std::move(m));
      }
    }
    result->Success();
  } else if (method == "notify") {
    ShowBalloon(StringField(map, "title"), StringField(map, "body"));
    result->Success();
  } else if (method == "hideWindow") {
    ::ShowWindow(window_, SW_HIDE);
    result->Success();
  } else if (method == "showWindow") {
    RestoreWindow(window_);
    result->Success();
  } else if (method == "media") {
    MediaSession::State state;
    state.status = StatusField(map);
    state.title = StringField(map, "title");
    state.artist = StringField(map, "artist");
    state.album = StringField(map, "album");
    state.cover_path = StringField(map, "coverPath");
    state.can_previous = BoolField(map, "canPrevious", false);
    state.can_next = BoolField(map, "canNext", false);
    state.position_ms = Int64Field(map, "positionMs");
    state.duration_ms = Int64Field(map, "durationMs");
    media_.Update(state);
    result->Success();
  } else if (method == "setWindowFrame") {
    // Self-drawn title bar on or off. The answer tells Dart whether this
    // build has it at all (a MissingPluginException on Dart's side reads as
    // "no": the platform keeps its system title bar).
    if (frame_ != nullptr) {
      frame_->SetEnabled(BoolField(map, "enabled", true));
    }
    result->Success(flutter::EncodableValue(frame_ != nullptr));
  } else if (method == "setCaptionRegions") {
    if (frame_ != nullptr) {
      frame_->SetCaption(DoubleField(map, "height", 56),
                         RectListField(map, "exclusions"));
    }
    result->Success();
  } else if (method == "minimizeWindow") {
    if (frame_ != nullptr) {
      frame_->Minimize();
    }
    result->Success();
  } else if (method == "toggleMaximizeWindow") {
    if (frame_ != nullptr) {
      frame_->ToggleMaximized();
    }
    result->Success();
  } else if (method == "closeWindow") {
    if (frame_ != nullptr) {
      frame_->Close();
    }
    result->Success();
  } else if (method == "floatingLyricsShow") {
    // The menu labels come with the show call: user-visible strings stay on
    // the Dart side (desktop_host.h).
    floating_.SetLabels({StringField(map, "lockLabel"),
                         StringField(map, "dualLineLabel"),
                         StringField(map, "smallLabel"),
                         StringField(map, "mediumLabel"),
                         StringField(map, "largeLabel"),
                         StringField(map, "closeLabel")});
    floating_.SetOptions(FloatingOptionsField(map));
    // x / y below 0: the default position.
    result->Success(flutter::EncodableValue(
        floating_.Show(IntField(map, "x"), IntField(map, "y"))));
  } else if (method == "floatingLyricsHide") {
    floating_.Hide();
    result->Success();
  } else if (method == "floatingLyricsLine") {
    floating_.SetLine(StringField(map, "text"), StringField(map, "sub"));
    result->Success();
  } else if (method == "floatingLyricsProgress") {
    floating_.SetProgress(DoubleField(map, "played", -1.0));
    result->Success();
  } else if (method == "floatingLyricsOptions") {
    floating_.SetOptions(FloatingOptionsField(map));
    result->Success();
  } else {
    result->NotImplemented();
  }
}

bool DesktopHost::AddIcon() {
  if (icon_added_) {
    UpdateTooltip();
    return true;
  }
  NOTIFYICONDATAW nid = BaseIconData(window_);
  nid.uFlags = NIF_MESSAGE | NIF_ICON | NIF_TIP;
  nid.uCallbackMessage = kTrayCallback;
  nid.hIcon = icon_;
  CopyTruncated(nid.szTip, tooltip_);
  // Fails when Explorer is not up yet (autostart at logon); TaskbarCreated
  // retries once it is.
  icon_added_ = ::Shell_NotifyIconW(NIM_ADD, &nid) != FALSE;
  return icon_added_;
}

void DesktopHost::RemoveIcon() {
  if (!icon_added_) {
    return;
  }
  NOTIFYICONDATAW nid = BaseIconData(window_);
  ::Shell_NotifyIconW(NIM_DELETE, &nid);
  icon_added_ = false;
}

void DesktopHost::UpdateTooltip() {
  if (!icon_added_) {
    return;
  }
  NOTIFYICONDATAW nid = BaseIconData(window_);
  nid.uFlags = NIF_TIP;
  CopyTruncated(nid.szTip, tooltip_);
  ::Shell_NotifyIconW(NIM_MODIFY, &nid);
}

void DesktopHost::ShowBalloon(const std::wstring& title,
                              const std::wstring& body) {
  if (!icon_added_) {
    return;
  }
  NOTIFYICONDATAW nid = BaseIconData(window_);
  nid.uFlags = NIF_INFO;
  nid.dwInfoFlags = NIIF_INFO | NIIF_NOSOUND;
  CopyTruncated(nid.szInfoTitle, title);
  CopyTruncated(nid.szInfo, body);
  ::Shell_NotifyIconW(NIM_MODIFY, &nid);
}

void DesktopHost::ShowMenu() {
  if (menu_.empty()) {
    return;
  }
  HMENU menu = ::CreatePopupMenu();
  if (menu == nullptr) {
    return;
  }
  for (const MenuItem& item : menu_) {
    if (item.separator) {
      ::AppendMenuW(menu, MF_SEPARATOR, 0, nullptr);
    } else if (item.id >= 0) {
      ::AppendMenuW(menu, MF_STRING | (item.enabled ? 0 : MF_GRAYED),
                    kMenuIdBase + item.id, item.label.c_str());
    }
  }
  POINT cursor;
  ::GetCursorPos(&cursor);
  // Without the foreground switch the menu does not close when the user
  // clicks elsewhere; the WM_NULL afterwards is the documented companion
  // (KB135788).
  ::SetForegroundWindow(window_);
  UINT command = static_cast<UINT>(::TrackPopupMenu(
      menu, TPM_RETURNCMD | TPM_RIGHTBUTTON | TPM_NONOTIFY, cursor.x, cursor.y,
      0, window_, nullptr));
  ::PostMessageW(window_, WM_NULL, 0, 0);
  ::DestroyMenu(menu);
  if (command >= kMenuIdBase) {
    channel_->InvokeMethod(
        "menuSelected", std::make_unique<flutter::EncodableValue>(
                            static_cast<int32_t>(command - kMenuIdBase)));
  }
}
