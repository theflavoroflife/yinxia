#include "flutter_window.h"

#include <variant>
#include <wincred.h>
#include <flutter/method_channel.h>
#include <flutter/standard_method_codec.h>

#include "flutter/generated_plugin_registrant.h"

namespace {
// design.md 19.4: store the opaque credential in Windows Credential Manager.
void RegisterCredentials(flutter::BinaryMessenger* messenger) {
  using flutter::EncodableMap;
  using flutter::EncodableValue;
  flutter::MethodChannel<EncodableValue> channel(
      messenger, "yinxia/credentials", &flutter::StandardMethodCodec::GetInstance());
  channel.SetMethodCallHandler([](const auto& call, auto result) {
    const auto* args = std::get_if<EncodableMap>(call.arguments());
    const auto get = [&](const char* name) -> const std::string* {
      if (!args) return nullptr;
      auto it = args->find(EncodableValue(name));
      return it == args->end() ? nullptr : std::get_if<std::string>(&it->second);
    };
    const auto* id = get("id");
    if (!id || id->size() != 36 || id->find_first_not_of("0123456789abcdefABCDEF-") != id->npos) {
      result->Error("invalid_arg");
      return;
    }
    std::wstring target = L"yinxia/account/";
    target.append(id->begin(), id->end());
    if (call.method_name() == "read") {
      PCREDENTIALW credential = nullptr;
      if (CredReadW(target.c_str(), CRED_TYPE_GENERIC, 0, &credential)) {
        std::string value(reinterpret_cast<const char*>(credential->CredentialBlob),
                          credential->CredentialBlobSize);
        CredFree(credential);
        result->Success(EncodableValue(value));
      } else if (GetLastError() == ERROR_NOT_FOUND) {
        result->Success();
      } else {
        result->Error("credential_error");
      }
    } else if (call.method_name() == "write") {
      const auto* value = get("value");
      if (!value || value->size() > CRED_MAX_CREDENTIAL_BLOB_SIZE) {
        result->Error("invalid_arg");
        return;
      }
      CREDENTIALW credential{};
      credential.Type = CRED_TYPE_GENERIC;
      credential.TargetName = target.data();
      credential.Persist = CRED_PERSIST_LOCAL_MACHINE;
      credential.CredentialBlobSize = static_cast<DWORD>(value->size());
      credential.CredentialBlob = reinterpret_cast<LPBYTE>(const_cast<char*>(value->data()));
      if (CredWriteW(&credential, 0)) result->Success();
      else result->Error("credential_error");
    } else if (call.method_name() == "delete") {
      if (CredDeleteW(target.c_str(), CRED_TYPE_GENERIC, 0) || GetLastError() == ERROR_NOT_FOUND)
        result->Success();
      else
        result->Error("credential_error");
    } else {
      result->NotImplemented();
    }
  });
}
}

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
  RegisterCredentials(flutter_controller_->engine()->messenger());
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
