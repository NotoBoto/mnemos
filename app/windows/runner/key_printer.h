#ifndef RUNNER_KEY_PRINTER_H_
#define RUNNER_KEY_PRINTER_H_

#include <windows.h>

#include <cstdint>
#include <string>
#include <vector>

// The parts of the recovery key page (app/lib/src/first_run/key_printer.dart,
// GdiKeyPrinter). The words are UTF-8, one per line; the QR is its modules,
// row by row, 1 for dark, without the quiet zone.
struct KeyPage {
  std::wstring job;
  std::wstring title;
  std::wstring header;
  std::vector<uint8_t>* words = nullptr;
  std::vector<uint8_t>* qr = nullptr;
  int qr_size = 0;
};

// Prints [page] after the system print dialog (PrintDlgEx), drawn with GDI:
// no printing library (owner's decision 17.12.2026). «Microsoft Print to
// PDF» makes a PDF. True when the dialog was shown (printed, or cancelled by
// the user); false when printing could not start or failed. Every copy of the
// words and the QR made here, and the buffers in [page], are zeroed.
bool PrintKeyPage(HWND owner, KeyPage& page);

#endif  // RUNNER_KEY_PRINTER_H_
