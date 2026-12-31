#include "flutter_window.h"

#include <flutter/method_channel.h>
#include <flutter/standard_method_codec.h>

#include <wtsapi32.h>

#include <optional>
#include <string>

#include "crash_guard.h"
#include "flutter/generated_plugin_registrant.h"
#include "key_printer.h"

#ifndef WDA_EXCLUDEFROMCAPTURE
#define WDA_EXCLUDEFROMCAPTURE 0x00000011
#endif

namespace {

std::wstring Utf16(const std::string& utf8) {
  if (utf8.empty()) return std::wstring();
  int n = MultiByteToWideChar(CP_UTF8, 0, utf8.c_str(),
                              static_cast<int>(utf8.size()), nullptr, 0);
  std::wstring w(n, L'\0');
  if (n > 0) {
    MultiByteToWideChar(CP_UTF8, 0, utf8.c_str(),
                        static_cast<int>(utf8.size()), &w[0], n);
  }
  return w;
}

}  // namespace

FlutterWindow::FlutterWindow(const flutter::DartProject& project)
    : project_(project) {}

FlutterWindow::~FlutterWindow() {}

bool FlutterWindow::OnCreate() {
  if (!Win32Window::OnCreate()) {
    return false;
  }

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

  // Screens with secrets (requirements 8.5): the window is left out of
  // screenshots and screen capture while one is shown. Windows 10 2004+
  // has WDA_EXCLUDEFROMCAPTURE; older ones get WDA_MONITOR (a black window
  // in captures).
  window_channel_ =
      std::make_unique<flutter::MethodChannel<flutter::EncodableValue>>(
          flutter_controller_->engine()->messenger(),
          "io.github.notoboto.mnemos/window",
          &flutter::StandardMethodCodec::GetInstance());
  window_channel_->SetMethodCallHandler(
      [this](const flutter::MethodCall<flutter::EncodableValue>& call,
             std::unique_ptr<flutter::MethodResult<flutter::EncodableValue>>
                 result) {
        if (call.method_name() == "copySecret") {
          const auto* text = std::get_if<std::string>(call.arguments());
          result->Success(flutter::EncodableValue(
              text != nullptr && CopySecret(*text)));
          return;
        }
        if (call.method_name() == "clearClipboard") {
          if (OpenClipboard(GetHandle())) {
            EmptyClipboard();
            CloseClipboard();
          }
          result->Success();
          return;
        }
        if (call.method_name() != "setSecure") {
          result->NotImplemented();
          return;
        }
        const auto* on = std::get_if<bool>(call.arguments());
        HWND hwnd = GetHandle();
        if (on != nullptr && *on) {
          if (!SetWindowDisplayAffinity(hwnd, WDA_EXCLUDEFROMCAPTURE)) {
            SetWindowDisplayAffinity(hwnd, WDA_MONITOR);
          }
        } else {
          SetWindowDisplayAffinity(hwnd, WDA_NONE);
        }
        result->Success();
      });

  screen_channel_ =
      std::make_unique<flutter::MethodChannel<flutter::EncodableValue>>(
          flutter_controller_->engine()->messenger(),
          "io.github.notoboto.mnemos/screen",
          &flutter::StandardMethodCodec::GetInstance());
  session_notifications_ =
      WTSRegisterSessionNotification(GetHandle(), NOTIFY_FOR_THIS_SESSION);

  key_printer_channel_ =
      std::make_unique<flutter::MethodChannel<flutter::EncodableValue>>(
          flutter_controller_->engine()->messenger(),
          "io.github.notoboto.mnemos/key_printer",
          &flutter::StandardMethodCodec::GetInstance());
  key_printer_channel_->SetMethodCallHandler(
      [this](const flutter::MethodCall<flutter::EncodableValue>& call,
             std::unique_ptr<flutter::MethodResult<flutter::EncodableValue>>
                 result) {
        if (call.method_name() != "printPage") {
          result->NotImplemented();
          return;
        }
        const auto* args =
            std::get_if<flutter::EncodableMap>(call.arguments());
        if (args == nullptr) {
          result->Success(flutter::EncodableValue(false));
          return;
        }
        auto find = [args](const char* name) -> const flutter::EncodableValue* {
          auto it = args->find(flutter::EncodableValue(name));
          return it == args->end() ? nullptr : &it->second;
        };
        auto text = [&find](const char* name) {
          const auto* v = find(name);
          const auto* s = v ? std::get_if<std::string>(v) : nullptr;
          return s ? Utf16(*s) : std::wstring();
        };
        // The codec's own buffers: zeroed by PrintKeyPage after use.
        auto bytes = [&find](const char* name) -> std::vector<uint8_t>* {
          const auto* v = find(name);
          const auto* b = v ? std::get_if<std::vector<uint8_t>>(v) : nullptr;
          return const_cast<std::vector<uint8_t>*>(b);
        };
        KeyPage page;
        page.job = text("job");
        page.title = text("title");
        page.header = text("header");
        page.words = bytes("words");
        page.qr = bytes("qr");
        const auto* size = find("qrSize");
        const auto* n = size ? std::get_if<int32_t>(size) : nullptr;
        page.qr_size = n ? *n : 0;
        if (page.words == nullptr) {
          if (page.qr != nullptr) SecureZeroMemory(page.qr->data(), page.qr->size());
          result->Success(flutter::EncodableValue(false));
          return;
        }
        if (printing_) {
          SecureZeroMemory(page.words->data(), page.words->size());
          if (page.qr != nullptr) {
            SecureZeroMemory(page.qr->data(), page.qr->size());
          }
          result->Success(flutter::EncodableValue(true));
          return;
        }
        printing_ = true;
        bool ok = PrintKeyPage(GetAncestor(GetHandle(), GA_ROOT), page);
        printing_ = false;
        result->Success(flutter::EncodableValue(ok));
      });

  // Requirements 8.6: Dart names the file for a mark of a native crash.
  diag_channel_ =
      std::make_unique<flutter::MethodChannel<flutter::EncodableValue>>(
          flutter_controller_->engine()->messenger(),
          "io.github.notoboto.mnemos/diag",
          &flutter::StandardMethodCodec::GetInstance());
  diag_channel_->SetMethodCallHandler(
      [](const flutter::MethodCall<flutter::EncodableValue>& call,
         std::unique_ptr<flutter::MethodResult<flutter::EncodableValue>>
             result) {
#ifdef MNEMOS_TEST_BACKEND
        // Only a debug build with the test backend has this (CMakeLists.txt):
        // app/integration_test/crash_1_native_test.dart.
        if (call.method_name() == "test-backend-crash") {
          SetErrorMode(SEM_NOGPFAULTERRORBOX);  // no dialog of Windows
          *reinterpret_cast<volatile int*>(static_cast<ULONG_PTR>(8)) = 1;
        }
#endif
        if (call.method_name() != "setCrashFile") {
          result->NotImplemented();
          return;
        }
        const auto* path = std::get_if<std::string>(call.arguments());
        result->Success(
            flutter::EncodableValue(path != nullptr && SetCrashFile(*path)));
      });

  SetChildContent(flutter_controller_->view()->GetNativeWindow());

  flutter_controller_->engine()->SetNextFrameCallback([&]() {
    this->Show();
  });

  // Flutter can complete the first frame before the "show window" callback is
  // registered. The following call ensures a frame is pending to ensure the
  // window is shown. It is a no-op if the first frame hasn't completed yet.
  flutter_controller_->ForceRedraw();

  return true;
}

