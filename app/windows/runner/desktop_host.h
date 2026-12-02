#ifndef RUNNER_DESKTOP_HOST_H_
#define RUNNER_DESKTOP_HOST_H_

// Native half of the "yinxia/desktop" method channel: tray icon, tray menu,
// hiding/restoring the main window, the activation message a second
// instance sends to the running one, the system media controls
// (media_session.h), the self-drawn title bar's window buttons
// (window_frame.h), and the floating desktop lyrics window
// (floating_lyrics.h). The Dart half (and the protocol) lives
// in lib/platform/desktop_host.dart.
//
// Keep this file and desktop_host.cpp pure ASCII (see main.cpp): every
// user-visible string, menu labels included, comes from Dart over the
// channel.

#include <flutter/binary_messenger.h>
#include <flutter/encodable_value.h>
#include <flutter/method_channel.h>
#include <windows.h>
#include <shellapi.h>

#include "audio_devices.h"
#include "floating_lyrics.h"
#include "media_session.h"
#include "window_frame.h"

#include <memory>
#include <optional>
#include <string>
#include <vector>

class DesktopHost {
 public:
  // |frame| is owned by the caller (FlutterWindow) and outlives this object.
  DesktopHost(flutter::BinaryMessenger* messenger, HWND window,
              WindowFrame* frame);
  ~DesktopHost();

  DesktopHost(const DesktopHost&) = delete;
  DesktopHost& operator=(const DesktopHost&) = delete;

  // Called first thing from FlutterWindow::MessageHandler. Returns a value
  // when the message was ours (tray callback, activation, taskbar restart).
  std::optional<LRESULT> HandleMessage(HWND hwnd, UINT message, WPARAM wparam,
                                       LPARAM lparam);

  // Tells Dart the window switched between maximized and not (the title
  // bar's middle button flips between maximize and restore).
  void NotifyWindowMaximized(bool maximized);

  // Registered message a second instance posts to the first (main.cpp).
  static UINT ActivateMessage();

  // Shows |window| again: restores it if minimized, shows it if hidden to
  // the tray, and brings it to the foreground.
  static void RestoreWindow(HWND window);

 private:
  struct MenuItem {
    int id = 0;
    std::wstring label;
    bool enabled = true;
    bool separator = false;
  };

  void HandleMethodCall(
      const flutter::MethodCall<flutter::EncodableValue>& call,
      std::unique_ptr<flutter::MethodResult<flutter::EncodableValue>> result);

  bool AddIcon();
  void RemoveIcon();
  void UpdateTooltip();
  void ShowBalloon(const std::wstring& title, const std::wstring& body);
  void ShowMenu();

  HWND window_;
  std::unique_ptr<flutter::MethodChannel<flutter::EncodableValue>> channel_;
  HICON icon_ = nullptr;
  bool icon_added_ = false;
  // Dart asked for the icon; survives an Explorer restart (TaskbarCreated).
  bool icon_wanted_ = false;
  std::wstring tooltip_;
  std::vector<MenuItem> menu_;
  UINT taskbar_created_ = 0;
  WindowFrame* frame_ = nullptr;
  MediaSession media_;
  // Default audio output device changes (headphones unplugged, FR-5.6).
  AudioDeviceWatcher audio_devices_;
  // Floating desktop lyrics (design.md 7.8): its own top-level window.
  FloatingLyrics floating_;
};

#endif  // RUNNER_DESKTOP_HOST_H_
