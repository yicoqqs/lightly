#define WIN32_LEAN_AND_MEAN
#define NOMINMAX
#include "video_picture_view.h"
#include "video_picture_resource.h"

#include <algorithm>
#include <cmath>
#include <string>
#include <utility>
#include <windowsx.h>
#include <commctrl.h>
#include <objidl.h>
using std::min;
using std::max;
#include <gdiplus.h>

namespace {
using namespace Gdiplus;

constexpr int kWidth = 376;
constexpr int kHeight = 402;
constexpr float kThumbInset = 8;
constexpr ARGB kSurface = 0xff2b272a;
constexpr ARGB kWell = 0xff1e1b1e;
constexpr ARGB kLine = 0xff464145;
constexpr ARGB kText = 0xfff6eff1;
constexpr ARGB kMuted = 0xffc7bec2;
constexpr ARGB kSoft = 0xffafa6ab;
constexpr ARGB kAccent = 0xffffb3b0;  // Dark player toolbar and volume slider.
constexpr ARGB kAccentHalo = kAccent & 0x33ffffff;
constexpr ARGB kAccentHover = 0xffffc6c3;
constexpr ARGB kAccentPressed = 0xffe69e9b;
constexpr ARGB kOnAccent = 0xff501d20;
constexpr ARGB kActive = 0xff553437;
constexpr ARGB kHover = 0xff433d41;

bool IsSlider(int id) {
  return id >= IDC_PICTURE_BRIGHTNESS && id <= IDC_PICTURE_SATURATION;
}

bool IsChoice(int id) {
  return id >= IDC_MODE_AUTO && id <= IDC_TEMP_WARM;
}

struct Canvas {
  Graphics g;
  const float width;
  const float height;
  const float scale;

  Canvas(HDC dc, const RECT& rect, float dpi_scale)
      : g(dc), width(rect.right / dpi_scale), height(rect.bottom / dpi_scale), scale(dpi_scale) {
    g.SetPageUnit(UnitPixel);
    g.ScaleTransform(scale, scale);
    g.SetSmoothingMode(SmoothingModeAntiAlias);
    g.SetTextRenderingHint(TextRenderingHintAntiAliasGridFit);
    g.Clear(Color(kSurface));
  }

  void Box(float x, float y, float w, float h, float radius, ARGB color, bool stroke = false) {
    const float d = radius * 2;
    GraphicsPath path;
    path.AddArc(x, y, d, d, 180, 90);
    path.AddArc(x + w - d, y, d, d, 270, 90);
    path.AddArc(x + w - d, y + h - d, d, d, 0, 90);
    path.AddArc(x, y + h - d, d, d, 90, 90);
    path.CloseFigure();
    if (stroke) {
      Pen pen(Color(color), 1.0f / scale);
      g.DrawPath(&pen, &path);
    } else {
      SolidBrush brush{Color(color)};
      g.FillPath(&brush, &path);
    }
  }

  void Line(float x, float y, float x2, float y2, ARGB color, float thickness = 1.5f) {
    Pen pen(Color(color), thickness);
    pen.SetLineCap(LineCapRound, LineCapRound, DashCapRound);
    g.DrawLine(&pen, x, y, x2, y2);
  }

  void Dot(float x, float y, float radius, ARGB color) {
    SolidBrush brush{Color(color)};
    g.FillEllipse(&brush, x - radius, y - radius, 2 * radius, 2 * radius);
  }

  void Text(const wchar_t* text, float x, float y, float w, float h, float size, ARGB color,
            StringAlignment alignment = StringAlignmentNear, bool bold = false) {
    Font font(L"Microsoft YaHei UI", size, bold ? FontStyleBold : FontStyleRegular, UnitPixel);
    StringFormat format;
    format.SetAlignment(alignment);
    format.SetLineAlignment(StringAlignmentCenter);
    format.SetFormatFlags(StringFormatFlagsNoWrap);
    format.SetTrimming(StringTrimmingEllipsisCharacter);
    SolidBrush ink{Color(color)};
    g.DrawString(text, -1, &font, RectF(x, y, w, h), &format, &ink);
  }

