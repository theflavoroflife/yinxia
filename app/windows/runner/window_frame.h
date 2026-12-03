#ifndef RUNNER_WINDOW_FRAME_H_
#define RUNNER_WINDOW_FRAME_H_

#include <windows.h>

#include <optional>
#include <vector>

// Self-drawn title bar (design.md 7.1 landing note, 2026-12-02).
//
// The window keeps its WS_OVERLAPPEDWINDOW styles, so Windows still owns the
// drop shadow, snapping, Alt+Space and the taskbar thumbnail; but the client
// area is stretched over the whole window and Flutter paints the title strip
// itself (logo, search box, theme / settings icons, window buttons).
//
// The standard "custom frame" pair of messages does it:
//   WM_NCCALCSIZE  Return 0 with the proposed rect as the client rect. A
//                  maximized or snapped window hangs off its monitor on
//                  purpose (the invisible resize borders), so the client rect
//                  is pinned back to the monitor's work area.
//   WM_NCHITTEST   Resize borders along the window edges; HTCAPTION for the
//                  title strip (Windows then runs the move loop, the
//                  double-click maximize and the right-click system menu by
//                  itself); HTCLIENT everywhere else. The parts of the strip
//                  Dart reported as interactive (search box, buttons) stay
//                  HTCLIENT so the Flutter view gets those clicks.
//
// The Flutter view is a child window covering the whole client area, so it is
// the window the mouse is over and the one Windows asks first (WM_NCHITTEST).
// Its default answer, HTCLIENT, would send every click straight to Flutter and
// the two messages above would never be consulted: the title strip could not
// be dragged and the edges could not be resized. AttachView subclasses the
// view and makes it answer HTTRANSPARENT wherever this frame would answer
// with a non-client hit; Windows then falls through to the top-level window,
// which gets the real WM_NCHITTEST and with it the standard move loop,
// double-click maximize, system menu and snapping. (Its placement needs no
// help: child windows are positioned relative to the parent's client area, so
// the usual "child at (0, 0), client size" is right with and without a frame.)
//
// The frame starts out disabled: the window is born with the system title bar
// and Dart turns the custom one on (setWindowFrame) when the user's setting
// says so. That way a Dart side that never comes up still leaves a window
// with a normal frame.
//
// Protocol with Dart (lib/platform/desktop_host.dart, channel
// "yinxia/desktop"): setWindowFrame, setCaptionRegions, minimizeWindow,
// toggleMaximizeWindow, closeWindow; native to Dart: windowMaximized.
//
// Keep this file and window_frame.cpp pure ASCII (see main.cpp).
class WindowFrame {
 public:
  explicit WindowFrame(HWND window);
  ~WindowFrame();

  WindowFrame(const WindowFrame&) = delete;
  WindowFrame& operator=(const WindowFrame&) = delete;

  bool enabled() const { return enabled_; }
  bool maximized() const { return maximized_; }

  void SetEnabled(bool enabled);

  // Makes Windows recompute the client area right away (WM_NCCALCSIZE). The
  // one that comes with CreateWindow arrives before this object exists, so
  // the window is born with the system frame's client area unless this runs.
  void Refresh();

  // |height| is the title strip height in logical (Dart) pixels. |exclusions|
  // are client-relative logical rectangles that stay clickable. Both are
  // stored in logical units and scaled at use time, so moving the window to
  // a monitor with another DPI needs no round trip.
  void SetCaption(double height, std::vector<RECT> exclusions);

  // Subclasses the Flutter view (see the top of this file). Must be called
  // after the view exists and while this object is alive; the destructor
  // removes the subclass.
  void AttachView(HWND view);

  void Minimize();
  void ToggleMaximized();
  void Close();

  // WM_SIZE (tracks the maximized state, whether or not the frame is on),
  // WM_NCCALCSIZE and WM_NCHITTEST (frame only). Returns a value when the
  // message was consumed.
  std::optional<LRESULT> HandleMessage(UINT message,
                                       WPARAM wparam,
                                       LPARAM lparam);

 private:
  static LRESULT CALLBACK ViewProc(HWND window, UINT message, WPARAM wparam,
                                   LPARAM lparam, UINT_PTR subclass_id,
                                   DWORD_PTR ref_data);

  double Scale() const;
  LRESULT HitTest(POINT screen) const;

  HWND window_ = nullptr;
  HWND view_ = nullptr;
  bool enabled_ = false;
  bool maximized_ = false;
  bool minimized_ = false;
  double caption_height_ = 56;
  std::vector<RECT> exclusions_;
};

#endif  // RUNNER_WINDOW_FRAME_H_
