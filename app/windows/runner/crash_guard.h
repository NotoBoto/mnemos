#ifndef RUNNER_CRASH_GUARD_H_
#define RUNNER_CRASH_GUARD_H_

#include <string>

// Crashes of native code for the app's diagnostic log (requirements 8.6;
// docs/ARCHITECTURE.md, section 6). An unhandled exception leaves one
// line in the file named by SetCrashFile: its code, the offset of its
// address in its memory region and whose module that is (exe, flutter,
// other). No names, no paths, no memory contents (INVARIANTS.md #25).
// The Dart side reads and deletes the file at the next start.
//
// Not caught: crashes before Dart has named the file, and exits that go
// past the unhandled exception filter (abort, __fastfail, a stack
// overflow that leaves no room for the filter). A crash with a corrupted
// process heap may leave no mark either: the filter allocates nothing
// itself, but CreateFileW does.

// Installs the filter. Called once, first thing in wWinMain.
void InstallCrashGuard();

// Sets the file the filter writes (UTF-8 path). False when the path does
// not fit the fixed buffer; the filter then keeps the path it had.
bool SetCrashFile(const std::string& utf8_path);

#endif  // RUNNER_CRASH_GUARD_H_