  void Background() {
    Box(0.5f, 0.5f, width - 1, height - 1, 14, 0xff514b4f, true);
    for (int i = 0; i < 3; ++i) {
      const float y = 20.0f + i * 6;
      const float x = i == 1 ? 33.0f : 25.0f;
      Line(20, y, 38, y, kAccent, 1.6f);
      Dot(x, y, 2.8f, kAccent);
      Dot(x, y, 1.1f, kSurface);
    }
    Text(L"画面设置", 46, 10, 132, 32, 17, kText, StringAlignmentNear, true);
    constexpr const wchar_t* labels[] = {L"HDR 模式", L"色调映射", L"色温"};
    for (int i = 0; i < 3; ++i) {
      const float y = 82.0f + i * 44;
      Text(labels[i], 19, y, 75, 36, 14, kText);
      Box(102, y, 254, 36, 10, kWell);
    }
    Line(20, 221, 356, 221, kLine, 1 / scale);
    Line(20, 345, 356, 345, kLine, 1 / scale);

    // Sun, half circle and droplet mirror the player's line icons.
    Pen pen(Color(kMuted), 1.45f);
    g.DrawEllipse(&pen, 23, 241, 8, 8);
    for (int i = 0; i < 8; ++i) {
      const float a = i * 0.78539816f;
      const float x = std::cos(a), y = std::sin(a);
      Line(27 + 6 * x, 245 + 6 * y, 27 + 7.5f * x, 245 + 7.5f * y, kMuted, 1.3f);
    }
    g.DrawEllipse(&pen, 20, 276, 14, 14);
    SolidBrush brush{Color(kMuted)};
    g.FillPie(&brush, 20, 276, 14, 14, 90, 180);
    GraphicsPath drop;
    drop.AddBezier(27, 313, 24, 317, 21, 319, 21, 322);
    drop.AddBezier(21, 322, 21, 330, 33, 330, 33, 322);
    drop.AddBezier(33, 322, 33, 319, 30, 317, 27, 313);
    g.DrawPath(&pen, &drop);
    Text(L"亮度", 42, 228, 58, 34, 14, kText);
    Text(L"对比度", 42, 266, 58, 34, 14, kText);
    Text(L"饱和度", 42, 304, 58, 34, 14, kText);
  }

  void Slider(int value, bool hot) {
    const float middle = width / 2;
    const float x = middle + (middle - kThumbInset) * value / 100;
    const float y = height / 2;
    Line(kThumbInset, y, width - kThumbInset, y, 0xff5e585c, 3.5f);
    if (value) Line(middle, y, x, y, kAccent, 3.5f);
    if (std::abs(x - middle) > 11) Line(middle, y - 3, middle, y + 3, 0xffbdb5b8, 1.3f);
    if (hot) Dot(x, y, 10, kAccentHalo);
    Dot(x, y, hot ? 7.0f : 6.0f, kAccent);
  }

  void Signal(const std::wstring& source, const std::wstring& output) {
    Text(L"片源", 0, 0, 36, height, 13, kSoft);
    Text(source.c_str(), 36, 0, 80, height, 13, kAccent, StringAlignmentNear, true);
    const float arrow = source == L"SDR" ? 80.0f : 123.0f;
    const float y = height / 2;
    Line(arrow, y, arrow + 14, y, kSoft, 1.3f);
    Line(arrow + 10, y - 4, arrow + 14, y, kSoft, 1.3f);
    Line(arrow + 10, y + 4, arrow + 14, y, kSoft, 1.3f);
    Text(L"输出", arrow + 29, 0, 36, height, 13, kSoft);
    Text(output.c_str(), arrow + 65, 0, 90, height, 13, kAccent, StringAlignmentNear, true);
  }

