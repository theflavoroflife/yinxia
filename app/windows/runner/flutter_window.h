#ifndef RUNNER_FLUTTER_WINDOW_H_
#define RUNNER_FLUTTER_WINDOW_H_

#include <flutter/dart_project.h>
#include <flutter/flutter_view_controller.h>

#include <memory>

#include "desktop_host.h"
#include "win32_window.h"
#include "window_frame.h"

// A window that does nothing but host a Flutter view.
class FlutterWindow : public Win32Window {
 public:
  // Creates a new FlutterWindow hosting a Flutter view running |project|.
  explicit FlutterWindow(const flutter::DartProject& project);
  virtual ~FlutterWindow();

 protected:
  // Win32Window:
  bool OnCreate() override;
  void OnDestroy() override;
  LRESULT MessageHandler(HWND window, UINT const message, WPARAM const wparam,
                         LPARAM const lparam) noexcept override;

 private:
  // The project to run.
  flutter::DartProject project_;

  // The Flutter instance hosted by this window.
  std::unique_ptr<flutter::FlutterViewController> flutter_controller_;

  // Self-drawn title bar state (window_frame.h). Must die before
  // flutter_controller_ is torn down: the desktop host holds a pointer.
  std::unique_ptr<WindowFrame> window_frame_;

  // Tray icon / window hide-restore channel (desktop_host.h). Must die
  // before flutter_controller_: it holds the engine's messenger.
  std::unique_ptr<DesktopHost> desktop_host_;
};

#endif  // RUNNER_FLUTTER_WINDOW_H_
