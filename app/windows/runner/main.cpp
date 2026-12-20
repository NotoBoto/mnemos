#include <flutter/dart_project.h>
#include <flutter/flutter_view_controller.h>
#include <windows.h>

#include "crash_guard.h"
#include "flutter_window.h"
#include "utils.h"

namespace {

// One instance per user session (stage 3 review, B5): two processes on the
// same key files, databases and TDLib folders lose data. Held until exit.
//
// A debug build with the test backend (MNEMOS_TEST_BACKEND, defined by
// CMakeLists.txt for the Debug configuration only) has its own data folder
// and so its own mutex: an integration test starts beside the app that is
// open on the same PC and never raises its window. Two test builds still
// exclude each other.
constexpr const wchar_t kSingleInstanceMutex[] =
#ifdef MNEMOS_TEST_BACKEND
    L"Local\\io.github.notoboto.mnemos.single.test-backend";
#else
    L"Local\\io.github.notoboto.mnemos.single";
#endif

// Brings the first instance's window to the front (restored if minimised).
void ShowFirstInstance() {
  HWND window = ::FindWindowW(L"FLUTTER_RUNNER_WIN32_WINDOW", L"Mnemos");
  if (window == nullptr) return;
  if (::IsIconic(window)) {
    ::ShowWindow(window, SW_RESTORE);
  } else {
    ::ShowWindow(window, SW_SHOW);
  }
  ::SetForegroundWindow(window);
}

}  // namespace

int APIENTRY wWinMain(_In_ HINSTANCE instance, _In_opt_ HINSTANCE prev,
                      _In_ wchar_t *command_line, _In_ int show_command) {
  // Requirements 8.6: a crash of native code leaves a mark for the log.
  InstallCrashGuard();
  HANDLE single = ::CreateMutexW(nullptr, TRUE, kSingleInstanceMutex);
  const DWORD mutex_error = ::GetLastError();
  // ACCESS_DENIED: the first instance runs elevated and holds it.
  if (mutex_error == ERROR_ALREADY_EXISTS ||
      (single == nullptr && mutex_error == ERROR_ACCESS_DENIED)) {
    if (single != nullptr) ::CloseHandle(single);
    ShowFirstInstance();
    return EXIT_SUCCESS;
  }

  // Attach to console when present (e.g., 'flutter run') or create a
  // new console when running with a debugger.
  if (!::AttachConsole(ATTACH_PARENT_PROCESS) && ::IsDebuggerPresent()) {
    CreateAndAttachConsole();
  }

  // Initialize COM, so that it is available for use in the library and/or
  // plugins.
  ::CoInitializeEx(nullptr, COINIT_APARTMENTTHREADED);

  flutter::DartProject project(L"data");

  std::vector<std::string> command_line_arguments =
      GetCommandLineArguments();

  project.set_dart_entrypoint_arguments(std::move(command_line_arguments));

  FlutterWindow window(project);
  Win32Window::Point origin(10, 10);
  Win32Window::Size size(1280, 720);
  if (!window.Create(L"Mnemos", origin, size)) {
    return EXIT_FAILURE;
  }
  window.SetQuitOnClose(true);

  ::MSG msg;
  while (::GetMessage(&msg, nullptr, 0, 0)) {
    ::TranslateMessage(&msg);
    ::DispatchMessage(&msg);
  }

  ::CoUninitialize();
  if (single != nullptr) {
    ::ReleaseMutex(single);
    ::CloseHandle(single);
  }
  return EXIT_SUCCESS;
}
