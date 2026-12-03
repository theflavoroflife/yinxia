#include "window_frame.h"

#include <commctrl.h>
#include <windowsx.h>

namespace {

// Subclass id of the Flutter view (AttachView).
constexpr UINT_PTR kViewSubclassId = 1;
// DesktopHost, MediaSession and AudioDevices use WM_APP + 1 through + 4.
constexpr UINT kRefreshAfterRestore = WM_APP + 5;

// Thickness of the resize zones, in logical pixels. Left / right / bottom
// sit in the invisible frame a WS_THICKFRAME window has outside its visible
// area (the client rect is clipped to the monitor, so these are mostly
// off-screen); the top edge has to come out of the visible client area.
constexpr double kSideBorder = 6;
constexpr double kTopBorder = 4;

RECT Scaled(const RECT& logical, double scale) {
  RECT out{};
  out.left = static_cast<LONG>(logical.left * scale);
  out.top = static_cast<LONG>(logical.top * scale);
  out.right = static_cast<LONG>(logical.right * scale);
  out.bottom = static_cast<LONG>(logical.bottom * scale);
  return out;
}

}  // namespace

WindowFrame::WindowFrame(HWND window) : window_(window) {
  maximized_ = ::IsZoomed(window) != FALSE;
}

WindowFrame::~WindowFrame() {
  if (view_ != nullptr) {
    ::RemoveWindowSubclass(view_, &WindowFrame::ViewProc, kViewSubclassId);
  }
}

void WindowFrame::AttachView(HWND view) {
  if (view == nullptr || view_ != nullptr) {
    return;
  }
  if (::SetWindowSubclass(view, &WindowFrame::ViewProc, kViewSubclassId,
                          reinterpret_cast<DWORD_PTR>(this))) {
    view_ = view;
  }
}

LRESULT CALLBACK WindowFrame::ViewProc(HWND window, UINT message,
                                       WPARAM wparam, LPARAM lparam,
                                       UINT_PTR subclass_id,
                                       DWORD_PTR ref_data) {
  auto* frame = reinterpret_cast<WindowFrame*>(ref_data);
  if (message == WM_NCHITTEST && frame->enabled_) {
    const LRESULT hit = frame->HitTest(
        POINT{GET_X_LPARAM(lparam), GET_Y_LPARAM(lparam)});
    // Anything that is not plain client area (title strip, resize edges) is
    // left to the top-level window, which answers with that same hit.
    if (hit != HTCLIENT) {
      return HTTRANSPARENT;
    }
  }
  return ::DefSubclassProc(window, message, wparam, lparam);
}

void WindowFrame::Refresh() {
  // Ask for a WM_NCCALCSIZE right now instead of waiting for the next resize:
  // that message is what switches between the system frame and the stretched
  // client area.
  ::SetWindowPos(window_, nullptr, 0, 0, 0, 0,
                 SWP_FRAMECHANGED | SWP_NOMOVE | SWP_NOSIZE | SWP_NOZORDER |
                     SWP_NOACTIVATE);
}

double WindowFrame::Scale() const {
  const UINT dpi = ::GetDpiForWindow(window_);
  return dpi == 0 ? 1.0 : dpi / 96.0;
}

void WindowFrame::SetEnabled(bool enabled) {
  if (enabled_ == enabled) {
    return;
  }
  enabled_ = enabled;
  Refresh();
}

void WindowFrame::SetCaption(double height, std::vector<RECT> exclusions) {
  caption_height_ = height;
  exclusions_ = std::move(exclusions);
}

void WindowFrame::Minimize() {
  // Let the window procedure handle the transition after the Flutter method
  // call returns, like a press of the native minimize button.
  ::PostMessageW(window_, WM_SYSCOMMAND, SC_MINIMIZE, 0);
}

void WindowFrame::ToggleMaximized() {
  ::ShowWindow(window_, ::IsZoomed(window_) ? SW_RESTORE : SW_MAXIMIZE);
}

void WindowFrame::Close() {
  // The same message the system title bar's X sends, so "close to tray" and
  // the exit-request path behave exactly as they do for the system button.
  ::PostMessageW(window_, WM_CLOSE, 0, 0);
}

