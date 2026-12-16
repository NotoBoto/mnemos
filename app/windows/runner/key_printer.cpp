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

// The words in [text], one per line: offsets into it, no copies (a short
// std::wstring keeps its letters inside itself, and a growing vector would
// leave them in freed memory; review).
struct Span {
  size_t at;
  size_t length;
};

std::vector<Span> Lines(const std::wstring& text) {
  size_t count = 1;
  for (wchar_t c : text) {
    if (c == L'\n') count++;
  }
  std::vector<Span> lines;
  lines.reserve(count);
  size_t at = 0;
  while (at <= text.size()) {
    size_t end = text.find(L'\n', at);
    if (end == std::wstring::npos) end = text.size();
    lines.push_back(Span{at, end - at});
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
// False when the words do not fit on the page (tiny paper): nothing is
// cut silently.
bool DrawPage(HDC dc, const KeyPage& page, const std::wstring& text_words,
              const std::vector<Span>& words) {
  const int dpi_x = GetDeviceCaps(dc, LOGPIXELSX);
  const int dpi_y = GetDeviceCaps(dc, LOGPIXELSY);
  // 0.75 inch from each edge of the paper, in the printable area's
  // coordinates (the unprintable strips need not be equal; review).
  const int off_x = GetDeviceCaps(dc, PHYSICALOFFSETX);
  const int off_y = GetDeviceCaps(dc, PHYSICALOFFSETY);
  const int paper_w = GetDeviceCaps(dc, PHYSICALWIDTH);
  const int paper_h = GetDeviceCaps(dc, PHYSICALHEIGHT);
  const int margin_x = dpi_x * 3 / 4;
  const int margin_y = dpi_y * 3 / 4;
  const int left = std::max(0, margin_x - off_x);
  const int right = std::min(GetDeviceCaps(dc, HORZRES),
                             paper_w - off_x - margin_x);
  const int bottom = std::min(GetDeviceCaps(dc, VERTRES),
                              paper_h - off_y - margin_y);
  int y = std::max(0, margin_y - off_y);
  if (right - left < dpi_x * 3) return false;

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
    DrawTextW(dc, text_words.c_str() + words[i].at,
              static_cast<int>(words[i].length), &wr,
              DT_LEFT | DT_SINGLELINE | DT_NOPREFIX);
  }
  SelectObject(dc, old);
  y += static_cast<int>((words.size() + 2) / 3) * row;
  bool fits = y <= bottom;
  y += dpi_y / 4;

  // The QR: 2.2 inches with the quiet zone, whole device pixels a module.
  const int n = page.qr_size;
  if (n > 0 && page.qr != nullptr &&
      page.qr->size() == static_cast<size_t>(n) * n) {
    const int quiet = 4;
    // 2.2 inches, or what is left of the page; the quiet zone is kept.
    const int room = std::min(dpi_x * 11 / 5, bottom - y);
    const int module = room / (n + 2 * quiet);
    if (module < 1) fits = false;
    const int qx = left + quiet * module;
    const int qy = y + quiet * module;
    HBRUSH black = CreateSolidBrush(RGB(0, 0, 0));
    for (int r = 0; r < n && module >= 1; r++) {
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
  return fits;
}

}  // namespace

bool PrintKeyPage(HWND owner, KeyPage& page) {
  PRINTDLGEXW pd{};
  pd.lStructSize = sizeof(pd);
  pd.hwndOwner = owner;
  // No «Print to file»: raw printer data with the key in a file of
  // nobody's choosing (review); «Microsoft Print to PDF» makes a file.
  pd.Flags = PD_RETURNDC | PD_NOPAGENUMS | PD_NOSELECTION |
             PD_NOCURRENTPAGE | PD_USEDEVMODECOPIESANDCOLLATE |
             PD_HIDEPRINTTOFILE;
  pd.nStartPage = START_PAGE_GENERAL;
  HRESULT hr = PrintDlgExW(&pd);
  bool shown = SUCCEEDED(hr);
  bool ok = shown;
  if (shown && pd.dwResultAction == PD_RESULT_PRINT && pd.hDC != nullptr) {
    std::wstring all = Wide(*page.words);
    std::vector<Span> words = Lines(all);
    DOCINFOW doc{};
    doc.cbSize = sizeof(doc);
    doc.lpszDocName = page.job.c_str();
    int job = StartDocW(pd.hDC, &doc);
    if (job <= 0) {
      // «Microsoft Print to PDF»: «Cancel» in its file dialog is the user's.
      DWORD e = GetLastError();
      ok = e == ERROR_CANCELLED || e == ERROR_PRINT_CANCELLED;
    } else if (StartPage(pd.hDC) <= 0) {
      AbortDoc(pd.hDC);
      ok = false;
    } else {
      if (!DrawPage(pd.hDC, page, all, words)) {
        AbortDoc(pd.hDC);
        ok = false;
      } else {
        ok = EndPage(pd.hDC) > 0 && EndDoc(pd.hDC) > 0;
        if (!ok) AbortDoc(pd.hDC);
      }
    }
    Wipe(all);
  }
  if (pd.hDC != nullptr) DeleteDC(pd.hDC);
  if (pd.hDevMode != nullptr) GlobalFree(pd.hDevMode);
  if (pd.hDevNames != nullptr) GlobalFree(pd.hDevNames);
  Wipe(page.words);
  Wipe(page.qr);
  return ok;
}
