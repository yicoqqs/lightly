#pragma once

#include "include/cef_frame.h"
#include "include/cef_v8.h"
#include "web_playback_preferences.h"

namespace lightly {

inline constexpr char kTabMediaMessage[] = "ClearDownload.TabMedia";
inline constexpr char kTabMediaOption[] = "monitorTabMedia";
inline constexpr char kTabMediaBinding[] = "reportTabMedia";
inline constexpr char kTabMediaScript[] = R"JS(
(() => {
  const report = globalThis.reportTabMedia;
  delete globalThis.reportTabMedia;
  if (typeof report !== 'function') return;
  let previous = false;
  const refresh = () => {
    const playing = Array.from(document.querySelectorAll('audio, video')).some(
      media => !media.paused && !media.ended && !media.muted && media.volume > 0 &&
        media.readyState >= HTMLMediaElement.HAVE_CURRENT_DATA &&
        (media.tagName === 'AUDIO' || media.webkitAudioDecodedByteCount > 0 ||
         media.srcObject?.getAudioTracks?.().some(track => track.enabled && !track.muted))
    );
    if (previous !== playing) {
      previous = playing;
      report(playing);
    }
  };
  for (const event of ['playing', 'pause', 'ended', 'emptied', 'volumechange']) {
    document.addEventListener(event, refresh, true);
  }
  window.addEventListener('pagehide', () => {
    previous = false;
    report(false);
  });
  setInterval(refresh, 1000);
})()
)JS";

class TabMediaBridge final : public CefV8Handler {
 public:
  bool Execute(const CefString&, CefRefPtr<CefV8Value>,
               const CefV8ValueList& arguments, CefRefPtr<CefV8Value>&,
               CefString&) override {
    if (arguments.size() != 1 || !arguments[0]->IsBool()) return false;
    const auto frame = CefV8Context::GetCurrentContext()->GetFrame();
    auto message = CefProcessMessage::Create(kTabMediaMessage);
    message->GetArgumentList()->SetBool(0, arguments[0]->GetBoolValue());
    frame->SendProcessMessage(PID_BROWSER, message);
    return true;
  }

 private:
  IMPLEMENT_REFCOUNTING(TabMediaBridge);
};

inline void InstallTabMedia(CefRefPtr<CefFrame> frame,
                            CefRefPtr<CefV8Context> context) {
  context->GetGlobal()->SetValue(
      kTabMediaBinding, CefV8Value::CreateFunction(kTabMediaBinding, new TabMediaBridge),
      V8_PROPERTY_ATTRIBUTE_NONE);
  CefRefPtr<CefV8Value> value;
  CefRefPtr<CefV8Exception> exception;
  context->Eval(kTabMediaScript, frame->GetURL(), 1, value, exception);
  context->Eval(kWebPlaybackPreferences, frame->GetURL(), 1, value, exception);
}

}  // namespace lightly
