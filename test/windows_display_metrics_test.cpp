#include "win32_window.h"

#include <iostream>
#include <vector>

namespace {

// Do not rely on assert, since this test also runs in Release builds.
#define CHECK(condition)                                                       \
  do {                                                                         \
    if (!(condition)) {                                                        \
      std::cerr << "Failed at line " << __LINE__ << ": " #condition << '\n';  \
      return 1;                                                                \
    }                                                                          \
  } while (false)

enum class Event { dpi, size, refreshed };

struct Host final : Win32Window {
  std::vector<Event> events;
  SIZE reported_size{};

  void OnDisplayMetricsChanged() override { events.push_back(Event::refreshed); }

  static LRESULT CALLBACK ChildProc(HWND hwnd, UINT message, WPARAM wparam,
                                    LPARAM lparam) {
    if (message == WM_NCCREATE) {
      const auto* create = reinterpret_cast<const CREATESTRUCTW*>(lparam);
      SetWindowLongPtrW(hwnd, GWLP_USERDATA,
                        reinterpret_cast<LONG_PTR>(create->lpCreateParams));
    }
    auto* host = reinterpret_cast<Host*>(GetWindowLongPtrW(hwnd, GWLP_USERDATA));
    if (host && message == WM_DPICHANGED_BEFOREPARENT) {
      host->events.push_back(Event::dpi);
    } else if (host && message == WM_SIZE) {
      host->events.push_back(Event::size);
      host->reported_size = {LOWORD(lparam), HIWORD(lparam)};
    }
    return DefWindowProcW(hwnd, message, wparam, lparam);
  }
};

void DrainMessages() {
  MSG msg{};
  while (PeekMessageW(&msg, nullptr, 0, 0, PM_REMOVE)) {
    DispatchMessageW(&msg);
  }
}

}  // namespace

int main() {
  WNDCLASSW wc{};
  wc.hInstance = GetModuleHandleW(nullptr);
  wc.lpfnWndProc = Host::ChildProc;
  wc.lpszClassName = L"LightlyDisplayMetricsProbe";
  CHECK(RegisterClassW(&wc));

  Host host;
  CHECK(host.Create(L"Display metrics test", {20, 20}, {480, 350}));
  const HWND hwnd = host.GetHandle();
  const HWND child = CreateWindowW(wc.lpszClassName, L"", WS_CHILD, 0, 0, 1, 1,
                                   hwnd, nullptr, wc.hInstance, &host);
  CHECK(child);
  host.SetChildContent(child, false);
  DrainMessages();
  host.events.clear();

  RECT initial{};
  CHECK(GetWindowRect(hwnd, &initial));
  const auto client = host.GetClientArea();
  const auto dpi = GetDpiForWindow(hwnd);
  const auto display_change = [hwnd] {
    SendMessageW(hwnd, WM_DISPLAYCHANGE, 32, MAKELPARAM(3840, 2160));
  };
  const auto dpi_change = [&] {
    SendMessageW(hwnd, WM_DPICHANGED, MAKEWPARAM(dpi, dpi),
                 reinterpret_cast<LPARAM>(&initial));
  };
  const std::vector<Event> refresh{Event::dpi, Event::size, Event::refreshed};

  // Each signal must work alone. A burst should publish one set of metrics
  // even when the actual client size stays unchanged.
  for (const auto signal : {WM_DPICHANGED, WM_DISPLAYCHANGE, WM_SETTINGCHANGE}) {
    if (signal == WM_DPICHANGED) dpi_change();
    if (signal == WM_DISPLAYCHANGE) display_change();
    if (signal == WM_SETTINGCHANGE) {
      SendMessageW(hwnd, WM_SETTINGCHANGE, SPI_SETLOGICALDPIOVERRIDE, 0);
    }
    CHECK(host.events.empty());
    DrainMessages();
    CHECK(host.events == refresh);
    CHECK(host.reported_size.cx == client.right &&
          host.reported_size.cy == client.bottom);
    RECT actual{};
    CHECK(GetWindowRect(hwnd, &actual) && EqualRect(&actual, &initial));
    CHECK(!IsWindowVisible(hwnd) && !IsZoomed(hwnd));
    host.events.clear();
  }

  // A stale child should also be brought back to the actual client bounds.
  CHECK(MoveWindow(child, 0, 0, 30, 20, FALSE));
  host.events.clear();
  display_change();
  dpi_change();
  SendMessageW(hwnd, WM_SETTINGCHANGE, SPI_SETWORKAREA, 0);
  CHECK(host.events.empty());
  DrainMessages();
  CHECK(host.events == refresh);
  RECT actual_child{};
  CHECK(GetClientRect(child, &actual_child) && EqualRect(&actual_child, &client));
  host.events.clear();

  // Toggle the minimized style without showing or activating a real window.
  const auto style = GetWindowLongPtrW(hwnd, GWL_STYLE);
  SetWindowLongPtrW(hwnd, GWL_STYLE, style | WS_MINIMIZE);
  CHECK(IsIconic(hwnd));
  display_change();
  dpi_change();
  DrainMessages();
  CHECK(host.events.empty() && IsIconic(hwnd) && !IsWindowVisible(hwnd));
  SetWindowLongPtrW(hwnd, GWL_STYLE, style);
  CHECK(!IsIconic(hwnd));
  SendMessageW(hwnd, WM_SIZE, SIZE_RESTORED,
               MAKELPARAM(client.right, client.bottom));
  DrainMessages();
  CHECK(host.events == refresh);
  CHECK(!IsWindowVisible(hwnd));

  host.events.clear();
  display_change();
  host.Destroy();
  DrainMessages();
  CHECK(host.events.empty() && !IsWindow(child));
  std::cout << "PASS: hidden display refresh, coalescing, restore and teardown\n";
  return 0;
}