namespace {

// A clipboard format with a DWORD value (the clipboard history and the
// cloud clipboard read these, docs: «Clipboard formats»).
void SetDwordFormat(const wchar_t* name, DWORD value) {
  UINT format = RegisterClipboardFormatW(name);
  if (format == 0) return;
  HGLOBAL mem = GlobalAlloc(GMEM_MOVEABLE, sizeof(DWORD));
  if (mem == nullptr) return;
  void* p = GlobalLock(mem);
  if (p == nullptr) {
    GlobalFree(mem);
    return;
  }
  *static_cast<DWORD*>(p) = value;
  GlobalUnlock(mem);
  if (SetClipboardData(format, mem) == nullptr) GlobalFree(mem);
}

}  // namespace

// The recovery key (requirements 8.4): as text, kept out of the clipboard
// history (Win+V), the cloud clipboard and clipboard monitors.
bool FlutterWindow::CopySecret(const std::string& utf8) {
  int n = MultiByteToWideChar(CP_UTF8, 0, utf8.c_str(),
                              static_cast<int>(utf8.size()), nullptr, 0);
  if (n == 0 && !utf8.empty()) return false;
  HGLOBAL mem = GlobalAlloc(GMEM_MOVEABLE, (n + 1) * sizeof(wchar_t));
  if (mem == nullptr) return false;
  auto* w = static_cast<wchar_t*>(GlobalLock(mem));
  if (w == nullptr) {
    GlobalFree(mem);
    return false;
  }
  MultiByteToWideChar(CP_UTF8, 0, utf8.c_str(), static_cast<int>(utf8.size()),
                      w, n);
  w[n] = L'\0';
  GlobalUnlock(mem);
  if (!OpenClipboard(GetHandle())) {
    GlobalFree(mem);
    return false;
  }
  EmptyClipboard();
  bool ok = SetClipboardData(CF_UNICODETEXT, mem) != nullptr;
  if (!ok) GlobalFree(mem);
  SetDwordFormat(L"ExcludeClipboardContentFromMonitorProcessing", 0);
  SetDwordFormat(L"CanIncludeInClipboardHistory", 0);
  SetDwordFormat(L"CanUploadToCloudClipboard", 0);
  CloseClipboard();
  return ok;
}

void FlutterWindow::OnDestroy() {
  if (session_notifications_) {
    WTSUnRegisterSessionNotification(GetHandle());
    session_notifications_ = false;
  }
  diag_channel_ = nullptr;
  key_printer_channel_ = nullptr;
  screen_channel_ = nullptr;
  window_channel_ = nullptr;
  if (flutter_controller_) {
    flutter_controller_ = nullptr;
  }

  Win32Window::OnDestroy();
}

LRESULT
FlutterWindow::MessageHandler(HWND hwnd, UINT const message,
                              WPARAM const wparam,
                              LPARAM const lparam) noexcept {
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
    case WM_WTSSESSION_CHANGE:
      if (wparam == WTS_SESSION_LOCK && screen_channel_) {
        screen_channel_->InvokeMethod("off", nullptr);
      }
      break;
  }

  return Win32Window::MessageHandler(hwnd, message, wparam, lparam);
}
