#include "key_printer.h"

#include <commdlg.h>

#include <algorithm>

namespace {

void Wipe(std::wstring& s) {
  if (!s.empty()) SecureZeroMemory(&s[0], s.size() * sizeof(wchar_t));
  s.clear();
}

void Wipe(std::vector<uint8_t>* v) {
  if (v != nullptr && !v->empty()) SecureZeroMemory(v->data(), v->size());
}

std::wstring Wide(const std::vector<uint8_t>& utf8) {
  if (utf8.empty()) return std::wstring();
  const char* p = reinterpret_cast<const char*>(utf8.data());
  int n = MultiByteToWideChar(CP_UTF8, 0, p, static_cast<int>(utf8.size()),
                              nullptr, 0);
  std::wstring w(n, L'\0');
  if (n > 0) {
    MultiByteToWideChar(CP_UTF8, 0, p, static_cast<int>(utf8.size()), &w[0],
                        n);
  }
  return w;
}

std::vector<std::wstring> Lines(const std::wstring& text) {
  std::vector<std::wstring> lines;
  size_t at = 0;
  while (at <= text.size()) {
    size_t end = text.find(L'\n', at);
    if (end == std::wstring::npos) end = text.size();
    lines.push_back(text.substr(at, end - at));
    at = end + 1;
  }
  return lines;
}

HFONT Font(HDC dc, int points, int weight) {
  int height = -MulDiv(points, GetDeviceCaps(dc, LOGPIXELSY), 72);
  return CreateFontW(height, 0, 0, 0, weight, FALSE, FALSE, FALSE,
                     DEFAULT_CHARSET, OUT_DEFAULT_PRECIS, CLIP_DEFAULT_PRECIS,
                     CLEARTYPE_QUALITY, DEFAULT_PITCH | FF_SWISS, L"Segoe UI");
}

// Draws [text] word-wrapped from [top] in [left, right]; returns the bottom.
int Paragraph(HDC dc, HFONT font, const std::wstring& text, int left,
              int right, int top) {
  HGDIOBJ old = SelectObject(dc, font);
  RECT r{left, top, right, top};
  DrawTextW(dc, text.c_str(), static_cast<int>(text.size()), &r,
            DT_WORDBREAK | DT_NOPREFIX | DT_CALCRECT);
  r.right = right;
  DrawTextW(dc, text.c_str(), static_cast<int>(text.size()), &r,
            DT_WORDBREAK | DT_NOPREFIX);
  SelectObject(dc, old);
  return r.bottom;
}

// The page: as on the Android page (recoveryKeyPage) — the title, the
// header, the words numbered in rows of three (1 2 3 / 4 5 6 …, requirements
// 8.4), the QR with a quiet zone of four modules.
void DrawPage(HDC dc, const KeyPage& page, const std::vector<std::wstring>& words) {
  const int dpi_x = GetDeviceCaps(dc, LOGPIXELSX);
  const int dpi_y = GetDeviceCaps(dc, LOGPIXELSY);
  const int width = GetDeviceCaps(dc, HORZRES);
  // 0.75 inch from the paper's edge, less the part the printer cannot reach.
  const int left =
      std::max(0, dpi_x * 3 / 4 - GetDeviceCaps(dc, PHYSICALOFFSETX));
  const int right = width - left;
  int y = std::max(0, dpi_y * 3 / 4 - GetDeviceCaps(dc, PHYSICALOFFSETY));

  SetBkMode(dc, TRANSPARENT);
  SetTextColor(dc, RGB(0, 0, 0));
  HFONT title = Font(dc, 20, FW_SEMIBOLD);
  HFONT text = Font(dc, 11, FW_NORMAL);
  HFONT word = Font(dc, 14, FW_NORMAL);

  y = Paragraph(dc, title, page.title, left, right, y) + dpi_y / 6;
  y = Paragraph(dc, text, page.header, left, right, y) + dpi_y / 4;

  HGDIOBJ old = SelectObject(dc, word);
  TEXTMETRICW tm{};
  GetTextMetricsW(dc, &tm);
  const int row = tm.tmHeight * 8 / 5;
  const int column = (right - left) / 3;
  const int number = dpi_x * 2 / 5;  // the number's box, right-aligned
  for (size_t i = 0; i < words.size(); i++) {
    const int x = left + static_cast<int>(i % 3) * column;
    const int top = y + static_cast<int>(i / 3) * row;
    std::wstring n = std::to_wstring(i + 1) + L".";
    RECT nr{x, top, x + number, top + row};
    SetTextColor(dc, RGB(0x55, 0x55, 0x55));
    DrawTextW(dc, n.c_str(), static_cast<int>(n.size()), &nr,
              DT_RIGHT | DT_SINGLELINE | DT_NOPREFIX);
    RECT wr{x + number + dpi_x / 10, top, x + column, top + row};
    SetTextColor(dc, RGB(0, 0, 0));
    DrawTextW(dc, words[i].c_str(), static_cast<int>(words[i].size()), &wr,
              DT_LEFT | DT_SINGLELINE | DT_NOPREFIX);
  }
  SelectObject(dc, old);
  y += static_cast<int>((words.size() + 2) / 3) * row + dpi_y / 4;

  // The QR: 2.2 inches with the quiet zone, whole device pixels a module.
  const int n = page.qr_size;
  if (n > 0 && page.qr != nullptr &&
      page.qr->size() == static_cast<size_t>(n) * n) {
    const int quiet = 4;
    const int module = std::max(1, dpi_x * 11 / 5 / (n + 2 * quiet));
    const int qx = left + quiet * module;
    const int qy = y + quiet * module;
    HBRUSH black = CreateSolidBrush(RGB(0, 0, 0));
    for (int r = 0; r < n; r++) {
      for (int c = 0; c < n; c++) {
        if ((*page.qr)[static_cast<size_t>(r) * n + c] == 0) continue;
        RECT m{qx + c * module, qy + r * module, qx + (c + 1) * module,
               qy + (r + 1) * module};
        FillRect(dc, &m, black);
      }
    }
    DeleteObject(black);
  }
  DeleteObject(title);
  DeleteObject(text);
  DeleteObject(word);
}

}  // namespace

