#include "floating_lyrics.h"

#include <d2d1helper.h>
#include <windowsx.h>

#include <algorithm>

namespace {

constexpr wchar_t kClassName[] = L"Yinxia.FloatingLyrics";

// Command ids of the window's menu.
constexpr int kMenuLock = 1;
constexpr int kMenuDualLine = 2;
constexpr int kMenuSizeSmall = 3;
constexpr int kMenuSizeMedium = 4;
constexpr int kMenuSizeLarge = 5;
constexpr int kMenuClose = 6;

// Font sizes behind the menu's three choices, DIP.
constexpr int kSizeSmall = 32;
constexpr int kSizeMedium = 44;
constexpr int kSizeLarge = 56;

// Colours, 0xRRGGBB. The unsung part is white and the sung part the app's
// primary red (theme.dart's YxPalette.primary), both on a dark outline so
// they read on light and dark backgrounds alike.
constexpr UINT32 kColourOutline = 0x101418;
constexpr UINT32 kColourPending = 0xF7F9FC;
constexpr UINT32 kColourSung = 0xFF3A3A;
constexpr float kOutlineAlpha = 0.66f;

// Layout, in DIP.
constexpr float kPadding = 14.0f;
constexpr float kLineGap = 6.0f;
constexpr float kSubScale = 0.62f;
constexpr float kOutlineWidth = 2.0f;

// Where the window goes when the user has not dragged it yet: its top edge
// sits this far down the screen's work area.
constexpr float kDefaultTop = 0.72f;

// The font. "Microsoft YaHei" is the UI font on Chinese Windows; DirectWrite
// falls back to another face wherever it is missing or lacks a glyph.
constexpr wchar_t kFontFamily[] = L"Microsoft YaHei";

}  // namespace

FloatingLyrics::FloatingLyrics(Callbacks callbacks)
    : callbacks_(std::move(callbacks)) {}

FloatingLyrics::~FloatingLyrics() {
  if (window_ != nullptr) {
    ::DestroyWindow(window_);  // WM_DESTROY clears window_
  }
  target_.Reset();
  if (old_bitmap_ != nullptr) {
    ::SelectObject(memory_dc_, old_bitmap_);
  }
  if (bitmap_ != nullptr) {
    ::DeleteObject(bitmap_);
  }
  if (memory_dc_ != nullptr) {
    ::DeleteDC(memory_dc_);
  }
  if (screen_dc_ != nullptr) {
    ::ReleaseDC(nullptr, screen_dc_);
  }
}

bool FloatingLyrics::EnsureWindow() {
  if (window_ != nullptr) {
    return true;
  }
  WNDCLASSW window_class{};
  window_class.style = CS_DBLCLKS;
  window_class.lpfnWndProc = &FloatingLyrics::WndProc;
  window_class.hInstance = ::GetModuleHandle(nullptr);
  window_class.hCursor = ::LoadCursorW(nullptr, IDC_ARROW);
  window_class.lpszClassName = kClassName;
  if (::RegisterClassW(&window_class) == 0 &&
      ::GetLastError() != ERROR_CLASS_ALREADY_EXISTS) {
    return false;
  }
  // Layered: we paint every pixel with its own alpha. Tool window: no taskbar
  // button and no Alt+Tab entry. NoActivate: clicking or dragging it never
  // takes the keyboard focus away from the window the user is working in.
  // Deliberately not owned by the main window, so it survives the player
  // going to the tray.
  const HWND window = ::CreateWindowExW(
      WS_EX_LAYERED | WS_EX_TOOLWINDOW | WS_EX_TOPMOST | WS_EX_NOACTIVATE,
      kClassName, L"", WS_POPUP, 0, 0, 0, 0, nullptr, nullptr,
      window_class.hInstance, this);
  return window != nullptr;
}

