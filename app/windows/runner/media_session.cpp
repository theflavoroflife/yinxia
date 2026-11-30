#include "media_session.h"

#include <SystemMediaTransportControlsInterop.h>
#include <roapi.h>
#include <shcore.h>
#include <shlwapi.h>
#include <windows.foundation.h>
#include <windows.storage.streams.h>
#include <wrl/event.h>
#include <wrl/implements.h>
#include <wrl/wrappers/corewrappers.h>

#include <vector>

namespace {

namespace wf = ABI::Windows::Foundation;
namespace wm = ABI::Windows::Media;
namespace wss = ABI::Windows::Storage::Streams;
using Microsoft::WRL::Callback;
using Microsoft::WRL::ComPtr;
using Microsoft::WRL::FtmBase;
using Microsoft::WRL::Implements;
using Microsoft::WRL::RuntimeClassFlags;
using Microsoft::WRL::ClassicCom;
using Microsoft::WRL::Wrappers::HStringReference;

using ButtonHandler =
    wf::ITypedEventHandler<wm::SystemMediaTransportControls*,
                           wm::SystemMediaTransportControlsButtonPressedEventArgs*>;
using SeekHandler =
    wf::ITypedEventHandler<wm::SystemMediaTransportControls*,
                           wm::PlaybackPositionChangeRequestedEventArgs*>;

// Covers are 320px JPEGs from the core's cache (a few dozen KB); anything
// past this is not a cover and not worth holding in memory.
constexpr DWORD kMaxThumbnailBytes = 16 * 1024 * 1024;

wf::TimeSpan Ticks(int64_t ms) {
  wf::TimeSpan span;
  span.Duration = ms * 10000;  // 100ns units.
  return span;
}

HStringReference Ref(const std::wstring& s) {
  return HStringReference(s.c_str(), static_cast<unsigned int>(s.size()));
}

wm::MediaPlaybackStatus ToWinRt(MediaSession::Status status) {
  switch (status) {
    case MediaSession::Status::kPlaying:
      return wm::MediaPlaybackStatus_Playing;
    case MediaSession::Status::kPaused:
      return wm::MediaPlaybackStatus_Paused;
    case MediaSession::Status::kStopped:
      return wm::MediaPlaybackStatus_Stopped;
    case MediaSession::Status::kClosed:
      break;
  }
  return wm::MediaPlaybackStatus_Closed;
}

bool SameDisplay(const MediaSession::State& a, const MediaSession::State& b) {
  return a.title == b.title && a.artist == b.artist && a.album == b.album &&
         a.cover_path == b.cover_path;
}

}  // namespace

MediaSession::MediaSession(HWND window) : window_(window) {}

MediaSession::~MediaSession() {
  if (!controls_) {
    return;
  }
  controls_->remove_ButtonPressed(button_token_);
  if (seek_registered_) {
    ComPtr<wm::ISystemMediaTransportControls2> controls2;
    if (SUCCEEDED(controls_.As(&controls2))) {
      controls2->remove_PlaybackPositionChangeRequested(seek_token_);
    }
  }
  controls_->put_PlaybackStatus(wm::MediaPlaybackStatus_Closed);
  controls_->put_IsEnabled(false);
}

// static
const char* MediaSession::ButtonName(WPARAM button) {
  switch (static_cast<wm::SystemMediaTransportControlsButton>(button)) {
    case wm::SystemMediaTransportControlsButton_Play:
      return "play";
    case wm::SystemMediaTransportControlsButton_Pause:
      return "pause";
    case wm::SystemMediaTransportControlsButton_Stop:
      return "stop";
    case wm::SystemMediaTransportControlsButton_Next:
      return "next";
    case wm::SystemMediaTransportControlsButton_Previous:
      return "previous";
    default:
      return nullptr;
  }
}

