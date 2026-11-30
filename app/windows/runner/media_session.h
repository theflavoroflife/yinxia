#ifndef RUNNER_MEDIA_SESSION_H_
#define RUNNER_MEDIA_SESSION_H_

// System media controls (design.md 7.7): the media card in the Windows
// volume flyout / lock screen, plus the hardware media keys that Windows
// routes to whichever app owns the current SMTC session.
//
// Talks to Windows.Media.SystemMediaTransportControls through the raw ABI
// and WRL rather than C++/WinRT: no exceptions (the runner builds with
// _HAS_EXCEPTIONS=0), and everything here is a handful of property puts.
//
// Threading: every public method runs on the platform (UI) thread. The two
// WinRT events fire on a thread-pool thread; their handlers only PostMessage
// kButtonMessage / kSeekMessage to the window, and DesktopHost forwards
// those to Dart from the UI thread.
//
// Keep this file pure ASCII (see main.cpp).

#include <windows.h>
#include <windows.media.h>
#include <wrl/client.h>

#include <cstdint>
#include <string>

class MediaSession {
 public:
  // wParam = SystemMediaTransportControlsButton.
  static constexpr UINT kButtonMessage = WM_APP + 2;
  // lParam = requested position in milliseconds.
  static constexpr UINT kSeekMessage = WM_APP + 3;

  enum class Status { kPlaying, kPaused, kStopped, kClosed };

  struct State {
    Status status = Status::kClosed;
    std::wstring title;
    std::wstring artist;
    std::wstring album;
    std::wstring cover_path;
    bool can_previous = false;
    bool can_next = false;
    int64_t position_ms = 0;
    int64_t duration_ms = 0;
  };

  explicit MediaSession(HWND window);
  ~MediaSession();

  MediaSession(const MediaSession&) = delete;
  MediaSession& operator=(const MediaSession&) = delete;

  // Pushes the whole state; only the parts that changed reach WinRT.
  void Update(const State& state);

  // Wire name ("play", "next", ...) of a SystemMediaTransportControlsButton,
  // or nullptr for buttons we never enable (record, rewind, channel...).
  static const char* ButtonName(WPARAM button);

 private:
  bool EnsureControls();
  void UpdateDisplay(const State& state);
  void UpdateTimeline(const State& state);
  Microsoft::WRL::ComPtr<ABI::Windows::Storage::Streams::IRandomAccessStreamReference>
  LoadThumbnail(const std::wstring& path);

  HWND window_;
  bool init_failed_ = false;
  Microsoft::WRL::ComPtr<ABI::Windows::Media::ISystemMediaTransportControls>
      controls_;
  EventRegistrationToken button_token_{};
  EventRegistrationToken seek_token_{};
  bool seek_registered_ = false;

  // What WinRT currently shows, to skip redundant updates (Dart pushes a
  // fresh state every few seconds for the timeline alone).
  bool has_last_ = false;
  State last_;
};

#endif  // RUNNER_MEDIA_SESSION_H_