  void Control(HWND window, int id, bool hot, bool warning) {
    const bool focus = GetFocus() == window &&
                       !(SendMessageW(window, WM_QUERYUISTATE, 0, 0) & UISF_HIDEFOCUS);
    const float x = width / 2;
    const float y = height / 2;
    wchar_t text[128]{};
    GetWindowTextW(window, text, ARRAYSIZE(text));
    if (IsSlider(id)) {
      Slider(static_cast<int>(SendMessageW(window, TBM_GETPOS, 0, 0)), hot || focus);
    } else if (IsChoice(id)) {
      const auto state = SendMessageW(window, BM_GETSTATE, 0, 0);
      const bool selected = (state & BST_CHECKED) != 0;
      g.Clear(Color(kWell));
      if (selected || hot) {
        Box(0.5f, 0.5f, width - 1, height - 1, 7, selected ? kActive : kHover);
      }
      Text(text, 0, 0, width, height, 13, selected ? kAccent : kMuted,
           StringAlignmentCenter, selected);
    } else if (id >= IDC_PICTURE_BRIGHTNESS_VALUE && id <= IDC_PICTURE_SATURATION_VALUE) {
      const int value = _wtoi(text);
      const auto number = (value > 0 ? L"+" : L"") + std::to_wstring(value);
      Box(0, 0, width - 1, height - 1, 6, 0xff393438);
      Text(number.c_str(), 0, 0, width, height, 13, value ? kAccent : kMuted, StringAlignmentCenter);
    } else if (id == IDC_PICTURE_STATUS) {
      if (!warning) {
        Line(1, y, 5, y + 4, kAccent);
        Line(5, y + 4, 12, y - 4, kAccent);
      }
      Text(text, warning ? 0.f : 18.f, 0, width - (warning ? 0.f : 18.f), height, 12,
           warning ? 0xffffc89b : kSoft);
    } else if (id == IDOK) {
      const bool down = (SendMessageW(window, BM_GETSTATE, 0, 0) & BST_PUSHED) != 0;
      Box(0.5f, 0.5f, width - 1, height - 1, y - 0.5f,
          down ? kAccentPressed : hot ? kAccentHover : kAccent);
      Text(text, 0, 0, width, height, 14, kOnAccent, StringAlignmentCenter, true);
    } else if (id == IDCANCEL) {
      if (hot) Dot(x, y, 14, kHover);
      Line(x - 5, y - 5, x + 5, y + 5, kMuted);
      Line(x - 5, y + 5, x + 5, y - 5, kMuted);
    } else if (id == IDC_PICTURE_RESET) {
      if (hot) Box(0, 0, width - 1, height - 1, 7, kHover);
      Pen arrow(Color(kMuted), 1.4f);
      g.DrawArc(&arrow, 9.0f, y - 6, 12.0f, 12.0f, 205.0f, 295.0f);
      Line(9, y - 6, 9, y - 2, kMuted);
      Line(9, y - 2, 13, y - 2, kMuted);
      Text(text, 26, 0, width - 26, height, 12.5f, hot ? kText : kMuted);
    }
    if (focus) Box(1, 1, width - 3, height - 3, 6, id == IDOK ? kWell : kAccent, true);
  }
};
}  // namespace

void VideoPictureView::Attach(HWND dialog) {
  dialog_ = dialog;
  Gdiplus::GdiplusStartupInput startup;
  Gdiplus::GdiplusStartup(&graphics_, &startup, nullptr);
  SetWindowTextW(dialog, L"画面设置");
  for (HWND child = GetWindow(dialog, GW_CHILD); child; child = GetWindow(child, GW_HWNDNEXT)) {
    SetWindowSubclass(child, Subclass, 1, reinterpret_cast<DWORD_PTR>(this));
  }
  SetWindowSubclass(dialog, Subclass, 1, reinterpret_cast<DWORD_PTR>(this));
  const HWND owner = GetWindow(dialog, GW_OWNER);
  Layout(GetDpiForWindow(owner), MonitorFromWindow(owner, MONITOR_DEFAULTTONEAREST));
}

void VideoPictureView::Detach() {
  dialog_ = hovered_ = dragging_ = last_slider_ = nullptr;
  source_.clear();
  output_.clear();
  status_.clear();
  if (graphics_) Gdiplus::GdiplusShutdown(std::exchange(graphics_, 0));
}

void VideoPictureView::SetSignal(const wchar_t* source, const wchar_t* output) {
  if (source_ == source && output_ == output) return;
  source_ = source;
  output_ = output;
  const auto text = L"片源  " + source_ + L"  →  输出  " + output_;
  SetDlgItemTextW(dialog_, IDC_PICTURE_SIGNAL, text.c_str());
}

void VideoPictureView::SetStatus(const wchar_t* message, bool warning) {
  if (status_ == message && warning_ == warning) return;
  status_ = message;
  warning_ = warning;
  SetDlgItemTextW(dialog_, IDC_PICTURE_STATUS, message);
}

