#ifndef RUNNER_FLUTTER_WINDOW_H_
#define RUNNER_FLUTTER_WINDOW_H_

#include <flutter/dart_project.h>
#include <flutter/flutter_view_controller.h>
#include <flutter/method_channel.h>
#include <flutter/encodable_value.h>

#include <memory>
#include <string>

#include "win32_window.h"

// A window that does nothing but host a Flutter view.
class FlutterWindow : public Win32Window {
 public:
  // Creates a new FlutterWindow hosting a Flutter view running |project|.
  explicit FlutterWindow(const flutter::DartProject& project);
  virtual ~FlutterWindow();

 protected:
  // Win32Window:
  bool OnCreate() override;
  void OnDestroy() override;
  LRESULT MessageHandler(HWND window, UINT const message, WPARAM const wparam,
                         LPARAM const lparam) noexcept override;

 private:
  // Copies the recovery key, kept out of the clipboard history.
  bool CopySecret(const std::string& utf8);

  // The project to run.
  flutter::DartProject project_;

  // The Flutter instance hosted by this window.
  std::unique_ptr<flutter::FlutterViewController> flutter_controller_;

  // «io.github.notoboto.mnemos/window»: setSecure (screens with secrets).
  std::unique_ptr<flutter::MethodChannel<flutter::EncodableValue>>
      window_channel_;

  // The Windows session was locked (Win+L): the app lock may lock too
  // (requirements 8.5), as on Android when the screen goes off.
  std::unique_ptr<flutter::MethodChannel<flutter::EncodableValue>>
      screen_channel_;
  bool session_notifications_ = false;

  // «io.github.notoboto.mnemos/key_printer»: printPage (the recovery key,
  // key_printer.cpp).
  std::unique_ptr<flutter::MethodChannel<flutter::EncodableValue>>
      key_printer_channel_;

  // «io.github.notoboto.mnemos/diag»: setCrashFile (crash_guard.cpp).
  std::unique_ptr<flutter::MethodChannel<flutter::EncodableValue>>
      diag_channel_;

  // A print job is open: its modal dialogs (the driver's «Save as» too)
  // let the app run, a second «Print» is ignored (review).
  bool printing_ = false;
};

#endif  // RUNNER_FLUTTER_WINDOW_H_
