#include <flutter/dart_project.h>
#include <flutter/flutter_view_controller.h>
#include <windows.h>

#include "desktop_host.h"
#include "flutter_window.h"
#include "utils.h"

namespace {

// Window title "Yinxia" in Chinese (U+97F3 U+5323). Spelled as code points
// so this file stays pure ASCII: MSVC on a zh-CN system reads sources as
// code page 936 and /WX turns C4819 into a hard error.
const wchar_t kTitle[] = {0x97F3, 0x5323, 0};

// Class name registered by win32_window.cpp (kWindowClassName there).
const wchar_t kWindowClass[] = L"FLUTTER_RUNNER_WIN32_WINDOW";

// One instance per user session: both would open the same library.db and
// config.json. A second launch (typically a Start-menu click while the first
// one sits in the tray) wakes the running window and quits. The mutex is
// never released explicitly; process exit does that.
bool HandOffToRunningInstance() {
  ::CreateMutexW(nullptr, FALSE, L"Local\\Yinxia.SingleInstance");
  if (::GetLastError() != ERROR_ALREADY_EXISTS) {
    return false;
  }
  HWND existing = ::FindWindowW(kWindowClass, kTitle);
  if (existing != nullptr) {
    DWORD pid = 0;
    ::GetWindowThreadProcessId(existing, &pid);
    // We were just launched by the user, so we hold the foreground right;
    // pass it on or SetForegroundWindow over there only flashes the taskbar.
    ::AllowSetForegroundWindow(pid);
    ::PostMessageW(existing, DesktopHost::ActivateMessage(), 0, 0);
  }
  return true;
}

}  // namespace

int APIENTRY wWinMain(_In_ HINSTANCE instance, _In_opt_ HINSTANCE prev,
                      _In_ wchar_t *command_line, _In_ int show_command) {
  if (HandOffToRunningInstance()) {
    return EXIT_SUCCESS;
  }

  // Attach to console when present (e.g., 'flutter run') or create a
  // new console when running with a debugger.
  if (!::AttachConsole(ATTACH_PARENT_PROCESS) && ::IsDebuggerPresent()) {
    CreateAndAttachConsole();
  }

  // Initialize COM, so that it is available for use in the library and/or
  // plugins.
  ::CoInitializeEx(nullptr, COINIT_APARTMENTTHREADED);

  flutter::DartProject project(L"data");

  std::vector<std::string> command_line_arguments =
      GetCommandLineArguments();

  project.set_dart_entrypoint_arguments(std::move(command_line_arguments));

  FlutterWindow window(project);
  Win32Window::Point origin(10, 10);
  Win32Window::Size size(1280, 720);
  if (!window.Create(kTitle, origin, size)) {
    return EXIT_FAILURE;
  }
  window.SetQuitOnClose(true);

  ::MSG msg;
  while (::GetMessage(&msg, nullptr, 0, 0)) {
    ::TranslateMessage(&msg);
    ::DispatchMessage(&msg);
  }

  ::CoUninitialize();
  return EXIT_SUCCESS;
}
