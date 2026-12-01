#ifndef RUNNER_AUDIO_DEVICES_H_
#define RUNNER_AUDIO_DEVICES_H_

#include <windows.h>

#include <mmdeviceapi.h>
#include <wrl/client.h>

// Watches the default audio output device (FR-5.6 on Windows: pause when
// headphones are unplugged). MMDevice's IMMNotificationClient calls back on a
// system thread; we only post a window message from there so the UI thread
// (DesktopHost) can forward it to Dart.
//
// Message ids: WM_APP + 1 tray, + 2 / + 3 media_session.h, + 4 this file.
class AudioDeviceWatcher {
 public:
  static constexpr UINT kDeviceChangedMessage = WM_APP + 4;

  explicit AudioDeviceWatcher(HWND window);

  // Registers the notification client. Returns false when MMDevice is not
  // available (no audio service); nothing is watched then.
  bool Start();

  ~AudioDeviceWatcher();

 private:
  HWND window_;
  Microsoft::WRL::ComPtr<IMMDeviceEnumerator> enumerator_;
  Microsoft::WRL::ComPtr<IMMNotificationClient> client_;
  bool registered_ = false;
};

#endif  // RUNNER_AUDIO_DEVICES_H_
