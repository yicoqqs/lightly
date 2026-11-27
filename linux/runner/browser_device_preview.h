#ifndef RUNNER_BROWSER_DEVICE_PREVIEW_H_
#define RUNNER_BROWSER_DEVICE_PREVIEW_H_

#include "include/cef_browser.h"

#include <algorithm>

struct BrowserDevicePreview {
  bool enabled = false;
  int width = 390;
  int height = 844;
  int zoom = 0;
  double pixel_ratio = 3;
  double applied_scale = 0;

  const char* Mode() const {
    return !enabled ? "desktop" : width > height ? "landscape" : "portrait";
  }

  void ApplyMode(CefRefPtr<CefBrowserHost> host) {
    applied_scale = 0;
    if (!enabled) {
      host->ExecuteDevToolsMethod(0, "Emulation.clearDeviceMetricsOverride", nullptr);
      zoom = 0;
      SetNetwork(host, -1, -1, 0, false);
      SetSaveData(host, 0);
    }
    auto touch = CefDictionaryValue::Create();
    touch->SetBool("enabled", enabled);
    host->ExecuteDevToolsMethod(0, "Emulation.setTouchEmulationEnabled", touch);
    auto mouse = CefDictionaryValue::Create();
    mouse->SetBool("enabled", enabled);
    mouse->SetString("configuration", "mobile");
    host->ExecuteDevToolsMethod(0, "Emulation.setEmitTouchEventsForMouse", mouse);
  }

  static void SetNetwork(CefRefPtr<CefBrowserHost> host, int download, int upload,
                         int latency, bool offline) {
    auto params = CefDictionaryValue::Create();
    params->SetBool("offline", offline);
    params->SetDouble("latency", latency);
    params->SetDouble("downloadThroughput", download < 0 ? -1 : download * 125.0);
    params->SetDouble("uploadThroughput", upload < 0 ? -1 : upload * 125.0);
    host->ExecuteDevToolsMethod(0, "Network.emulateNetworkConditions", params);
  }

  static void SetSaveData(CefRefPtr<CefBrowserHost> host, int mode) {
    auto saver = CefDictionaryValue::Create();
    if (mode != 0) saver->SetBool("dataSaverEnabled", mode == 1);
    host->ExecuteDevToolsMethod(0, "Emulation.setDataSaverOverride", saver);
    auto headers = CefDictionaryValue::Create();
    if (mode == 1) headers->SetString("Save-Data", "on");
    auto params = CefDictionaryValue::Create();
    params->SetDictionary("headers", headers);
    host->ExecuteDevToolsMethod(0, "Network.setExtraHTTPHeaders", params);
  }

  void Layout(CefRefPtr<CefBrowserHost> host, int density, CefRect& page) {
    const int toolbar = std::min(page.height, 36 * density);
    page.y += toolbar;
    page.height -= toolbar;
    if (page.IsEmpty()) return;
    const double scale = zoom == 0
        ? std::min({1.0, page.width / (width * static_cast<double>(density)),
                     page.height / (height * static_cast<double>(density))})
        : zoom / 100.0;
    const int view_width = std::clamp(static_cast<int>(width * density * scale), 1, page.width);
    const int view_height = std::clamp(static_cast<int>(height * density * scale), 1, page.height);
    page.x += (page.width - view_width) / 2;
    page.y += (page.height - view_height) / 2;
    page.width = view_width;
    page.height = view_height;
    if (applied_scale == scale) return;

    auto metrics = CefDictionaryValue::Create();
    metrics->SetInt("width", width);
    metrics->SetInt("height", height);
    metrics->SetInt("screenWidth", width);
    metrics->SetInt("screenHeight", height);
    metrics->SetDouble("deviceScaleFactor", pixel_ratio);
    metrics->SetBool("mobile", true);
    metrics->SetDouble("scale", scale);
    auto orientation = CefDictionaryValue::Create();
    orientation->SetString("type", width > height ? "landscapePrimary" : "portraitPrimary");
    orientation->SetInt("angle", width > height ? 90 : 0);
    metrics->SetDictionary("screenOrientation", orientation);
    if (host->ExecuteDevToolsMethod(0, "Emulation.setDeviceMetricsOverride", metrics)) {
      applied_scale = scale;
    }
  }
};

#endif