bool MediaSession::EnsureControls() {
  if (controls_) {
    return true;
  }
  if (init_failed_) {
    return false;
  }
  // Only fails on systems without SMTC (Server Core, Windows 7); retrying
  // on every state push would not change that.
  init_failed_ = true;

  ComPtr<ISystemMediaTransportControlsInterop> interop;
  HRESULT hr = ::RoGetActivationFactory(
      HStringReference(RuntimeClass_Windows_Media_SystemMediaTransportControls)
          .Get(),
      IID_PPV_ARGS(&interop));
  if (FAILED(hr)) {
    return false;
  }
  ComPtr<wm::ISystemMediaTransportControls> controls;
  hr = interop->GetForWindow(window_, IID_PPV_ARGS(&controls));
  if (FAILED(hr)) {
    return false;
  }

  // The events arrive on a thread-pool thread: the handlers must be agile
  // (FtmBase) and may only hand the work to the UI thread. They capture the
  // HWND, not |this|; a post to a destroyed window is simply dropped.
  HWND window = window_;
  auto on_button = Callback<Implements<RuntimeClassFlags<ClassicCom>,
                                       ButtonHandler, FtmBase>>(
      [window](wm::ISystemMediaTransportControls*,
               wm::ISystemMediaTransportControlsButtonPressedEventArgs* args)
          -> HRESULT {
        wm::SystemMediaTransportControlsButton button;
        if (args != nullptr && SUCCEEDED(args->get_Button(&button))) {
          ::PostMessageW(window, kButtonMessage, static_cast<WPARAM>(button),
                         0);
        }
        return S_OK;
      });
  if (!on_button ||
      FAILED(controls->add_ButtonPressed(on_button.Get(), &button_token_))) {
    return false;
  }

  // Seek from the flyout's progress bar (Windows 11). Optional: without
  // ISystemMediaTransportControls2 the card simply has no timeline.
  ComPtr<wm::ISystemMediaTransportControls2> controls2;
  if (SUCCEEDED(controls.As(&controls2))) {
    auto on_seek = Callback<Implements<RuntimeClassFlags<ClassicCom>,
                                       SeekHandler, FtmBase>>(
        [window](wm::ISystemMediaTransportControls*,
                 wm::IPlaybackPositionChangeRequestedEventArgs* args)
            -> HRESULT {
          wf::TimeSpan position;
          if (args != nullptr &&
              SUCCEEDED(args->get_RequestedPlaybackPosition(&position))) {
            ::PostMessageW(window, kSeekMessage, 0,
                           static_cast<LPARAM>(position.Duration / 10000));
          }
          return S_OK;
        });
    if (on_seek && SUCCEEDED(controls2->add_PlaybackPositionChangeRequested(
                       on_seek.Get(), &seek_token_))) {
      seek_registered_ = true;
    }
  }

  controls->put_IsPlayEnabled(true);
  controls->put_IsPauseEnabled(true);
  // Stop would read as "drop the queue"; we map it to pause anyway, so the
  // card does not offer it.
  controls->put_IsStopEnabled(false);
  controls_ = controls;
  init_failed_ = false;
  return true;
}

void MediaSession::Update(const State& state) {
  if (state.status == Status::kClosed) {
    if (!controls_ || (has_last_ && last_.status == Status::kClosed)) {
      return;
    }
    controls_->put_PlaybackStatus(wm::MediaPlaybackStatus_Closed);
    ComPtr<wm::ISystemMediaTransportControlsDisplayUpdater> display;
    if (SUCCEEDED(controls_->get_DisplayUpdater(&display))) {
      display->ClearAll();
      display->Update();
    }
    // Disabled = Windows stops routing the media keys to us, so they go
    // back to whatever else is playing.
    controls_->put_IsEnabled(false);
    last_ = state;
    has_last_ = true;
    return;
  }
  if (!EnsureControls()) {
    return;
  }
  const bool reopened = !has_last_ || last_.status == Status::kClosed;
  if (reopened) {
    controls_->put_IsEnabled(true);
  }
  if (reopened || last_.status != state.status) {
    controls_->put_PlaybackStatus(ToWinRt(state.status));
  }
  if (reopened || last_.can_next != state.can_next) {
    controls_->put_IsNextEnabled(state.can_next);
  }
  if (reopened || last_.can_previous != state.can_previous) {
    controls_->put_IsPreviousEnabled(state.can_previous);
  }
  if (reopened || !SameDisplay(last_, state)) {
    UpdateDisplay(state);
  }
  if (reopened || last_.position_ms != state.position_ms ||
      last_.duration_ms != state.duration_ms) {
    UpdateTimeline(state);
  }
  last_ = state;
  has_last_ = true;
}

