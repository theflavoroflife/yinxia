// Dev-time check for windows/runner/downloader_console.cpp (design.md 6.5).
//
// It runs the launcher exactly as the "yinxia/desktop" channel runs it, so the
// real launch code can be tried without clicking through the app. It opens a
// real downloader window on the desktop and takes the focus for a moment: run
// it only a few times, and close that window yourself afterwards.
//
// The launcher has no Flutter dependency on purpose, so this builds on its
// own with MinGW. From the repository root (g++ is C:\mingw64\bin\g++ here):
//
//   g++ -std=c++17 -municode -Wall -Wextra -Werror -I app ^
//       app/tool/downloader_console_check.cpp app/windows/runner/downloader_console.cpp ^
//       -o <somewhere on D:>\downloader_console_check.exe
//   downloader_console_check.exe <folder with python.exe and run_downloader.py> <download directory> [classic]
//
// It prints which window the downloader was started in: "terminal" (Windows
// Terminal), "classic" (the console host) or "failed" (with GetLastError()).
// "classic" skips Windows Terminal even where it is installed, to try the
// fallback. A name that is not python.exe must print "failed" and open
// nothing. To check by hand: the downloader shows the second argument as its
// download directory, and its window carries the downloader's name as its title
// instead of the path of python.exe.
//
// Keep this file pure ASCII (see windows/runner/main.cpp).

#include <windows.h>

#include <cstdio>
#include <cwchar>
#include <string>

#include "windows/runner/downloader_console.h"

int wmain(int argc, wchar_t** argv) {
  if (argc < 3 || argc > 4) {
    std::fwprintf(stderr,
                  L"usage: downloader_console_check.exe <python.exe> <download "
                  L"directory> [classic]\n");
    return 2;
  }
  if (argc == 4 && std::wcscmp(argv[3], L"classic") != 0) {
    std::fwprintf(stderr, L"unknown option, only \"classic\" is known\n");
    return 2;
  }
  const std::wstring terminal = argc == 4 ? std::wstring() : FindWindowsTerminal();
  switch (OpenQqMusicDownloader(argv[1], argv[2], terminal)) {
    case DownloaderConsole::kWindowsTerminal:
      std::printf("terminal\n");
      return 0;
    case DownloaderConsole::kClassicConsole:
      std::printf("classic\n");
      return 0;
    default:
      std::printf("failed (GetLastError %lu)\n", ::GetLastError());
      return 1;
  }
}
