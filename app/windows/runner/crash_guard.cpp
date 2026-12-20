#include "crash_guard.h"

#include <windows.h>

namespace {

constexpr int kMaxPath = 1024;

// The path of the mark, written by SetCrashFile on the platform thread
// and read by the filter on whichever thread crashed: |g_path_set| is 1
// only while |g_path| is whole.
wchar_t g_path[kMaxPath] = {};
volatile LONG g_path_set = 0;
volatile LONG g_entered = 0;
LPTOP_LEVEL_EXCEPTION_FILTER g_previous = nullptr;
void* g_exe_base = nullptr;
void* g_flutter_base = nullptr;

char* Put(char* out, const char* text) {
  while (*text != '\0') *out++ = *text++;
  return out;
}

char* PutHex(char* out, unsigned long long value, int digits) {
  for (int shift = (digits - 1) * 4; shift >= 0; shift -= 4) {
    *out++ = "0123456789ABCDEF"[(value >> shift) & 0xF];
  }
  return out;
}

// Runs in a crashed process: no allocation of its own, no locks of the
// runtime, only a few system calls and a buffer on the stack. One of the
// calls is not free of the heap: CreateFileW allocates from the process
// heap while it translates the path. With a corrupted heap it can fault
// again inside the filter; the mark is then lost and the previous filter
// is not called (a known limit, see crash_guard.h).
LONG WINAPI Filter(EXCEPTION_POINTERS* info) {
  if (InterlockedExchange(&g_entered, 1) == 0 &&
      InterlockedCompareExchange(&g_path_set, 1, 1) == 1 &&
      info != nullptr && info->ExceptionRecord != nullptr) {
    const EXCEPTION_RECORD* record = info->ExceptionRecord;
    void* address = record->ExceptionAddress;
    void* base = nullptr;
    MEMORY_BASIC_INFORMATION region;
    if (VirtualQuery(address, &region, sizeof(region)) == sizeof(region)) {
      base = region.AllocationBase;
    }
    const char* module = "other";
    if (base != nullptr && base == g_exe_base) {
      module = "exe";
    } else if (base != nullptr && base == g_flutter_base) {
      module = "flutter";
    }
    const unsigned long long offset =
        static_cast<unsigned long long>(reinterpret_cast<ULONG_PTR>(address) -
                                        reinterpret_cast<ULONG_PTR>(base));
    char line[128];
    char* end = Put(line, "mnemos-crash 1 seh\ncode=");
    end = PutHex(end, record->ExceptionCode, 8);
    end = Put(end, " offset=");
    end = PutHex(end, offset, 16);
    end = Put(end, " module=");
    end = Put(end, module);
    *end++ = '\n';
    HANDLE file = CreateFileW(g_path, GENERIC_WRITE, 0, nullptr, CREATE_ALWAYS,
                              FILE_ATTRIBUTE_NORMAL, nullptr);
    if (file != INVALID_HANDLE_VALUE) {
      DWORD written = 0;
      WriteFile(file, line, static_cast<DWORD>(end - line), &written, nullptr);
      CloseHandle(file);
    }
  }
  // The exception goes on as it would without this filter.
  return g_previous != nullptr ? g_previous(info) : EXCEPTION_CONTINUE_SEARCH;
}

}  // namespace

void InstallCrashGuard() {
  g_exe_base = GetModuleHandleW(nullptr);
  g_previous = SetUnhandledExceptionFilter(Filter);
}

bool SetCrashFile(const std::string& utf8_path) {
  if (utf8_path.empty()) return false;
  wchar_t path[kMaxPath];
  // Without the terminating zero in the input, none is written: the size
  // is checked against the buffer less one.
  int n = MultiByteToWideChar(CP_UTF8, MB_ERR_INVALID_CHARS, utf8_path.c_str(),
                              static_cast<int>(utf8_path.size()), path,
                              kMaxPath - 1);
  if (n <= 0) return false;
  path[n] = L'\0';
  // Loaded by now; found here, not in the filter (the loader lock).
  g_flutter_base = GetModuleHandleW(L"flutter_windows.dll");
  InterlockedExchange(&g_path_set, 0);
  for (int i = 0; i <= n; i++) g_path[i] = path[i];
  InterlockedExchange(&g_path_set, 1);
  return true;
}