std::optional<LRESULT> WindowFrame::HandleMessage(UINT message,
                                                  WPARAM wparam,
                                                  LPARAM lparam) {
  if (message == WM_SIZE) {
    if (wparam == SIZE_MINIMIZED) {
      minimized_ = true;
    } else if (minimized_ &&
               (wparam == SIZE_RESTORED || wparam == SIZE_MAXIMIZED)) {
      minimized_ = false;
      if (enabled_) {
        // Refresh after the system finishes restoring the window. This is
        // the same frame recalculation as changing the title bar setting.
        ::PostMessageW(window_, kRefreshAfterRestore, 0, 0);
      }
    }
    // SIZE_MINIMIZED (1), SIZE_RESTORED (0): not maximized.
    maximized_ = wparam == SIZE_MAXIMIZED;
    return std::nullopt;
  }
  if (message == kRefreshAfterRestore) {
    if (enabled_ && !::IsIconic(window_)) {
      Refresh();
    }
    return 0;
  }
  if (!enabled_) {
    return std::nullopt;
  }

  switch (message) {
    case WM_NCCALCSIZE: {
      // wParam == FALSE (creation): leave the proposed window rect alone,
      // which makes it the client rect. Returning 0 is all that is needed.
      if (wparam == FALSE) {
        return 0;
      }
      auto* params = reinterpret_cast<NCCALCSIZE_PARAMS*>(lparam);
      RECT* client = &params->rgrc[0];
      MONITORINFO monitor{};
      monitor.cbSize = sizeof(monitor);
      if (::GetMonitorInfoW(
              ::MonitorFromWindow(window_, MONITOR_DEFAULTTONEAREST),
              &monitor)) {
        // A maximized window is bigger than the work area by its whole frame.
        if (::IsZoomed(window_)) {
          *client = monitor.rcWork;
        } else {
          // Snapped to an edge (or dragged partly off-screen): the invisible
          // borders hang off the work area. Clip them so no client pixels
          // end up outside the monitor.
          if (client->left < monitor.rcWork.left) {
            client->left = monitor.rcWork.left;
          }
          if (client->right > monitor.rcWork.right) {
            client->right = monitor.rcWork.right;
          }
          if (client->top < monitor.rcWork.top) {
            client->top = monitor.rcWork.top;
          }
          if (client->bottom > monitor.rcWork.bottom) {
            client->bottom = monitor.rcWork.bottom;
          }
        }
      }
      return 0;
    }
    case WM_NCHITTEST:
      return HitTest(POINT{GET_X_LPARAM(lparam), GET_Y_LPARAM(lparam)});
  }
  return std::nullopt;
}

LRESULT WindowFrame::HitTest(POINT screen) const {
  RECT win{};
  ::GetWindowRect(window_, &win);
  const double scale = Scale();

  // A maximized window cannot be resized; its window edges are off-screen
  // anyway.
  if (!maximized_) {
    const int side = static_cast<int>(kSideBorder * scale);
    const int top = static_cast<int>(kTopBorder * scale);
    const bool left = screen.x < win.left + side;
    const bool right = screen.x >= win.right - side;
    const bool top_edge = screen.y < win.top + top;
    const bool bottom = screen.y >= win.bottom - side;
    if (top_edge) {
      return left ? HTTOPLEFT : right ? HTTOPRIGHT : HTTOP;
    }
    if (bottom) {
      return left ? HTBOTTOMLEFT : right ? HTBOTTOMRIGHT : HTBOTTOM;
    }
    if (left) {
      return HTLEFT;
    }
    if (right) {
      return HTRIGHT;
    }
  }

  POINT client = screen;
  ::ScreenToClient(window_, &client);
  if (client.y >= 0 &&
      client.y < static_cast<LONG>(caption_height_ * scale)) {
    for (const RECT& logical : exclusions_) {
      const RECT physical = Scaled(logical, scale);
      if (::PtInRect(&physical, client)) {
        return HTCLIENT;
      }
    }
    return HTCAPTION;
  }
  return HTCLIENT;
}