void VideoPictureView::Layout(UINT dpi, HMONITOR monitor) {
  scale_ = (dpi ? dpi : 96) / 96.f;
  MONITORINFO screen{sizeof(screen)};
  if (GetMonitorInfoW(monitor, &screen)) {
    const auto& work = screen.rcWork;
    scale_ = std::min({scale_, (work.right - work.left) / float(kWidth),
                      (work.bottom - work.top) / float(kHeight)});
  }
  const auto px = [this](int n) { return static_cast<int>(std::lround(n * scale_)); };
  const auto place = [&](int id, int x, int y, int w, int h) {
    SetWindowPos(GetDlgItem(dialog_, id), nullptr, px(x), px(y), px(x + w) - px(x),
                 px(y + h) - px(y), SWP_NOZORDER | SWP_NOACTIVATE);
  };
  const int width = px(kWidth), height = px(kHeight);
  SetWindowPos(dialog_, nullptr, 0, 0, width, height,
               SWP_NOMOVE | SWP_NOZORDER | SWP_NOACTIVATE);
  const auto clip = CreateRoundRectRgn(0, 0, width + 1, height + 1, px(28), px(28));
  if (clip && !SetWindowRgn(dialog_, clip, TRUE)) DeleteObject(clip);
  place(IDC_PICTURE_RESET, 231, 11, 88, 30);
  place(IDCANCEL, 330, 10, 32, 32);
  place(IDC_PICTURE_SIGNAL, 19, 44, 337, 24);
  // Allow room for the longer HDR conversion label even in bold.
  place(IDC_MODE_AUTO, 105, 85, 63, 30);
  place(IDC_MODE_SDR, 169, 85, 100, 30);
  place(IDC_MODE_NATIVE, 270, 85, 83, 30);
  constexpr int temperatures[] = {IDC_TEMP_COOL, IDC_TEMP_NEUTRAL, IDC_TEMP_WARM};
  for (int row = 0; row < 3; ++row) {
    place(IDC_MAP_AUTO + row, 105 + row * 83, 129, 82, 30);
    place(temperatures[row], 105 + row * 83, 173, 82, 30);
    place(IDC_PICTURE_BRIGHTNESS + row, 101, 229 + row * 38, 206, 32);
    place(IDC_PICTURE_BRIGHTNESS_VALUE + row, 313, 233 + row * 38, 44, 25);
  }
  place(IDC_PICTURE_STATUS, 20, 354, 239, 38);
  place(IDOK, 272, 357, 84, 33);
  RedrawWindow(dialog_, nullptr, nullptr, RDW_INVALIDATE | RDW_ALLCHILDREN);
}

void VideoPictureView::Paint(HWND window, HDC dc) {
  RECT rect{};
  GetClientRect(window, &rect);
  if (IsRectEmpty(&rect) || !dc) return;
  HDC buffer = CreateCompatibleDC(dc);
  HBITMAP bitmap = CreateCompatibleBitmap(dc, rect.right, rect.bottom);
  const auto old = SelectObject(buffer, bitmap);
  {
    Canvas canvas(buffer, rect, scale_);
    if (window == dialog_) canvas.Background();
    else if (GetDlgCtrlID(window) == IDC_PICTURE_SIGNAL) canvas.Signal(source_, output_);
    else canvas.Control(window, GetDlgCtrlID(window), window == hovered_ || window == dragging_, warning_);
  }
  BitBlt(dc, 0, 0, rect.right, rect.bottom, buffer, 0, 0, SRCCOPY);
  SelectObject(buffer, old);
  DeleteObject(bitmap);
  DeleteDC(buffer);
}

void VideoPictureView::Slide(HWND slider, LPARAM point, bool reset) {
  RECT rc{};
  GetClientRect(slider, &rc);
  const float half = rc.right / 2.f;
  const float ratio = (GET_X_LPARAM(point) - half) / (half - kThumbInset * scale_);
  const int value = reset ? 0 : std::clamp(static_cast<int>(std::lround(100 * ratio)), -100, 100);
  if (SendMessageW(slider, TBM_GETPOS, 0, 0) == value) return;
  SendMessageW(slider, TBM_SETPOS, FALSE, value);
  SendMessageW(dialog_, WM_HSCROLL, TB_THUMBTRACK, reinterpret_cast<LPARAM>(slider));
}

