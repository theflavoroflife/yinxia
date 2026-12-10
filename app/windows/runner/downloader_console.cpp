#include "downloader_console.h"

#include <algorithm>
#include <cwchar>
#include <iterator>
#include <vector>

#include <windows.h>

namespace {

constexpr wchar_t kDownloadDir[] = L"QQMUSIC_DOWNLOAD_DIR=";
constexpr wchar_t kCookie[] = L"QQMUSIC_COOKIE=";

// The downloader never names its own window, so the title bar and the taskbar
// would show the path of python.exe. Written as code points: this file is pure
// ASCII (see main.cpp).
const wchar_t kWindowTitle[] = {0x51, 0x51, 0x20, 0x97F3, 0x4E50, 0x4E0B,
                                0x8F7D, 0x5668, 0};

// The download directory is handed over in the child's environment and
// nowhere else: a path can hold spaces and every other character a Windows
// file name allows, and nothing that parses a command line (a shell, wt.exe)
// gets to see it. Inherited entries carrying one of our two names are dropped
// first, so a QQMUSIC_COOKIE set outside the app never reaches the downloader.
bool BuildChildEnvironment(const std::wstring& directory,
                           std::wstring* environment) {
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
  environment->clear();
  for (const auto& entry : entries) {
    environment->append(entry);
    environment->push_back(L'\0');
  }
  environment->push_back(L'\0');
  return true;
}

// Runs |command| (a full CreateProcess command line, |application| being the
// program it names) with |environment| and |working_directory|. |flags| is
// CREATE_NEW_CONSOLE for the classic console; wt.exe is a GUI program that
// makes its own window and needs none. |title| names the console window when
// one is created and is ignored otherwise. The handles are dropped right away:
// the downloader outlives the call and is not waited on.
bool StartProcess(const std::wstring& application, std::wstring command,
                  std::wstring environment, const std::wstring& working_directory,
                  DWORD flags, const wchar_t* title) {
  STARTUPINFOW startup{};
  startup.cb = sizeof(startup);
  startup.lpTitle = const_cast<LPWSTR>(title);
  PROCESS_INFORMATION child{};
  if (!::CreateProcessW(application.c_str(), command.data(), nullptr, nullptr,
                        FALSE, flags | CREATE_UNICODE_ENVIRONMENT,
                        environment.data(), working_directory.c_str(), &startup,
                        &child)) {
    return false;
  }
  ::CloseHandle(child.hThread);
  ::CloseHandle(child.hProcess);
  return true;
}

}  // namespace

std::wstring FindWindowsTerminal() {
  wchar_t buffer[MAX_PATH];
  constexpr DWORD kCapacity = MAX_PATH;
  const DWORD length = ::SearchPathW(nullptr, L"wt.exe", nullptr, kCapacity,
                                     buffer, nullptr);
  if (length > 0 && length < kCapacity) {
    return buffer;
  }
  // The package registers the "wt" app execution alias in this folder, which
  // is on PATH by default. Look there too, so a PATH without it (a stripped
  // environment, an old profile) still finds the terminal.
  const DWORD local = ::GetEnvironmentVariableW(L"LOCALAPPDATA", buffer, kCapacity);
  if (local > 0 && local < kCapacity) {
    std::wstring alias(buffer, local);
    alias.append(L"\\Microsoft\\WindowsApps\\wt.exe");
    if (::GetFileAttributesW(alias.c_str()) != INVALID_FILE_ATTRIBUTES) {
      return alias;
    }
  }
  return std::wstring();
}

DownloaderConsole OpenQqMusicDownloader(const std::wstring& executable,
                                        const std::wstring& directory,
                                        const std::wstring& terminal) {
  const auto separator = executable.find_last_of(L"\\/");
  if (separator == std::wstring::npos || executable.find(L'\0') != std::wstring::npos ||
      executable.find(L'"') != std::wstring::npos ||
      directory.empty() || directory.find(L'\0') != std::wstring::npos ||
      ::CompareStringOrdinal(executable.c_str() + separator + 1, -1,
                             L"python.exe", -1, TRUE) != CSTR_EQUAL) {
    return DownloaderConsole::kFailed;
  }
  const auto bundle = executable.substr(0, separator);
  const auto script = executable.substr(0, separator + 1) + L"run_downloader.py";
  std::wstring environment;
  if (!BuildChildEnvironment(directory, &environment)) {
    return DownloaderConsole::kFailed;
  }

  // Every path on the wt.exe command line is quoted, and none ends in a
  // backslash: wt.exe would read the quote after a trailing one as escaped.
  if (!terminal.empty() && terminal.find(L'"') == std::wstring::npos) {
    // "-w new": a window of its own, never a tab in one the user is working
    // in. "-d" keeps the working directory on the bundle folder, the same as
    // the classic console below.
    auto command = L"\"" + terminal + L"\" -w new -d \"" + bundle +
                   L"\" --title \"" + kWindowTitle + L"\" \"" + executable +
                   L"\" -I -B \"" + script + L"\"";
    if (StartProcess(terminal, std::move(command), environment, bundle, 0,
                     nullptr)) {
      return DownloaderConsole::kWindowsTerminal;
    }
  }

  auto command = L"\"" + executable + L"\" -I -B run_downloader.py";
  if (!StartProcess(executable, std::move(command), environment,
                    executable.substr(0, separator + 1), CREATE_NEW_CONSOLE,
                    kWindowTitle)) {
    return DownloaderConsole::kFailed;
  }
  return DownloaderConsole::kClassicConsole;
}
