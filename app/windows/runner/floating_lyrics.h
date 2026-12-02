#ifndef RUNNER_FLOATING_LYRICS_H_
#define RUNNER_FLOATING_LYRICS_H_

#include <windows.h>

#include <d2d1.h>
#include <dwrite.h>
#include <wrl/client.h>

#include <functional>
#include <string>

// Floating desktop lyrics (design.md 7.8): a small always-on-top window with
// no frame and a transparent background that shows the line being sung, the
// way NetEase Cloud Music's desktop lyrics do.
//
// Flutter owns the content. Dart decides which line is current and how far
// the karaoke sweep has got and pushes both here; this class only paints what
// it is given (DirectWrite + Direct2D into a layered window) and reports what
// the user does with the window back:
//   * unlocked: the whole window is a drag handle (HTCAPTION, so Windows runs
//     the move loop), a double-click locks it, a right-click opens a menu;
//   * locked (or showing no text): click-through, so it never gets in the way
//     of whatever is underneath.
//
// The window is a tool window (no taskbar button, not in Alt+Tab), never
// takes focus, and is not owned by the main window: it stays up while the
// player sits in the tray.
//
// Keep this file and floating_lyrics.cpp pure ASCII (see main.cpp).
struct FloatingLyricsOptions {
  // Click-through and not draggable.
  bool locked = false;

  // Show the second line when Dart supplied one.
  bool dual_line = true;

  // Font size of the main line, in DIP.
  int font_size = 44;
};

// Labels of the window's right-click menu. Dart sends them, like it does for
// the tray menu: user-visible strings stay on the Dart side.
struct FloatingLyricsLabels {
  std::wstring lock;
  std::wstring dual_line;
  std::wstring size_small;
  std::wstring size_medium;
  std::wstring size_large;
  std::wstring close;
};

class FloatingLyrics {
 public:
  struct Callbacks {
    // The user picked "close" in the window's menu.
    std::function<void()> on_closed;

    // The user changed something through the window itself (menu, double-click).
    std::function<void(const FloatingLyricsOptions& options)> on_options_changed;

    // The user dragged the window. Screen coordinates, physical pixels.
    std::function<void(int x, int y)> on_moved;
  };

  explicit FloatingLyrics(Callbacks callbacks);
  ~FloatingLyrics();

  FloatingLyrics(const FloatingLyrics&) = delete;
  FloatingLyrics& operator=(const FloatingLyrics&) = delete;

  // Creates the window if needed and shows it. |x| / |y| below 0 mean "put it
  // where it goes by default" (centred, in the lower part of the screen).
  // Returns false if the window could not be created; every other call is
  // then a no-op.
  bool Show(int x, int y);

  void Hide();

  void SetLabels(const FloatingLyricsLabels& labels);

  void SetOptions(const FloatingLyricsOptions& options);

  // |text| is the line being sung, |sub| an optional second line (its
  // translation, or the next line). Both empty = nothing to show: the window
  // becomes fully transparent and click-through.
  void SetLine(const std::wstring& text, const std::wstring& sub);

  // How far the karaoke sweep has got, as a (possibly fractional) count of
  // UTF-16 code units into |text|. Negative = the line has no word timing;
  // it is drawn in one colour.
  void SetProgress(double played);

  static LRESULT CALLBACK WndProc(HWND window, UINT message, WPARAM wparam,
                                  LPARAM lparam);
  LRESULT HandleMessage(UINT message, WPARAM wparam, LPARAM lparam);

  bool EnsureWindow();
  void EnsureResources();
  void EnsureFormat(Microsoft::WRL::ComPtr<IDWriteTextFormat>* slot, float px);
  // Measures the lines, sizes and places the window, paints it.
  void Layout();
  void Render(POINT* destination = nullptr);
  void DrawLine(IDWriteTextLayout* layout, D2D1_POINT_2F origin, float height,
                bool karaoke, float sweep);
  float SweepX(IDWriteTextLayout* layout) const;
  void EnsureBitmap(int width, int height);
  void ApplyClickThrough();
  void ShowMenu(POINT screen);
  void ToggleLocked();
  void NotifyOptions();

  RECT WorkArea() const;
  float Scale() const { return dpi_ / 96.0f; }

  Callbacks callbacks_;
  FloatingLyricsOptions options_;
  FloatingLyricsLabels labels_;

  HWND window_ = nullptr;
  bool shown_ = false;
  bool moving_ = false;

  std::wstring text_;
  std::wstring sub_;
  double played_ = -1.0;

  // Where the window's top-left corner goes. Negative = default position.
  int anchor_x_ = -1;
  int anchor_y_ = -1;
  UINT dpi_ = 96;

  int width_ = 0;
  int height_ = 0;
  float main_height_ = 0.0f;
  float sub_height_ = 0.0f;

  Microsoft::WRL::ComPtr<ID2D1Factory> d2d_;
  Microsoft::WRL::ComPtr<IDWriteFactory> dwrite_;
  Microsoft::WRL::ComPtr<ID2D1DCRenderTarget> target_;
  Microsoft::WRL::ComPtr<ID2D1SolidColorBrush> outline_brush_;
  Microsoft::WRL::ComPtr<ID2D1SolidColorBrush> pending_brush_;
  Microsoft::WRL::ComPtr<ID2D1SolidColorBrush> sung_brush_;
  Microsoft::WRL::ComPtr<IDWriteTextFormat> main_format_;
  Microsoft::WRL::ComPtr<IDWriteTextFormat> sub_format_;
  Microsoft::WRL::ComPtr<IDWriteTextLayout> main_layout_;
  Microsoft::WRL::ComPtr<IDWriteTextLayout> sub_layout_;

  HDC screen_dc_ = nullptr;
  HDC memory_dc_ = nullptr;
  HBITMAP bitmap_ = nullptr;
  HGDIOBJ old_bitmap_ = nullptr;
};

#endif  // RUNNER_FLOATING_LYRICS_H_