void FloatingLyrics::EnsureResources() {
  if (target_ != nullptr) {
    return;
  }
  if (d2d_ == nullptr &&
      FAILED(D2D1CreateFactory(D2D1_FACTORY_TYPE_SINGLE_THREADED,
                               d2d_.GetAddressOf()))) {
    return;
  }
  if (dwrite_ == nullptr &&
      FAILED(::DWriteCreateFactory(
          DWRITE_FACTORY_TYPE_SHARED, __uuidof(IDWriteFactory),
          reinterpret_cast<IUnknown**>(dwrite_.GetAddressOf())))) {
    return;
  }
  // A render target that draws into a GDI device context: the result is an
  // ordinary bitmap we can hand to UpdateLayeredWindow. Per-pixel alpha
  // means no ClearType, hence grayscale text antialiasing below.
  const D2D1_RENDER_TARGET_PROPERTIES properties = D2D1::RenderTargetProperties(
      D2D1_RENDER_TARGET_TYPE_DEFAULT,
      D2D1::PixelFormat(DXGI_FORMAT_B8G8R8A8_UNORM,
                        D2D1_ALPHA_MODE_PREMULTIPLIED));
  if (FAILED(d2d_->CreateDCRenderTarget(&properties,
                                        target_.GetAddressOf()))) {
    return;
  }
  target_->SetTextAntialiasMode(D2D1_TEXT_ANTIALIAS_MODE_GRAYSCALE);
  target_->CreateSolidColorBrush(
      D2D1::ColorF(kColourOutline, kOutlineAlpha),
      outline_brush_.GetAddressOf());
  target_->CreateSolidColorBrush(D2D1::ColorF(kColourPending),
                                pending_brush_.GetAddressOf());
  target_->CreateSolidColorBrush(D2D1::ColorF(kColourSung),
                                sung_brush_.GetAddressOf());
  screen_dc_ = ::GetDC(nullptr);
  memory_dc_ = ::CreateCompatibleDC(screen_dc_);
}

void FloatingLyrics::EnsureFormat(
    Microsoft::WRL::ComPtr<IDWriteTextFormat>* slot, float px) {
  if (*slot != nullptr && (*slot)->GetFontSize() == px) {
    return;
  }
  dwrite_->CreateTextFormat(kFontFamily, nullptr, DWRITE_FONT_WEIGHT_BOLD,
                            DWRITE_FONT_STYLE_NORMAL, DWRITE_FONT_STRETCH_NORMAL,
                            px, L"", slot->ReleaseAndGetAddressOf());
  if (*slot != nullptr) {
    (*slot)->SetWordWrapping(DWRITE_WORD_WRAPPING_NO_WRAP);
    (*slot)->SetTextAlignment(DWRITE_TEXT_ALIGNMENT_LEADING);
    (*slot)->SetParagraphAlignment(DWRITE_PARAGRAPH_ALIGNMENT_NEAR);
  }
}

RECT FloatingLyrics::WorkArea() const {
  // The monitor the window's corner is on; the primary one while the window
  // has never been placed.
  POINT point{anchor_x_, anchor_y_};
  if (anchor_x_ < 0 || anchor_y_ < 0) {
    point = POINT{0, 0};
  }
  MONITORINFO info{};
  info.cbSize = sizeof(info);
  if (::GetMonitorInfoW(::MonitorFromPoint(point, MONITOR_DEFAULTTONEAREST),
                       &info)) {
    return info.rcWork;
  }
  RECT fallback{};
  fallback.right = ::GetSystemMetrics(SM_CXSCREEN);
  fallback.bottom = ::GetSystemMetrics(SM_CYSCREEN);
  return fallback;
}

bool FloatingLyrics::Show(int x, int y) {
  if (!EnsureWindow()) {
    return false;
  }
  anchor_x_ = x;
  anchor_y_ = y;
  dpi_ = ::GetDpiForWindow(window_);
  shown_ = true;
  Layout();
  ::ShowWindow(window_, SW_SHOWNA);
  return true;
}

void FloatingLyrics::Hide() {
  shown_ = false;
  if (window_ != nullptr) {
    ::ShowWindow(window_, SW_HIDE);
  }
}

void FloatingLyrics::SetLabels(const FloatingLyricsLabels& labels) {
  labels_ = labels;
}

void FloatingLyrics::SetOptions(const FloatingLyricsOptions& options) {
  const bool reflow =
      options.font_size != options_.font_size ||
      options.dual_line != options_.dual_line;
  options_ = options;
  if (window_ == nullptr) {
    return;
  }
  if (reflow) {
    Layout();
  } else {
    ApplyClickThrough();
    Render();
  }
}