bool PrintKeyPage(HWND owner, KeyPage& page) {
  PRINTDLGEXW pd{};
  pd.lStructSize = sizeof(pd);
  pd.hwndOwner = owner;
  pd.Flags = PD_RETURNDC | PD_NOPAGENUMS | PD_NOSELECTION |
             PD_NOCURRENTPAGE | PD_USEDEVMODECOPIESANDCOLLATE;
  pd.nStartPage = START_PAGE_GENERAL;
  HRESULT hr = PrintDlgExW(&pd);
  bool shown = SUCCEEDED(hr);
  bool ok = shown;
  if (shown && pd.dwResultAction == PD_RESULT_PRINT && pd.hDC != nullptr) {
    std::wstring all = Wide(*page.words);
    std::vector<std::wstring> words = Lines(all);
    Wipe(all);
    DOCINFOW doc{};
    doc.cbSize = sizeof(doc);
    doc.lpszDocName = page.job.c_str();
    int job = StartDocW(pd.hDC, &doc);
    if (job <= 0) {
      // «Microsoft Print to PDF»: «Cancel» in its file dialog is the user's.
      ok = GetLastError() == ERROR_CANCELLED;
    } else if (StartPage(pd.hDC) <= 0) {
      AbortDoc(pd.hDC);
      ok = false;
    } else {
      DrawPage(pd.hDC, page, words);
      ok = EndPage(pd.hDC) > 0 && EndDoc(pd.hDC) > 0;
      if (!ok) AbortDoc(pd.hDC);
    }
    for (auto& w : words) Wipe(w);
  }
  if (pd.hDC != nullptr) DeleteDC(pd.hDC);
  if (pd.hDevMode != nullptr) GlobalFree(pd.hDevMode);
  if (pd.hDevNames != nullptr) GlobalFree(pd.hDevNames);
  Wipe(page.words);
  Wipe(page.qr);
  return ok;
}
