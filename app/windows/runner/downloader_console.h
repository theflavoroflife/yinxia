#ifndef RUNNER_DOWNLOADER_CONSOLE_H_
#define RUNNER_DOWNLOADER_CONSOLE_H_

#include <string>

// The window the bundled QQ music downloader (design.md 6.5) runs in.
//
// This file and its .cpp keep clear of the Flutter headers on purpose:
// tool/downloader_console_check.cpp links the .cpp on its own and runs the
// very code the "yinxia/desktop" channel runs, so the launcher can be tried
// without clicking through the app.
//
// Keep this file and downloader_console.cpp pure ASCII (see main.cpp).

// How the downloader ended up being started.
enum class DownloaderConsole {
  kFailed,           // nothing was started
  kClassicConsole,   // a conhost.exe console window
  kWindowsTerminal,  // a Windows Terminal window
};

// Full path of the launcher of Windows Terminal (wt.exe), or empty when
// Windows Terminal is not installed.
std::wstring FindWindowsTerminal();

// Starts "<executable> -I -B run_downloader.py" (the script sits next to
// python.exe) in a window of its own, with |directory| as its download
// directory. The directory reaches the child in its environment as
// QQMUSIC_DOWNLOAD_DIR; a QQMUSIC_COOKIE from this process's environment is
// never passed on. The window is titled like the dialog that opens it.
//
// |terminal| is what FindWindowsTerminal() returned. Unless it is empty the
// downloader opens in a new Windows Terminal window. The classic console host
// is the fallback: it crashed when its window was resized (design.md 6.5), so
// it is only used when Windows Terminal is missing or would not start.
DownloaderConsole OpenQqMusicDownloader(const std::wstring& executable,
                                        const std::wstring& directory,
                                        const std::wstring& terminal);

#endif  // RUNNER_DOWNLOADER_CONSOLE_H_