void FloatingLyrics::SetLine(const std::wstring& text,
                             const std::wstring& sub) {
  if (text == text_ && sub == sub_) {
    return;
  }
  text_ = text;
  sub_ = sub;
  played_ = -1.0;
  if (window_ != nullptr) {
    Layout();
  }
}

void FloatingLyrics::SetProgress(double played) {
  if (played == played_) {
    return;
  }
  played_ = played;
  // Only repaint the sweep. Passing a destination would move the window
  // back to its old position during the system's drag loop.
  if (window_ != nullptr && shown_) {
    Render();
  }
}

void FloatingLyrics::Layout() {
  if (window_ == nullptr) {
    return;
  }
  EnsureResources();
  ApplyClickThrough();
  if (target_ == nullptr || dwrite_ == nullptr) {
    return;
  }

  const bool has_text = !text_.empty();
  const bool has_sub = options_.dual_line && !sub_.empty();
  if (!has_text && !has_sub) {
    // Nothing to show. The window stays where it is and just goes fully
    // transparent (and click-through, see ApplyClickThrough).
    Render();
    return;
  }

  const float scale = Scale();
  const float pad = kPadding * scale;
  const RECT work = WorkArea();
  const float max_text =
      std::max(100.0f, static_cast<float>(work.right - work.left) - pad * 2.0f);

  // Set the type, measure, and if a line is wider than the screen allows
  // scale everything down and measure once more.
  float widest = 0.0f;
  DWRITE_TEXT_METRICS main_metrics{};
  DWRITE_TEXT_METRICS sub_metrics{};
  float fit = 1.0f;
  for (int pass = 0; pass < 3; pass++) {
    EnsureFormat(&main_format_, options_.font_size * scale * fit);
    EnsureFormat(&sub_format_, options_.font_size * kSubScale * scale * fit);
    main_layout_.Reset();
    sub_layout_.Reset();
    widest = 0.0f;
    if (has_text) {
      dwrite_->CreateTextLayout(text_.c_str(),
                                static_cast<UINT32>(text_.size()),
                                main_format_.Get(), 1.0e6f, 1.0e6f,
                                main_layout_.GetAddressOf());
      if (main_layout_ != nullptr &&
          SUCCEEDED(main_layout_->GetMetrics(&main_metrics))) {
        widest = std::max(widest, main_metrics.widthIncludingTrailingWhitespace);
      }
    }
    if (has_sub) {
      dwrite_->CreateTextLayout(sub_.c_str(),
                                static_cast<UINT32>(sub_.size()),
                                sub_format_.Get(), 1.0e6f, 1.0e6f,
                                sub_layout_.GetAddressOf());
      if (sub_layout_ != nullptr &&
          SUCCEEDED(sub_layout_->GetMetrics(&sub_metrics))) {
        widest = std::max(widest, sub_metrics.widthIncludingTrailingWhitespace);
      }
    }
    if (widest <= max_text || fit <= 0.15f) {
      break;
    }
    fit *= max_text / widest;
  }

  const int new_width =
      static_cast<int>(std::ceil(pad * 2.0f + widest));
  const int new_height = static_cast<int>(std::ceil(
      pad * 2.0f + main_metrics.height +
      (has_sub ? kLineGap * scale + sub_metrics.height : 0.0f)));
  main_height_ = main_metrics.height;
  sub_height_ = sub_metrics.height;
  EnsureBitmap(new_width, new_height);

  // Where the window goes. Dragged by the user: its top-left corner stays
  // put. Never dragged: centred, in the lower part of the screen. Either way
  // it is kept on the monitor.
  const int work_width = work.right - work.left;
  const int work_height = work.bottom - work.top;
  int left = anchor_x_ >= 0
                 ? anchor_x_
                 : work.left + (work_width - width_) / 2;
  int top = anchor_y_ >= 0
                ? anchor_y_
                : work.top + static_cast<int>(work_height * kDefaultTop);
  left = std::clamp(left, static_cast<int>(work.left), std::max(static_cast<int>(work.left), static_cast<int>(work.right) - width_));
  top = std::clamp(top, static_cast<int>(work.top), std::max(static_cast<int>(work.top), static_cast<int>(work.bottom) - height_));
  POINT destination{left, top};
  Render(moving_ ? nullptr : &destination);
}

