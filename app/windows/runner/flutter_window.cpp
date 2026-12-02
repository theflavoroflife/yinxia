#include "flutter_window.h"

#include <optional>

#include "flutter/generated_plugin_registrant.h"

FlutterWindow::FlutterWindow(const flutter::DartProject& project)
    : project_(project) {}

FlutterWindow::~FlutterWindow() {}

bool FlutterWindow::OnCreate() {
  if (!Win32Window::OnCreate()) {
    return false;
  }

  // Self-drawn title bar (window_frame.h). Off at first: the window starts
  // with the system frame and Dart switches it on per the user's setting.
  window_frame_ = std::make_unique<WindowFrame>(GetHandle());

  RECT frame = GetClientArea();

  // The size here must match the window dimensions to avoid unnecessary surface
  // creation / destruction in the startup path.
  flutter_controller_ = std::make_unique<flutter::FlutterViewController>(
      frame.right - frame.left, frame.bottom - frame.top, project_);
  // Ensure that basic setup of the controller was successful.
  if (!flutter_controller_->engine() || !flutter_controller_->view()) {
    return false;
  }
  RegisterPlugins(flutter_controller_->engine());
  desktop_host_ = std::make_unique<DesktopHost>(
      flutter_controller_->engine()->messenger(), GetHandle(),
      window_frame_.get());
  // Child windows are placed relative to the parent's client area, so the
  // base class keeps the view at the client origin (0, 0) with or without a
  // system frame. The view also has to step aside for the title strip and the
  // resize edges (window_frame.h); it is destroyed with the controller, i.e.
  // after window_frame_, which removes the subclass in its destructor.
  const HWND view = flutter_controller_->view()->GetNativeWindow();
  SetChildContent(view);
  window_frame_->AttachView(view);

  flutter_controller_->engine()->SetNextFrameCallback([&]() {
    this->Show();
  });

  // Flutter can complete the first frame before the "show window" callback is
  // registered. The following call ensures a frame is pending to ensure the
  // window is shown. It is a no-op if the first frame hasn't completed yet.
  flutter_controller_->ForceRedraw();

  return true;
}

void FlutterWindow::OnDestroy() {
  desktop_host_ = nullptr;
  window_frame_ = nullptr;
  if (flutter_controller_) {
    flutter_controller_ = nullptr;
  }

  Win32Window::OnDestroy();
}

LRESULT
FlutterWindow::MessageHandler(HWND hwnd, UINT const message,
                              WPARAM const wparam,
                              LPARAM const lparam) noexcept {
  if (window_frame_) {
    const bool was_maximized = window_frame_->maximized();
    // WM_NCCALCSIZE / WM_NCHITTEST while the custom title bar is on.
    if (std::optional<LRESULT> result =
            window_frame_->HandleMessage(message, wparam, lparam)) {
      return *result;
    }
    if (message == WM_SIZE && window_frame_->maximized() != was_maximized &&
        desktop_host_) {
      desktop_host_->NotifyWindowMaximized(window_frame_->maximized());
    }
  }

  if (desktop_host_) {
    std::optional<LRESULT> result =
        desktop_host_->HandleMessage(hwnd, message, wparam, lparam);
    if (result) {
      return *result;
    }
  }

  // Give Flutter, including plugins, an opportunity to handle window messages.
  if (flutter_controller_) {
    std::optional<LRESULT> result =
        flutter_controller_->HandleTopLevelWindowProc(hwnd, message, wparam,
                                                      lparam);
    if (result) {
      return *result;
    }
  }

  switch (message) {
    case WM_FONTCHANGE:
      flutter_controller_->engine()->ReloadSystemFonts();
      break;
  }

  return Win32Window::MessageHandler(hwnd, message, wparam, lparam);
}