void MediaSession::UpdateDisplay(const State& state) {
  ComPtr<wm::ISystemMediaTransportControlsDisplayUpdater> display;
  if (FAILED(controls_->get_DisplayUpdater(&display))) {
    return;
  }
  display->put_Type(wm::MediaPlaybackType_Music);
  ComPtr<wm::IMusicDisplayProperties> music;
  if (SUCCEEDED(display->get_MusicProperties(&music))) {
    music->put_Title(Ref(state.title).Get());
    music->put_Artist(Ref(state.artist).Get());
    ComPtr<wm::IMusicDisplayProperties2> music2;
    if (SUCCEEDED(music.As(&music2))) {
      music2->put_AlbumTitle(Ref(state.album).Get());
    }
  }
  // nullptr clears the previous track's cover.
  ComPtr<wss::IRandomAccessStreamReference> thumbnail;
  if (!state.cover_path.empty()) {
    thumbnail = LoadThumbnail(state.cover_path);
  }
  display->put_Thumbnail(thumbnail.Get());
  display->Update();
}

void MediaSession::UpdateTimeline(const State& state) {
  ComPtr<wm::ISystemMediaTransportControls2> controls2;
  if (FAILED(controls_.As(&controls2))) {
    return;
  }
  ComPtr<IInspectable> instance;
  HRESULT hr = ::RoActivateInstance(
      HStringReference(
          RuntimeClass_Windows_Media_SystemMediaTransportControlsTimelineProperties)
          .Get(),
      &instance);
  ComPtr<wm::ISystemMediaTransportControlsTimelineProperties> timeline;
  if (FAILED(hr) || FAILED(instance.As(&timeline))) {
    return;
  }
  const int64_t duration = state.duration_ms > 0 ? state.duration_ms : 0;
  int64_t position = state.position_ms < 0 ? 0 : state.position_ms;
  if (position > duration) {
    position = duration;
  }
  timeline->put_StartTime(Ticks(0));
  timeline->put_EndTime(Ticks(duration));
  timeline->put_MinSeekTime(Ticks(0));
  timeline->put_MaxSeekTime(Ticks(duration));
  timeline->put_Position(Ticks(position));
  controls2->UpdateTimelineProperties(timeline.Get());
}

ComPtr<wss::IRandomAccessStreamReference> MediaSession::LoadThumbnail(
    const std::wstring& path) {
  // Read the whole file up front instead of handing Windows a file stream:
  // the cover cache may rewrite or evict the file while the card is up.
  // (RandomAccessStreamReference.CreateFromUri is no shortcut either: it is
  // meant for http/ms-appx URIs, not plain file paths of unpackaged apps.)
  HANDLE file = ::CreateFileW(path.c_str(), GENERIC_READ,
                              FILE_SHARE_READ | FILE_SHARE_DELETE, nullptr,
                              OPEN_EXISTING, FILE_ATTRIBUTE_NORMAL, nullptr);
  if (file == INVALID_HANDLE_VALUE) {
    return nullptr;
  }
  LARGE_INTEGER size{};
  std::vector<BYTE> bytes;
  if (::GetFileSizeEx(file, &size) && size.QuadPart > 0 &&
      size.QuadPart <= kMaxThumbnailBytes) {
    bytes.resize(static_cast<size_t>(size.QuadPart));
    DWORD read = 0;
    if (!::ReadFile(file, bytes.data(), static_cast<DWORD>(bytes.size()),
                    &read, nullptr) ||
        read != bytes.size()) {
      bytes.clear();
    }
  }
  ::CloseHandle(file);
  if (bytes.empty()) {
    return nullptr;
  }

  ComPtr<IStream> stream;
  stream.Attach(
      ::SHCreateMemStream(bytes.data(), static_cast<UINT>(bytes.size())));
  if (!stream) {
    return nullptr;
  }
  ComPtr<wss::IRandomAccessStream> random_access;
  if (FAILED(::CreateRandomAccessStreamOverStream(
          stream.Get(), BSOS_DEFAULT, IID_PPV_ARGS(&random_access)))) {
    return nullptr;
  }
  ComPtr<wss::IRandomAccessStreamReferenceStatics> statics;
  if (FAILED(::RoGetActivationFactory(
          HStringReference(
              RuntimeClass_Windows_Storage_Streams_RandomAccessStreamReference)
              .Get(),
          IID_PPV_ARGS(&statics)))) {
    return nullptr;
  }
  ComPtr<wss::IRandomAccessStreamReference> reference;
  if (FAILED(statics->CreateFromStream(random_access.Get(), &reference))) {
    return nullptr;
  }
  return reference;
}