LRESULT CALLBACK VideoPictureView::Subclass(HWND window, UINT message, WPARAM wp, LPARAM lp,
                                            UINT_PTR id, DWORD_PTR data) {
  auto& view = *reinterpret_cast<VideoPictureView*>(data);
  const bool panel = window == view.dialog_;
  const int control = panel ? 0 : GetDlgCtrlID(window);
  const bool slider = IsSlider(control);
  const bool button = IsChoice(control) || control == IDOK || control == IDCANCEL ||
                      control == IDC_PICTURE_RESET;
  switch (message) {
    case WM_ERASEBKGND: return TRUE;
    case WM_PRINTCLIENT:
      view.Paint(window, reinterpret_cast<HDC>(wp));
      return 0;
    case WM_PAINT: {
      PAINTSTRUCT paint{};
      const auto dc = BeginPaint(window, &paint);
      view.Paint(window, dc);
      EndPaint(window, &paint);
      return 0;
    }
    case WM_DPICHANGED:
      if (panel) {
        const auto rect = reinterpret_cast<RECT*>(lp);
        SetWindowPos(window, nullptr, rect->left, rect->top, 0, 0,
                     SWP_NOSIZE | SWP_NOZORDER | SWP_NOACTIVATE);
        view.Layout(HIWORD(wp), MonitorFromRect(rect, MONITOR_DEFAULTTONEAREST));
        return 0;
      }
      break;
    case WM_NCHITTEST:
      if (panel) {
        POINT pt{GET_X_LPARAM(lp), GET_Y_LPARAM(lp)};
        ScreenToClient(window, &pt);
        if (pt.y < 44 * view.scale_ && pt.x < 226 * view.scale_) return HTCAPTION;
      }
      break;
    case WM_SETCURSOR:
      if (button || slider) {
        SetCursor(LoadCursorW(nullptr, IDC_HAND));
        return TRUE;
      }
      break;
    case WM_MOUSEMOVE:
      if ((slider || button) && view.hovered_ != window) {
        TRACKMOUSEEVENT track{sizeof(track), TME_LEAVE, window, 0};
        TrackMouseEvent(&track);
        view.hovered_ = window;
        InvalidateRect(window, nullptr, FALSE);
      }
      if (slider && view.dragging_ == window) {
        if (std::abs(GET_X_LPARAM(lp) - view.pressed_at_.x) > GetSystemMetrics(SM_CXDRAG) ||
            std::abs(GET_Y_LPARAM(lp) - view.pressed_at_.y) > GetSystemMetrics(SM_CYDRAG)) {
          view.last_slider_ = nullptr;
        }
        view.Slide(window, lp, false);
        return 0;
      }
      break;
    case WM_MOUSELEAVE:
      if (view.hovered_ == window) view.hovered_ = nullptr;
      InvalidateRect(window, nullptr, FALSE);
      break;
    case WM_LBUTTONDOWN:
    case WM_LBUTTONDBLCLK:
      if (slider) {
        SetFocus(window);
        // The standard trackbar class does not always register CS_DBLCLKS.
        const auto now = GetTickCount64();
        const POINT at{GET_X_LPARAM(lp), GET_Y_LPARAM(lp)};
        const bool reset = message == WM_LBUTTONDBLCLK ||
            (view.last_slider_ == window && now - view.last_press_ <= GetDoubleClickTime() &&
             std::abs(at.x - view.pressed_at_.x) <= GetSystemMetrics(SM_CXDOUBLECLK) / 2 &&
             std::abs(at.y - view.pressed_at_.y) <= GetSystemMetrics(SM_CYDOUBLECLK) / 2);
        view.last_slider_ = reset ? nullptr : window;
        if (!reset) {
          view.pressed_at_ = at;
          view.last_press_ = now;
          view.dragging_ = window;
          SetCapture(window);
        }
        view.Slide(window, lp, reset);
        return 0;
      }
      break;
    case WM_LBUTTONUP:
      if (slider) {
        if (GetCapture() == window) ReleaseCapture();
        return 0;
      }
      break;
    case WM_CAPTURECHANGED:
      if (window == view.dragging_) view.dragging_ = nullptr;
      InvalidateRect(window, nullptr, FALSE);
      break;
    case WM_SETFOCUS:
    case WM_KILLFOCUS:
    case WM_UPDATEUISTATE:
    case BM_SETCHECK:
    case BM_SETSTATE:
      InvalidateRect(window, nullptr, FALSE);
      break;
    case WM_NCDESTROY:
      RemoveWindowSubclass(window, Subclass, id);
      break;
  }
  return DefSubclassProc(window, message, wp, lp);
}