void FloatingLyrics::EnsureBitmap(int width, int height) {
  if (bitmap_ != nullptr && width_ == width && height_ == height) {
    return;
  }
  if (old_bitmap_ != nullptr) {
    ::SelectObject(memory_dc_, old_bitmap_);
    old_bitmap_ = nullptr;
  }
  if (bitmap_ != nullptr) {
    ::DeleteObject(bitmap_);
  }
  BITMAPINFO info{};
  info.bmiHeader.biSize = sizeof(BITMAPINFOHEADER);
  info.bmiHeader.biWidth = width;
  info.bmiHeader.biHeight = -height;  // top-down
  info.bmiHeader.biPlanes = 1;
  info.bmiHeader.biBitCount = 32;
  info.bmiHeader.biCompression = BI_RGB;
  void* bits = nullptr;
  bitmap_ = ::CreateDIBSection(screen_dc_, &info, DIB_RGB_COLORS, &bits,
                               nullptr, 0);
  if (bitmap_ == nullptr) {
    width_ = 0;
    height_ = 0;
    return;
  }
  old_bitmap_ = ::SelectObject(memory_dc_, bitmap_);
  width_ = width;
  height_ = height;
  const RECT bounds{0, 0, width, height};
  target_->BindDC(memory_dc_, &bounds);
}

void FloatingLyrics::Render(POINT* destination) {
  if (target_ == nullptr || bitmap_ == nullptr) {
    return;
  }
  const bool has_text = !text_.empty();
  const bool has_sub = options_.dual_line && !sub_.empty();
  // Windows skips alpha-zero pixels before asking for WM_NCHITTEST.
  // One alpha step makes the gaps and padding part of the drag handle.
  const float background_alpha =
      (has_text || has_sub) && !options_.locked ? 1.0f / 255.0f : 0.0f;
  target_->BeginDraw();
  target_->Clear(D2D1::ColorF(0.0f, 0.0f, 0.0f, background_alpha));
  const float scale = Scale();
  const float pad = kPadding * scale;
  if (has_text && main_layout_ != nullptr) {
    const bool karaoke = played_ >= 0.0;
    DrawLine(main_layout_.Get(), D2D1::Point2F(pad, pad), main_height_,
             karaoke, karaoke ? SweepX(main_layout_.Get()) : 0.0f);
  }
  if (has_sub && sub_layout_ != nullptr) {
    DrawLine(sub_layout_.Get(),
             D2D1::Point2F(pad, pad + main_height_ + kLineGap * scale),
             sub_height_, false, 0.0f);
  }
  if (FAILED(target_->EndDraw())) {
    return;
  }
  SIZE size{width_, height_};
  POINT source{0, 0};
  BLENDFUNCTION blend{};
  blend.BlendOp = AC_SRC_OVER;
  blend.SourceConstantAlpha = 255;
  blend.AlphaFormat = AC_SRC_ALPHA;
  ::UpdateLayeredWindow(window_, screen_dc_, destination, &size, memory_dc_,
                        &source, 0, &blend, ULW_ALPHA);
}

void FloatingLyrics::DrawLine(IDWriteTextLayout* layout, D2D1_POINT_2F origin,
                              float height, bool karaoke, float sweep) {
  // Outline first: the glyphs themselves, stamped in the outline colour a
  // little way up, down, left and right. Then the text, in two passes when
  // the line has word timing: everything in the unsung colour, and the part
  // behind the sweep again in the sung colour.
  const float r = kOutlineWidth * Scale();
  const D2D1_POINT_2F stamps[8] = {
      D2D1::Point2F(r, 0),   D2D1::Point2F(-r, 0),  D2D1::Point2F(0, r),
      D2D1::Point2F(0, -r),  D2D1::Point2F(r, r),   D2D1::Point2F(-r, r),
      D2D1::Point2F(r, -r),  D2D1::Point2F(-r, -r),
  };
  for (const D2D1_POINT_2F& stamp : stamps) {
    target_->DrawTextLayout(
        D2D1::Point2F(origin.x + stamp.x, origin.y + stamp.y), layout,
        outline_brush_.Get());
  }
  target_->DrawTextLayout(origin, layout, pending_brush_.Get());
  if (karaoke && sweep > 0.5f) {
    target_->PushAxisAlignedClip(
        D2D1::RectF(origin.x - r * 2.0f, origin.y - r * 2.0f, origin.x + sweep,
                    origin.y + height + r * 2.0f),
        D2D1_ANTIALIAS_MODE_PER_PRIMITIVE);
    target_->DrawTextLayout(origin, layout, sung_brush_.Get());
    target_->PopAxisAlignedClip();
  }
}

