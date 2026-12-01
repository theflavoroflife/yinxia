#include "audio_devices.h"

#include <wrl/implements.h>

namespace {

using Microsoft::WRL::ClassicCom;
using Microsoft::WRL::ComPtr;
using Microsoft::WRL::FtmBase;
using Microsoft::WRL::Make;
using Microsoft::WRL::RuntimeClass;
using Microsoft::WRL::RuntimeClassFlags;

// Classic COM callback object. MMDevice calls it on a system thread, so it
// is agile (FtmBase) and only posts a window message; the UI thread
// (DesktopHost::HandleMessage) does the rest. Every method other than
// OnDefaultDeviceChanged is a no-op. Windows reports a default-device change
// once per role (console + multimedia), so one unplug may post twice; the
// Dart side treats "pause" as idempotent.
class DeviceNotificationClient
    : public RuntimeClass<RuntimeClassFlags<ClassicCom>, FtmBase,
                          IMMNotificationClient> {
 public:
  DeviceNotificationClient(HWND window) : window_(window) {}

  STDMETHOD(OnDeviceStateChanged)(LPCWSTR, DWORD) override { return S_OK; }
  STDMETHOD(OnDeviceAdded)(LPCWSTR) override { return S_OK; }
  STDMETHOD(OnDeviceRemoved)(LPCWSTR) override { return S_OK; }
  STDMETHOD(OnDefaultDeviceChanged)(EDataFlow flow, ERole role, LPCWSTR) override {
    // eCommunications is the voice-chat device; switching it is not "the
    // headphones went away".
    if (flow == eRender && role != eCommunications) {
      ::PostMessageW(window_, AudioDeviceWatcher::kDeviceChangedMessage, 0, 0);
    }
    return S_OK;
  }
  STDMETHOD(OnPropertyValueChanged)(LPCWSTR, const PROPERTYKEY) override {
    return S_OK;
  }

 private:
  HWND window_;
};

}  // namespace

AudioDeviceWatcher::AudioDeviceWatcher(HWND window) : window_(window) {}

AudioDeviceWatcher::~AudioDeviceWatcher() {
  if (registered_ && enumerator_) {
    enumerator_->UnregisterEndpointNotificationCallback(client_.Get());
  }
}

bool AudioDeviceWatcher::Start() {
  if (registered_) {
    return true;
  }
  // The Flutter runner initializes COM (STA) before creating the window.
  HRESULT hr = ::CoCreateInstance(__uuidof(MMDeviceEnumerator), nullptr,
                                  CLSCTX_INPROC_SERVER, IID_PPV_ARGS(&enumerator_));
  if (FAILED(hr)) {
    return false;
  }
  ComPtr<DeviceNotificationClient> client = Make<DeviceNotificationClient>(window_);
  if (!client || FAILED(client.As(&client_))) {
    return false;
  }
  hr = enumerator_->RegisterEndpointNotificationCallback(client_.Get());
  registered_ = SUCCEEDED(hr);
  return registered_;
}