float FloatingLyrics::SweepX(IDWriteTextLayout* layout) const {
  // played_ counts UTF-16 code units; DirectWrite measures whole clusters
  // (a character plus its combining marks, a surrogate pair). The sweep is
  // the leading edge of the cluster the count lands in, plus that share of
  // the cluster's width.
  const double length = static_cast<double>(text_.size());
  if (played_ >= length) {
    return 1.0e6f;
  }
  const UINT32 position = static_cast<UINT32>(played_);
  const float share = static_cast<float>(played_ - position);
  float start = 0.0f;
  float next = 0.0f;
  for (UINT32 at = position; at <= static_cast<UINT32>(text_.size()); at++) {
    DWRITE_HIT_TEST_METRICS metrics{};
    float x = 0.0f;
    float y = 0.0f;
    // (The current Windows SDK takes the trailing-hit flag by value.)
    if (FAILED(layout->HitTestTextPosition(at, FALSE, &x, &y, &metrics))) {
      break;
    }
    const float leading = metrics.width > 0.0f ? metrics.left : x;
    if (at == position) {
      start = leading;
    } else if (leading > start) {
      next = leading;
      break;
    }
  }
  if (next <= start) {
    DWRITE_TEXT_METRICS metrics{};
    if (SUCCEEDED(layout->GetMetrics(&metrics))) {
      next = metrics.widthIncludingTrailingWhitespace;
    }
  }
  return start + (next - start) * share;
}

void FloatingLyrics::ApplyClickThrough() {
  if (window_ == nullptr) {
    return;
  }
  // Locked, or showing nothing at all: let every click through to whatever
  // is underneath. An unlocked window with text on it is the drag handle.
  const bool shows_something = !text_.empty() || (options_.dual_line && !sub_.empty());
  const bool pass_through = options_.locked || !shows_something;
  const LONG_PTR style = ::GetWindowLongPtrW(window_, GWL_EXSTYLE);
  const LONG_PTR wanted =
      pass_through ? (style | WS_EX_TRANSPARENT) : (style & ~WS_EX_TRANSPARENT);
  if (wanted == style) {
    return;
  }
  ::SetWindowLongPtrW(window_, GWL_EXSTYLE, wanted);
  ::SetWindowPos(window_, nullptr, 0, 0, 0, 0,
                 SWP_NOMOVE | SWP_NOSIZE | SWP_NOZORDER | SWP_NOACTIVATE |
                     SWP_FRAMECHANGED);
}

void FloatingLyrics::ToggleLocked() {
  auto options = options_;
  options.locked = !options.locked;
  SetOptions(options);
  NotifyOptions();
}

void FloatingLyrics::NotifyOptions() {
  if (callbacks_.on_options_changed) {
    callbacks_.on_options_changed(options_);
  }
}

void FloatingLyrics::ShowMenu(POINT screen) {
  HMENU menu = ::CreatePopupMenu();
  if (menu == nullptr) {
    return;
  }
  const int size = options_.font_size;
  ::AppendMenuW(menu, MF_STRING | (options_.locked ? MF_CHECKED : 0), kMenuLock,
                labels_.lock.c_str());
  ::AppendMenuW(menu, MF_STRING | (options_.dual_line ? MF_CHECKED : 0),
                kMenuDualLine, labels_.dual_line.c_str());
  ::AppendMenuW(menu, MF_SEPARATOR, 0, nullptr);
  ::AppendMenuW(menu, MF_STRING | (size <= kSizeSmall ? MF_CHECKED : 0),
                kMenuSizeSmall, labels_.size_small.c_str());
  ::AppendMenuW(
      menu,
      MF_STRING | (size > kSizeSmall && size <= kSizeMedium ? MF_CHECKED : 0),
      kMenuSizeMedium, labels_.size_medium.c_str());
  ::AppendMenuW(menu, MF_STRING | (size > kSizeMedium ? MF_CHECKED : 0),
                kMenuSizeLarge, labels_.size_large.c_str());
  ::AppendMenuW(menu, MF_SEPARATOR, 0, nullptr);
  ::AppendMenuW(menu, MF_STRING, kMenuClose, labels_.close.c_str());

  // KB135788: a popup menu only closes on an outside click if its window is
  // the foreground one. Take the foreground for the menu and give it
  // straight back to the window the user was working in.
  const HWND previous = ::GetForegroundWindow();
  ::SetForegroundWindow(window_);
  const int picked = ::TrackPopupMenu(
      menu, TPM_RETURNCMD | TPM_RIGHTBUTTON | TPM_NONOTIFY, screen.x, screen.y,
      0, window_, nullptr);
  ::PostMessageW(window_, WM_NULL, 0, 0);
  if (previous != nullptr && previous != window_) {
    ::SetForegroundWindow(previous);
  }
  ::DestroyMenu(menu);

  switch (picked) {
    case kMenuLock:
      ToggleLocked();
      break;
    case kMenuDualLine:
      options_.dual_line = !options_.dual_line;
      Layout();
      NotifyOptions();
      break;
    case kMenuSizeSmall:
    case kMenuSizeMedium:
    case kMenuSizeLarge: {
      const int chosen = picked == kMenuSizeSmall   ? kSizeSmall
                         : picked == kMenuSizeMedium ? kSizeMedium
                                                     : kSizeLarge;
      if (chosen != options_.font_size) {
        options_.font_size = chosen;
        Layout();
        NotifyOptions();
      }
      break;
    }
    case kMenuClose:
      Hide();
      if (callbacks_.on_closed) {
        callbacks_.on_closed();
      }
      break;
    default:
      break;  // Dismissed.
  }
}

LRESULT CALLBACK FloatingLyrics::WndProc(HWND window, UINT message,
                                         WPARAM wparam, LPARAM lparam) {
  FloatingLyrics* self = reinterpret_cast<FloatingLyrics*>(
      ::GetWindowLongPtrW(window, GWLP_USERDATA));
  if (message == WM_NCCREATE) {
    auto* create = reinterpret_cast<CREATESTRUCTW*>(lparam);
    self = static_cast<FloatingLyrics*>(create->lpCreateParams);
    ::SetWindowLongPtrW(window, GWLP_USERDATA, reinterpret_cast<LONG_PTR>(self));
    self->window_ = window;
  }
  if (self != nullptr && self->window_ == window) {
    return self->HandleMessage(message, wparam, lparam);
  }
  return ::DefWindowProcW(window, message, wparam, lparam);
}

LRESULT FloatingLyrics::HandleMessage(UINT message, WPARAM wparam,
                                      LPARAM lparam) {
  switch (message) {
    case WM_NCHITTEST:
      // Only an unlocked window with text on it is ever asked (the others
      // are WS_EX_TRANSPARENT). All of it is the drag handle; the menu and
      // the lock toggle hang off the non-client mouse messages this brings.
      return HTCAPTION;
    case WM_NCRBUTTONUP:
      ShowMenu(POINT{GET_X_LPARAM(lparam), GET_Y_LPARAM(lparam)});
      return 0;
    case WM_NCLBUTTONDBLCLK:
      ToggleLocked();
      return 0;
    case WM_ENTERSIZEMOVE:
      moving_ = true;
      return 0;
    case WM_EXITSIZEMOVE: {
      moving_ = false;
      RECT rect{};
      if (!::GetWindowRect(window_, &rect)) {
        return 0;
      }
      anchor_x_ = rect.left;
      anchor_y_ = rect.top;
      if (callbacks_.on_moved) {
        callbacks_.on_moved(rect.left, rect.top);
      }
      return 0;
    }
    case WM_DPICHANGED:
      // The window moved to a monitor with another scale factor: everything
      // is laid out again from DIP.
      dpi_ = HIWORD(wparam);
      Layout();
      return 0;
    case WM_DESTROY:
      window_ = nullptr;
      shown_ = false;
      moving_ = false;
      return 0;
    default:
      return ::DefWindowProcW(window_, message, wparam, lparam);
  }
}

