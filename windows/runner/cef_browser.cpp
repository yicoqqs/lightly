#include "cef_browser.h"
#include "flutter_window.h"
#include "browser_passwords.h"
#include "browser_login_fields.h"

#include "../../native/cef_favicon_download.h"
#include "../../native/cef_tab_media.h"

#include <shlobj.h>
#include <shellapi.h>

#include <filesystem>
#include <map>
#include <set>
#include <string>
#include <utility>

#include "include/cef_client.h"
#include "include/cef_devtools_message_observer.h"
#include "include/cef_id_mappers.h"
#include "include/cef_image.h"
#include "include/cef_parser.h"
#include "include/cef_v8.h"
#include "include/cef_task.h"

namespace {
using lightly::FaviconDownload;

constexpr char kWorkPrefix[] = "https://www.douyin.com/video/";

constexpr char kCastCommandMessage[] = "ClearDownload.CastCommand";
class CastCommandBridge final : public CefV8Handler {
 public:
  bool Execute(const CefString&, CefRefPtr<CefV8Value>,
               const CefV8ValueList& arguments, CefRefPtr<CefV8Value>&,
               CefString&) override {
    if (arguments.size() != 1 || !arguments[0]->IsString()) return false;
    const auto frame = CefV8Context::GetCurrentContext()->GetFrame();
    auto message = CefProcessMessage::Create(kCastCommandMessage);
    message->GetArgumentList()->SetString(0, arguments[0]->GetStringValue());
    frame->SendProcessMessage(PID_BROWSER, message);
    return true;
  }

 private:
  IMPLEMENT_REFCOUNTING(CastCommandBridge);
};

constexpr char kWorkMessage[] = "ClearDownload.DouyinWork";
constexpr char kBilibiliVideoPrefix[] = "https://www.bilibili.com/video/";
constexpr char kBilibiliDownloadAction[] = "https://www.bilibili.com/.clear-download/video";
constexpr char kDouyinOrigin[] = "https://www.douyin.com/";
constexpr char kDirectVideoPath[] = "/.clear-download/direct-video";
constexpr char kHlsVideoPath[] = "/.clear-download/hls-video";
constexpr char kDashVideoPath[] = "/.clear-download/dash-video";
constexpr char kYouTubeVideoAction[] = "https://www.youtube.com/.clear-download/youtube-video";
constexpr char kWindowsCastPath[] = "/.clear-download/windows-cast";
constexpr char kCastCommandBinding[] = "clearDownloadCastCommand";
constexpr char kDouyinDownloadAction[] = "https://www.douyin.com/.clear-download/video";
constexpr std::string_view kDouyinWorkAction =
    "https://www.douyin.com/.clear-download/video?id=";

// The app owns the password store: login forms report the credentials they are
// about to submit and Chromium's own password manager stays disabled.
constexpr char kSaveLoginBinding[] = "clearDownloadSaveLogin";
constexpr char kLoginWorld[] = "ClearDownload.LoginForms";
constexpr char kStartupPaintScript[] = R"JS(
new Promise(resolve => {
  const existing = performance.getEntriesByName('first-contentful-paint')[0];
  if (existing) { resolve(existing.startTime); return; }
  const observer = new PerformanceObserver(list => {
    const paint = list.getEntries().find(entry => entry.name === 'first-contentful-paint');
    if (!paint) return;
    observer.disconnect();
    resolve(paint.startTime);
  });
  observer.observe({type: 'paint', buffered: true});
  setTimeout(() => { observer.disconnect(); resolve(null); }, 5000);
})
)JS";
const std::string kSaveLoginScript = std::string(R"JS((() => {
  if (window !== window.top) return;
)JS") + kFindLoginUsername + R"JS(
  const usable = field => field && field.isConnected && !field.disabled &&
    !field.readOnly && field.getClientRects().length > 0 &&
    getComputedStyle(field).visibility === 'visible';
  const report = (form, root = document) => {
    try {
      if (typeof window.clearDownloadSaveLogin !== 'function') return;
      const inputs = form ? form.elements : root.querySelectorAll('input');
      const passwords = Array.from(inputs).filter(field =>
        field instanceof HTMLInputElement && field.type === 'password' &&
        field.form === form && usable(field) && field.value);
      if (passwords.length !== 1) return;
      const password = passwords[0];
      if (password.autocomplete.split(' ').includes('new-password')) return;
      if (password.form &&
          new URL(password.form.getAttribute('action') || document.URL,
                  document.baseURI).origin !== location.origin) return;
      const username = findLoginUsername(password, root, usable, true);
      if (!username || username.value.length > 513 || password.value.length > 2560) return;
      window.clearDownloadSaveLogin(JSON.stringify({
        origin: location.origin,
        username: username.value,
        password: password.value,
      }));
    } catch (_) {}
  };
  let suggestionField;
  const dismissSuggestions = () => {
    if (!suggestionField) return;
    suggestionField = undefined;
    window.clearDownloadSaveLogin(JSON.stringify({
      dismissSuggestions: true, origin: location.origin,
    }));
  };
  let lastQuery;
  const choose = (field, force = false, allowPassword = false) => {
    if (typeof window.clearDownloadSaveLogin !== 'function' ||
        !(field instanceof HTMLInputElement) || !usable(field) ||
        !['text', 'email', 'tel', 'number', 'password'].includes(field.type)) return false;
    const scope = field.form || document;
    const passwords = Array.from(scope.querySelectorAll('input[type=password]'))
      .filter(usable);
    if (passwords.length !== 1 ||
        passwords[0].autocomplete.split(' ').includes('new-password')) return false;
    if (field === passwords[0] && !allowPassword) return false;
    if (field !== passwords[0] &&
        findLoginUsername(passwords[0], document, usable, false) !== field) {
      return false;
    }
    const query = field === passwords[0] ? '' : field.value.slice(0, 513);
    if (!force && field === suggestionField && query === lastQuery) return true;
    suggestionField = field;
    lastQuery = query;
    const rect = field.getBoundingClientRect();
    window.clearDownloadSaveLogin(JSON.stringify({
      choose: true, origin: location.origin, query,
      x: Math.round(Math.max(0, rect.left) * devicePixelRatio),
      y: Math.round(Math.min(innerHeight, rect.bottom) * devicePixelRatio),
    }));
    return true;
  };
  document.addEventListener('submit', event => {
    if (event.isTrusted && event.target instanceof HTMLFormElement) {
      dismissSuggestions();
      report(event.target);
    }
  }, true);
  document.addEventListener('focusin', event => {
    if (event.isTrusted) choose(event.target);
  }, true);
  document.addEventListener('focusout', dismissSuggestions, true);
  document.addEventListener('input', event => {
    if (event.isTrusted && !event.isComposing && event.target === document.activeElement) {
      choose(event.target);
    }
  }, true);
  document.addEventListener('compositionend', event => {
    if (event.isTrusted && event.target === document.activeElement) choose(event.target);
  }, true);
  document.addEventListener('scroll', dismissSuggestions, true);
  window.addEventListener('blur', dismissSuggestions);
  window.addEventListener('resize', dismissSuggestions);
  document.addEventListener('click', event => {
    if (!event.isTrusted || event.button !== 0) return;
    const target = event.target;
    if (choose(target)) return;
    dismissSuggestions();
    if (!(target instanceof Element) ||
        target.closest('textarea, select, [contenteditable]') ||
        (target instanceof HTMLInputElement &&
         !['submit', 'button', 'image'].includes(target.type))) return;
    const control = target.closest(
      'button, input[type=submit], input[type=button], input[type=image], [role=button], a, [onclick]');
    if (!control) return;
    const label = [control.textContent, control.value, control.getAttribute('aria-label'),
      control.getAttribute('title')].join(' ');
    if (/\u767b\u5f55|\u767b\u5165|\u767b\u9646|sign\s*in|log\s*in/i.test(label)) {
      report(control.form || control.closest('form'), control.getRootNode());
    }
  }, true);
  document.addEventListener('keydown', event => {
    if (!event.isTrusted || event.repeat || event.isComposing || event.keyCode === 229) return;
    if (event.key === 'Escape') dismissSuggestions();
    if (event.key === 'ArrowDown' && event.altKey && !event.ctrlKey &&
        !event.metaKey && !event.shiftKey) {
      if (choose(event.target, true, true)) event.preventDefault();
      return;
    }
    const field = event.target;
    if (event.key !== 'Enter' || !(field instanceof HTMLInputElement)) return;
    const form = field.form;
    const root = field.getRootNode();
    if (field.type === 'password' || (form && Array.from(form.elements).some(input =>
      input instanceof HTMLInputElement && input.type === 'password' && usable(input) &&
      findLoginUsername(input, root, usable, true) === field))) {
      report(form, root);
    }
  }, true);
})();)JS";
const std::string kPlayerDownloadButton = std::string(R"JS(
((sendCast) => {
  if (typeof window.__clearDownloadPlayer === 'function') {
    window.__clearDownloadPlayer();
    return;
  }
  const douyin = location.hostname === 'www.douyin.com';
  const bilibili = location.hostname === 'www.bilibili.com';
  let castRequestId = 0;
  const castDocument = crypto.randomUUID?.() || String(Math.random());
  const castRequests = new WeakMap();
  const recentPlaylists = new Set();
  const rememberPlaylist = entry => {
    const url = new URL(entry.name);
    if (!/^https?:$/.test(url.protocol) || !/\.(m3u8|mpd)$/i.test(url.pathname)) return;
    recentPlaylists.delete(url.href);
    recentPlaylists.add(url.href);
    if (recentPlaylists.size > 12) recentPlaylists.delete(recentPlaylists.keys().next().value);
  };
  const mediaRequests = new PerformanceObserver(list => {
    for (const entry of list.getEntries()) rememberPlaylist(entry);
  });
  mediaRequests.observe({type: 'resource', buffered: true});
  const hasWork = () => {
    if (!douyin) return location.pathname.startsWith('/video/');
    const ids = new URLSearchParams(location.search).getAll('modal_id');
    return /^\/video\/\d{8,30}\/?$/.test(location.pathname) ||
        (/^\/jingxuan\/?$/.test(location.pathname) &&
         ids.length === 1 && /^\d{8,30}$/.test(ids[0]));
  };
  const isLivePage = () => douyin && /^\/live(?:\/|$)/.test(location.pathname);
  const cardWorkId = video => {
    const idOn = element => {
      for (const name of ['data-aweme-id', 'data-video-id', 'data-item-id']) {
        const id = element.getAttribute(name);
        if (id && /^\d{8,30}$/.test(id)) return id;
      }
      return null;
    };
    const videoId = idOn(video);
    if (videoId) return videoId;
    // The recommendation player can receive the work as component props
    // without rendering a permalink or a data attribute.
    let playerFiber;
    for (let element = video; element && element !== document.body;
         element = element.parentElement) {
      if (element.querySelectorAll('video').length > 1) break;
      const key = Object.getOwnPropertyNames(element)
          .find(name => name.startsWith('__reactFiber$'));
      if (key) {
        playerFiber = element[key];
        break;
      }
    }
    for (let fiber = playerFiber, depth = 0;
         fiber && depth < 24; fiber = fiber.return, ++depth) {
      const node = fiber.stateNode;
      if (node instanceof Element && node.querySelectorAll('video').length > 1) break;
      const ids = new Set();
      const collect = (work, depth) => {
        if (!work || typeof work !== 'object' || Array.isArray(work)) return;
        const id = work.aweme_id ?? work.awemeId ??
            (work.video && (work.desc || work.author) ? work.id : null);
        if (typeof id === 'string' && /^\d{8,30}$/.test(id)) ids.add(id);
        if (!depth) return;
        for (const key of ['aweme', 'awemeInfo', 'awemeDetail', 'awemeData',
                           'item', 'itemInfo', 'itemData', 'videoInfo', 'data']) {
          collect(work[key], depth - 1);
        }
      };
      collect(fiber.memoizedProps, 3);
      if (ids.size === 1) return ids.values().next().value;
      if (ids.size > 1) break;
    }
    for (let card = video.parentElement; card && card !== document.body;
         card = card.parentElement) {
      if (card.querySelectorAll('video').length !== 1) break;
      const cardId = idOn(card);
      if (cardId) return cardId;
      const ids = new Set();
      for (const link of card.querySelectorAll('a[href]')) {
        const url = new URL(link.href, location.href);
        if (url.origin !== location.origin) continue;
        const match = /^\/video\/(\d{8,30})\/?$/.exec(url.pathname);
        if (match) ids.add(match[1]);
        if (/^\/jingxuan\/?$/.test(url.pathname)) {
          const modalIds = url.searchParams.getAll('modal_id');
          if (modalIds.length === 1 && /^\d{8,30}$/.test(modalIds[0])) {
            ids.add(modalIds[0]);
          }
        }
      }
      if (ids.size) return ids.size === 1 ? ids.values().next().value : null;
    }
    return null;
  };
  const playingVideo = () => {
    let video;
    let visibleArea = 0;
    for (const candidate of document.querySelectorAll('video')) {
      if (candidate.paused || candidate.ended || candidate.readyState < 2) continue;
      const rect = candidate.getBoundingClientRect();
      const area = Math.max(0, Math.min(rect.right, innerWidth) - Math.max(0, rect.left)) *
          Math.max(0, Math.min(rect.bottom, innerHeight) - Math.max(0, rect.top));
      if (area > visibleArea) {
        visibleArea = area;
        video = candidate;
      }
    }
    return video;
  };
  let currentPlayer;
  let currentVideo;
  let castPanelVideo;
  let castingVideo;
  let castingDevice;
  let detach = () => {};
  const attach = () => {
    let player;
    let video;
    if (!isLivePage()) {
      video = castPanelVideo?.isConnected ? castPanelVideo
          : playingVideo() || (castingVideo?.isConnected ? castingVideo : null);
      if (!video && bilibili && hasWork()) {
        const container = document.querySelector('#bilibili-player, .bpx-player-container');
        video = container?.querySelector('video, bwp-video');
      }
      player = video?.parentElement;
    }
    if (player === currentPlayer && video === currentVideo &&
        (!video || document.querySelector('[data-clear-download-button]'))) return;
    detach();
    detach = () => {};
    currentPlayer = player;
    currentVideo = video;
    if (!video) return;
    const svgNamespace = 'http://www.w3.org/2000/svg';
    const iconButton = (label, shape) => {
      const control = document.createElement('button');
      control.type = 'button';
      control.title = label;
      control.setAttribute('aria-label', label);
      control.style.cssText = 'display:grid;place-items:center;min-width:36px;' +
          'min-height:36px;white-space:nowrap;writing-mode:horizontal-tb;' +
          'padding:0 5px;border:0;border-radius:12px;' +
          'background:transparent;color:white;font:13px system-ui;cursor:pointer';
      const icon = document.createElementNS(svgNamespace, 'svg');
      icon.setAttribute('width', '25');
      icon.setAttribute('height', '25');
      icon.setAttribute('viewBox', '0 0 24 24');
      icon.setAttribute('aria-hidden', 'true');
      const path = document.createElementNS(svgNamespace, 'path');
      path.setAttribute('d', shape);
      path.setAttribute('fill', 'none');
      path.setAttribute('stroke', 'currentColor');
      path.setAttribute('stroke-width', '2.15');
      path.setAttribute('stroke-linecap', 'round');
      path.setAttribute('stroke-linejoin', 'round');
      const contrast = path.cloneNode();
      contrast.setAttribute('stroke', '#000');
      contrast.setAttribute('stroke-opacity', '.5');
      contrast.setAttribute('stroke-width', '3.9');
      icon.append(contrast, path);
      control.append(icon);
      return [control, icon];
    };
    const toolbar = document.createElement('div');
    toolbar.dataset.clearDownloadButton = '';
    toolbar.style.cssText = 'position:fixed;top:0;left:0;z-index:2147483647;' +
        'display:flex;gap:6px;width:max-content;align-items:center;pointer-events:none';
    const [button, icon] = iconButton('\u4e0b\u8f7d\u5f53\u524d\u89c6\u9891',
        'M8.6 2.1H6.7Q2 2.1 2 6.8v10.3q0 4.7 4.7 4.7h10.6Q22 21.8 22 17.1V6.8q0-4.7-4.7-4.7h-1.9' +
        'M12 6.9V16m-3.75-3.65L12 16l3.75-3.65');
)JS") + R"JS(
    const [cast] = iconButton('\u6295\u5c4f',
        'M4.25 2.75h15.5A2.25 2.25 0 0 1 22 5v11a2.25 2.25 0 0 1-2.25 2.25h-15.5A2.25 2.25 0 0 1 2 16V5a2.25 2.25 0 0 1 2.25-2.25z' +
        'M7.5 21.5h9M5.75 8.5h5.35M8.4 8.5v5.05M12.95 8.5l2.65 5.05 2.65-5.05');
    button.style.pointerEvents = cast.style.pointerEvents = 'auto';
    cast.setAttribute('aria-expanded', 'false');
    cast.setAttribute('aria-haspopup', 'dialog');
    const panel = document.createElement('div');
    panel.setAttribute('role', 'dialog');
    panel.setAttribute('aria-label', '\u6295\u5c4f\u8bbe\u5907');
    panel.style.cssText = 'display:none;pointer-events:auto;position:absolute;top:calc(100% + 8px);' +
        'left:50%;transform:translateX(-50%);box-sizing:border-box;' +
        'width:min(300px,var(--cast-panel-width,300px));max-height:var(--cast-panel-height,260px);' +
        'overflow:auto;overscroll-behavior:contain;padding:12px;border:1px solid #ffffff26;' +
        'border-radius:14px;background:#1f2024;color:#fff;box-shadow:0 8px 24px #0006;' +
        'font:13px/1.45 system-ui;text-align:left;writing-mode:horizontal-tb';
    const heading = document.createElement('div');
    heading.style.cssText = 'display:flex;align-items:center;justify-content:space-between;' +
        'gap:8px;font-size:14px;font-weight:650';
    const title = document.createElement('span');
    title.textContent = '\u6295\u5c4f\u8bbe\u5907';
    const actionButton = (label, prominent = false) => {
      const action = document.createElement('button');
      action.type = 'button';
      action.textContent = label;
      action.style.cssText = 'padding:6px 9px;border:0;border-radius:8px;' +
          'font:inherit;cursor:pointer;color:#fff;background:' +
          (prominent ? '#474a55' : 'transparent');
      return action;
    };
    const close = actionButton('\u00d7');
    close.setAttribute('aria-label', '\u5173\u95ed');
    heading.append(title, close);
    const status = document.createElement('p');
    status.setAttribute('role', 'status');
    status.style.cssText = 'margin:5px 0 10px;color:#d2d3da;font:inherit';
    const actions = document.createElement('div');
    actions.style.cssText = 'display:flex;flex-wrap:wrap;gap:4px';
    const retry = actionButton('\u91cd\u65b0\u641c\u7d22');
    const remote = actionButton('\u6295\u5c4f\u9065\u63a7');
    remote.hidden = true;
    const windows = actionButton('Windows \u65e0\u7ebf\u663e\u793a');
    const devices = document.createElement('div');
    actions.append(retry, remote, windows);
    panel.append(heading, status, devices, actions);
    toolbar.append(button, cast, panel);

    let panelOpen = false;
    let selectingQuality = false;
    let casting = false;
    let discoveryTimer;
    let discoveryStage;
    let deviceSelected = false;
    if (!castRequests.has(video)) {
      castRequests.set(video, castDocument + ':' + ++castRequestId);
    }
    const requestId = castRequests.get(video);
    const command = (action, extra = {}) => sendCast?.(
        JSON.stringify({action, requestId, ...extra}));
    const stopSearch = () => {
      if (panelOpen) command('close');
    };
    const closePanel = (notify = true) => {
      clearTimeout(discoveryTimer);
      if (notify) stopSearch();
      panelOpen = false;
      if (castPanelVideo === video) castPanelVideo = undefined;
      panel.style.display = 'none';
      cast.setAttribute('aria-expanded', 'false');
    };
    const dismissOutside = event => {
      if (panelOpen && !panel.contains(event.target) && !cast.contains(event.target)) closePanel();
    };
    const dismissOnEscape = event => {
      if (panelOpen && event.key === 'Escape') {
        closePanel();
        cast.focus({preventScroll:true});
      }
    };
    for (const type of ['pointerdown', 'click']) {
      panel.addEventListener(type, event => event.stopPropagation());
    }
    const castTarget = () => {
      if (video.mediaKeys) return null;
      const source = video.currentSrc || video.src;
      const url = source ? new URL(source, document.baseURI) : null;
      const playlist = url && /^https?:$/.test(url.protocol) && /\.(m3u8|mpd)$/i.test(url.pathname)
          ? url.href
          : (!douyin && (!url || url.protocol === 'blob:')) ? Array.from(recentPlaylists).pop() : null;
      if (playlist) return playlist;
      return url && /^https?:$/.test(url.protocol) ? url.href : null;
    };
    const discover = () => {
      clearTimeout(discoveryTimer);
      deviceSelected = false;
      discoveryStage = 0;
      devices.replaceChildren();
      status.textContent = '\u6b63\u5728\u641c\u7d22\u9644\u8fd1\u8bbe\u5907\u2026';
      const searching = status.textContent;
      discoveryTimer = setTimeout(() => {
        if (panelOpen && status.textContent === searching) {
          const messages = [
            '\u6d4f\u89c8\u5668\u672a\u786e\u8ba4\u6295\u5c4f\u8bf7\u6c42',
            '\u5e94\u7528\u672a\u8fd4\u56de\u6295\u5c4f\u72b6\u6001',
            '\u6295\u5c4f\u641c\u7d22\u672a\u8fd4\u56de\u6700\u7ec8\u7ed3\u679c',
          ];
          status.textContent = messages[discoveryStage];
        }
      }, 15000);
      command('discover');
    };
    cast.addEventListener('click', event => {
      if (!event.isTrusted || !video.isConnected) return;
      event.stopPropagation();
      if (panelOpen) {
        closePanel();
        return;
      }
      panelOpen = true;
      castPanelVideo = video;
      panel.style.display = 'block';
      cast.setAttribute('aria-expanded', 'true');
      if (sendCast) discover();
      else {
        retry.hidden = true;
        status.textContent = '\u53ef\u901a\u8fc7 Windows \u8fde\u63a5\u65e0\u7ebf\u663e\u793a\u5668';
      }
      updatePosition();
    });
    remote.addEventListener('click', event => {
      if (event.isTrusted) {
        closePanel();
        command('remote');
      }
    });
    const applyCastState = state => {
      if (state?.requestId !== requestId || !video.isConnected) return;
      if (typeof state.activeCast === 'boolean') remote.hidden = !state.activeCast;
      if (typeof state.casting === 'boolean') {
        casting = state.casting;
        if (casting) {
          castingVideo = video;
          castingDevice = state.device;
        } else if (castingVideo === video) {
          castingVideo = undefined;
          castingDevice = undefined;
        }
        cast.title = casting ? '\u6295\u5c4f\u4e2d\uff1a' + state.device : '\u6295\u5c4f';
        cast.setAttribute('aria-label', cast.title);
        cast.style.color = casting ? '#8ab4f8' : '';
        if (casting && !state.otherVideo) {
          closePanel();
          video.pause();
        }
        if (typeof state.resumeMs === 'number') {
          video.currentTime = state.resumeMs / 1000;
        }
        if (state.resume) video.play().catch(() => {});
      }
      if (typeof state.message === 'string' &&
          (!deviceSelected || !Array.isArray(state.devices))) {
        if (!Array.isArray(state.devices)) selectingQuality = false;
        status.textContent = state.message;
      }
      if (Array.isArray(state.devices)) {
        discoveryStage = 2;
        devices.replaceChildren(...state.devices.map(device => {
          const item = actionButton(device.name + (device.recent
              ? ' \u00b7 \u4e0a\u6b21\u4f7f\u7528' : ''), true);
          item.style.cssText += ';display:block;margin-bottom:5px;max-width:100%;overflow-wrap:anywhere';
          item.addEventListener('click', event => {
            if (!event.isTrusted || selectingQuality) return;
            deviceSelected = true;
            clearTimeout(discoveryTimer);
            const workId = douyin && !video.mediaKeys
                ? (/^\/video\/(\d{8,30})\/?$/.exec(location.pathname)?.[1] ||
                   (hasWork() ? new URLSearchParams(location.search).get('modal_id') : cardWorkId(video)))
                : null;
            const chooseQuality = Boolean(workId || (bilibili && hasWork() && !video.mediaKeys));
            const url = chooseQuality ? null : castTarget();
            const direct = url && !/\.mpd$/i.test(new URL(url).pathname);
            if (!direct && !chooseQuality) {
              status.textContent = '\u5f53\u524d\u89c6\u9891\u6682\u4e0d\u652f\u6301\u6295\u5c4f';
              return;
            }
            selectingQuality = chooseQuality;
            status.textContent = chooseQuality
                ? '\u6b63\u5728\u6253\u5f00\u6e05\u6670\u5ea6\u9009\u62e9\u2026'
                : '\u6b63\u5728\u8fde\u63a5 ' + device.name + '\u2026';
            const title = (navigator.mediaSession?.metadata?.title || document.title).slice(0, 160);
            command('start', {device:device.index, url:direct ? url : null, workId, chooseQuality, title,
              position:Number.isFinite(video.currentTime) ? video.currentTime : 0});
          });
          return item;
        }));
      }
    };
    const receiveCastState = event => {
      const state = event.detail;
      if (state?.requestId !== requestId && state?.casting === false &&
          state.requestId === castRequests.get(castingVideo)) {
        castingVideo = undefined;
        castingDevice = undefined;
      }
      applyCastState(state);
    };
    document.addEventListener('clear-download-cast-state', receiveCastState);
    const acknowledgeCast = () => {
      if (panelOpen && discoveryStage === 0) discoveryStage = 1;
    };
    document.addEventListener('clear-download-cast-received', acknowledgeCast);
    if (castingVideo === video) {
      applyCastState({
        requestId, casting:true, device:castingDevice, otherVideo:true
      });
    }
    close.addEventListener('click', () => {
      closePanel();
      cast.focus({preventScroll:true});
    });
    retry.addEventListener('click', event => {
      if (event.isTrusted) discover();
    });
    windows.addEventListener('click', event => {
      if (event.isTrusted && video.isConnected) {
        closePanel();
        location.href = '/.clear-download/windows-cast';
      }
    });
    document.addEventListener('pointerdown', dismissOutside, true);
    document.addEventListener('keydown', dismissOnEscape, true);
    let messageTimer;
    const showMessage = message => {
      button.textContent = message;
      button.style.backgroundColor = '#202124b3';
      clearTimeout(messageTimer);
      messageTimer = setTimeout(() => {
        button.replaceChildren(icon);
        button.style.backgroundColor = 'transparent';
        updatePosition();
      }, 2500);
      updatePosition();
    };
    button.addEventListener('click', event => {
      if (!event.isTrusted || !video.isConnected) return;
      event.stopPropagation();
      if (location.origin === 'https://www.youtube.com' && location.pathname === '/watch' &&
          /^[A-Za-z0-9_-]{11}$/.test(new URLSearchParams(location.search).get('v') || '')) {
        location.href = '/.clear-download/youtube-video';
        return;
      }
      if (douyin || (bilibili && hasWork())) {
        const id = douyin && !hasWork()
            ? cardWorkId(playingVideo() ?? video)
            : null;
        if (!id && !hasWork()) {
          showMessage('\u8bf7\u4ece\u5206\u4eab\u83dc\u5355\u590d\u5236\u4f5c\u54c1\u94fe\u63a5');
          return;
        }
        location.href = id ? '/.clear-download/video?id=' + id : '/.clear-download/video';
        return;
      }
      const source = video.currentSrc || video.src;
      const url = source ? new URL(source, document.baseURI) : null;
      if (video.mediaKeys) {
        showMessage('\u6b64\u89c6\u9891\u4f7f\u7528 DRM\uff0c\u65e0\u6cd5\u4e0b\u8f7d');
        return;
      }
      const manifest = url && /^https?:$/.test(url.protocol) && /\.(m3u8|mpd)$/i.test(url.pathname)
          ? url.href
          : (!url || url.protocol === 'blob:') ? Array.from(recentPlaylists).pop() : null;
      if (manifest) {
        const title = Array.from(navigator.mediaSession?.metadata?.title ||
            (window === window.top ? document.title : '')).slice(0, 160).join('');
        const format = /\.mpd$/i.test(new URL(manifest).pathname) ? 'dash' : 'hls';
        location.href = '/.clear-download/' + format + '-video?url=' + encodeURIComponent(manifest) +
            '&title=' + encodeURIComponent(title);
        return;
      }
      if (!url || !/^https?:$/.test(url.protocol)) {
        showMessage('\u5f53\u524d\u89c6\u9891\u6ca1\u6709\u53ef\u76f4\u63a5\u4e0b\u8f7d\u7684\u5730\u5740');
        return;
      }
      location.href = '/.clear-download/direct-video?url=' + encodeURIComponent(url.href);
    });
)JS" + R"JS(
    const fullscreen = document.fullscreenElement;
    const fullscreenPlayer = fullscreen?.contains(video) ? fullscreen : null;
    const overlay = fullscreenPlayer && fullscreenPlayer !== video
        ? fullscreenPlayer : document.body;
    overlay.append(toolbar);
    const updatePosition = () => {
      const bounds = video.getBoundingClientRect();
      const visibleTop = Math.max(bounds.top, 0);
      const visibleBottom = Math.min(bounds.bottom, innerHeight);
      const visibleLeft = Math.max(bounds.left, 0);
      const visibleRight = Math.min(bounds.right, innerWidth);
      const top = visibleTop + 12;
      toolbar.style.setProperty('--cast-panel-width', Math.max(0, visibleRight - visibleLeft - 12) + 'px');
      toolbar.style.setProperty('--cast-panel-height', Math.max(0, visibleBottom - top - 48) + 'px');
      toolbar.style.visibility =
          visibleBottom - top >= toolbar.offsetHeight &&
          visibleRight - visibleLeft >= toolbar.offsetWidth ? 'visible' : 'hidden';
      toolbar.style.left = ((visibleLeft + visibleRight - toolbar.offsetWidth) / 2) + 'px';
      toolbar.style.top = top + 'px';
    };
    const refreshFullscreen = () => {
      detach();
      attach();
    };
    let controlsTimer;
    const activityEvents = ['pointermove', 'pointerdown', 'keydown', 'wheel'];
    const showControls = () => {
      clearTimeout(controlsTimer);
      button.style.visibility = '';
      cast.style.visibility = '';
      controlsTimer = setTimeout(() => {
        button.style.visibility = 'hidden';
        cast.style.visibility = 'hidden';
      }, 2500);
    };
    for (const type of activityEvents) {
      document.addEventListener(type, showControls, true);
    }
    const resize = new ResizeObserver(updatePosition);
    resize.observe(player);
    resize.observe(video);
    window.addEventListener('scroll', updatePosition, true);
    window.addEventListener('resize', updatePosition);
    document.addEventListener('fullscreenchange', refreshFullscreen);
    detach = () => {
      clearTimeout(messageTimer);
      clearTimeout(controlsTimer);
      for (const type of activityEvents) {
        document.removeEventListener(type, showControls, true);
      }
      closePanel(!selectingQuality);
      document.removeEventListener('pointerdown', dismissOutside, true);
      document.removeEventListener('keydown', dismissOnEscape, true);
      document.removeEventListener('clear-download-cast-received', acknowledgeCast);
      resize.disconnect();
      window.removeEventListener('scroll', updatePosition, true);
      window.removeEventListener('resize', updatePosition);
      document.removeEventListener('fullscreenchange', refreshFullscreen);
      document.removeEventListener('clear-download-cast-state', receiveCastState);
      toolbar.remove();
    };
    showControls();
    updatePosition();
  };
  window.__clearDownloadPlayer = attach;
  attach();
  const observer = new MutationObserver(attach);
  observer.observe(document.documentElement, {childList:true, subtree:true});
  document.addEventListener('loadeddata', attach, true);
  document.addEventListener('playing', attach, true);
  document.addEventListener('pause', attach, true);
  document.addEventListener('ended', attach, true);
  window.addEventListener('scroll', attach, true);
  if (douyin) {
    window.addEventListener('popstate', attach);
  }
})(typeof sendCast === "function" ? sendCast : undefined);
)JS";
bool initialized = false;
std::function<bool()> initialize_on_demand;
int browser_count = 0;
int pending_browser_count = 0;

class SiteStorageTask final : public CefTask {
 public:
  explicit SiteStorageTask(std::function<void()> run) : run_(std::move(run)) {}
  void Execute() override { run_(); }

 private:
  const std::function<void()> run_;
  IMPLEMENT_REFCOUNTING(SiteStorageTask);
};

class SiteStorageClearer final : public CefClient,
                                 public CefLifeSpanHandler,
                                 public CefLoadHandler,
                                 public CefDevToolsMessageObserver {
 public:
  SiteStorageClearer(std::string origin, std::function<void(bool)> done)
      : origin_(std::move(origin)), done_(std::move(done)) {}

  CefRefPtr<CefLifeSpanHandler> GetLifeSpanHandler() override { return this; }
  CefRefPtr<CefLoadHandler> GetLoadHandler() override { return this; }

  void OnAfterCreated(CefRefPtr<CefBrowser> browser) override {
    --pending_browser_count;
    ++browser_count;
    CefPostDelayedTask(TID_UI, new SiteStorageTask(
        [self = CefRefPtr<SiteStorageClearer>(this), browser] {
          if (self->done_ && browser->IsValid()) self->Finish(browser, false);
        }), 10000);
  }

  void OnLoadEnd(CefRefPtr<CefBrowser> browser, CefRefPtr<CefFrame> frame,
                 int) override {
    if (!frame->IsMain() || registration_ || !done_) return;
    const auto host = browser->GetHost();
    registration_ = host->AddDevToolsMessageObserver(this);
    auto parameters = CefDictionaryValue::Create();
    parameters->SetString("origin", origin_);
    parameters->SetString("storageTypes",
        "local_storage,indexeddb,cache_storage,service_workers,file_systems");
    if (!registration_ ||
        !host->ExecuteDevToolsMethod(1, "Storage.clearDataForOrigin", parameters)) {
      Finish(browser, false);
    }
  }

  void OnDevToolsMethodResult(CefRefPtr<CefBrowser> browser, int id, bool success,
                              const void*, size_t) override {
    if (id != 1 || !done_) return;
    CefPostTask(TID_UI, new SiteStorageTask(
        [self = CefRefPtr<SiteStorageClearer>(this), browser, success] {
          if (self->done_ && browser->IsValid()) self->Finish(browser, success);
        }));
  }

  void OnBeforeClose(CefRefPtr<CefBrowser>) override {
    --browser_count;
    registration_ = nullptr;
    if (auto done = std::exchange(done_, {})) done(false);
  }

 private:
  void Finish(CefRefPtr<CefBrowser> browser, bool success) {
    auto done = std::exchange(done_, {});
    registration_ = nullptr;
    browser->GetHost()->CloseBrowser(true);
    done(success);
  }

  const std::string origin_;
  std::function<void(bool)> done_;
  CefRefPtr<CefRegistration> registration_;
  IMPLEMENT_REFCOUNTING(SiteStorageClearer);
};
CefRefPtr<CefRequestContext> persistent_context;

class WorkBridge final : public CefV8Handler {
 public:
  bool Execute(const CefString&, CefRefPtr<CefV8Value>,
               const CefV8ValueList& arguments, CefRefPtr<CefV8Value>&,
               CefString&) override {
    if (arguments.size() != 1 || !arguments[0]->IsString()) return false;
    auto value = arguments[0]->GetStringValue();
    if (value.empty() || value.length() >= 32768) return false;
    auto message = CefProcessMessage::Create(kWorkMessage);
    message->GetArgumentList()->SetString(0, value);
    CefV8Context::GetCurrentContext()->GetFrame()->SendProcessMessage(
        PID_BROWSER, message);
    return true;
  }

 private:
  IMPLEMENT_REFCOUNTING(WorkBridge);
};

bool IsPasswordManagerUrl(const CefString& url) {
  CefURLParts parts;
  return CefParseURL(url, parts) &&
         CefString(&parts.scheme) == "chrome" &&
         CefString(&parts.host) == "password-manager" &&
         CefString(&parts.username).empty() &&
         CefString(&parts.password).empty() &&
         CefString(&parts.port).empty();
}

bool IsPanSouAdRedirect(const CefString& source, const CefString& target) {
  CefURLParts destination;
  if (!CefParseURL(target, destination) ||
      CefString(&destination.host) != "ri1.xlfn.cc") return false;
  CefURLParts origin;
  if (!CefParseURL(source, origin)) return false;
  const CefString host(&origin.host);
  return host == "pansou.app" || host == "www.pansou.app";
}

class CloseChromeTabTask final : public CefTask {
 public:
  explicit CloseChromeTabTask(CefRefPtr<CefBrowser> browser)
      : browser_(std::move(browser)) {}

  void Execute() override {
    if (browser_->IsValid()) browser_->GetHost()->CloseBrowser(true);
  }

 private:
  const CefRefPtr<CefBrowser> browser_;
  IMPLEMENT_REFCOUNTING(CloseChromeTabTask);
};

// Chromium's autofill menu can open a Chrome-style window independently
// of the embedded tab. Its first navigation belongs to this default client.
class ChromeWindowClient final : public CefClient,
                                 public CefRequestHandler,
                                 public CefDisplayHandler,
                                 public CefLifeSpanHandler {
 public:
  CefRefPtr<CefRequestHandler> GetRequestHandler() override { return this; }
  CefRefPtr<CefDisplayHandler> GetDisplayHandler() override { return this; }
  CefRefPtr<CefLifeSpanHandler> GetLifeSpanHandler() override { return this; }

  bool OnBeforeBrowse(CefRefPtr<CefBrowser> browser, CefRefPtr<CefFrame> frame,
                      CefRefPtr<CefRequest> request, bool, bool) override {
    return frame->IsMain() && RedirectPasswordManager(browser, request->GetURL());
  }

  void OnAddressChange(CefRefPtr<CefBrowser> browser, CefRefPtr<CefFrame> frame,
                       const CefString& url) override {
    if (frame->IsMain()) RedirectPasswordManager(browser, url);
  }

  void OnBeforeClose(CefRefPtr<CefBrowser> browser) override {
    redirecting_.erase(browser->GetIdentifier());
  }

 private:
  bool RedirectPasswordManager(CefRefPtr<CefBrowser> browser, const CefString& url) {
    if (!IsPasswordManagerUrl(url)) return false;
    const auto id = browser->GetIdentifier();
    if (redirecting_.contains(id)) return true;
    const auto target = FlutterWindow::last_active_window;
    if (!IsWindow(target) ||
        !PostMessageW(target, FlutterWindow::kOpenPasswords, 0, 0)) return false;
    redirecting_.insert(id);
    CefPostTask(TID_UI, new CloseChromeTabTask(browser));
    return true;
  }

  std::set<int> redirecting_;
  IMPLEMENT_REFCOUNTING(ChromeWindowClient);
};

bool ReadWholeFile(const std::filesystem::path& path, std::string* out) {
  const HANDLE file =
      CreateFileW(path.c_str(), GENERIC_READ, FILE_SHARE_READ | FILE_SHARE_WRITE,
                  nullptr, OPEN_EXISTING, FILE_ATTRIBUTE_NORMAL, nullptr);
  if (file == INVALID_HANDLE_VALUE) return false;
  LARGE_INTEGER size{};
  if (!GetFileSizeEx(file, &size) || size.QuadPart <= 0 ||
      size.QuadPart > (8ll << 20)) {
    CloseHandle(file);
    return false;
  }
  out->resize(static_cast<size_t>(size.QuadPart));
  DWORD read = 0;
  const bool ok = ReadFile(file, out->data(), static_cast<DWORD>(out->size()),
                           &read, nullptr) != FALSE &&
                  read == out->size();
  CloseHandle(file);
  if (!ok) out->clear();
  return ok;
}

bool WriteWholeFile(const std::filesystem::path& path, const std::string& bytes) {
  const HANDLE file =
      CreateFileW(path.c_str(), GENERIC_WRITE, 0, nullptr, CREATE_ALWAYS,
                  FILE_ATTRIBUTE_NORMAL, nullptr);
  if (file == INVALID_HANDLE_VALUE) return false;
  DWORD written = 0;
  const bool ok = WriteFile(file, bytes.data(), static_cast<DWORD>(bytes.size()),
                            &written, nullptr) != FALSE &&
                  written == bytes.size();
  CloseHandle(file);
  return ok;
}

// Chromium's own password manager would store logins in its "Login Data"
// database, outside the Windows credential store this app manages. Turning the
// service off keeps every password in one place and stops a duplicate bubble.
// Editing happens before CefInitialize, so no CEF value APIs may be used here.
bool IsJsonSpace(char ch) {
  return ch == ' ' || ch == '\t' || ch == '\r' || ch == '\n';
}

// Nesting depth at |index|, ignoring braces that appear inside strings.
int JsonDepthAt(const std::string& json, size_t index) {
  int depth = 0;
  bool in_string = false;
  bool escaped = false;
  for (size_t i = 0; i < index && i < json.size(); ++i) {
    const char ch = json[i];
    if (in_string) {
      if (escaped) {
        escaped = false;
      } else if (ch == '\\') {
        escaped = true;
      } else if (ch == '"') {
        in_string = false;
      }
    } else if (ch == '"') {
      in_string = true;
    } else if (ch == '{' || ch == '[') {
      ++depth;
    } else if (ch == '}' || ch == ']') {
      --depth;
    }
  }
  return depth;
}

// Offset of the value that belongs to the top-level |key|, or npos.
size_t FindTopLevelValue(const std::string& json, const std::string& key) {
  const std::string quoted = "\"" + key + "\"";
  size_t pos = 0;
  while ((pos = json.find(quoted, pos)) != std::string::npos) {
    size_t next = pos + quoted.size();
    while (next < json.size() && IsJsonSpace(json[next])) ++next;
    if (next < json.size() && json[next] == ':' && JsonDepthAt(json, pos) == 1) {
      size_t value = next + 1;
      while (value < json.size() && IsJsonSpace(json[value])) ++value;
      return value;
    }
    pos = next;
  }
  return std::string::npos;
}

// Forces |key| to false inside the object that opens at |object|.
bool SetObjectBoolFalse(std::string* json, size_t object,
                        const std::string& key) {
  if (object >= json->size() || (*json)[object] != '{') return false;
  const std::string quoted = "\"" + key + "\"";
  size_t pos = json->find(quoted, object + 1);
  if (pos != std::string::npos) {
    size_t next = pos + quoted.size();
    while (next < json->size() && IsJsonSpace((*json)[next])) ++next;
    if (next < json->size() && (*json)[next] == ':') {
      size_t value = next + 1;
      while (value < json->size() && IsJsonSpace((*json)[value])) ++value;
      if (json->compare(value, 4, "true") == 0) {
        json->replace(value, 4, "false");
        return true;
      }
      if (json->compare(value, 5, "false") == 0) return true;
    }
  }
  json->insert(object + 1, quoted + ":false,");
  return true;
}

bool PatchPasswordPrefs(std::string* json) {
  const size_t root = json->find('{');
  if (root == std::string::npos) return false;
  if (!SetObjectBoolFalse(json, root, "credentials_enable_service")) {
    return false;
  }
  const size_t profile = FindTopLevelValue(*json, "profile");
  if (profile != std::string::npos && (*json)[profile] == '{') {
    return SetObjectBoolFalse(json, profile, "password_manager_enabled");
  }
  json->insert(root + 1, "\"profile\":{\"password_manager_enabled\":false},");
  return true;
}

void DisableChromiumPasswordManager(const std::filesystem::path& profile) {
  const auto prefs = profile / L"Preferences";
  std::error_code error;
  if (!std::filesystem::exists(prefs, error)) return;
  std::string data;
  if (!ReadWholeFile(prefs, &data)) return;
  auto patched = data;
  if (!PatchPasswordPrefs(&patched) || patched == data) return;
  auto temporary = prefs;
  temporary += L".clear-download";
  if (!WriteWholeFile(temporary, patched)) return;
  if (!MoveFileExW(temporary.c_str(), prefs.c_str(),
                   MOVEFILE_REPLACE_EXISTING | MOVEFILE_WRITE_THROUGH)) {
    std::filesystem::remove(temporary, error);
  }
}

class BrowserApp final : public CefApp,
                         public CefRenderProcessHandler,
                         public CefBrowserProcessHandler {
 public:
  CefRefPtr<CefBrowserProcessHandler> GetBrowserProcessHandler() override {
    return this;
  }

  CefRefPtr<CefClient> GetDefaultClient() override {
    return new ChromeWindowClient;
  }

  CefRefPtr<CefRenderProcessHandler> GetRenderProcessHandler() override {
    return this;
  }

  void OnBrowserCreated(CefRefPtr<CefBrowser> browser,
                        CefRefPtr<CefDictionaryValue> extra_info) override {
    if (extra_info && extra_info->GetBool(lightly::kTabMediaOption)) {
      media_browsers_.insert(browser->GetIdentifier());
    }
    if (extra_info && extra_info->HasKey("workScript")) {
      work_scripts_[browser->GetIdentifier()] = extra_info->GetString("workScript");
    }
  }

  void OnBrowserDestroyed(CefRefPtr<CefBrowser> browser) override {
    work_scripts_.erase(browser->GetIdentifier());
    media_browsers_.erase(browser->GetIdentifier());
  }

  void OnContextCreated(CefRefPtr<CefBrowser> browser, CefRefPtr<CefFrame> frame,
                        CefRefPtr<CefV8Context> context) override {
    if (media_browsers_.contains(browser->GetIdentifier())) {
      lightly::InstallTabMedia(frame, context);
      const auto address = frame->GetURL().ToString();
      if (address.starts_with("http://") || address.starts_with("https://")) {
        context->GetGlobal()->SetValue(
            kCastCommandBinding,
            CefV8Value::CreateFunction(kCastCommandBinding, new CastCommandBridge),
            V8_PROPERTY_ATTRIBUTE_NONE);
        const auto script = std::string(
            "((sendCast) => { delete globalThis.clearDownloadCastCommand; "
            "const install = () => {") + kPlayerDownloadButton +
            "}; if (document.documentElement) install(); "
            "else addEventListener('DOMContentLoaded', install, {once:true}); "
            "})(globalThis.clearDownloadCastCommand);";
        CefRefPtr<CefV8Value> value;
        CefRefPtr<CefV8Exception> exception;
        context->Eval(script, frame->GetURL(), 1, value, exception);
      }
    }
    auto script = work_scripts_.find(browser->GetIdentifier());
    if (script == work_scripts_.end() || !frame->IsMain() ||
        !frame->GetURL().ToString().starts_with(kWorkPrefix)) {
      return;
    }
    context->GetGlobal()->SetValue(
        "clearDownloadPublishWork",
        CefV8Value::CreateFunction("clearDownloadPublishWork", new WorkBridge),
        static_cast<cef_v8_propertyattribute_t>(
            V8_PROPERTY_ATTRIBUTE_READONLY | V8_PROPERTY_ATTRIBUTE_DONTDELETE));
    frame->ExecuteJavaScript(script->second, frame->GetURL(), 1);
  }

 private:
  std::map<int, CefString> work_scripts_;
  std::set<int> media_browsers_;
  IMPLEMENT_REFCOUNTING(BrowserApp);
};

class LoginSuggestionsTask final : public CefTask {
 public:
  LoginSuggestionsTask(CefRefPtr<CefBrowser> browser, std::string origin,
                       int x, int y, std::wstring query = {})
      : browser_(std::move(browser)), origin_(std::move(origin)), x_(x), y_(y),
        query_(std::move(query)) {}

  void Execute() override {
    if (origin_.empty()) HideBrowserLoginSuggestions(browser_);
    else ShowBrowserLoginSuggestions(browser_, origin_, x_, y_, query_);
  }

 private:
  const CefRefPtr<CefBrowser> browser_;
  const std::string origin_;
  const int x_;
  const int y_;
  const std::wstring query_;
  IMPLEMENT_REFCOUNTING(LoginSuggestionsTask);
};

class LoginCaptureObserver final : public CefDevToolsMessageObserver {
 public:
  LoginCaptureObserver(BrowserLogin callback, std::function<void(double)> on_first_paint)
      : callback_(std::move(callback)), on_first_paint_(std::move(on_first_paint)) {}

  void InstallForDocument(CefRefPtr<CefBrowserHost> host) {
    world_message_ = 0;
    binding_message_ = 0;
    frame_tree_message_ = host->ExecuteDevToolsMethod(0, "Page.getFrameTree", nullptr);
  }

  void MeasurePaint(CefRefPtr<CefBrowserHost> host) {
    if (!on_first_paint_) return;
    auto params = CefDictionaryValue::Create();
    params->SetString("expression", kStartupPaintScript);
    params->SetBool("returnByValue", true);
    params->SetBool("awaitPromise", true);
    params->SetBool("silent", true);
    paint_message_ = host->ExecuteDevToolsMethod(0, "Runtime.evaluate", params);
  }

  void OnDevToolsMethodResult(CefRefPtr<CefBrowser> browser, int message_id, bool success,
                              const void* data, size_t size) override {
    if (message_id == binding_message_) {
      binding_message_ = 0;
      if (success) {
        auto params = CefDictionaryValue::Create();
        params->SetInt("contextId", login_context_);
        params->SetString("expression", kSaveLoginScript);
        browser->GetHost()->ExecuteDevToolsMethod(0, "Runtime.evaluate", params);
      }
      return;
    }
    if (message_id != paint_message_ && message_id != frame_tree_message_ &&
        message_id != world_message_) return;
    if (!success || !data) return;
    const auto parsed = CefParseJSON(
        std::string(static_cast<const char*>(data), size), JSON_PARSER_RFC);
    const auto response = parsed ? parsed->GetDictionary() : nullptr;
    if (!response) return;
    if (message_id == frame_tree_message_) {
      frame_tree_message_ = 0;
      const auto tree = response->GetDictionary("frameTree");
      const auto frame = tree ? tree->GetDictionary("frame") : nullptr;
      const auto frame_id = frame ? frame->GetString("id") : CefString();
      if (frame_id.empty()) return;
      auto params = CefDictionaryValue::Create();
      params->SetString("frameId", frame_id);
      params->SetString("worldName", kLoginWorld);
      world_message_ = browser->GetHost()->ExecuteDevToolsMethod(
          0, "Page.createIsolatedWorld", params);
      return;
    }
    if (message_id == world_message_) {
      world_message_ = 0;
      login_context_ = response->GetInt("executionContextId");
      if (login_context_ <= 0) return;
      auto params = CefDictionaryValue::Create();
      params->SetString("name", kSaveLoginBinding);
      params->SetInt("executionContextId", login_context_);
      binding_message_ = browser->GetHost()->ExecuteDevToolsMethod(
          0, "Runtime.addBinding", params);
      return;
    }
    paint_message_ = 0;
    const auto result = response ? response->GetDictionary("result") : nullptr;
    if (!result) return;
    const auto type = result->GetType("value");
    if (type == VTYPE_DOUBLE) on_first_paint_(result->GetDouble("value"));
    if (type == VTYPE_INT) on_first_paint_(result->GetInt("value"));
  }

  void OnDevToolsEvent(CefRefPtr<CefBrowser> browser, const CefString& method,
                       const void* params, size_t size) override {
    if (!callback_ || method != "Runtime.bindingCalled" || !params ||
        size > 16384) return;
    const auto parsed = CefParseJSON(
        CefString(std::string(static_cast<const char*>(params), size)),
        JSON_PARSER_RFC);
    if (!parsed || parsed->GetType() != VTYPE_DICTIONARY) return;
    const auto event = parsed->GetDictionary();
    if (event->GetString("name") != kSaveLoginBinding ||
        event->GetInt("executionContextId") != login_context_) return;
    const auto payload = event->GetString("payload");
    if (payload.empty() || payload.length() > 8192) return;
    const auto value = CefParseJSON(payload, JSON_PARSER_RFC);
    if (!value || value->GetType() != VTYPE_DICTIONARY) return;
    const auto fields = value->GetDictionary();
    auto origin = fields->GetString("origin").ToString();
    if (origin.empty() || origin.size() > 256) return;
    if (fields->GetBool("dismissSuggestions")) {
      CefPostTask(TID_UI, new LoginSuggestionsTask(browser, {}, 0, 0));
      return;
    }
    if (fields->GetBool("choose")) {
      auto query = fields->GetString("query").ToWString();
      if (query.size() > 513) return;
      CefPostTask(TID_UI, new LoginSuggestionsTask(
          browser, std::move(origin), fields->GetInt("x"), fields->GetInt("y"),
          std::move(query)));
      return;
    }
    CefURLParts parts;
    const auto frame = browser->GetMainFrame();
    if (!frame || !CefParseURL(frame->GetURL(), parts)) return;
    auto current_origin = CefString(&parts.origin).ToString();
    if (!current_origin.empty() && current_origin.back() == '/') current_origin.pop_back();
    if (origin != current_origin) return;
    auto username = fields->GetString("username").ToString();
    auto password = fields->GetString("password").ToString();
    if (password.empty() || password.size() > 2560 || username.size() > 2048) {
      return;
    }
    callback_(browser, username, password);
  }

 private:
  const BrowserLogin callback_;
  const std::function<void(double)> on_first_paint_;
  int frame_tree_message_ = 0;
  int world_message_ = 0;
  int binding_message_ = 0;
  int login_context_ = 0;
  int paint_message_ = 0;
  IMPLEMENT_REFCOUNTING(LoginCaptureObserver);
};

// Chrome-style browsers can commit their internal error document after a
// failed request. Report that commit even when the load callback lacked a URL.
class NavigationFailureObserver final : public CefDevToolsMessageObserver {
 public:
  using Callback = std::function<void(CefRefPtr<CefBrowser>, const CefString&, int)>;
  explicit NavigationFailureObserver(Callback report) : report_(std::move(report)) {}

  void OnDevToolsEvent(CefRefPtr<CefBrowser> browser, const CefString& method,
                       const void* data, size_t size) override {
    if (!data || (method != "Network.requestWillBeSent" &&
                  method != "Network.loadingFailed" &&
                  method != "Network.responseReceived" &&
                  method != "Network.loadingFinished" &&
                  method != "Page.frameNavigated")) return;
    if (method == "Network.requestWillBeSent" &&
        std::string_view(static_cast<const char*>(data), size).find("\"Document\"") ==
            std::string_view::npos) return;
    const auto value = CefParseJSON(
        std::string(static_cast<const char*>(data), size), JSON_PARSER_RFC);
    const auto params = value ? value->GetDictionary() : nullptr;
    if (!params) return;
    if (method == "Page.frameNavigated") {
      const auto frame = params->GetDictionary("frame");
      if (!frame || frame->HasKey("parentId")) return;
      const auto unreachable = frame->GetString("unreachableUrl");
      const auto loader = frame->GetString("loaderId").ToString();
      // A committed HTTP error document can contain a site-provided recovery
      // or verification page. Only replace an unreachable navigation.
      if (!unreachable.empty()) {
        const auto address = unreachable.ToString();
        int code = 0;
        for (const auto& [id, failure] : failures_) {
          if (id == loader || failure.first == address) {
            code = failure.second;
            if (id == loader) break;
          }
        }
        const auto response = server_errors_.find(loader);
        if (response != server_errors_.end() && response->second.first == address) {
          code = response->second.second;
        } else {
          for (const auto& [id, saved_response] : server_errors_) {
            if (saved_response.first == address) {
              code = saved_response.second;
              break;
            }
          }
        }
        report_(browser, unreachable, code);
      }
      failures_.clear();
      server_errors_.clear();
      return;
    }

    const auto request_id = params->GetString("requestId").ToString();
    if (request_id.empty()) return;
    if (method == "Network.responseReceived") {
      if (params->GetString("type") != "Document") return;
      const auto response = params->GetDictionary("response");
      const int status = response ? response->GetInt("status") : 0;
      if (status < 500 || status > 599) return;
      if (server_errors_.size() >= 64) server_errors_.clear();
      server_errors_[params->GetString("loaderId").ToString()] = {
          response->GetString("url").ToString(), status};
      return;
    }
    if (method == "Network.requestWillBeSent") {
      if (params->GetString("type") != "Document") return;
      const auto request = params->GetDictionary("request");
      if (!request) return;
      if (requests_.size() >= 64) requests_.clear();
      requests_[request_id] = request->GetString("url").ToString();
      return;
    }
    const auto request = requests_.find(request_id);
    if (request == requests_.end()) return;
    if (method == "Network.loadingFailed" && !params->GetBool("canceled")) {
      const auto code = ErrorCode(params->GetString("errorText").ToString());
      if (failures_.size() >= 64) failures_.clear();
      failures_[request_id] = {request->second, code};
    }
    requests_.erase(request);
  }

 private:
  static int ErrorCode(std::string_view error) {
#define NET_ERROR(label, value) if (error == "net::ERR_" #label) return value;
#include "include/base/internal/cef_net_error_list.h"
#undef NET_ERROR
    return 0;
  }

  const Callback report_;
  std::map<std::string, std::string> requests_;
  std::map<std::string, std::pair<std::string, int>> failures_;
  std::map<std::string, std::pair<std::string, int>> server_errors_;
  IMPLEMENT_REFCOUNTING(NavigationFailureObserver);
};

class BrowserClient final : public CefClient,
                            public CefFrameHandler,
                            public CefDisplayHandler,
                            public CefLoadHandler,
                            public CefLifeSpanHandler,
                            public CefRequestHandler,
                            public CefContextMenuHandler,
                            public CefPermissionHandler,
                            public CefCommandHandler,
                            public CefKeyboardHandler,
                            public CefDownloadHandler {
 public:
  BrowserClient(NavigationFilter filter, bool redirect_popups,
                BrowserMessage on_message, BrowserState on_state,
                BrowserDownload on_download, BrowserCastCommand on_cast_command,
                DevToolsPopup on_devtools,
                std::function<void()> on_open_passwords, BrowserLogin on_login,
                std::function<void(CefRefPtr<CefBrowser>)> on_created = {},
                std::function<void(double)> on_first_paint = {},
                std::function<void(CefRefPtr<CefBrowser>, bool)> on_audio_changed = {},
                std::function<void(const CefString&)> on_view_source = {},
                std::function<void(CefRefPtr<CefBrowser>, bool)> on_fullscreen = {},
                BrowserOpenLink on_open_link = {},
                std::function<void(int)> on_closed = {})
      : filter_(std::move(filter)), redirect_popups_(redirect_popups),
        on_message_(std::move(on_message)), on_state_(std::move(on_state)),
        on_download_(std::move(on_download)),
        on_cast_command_(std::move(on_cast_command)),
        on_devtools_(std::move(on_devtools)),
        on_open_passwords_(std::move(on_open_passwords)),
        on_login_(std::move(on_login)),
        on_created_(std::move(on_created)),
        on_first_paint_(std::move(on_first_paint)),
        on_audio_changed_(std::move(on_audio_changed)),
        on_view_source_(std::move(on_view_source)),
        on_fullscreen_(std::move(on_fullscreen)),
        on_open_link_(std::move(on_open_link)), on_closed_(std::move(on_closed)) {}

  CefRefPtr<CefFrameHandler> GetFrameHandler() override {
    return on_audio_changed_ ? this : nullptr;
  }

  void OnFrameDetached(CefRefPtr<CefBrowser> browser,
                       CefRefPtr<CefFrame> frame) override {
    UpdateMediaState(browser, frame, false);
  }

  void OnLoadStart(CefRefPtr<CefBrowser> browser, CefRefPtr<CefFrame> frame,
                   TransitionType) override {
    if (frame->IsMain()) {
      HideBrowserLoginSuggestions(browser);
      if (!failed_url_.empty() && filter_(frame->GetURL())) {
        failed_url_.clear();
        failed_error_ = 0;
        PublishState(browser);
      }
    }
    UpdateMediaState(browser, frame, false);
  }

  void OnBeforeDevToolsPopup(CefRefPtr<CefBrowser>, CefWindowInfo& window_info,
                             CefRefPtr<CefClient>& client, CefBrowserSettings&,
                             CefRefPtr<CefDictionaryValue>&,
                             bool* use_default_window) override {
    if (on_devtools_) on_devtools_(window_info, client, use_default_window);
  }

  CefRefPtr<CefDisplayHandler> GetDisplayHandler() override { return this; }
  CefRefPtr<CefLoadHandler> GetLoadHandler() override { return this; }
  CefRefPtr<CefKeyboardHandler> GetKeyboardHandler() override {
    return on_download_ ? this : nullptr;
  }

  bool OnPreKeyEvent(CefRefPtr<CefBrowser> browser, const CefKeyEvent& event,
                     CefEventHandle, bool*) override {
    if (on_fullscreen_ && event.type == KEYEVENT_RAWKEYDOWN &&
        event.windows_key_code == VK_ESCAPE && browser->GetHost()->IsFullscreen()) {
      browser->GetHost()->ExitFullscreen(true);
      return true;
    }
    if (on_devtools_ && event.type == KEYEVENT_RAWKEYDOWN &&
        event.windows_key_code == VK_F12 &&
        !(event.modifiers & (EVENTFLAG_CONTROL_DOWN | EVENTFLAG_SHIFT_DOWN |
                            EVENTFLAG_ALT_DOWN | EVENTFLAG_COMMAND_DOWN))) {
      if (!(event.modifiers & EVENTFLAG_IS_REPEAT)) {
        const auto window = GetAncestor(browser->GetHost()->GetWindowHandle(), GA_ROOT);
        PostMessageW(window, FlutterWindow::kBrowserShortcut, VK_F12, 0);
      }
      return true;
    }
    if (event.type != KEYEVENT_RAWKEYDOWN ||
        !(event.modifiers & EVENTFLAG_CONTROL_DOWN) ||
        (event.modifiers & (EVENTFLAG_ALT_DOWN |
                            EVENTFLAG_COMMAND_DOWN))) {
      return false;
    }
    const auto key = event.windows_key_code;
    const bool shift = (event.modifiers & EVENTFLAG_SHIFT_DOWN) != 0;
    if (shift ? key != 'O' && key != 'B' && key != 'A' && key != 'T'
              : key != 'N' && key != 'D' && key != 'H') {
      return false;
    }
    if (!(event.modifiers & EVENTFLAG_IS_REPEAT)) {
      const auto window = GetAncestor(browser->GetHost()->GetWindowHandle(), GA_ROOT);
      PostMessageW(window, FlutterWindow::kBrowserShortcut, key, 0);
    }
    return true;
  }

  void OnFullscreenModeChange(CefRefPtr<CefBrowser> browser,
                              bool fullscreen) override {
    if (on_fullscreen_) on_fullscreen_(browser, fullscreen);
  }

  void OnLoadEnd(CefRefPtr<CefBrowser> browser, CefRefPtr<CefFrame> frame,
                 int status) override {
    const auto url = frame->GetURL();
    if (login_observer_ && frame->IsMain() && status >= 200 && status < 400) {
      const auto address = url.ToString();
      if (address.starts_with("http://") || address.starts_with("https://")) {
        login_observer_->InstallForDocument(browser->GetHost());
        if (on_first_paint_) login_observer_->MeasurePaint(browser->GetHost());
      }
    }
    const auto address = url.ToString();
    if (on_download_ && status >= 200 && status < 400 &&
        (address.starts_with("http://") || address.starts_with("https://"))) {
      frame->ExecuteJavaScript(kPlayerDownloadButton, url, 1);
    }
  }

  void OnAddressChange(CefRefPtr<CefBrowser> browser, CefRefPtr<CefFrame> frame,
                       const CefString& url) override {
    if (!frame->IsMain()) return;
    PublishState(browser);
    if (on_download_ && url.ToString().starts_with(kBilibiliVideoPrefix)) {
      frame->ExecuteJavaScript(kPlayerDownloadButton, url, 1);
    }
  }

  void OnTitleChange(CefRefPtr<CefBrowser> browser, const CefString& title) override {
    page_title_ = title.ToString();
    PublishState(browser, &title);
  }

  void OnLoadingProgressChange(CefRefPtr<CefBrowser> browser, double progress) override {
    PublishState(browser, nullptr, nullptr, progress);
  }

  void OnLoadError(CefRefPtr<CefBrowser> browser, CefRefPtr<CefFrame> frame,
                   ErrorCode error, const CefString&, const CefString& failed_url) override {
    if (!frame->IsMain() || error == ERR_ABORTED) return;
    ReportNavigationFailure(browser, failed_url.empty() ? frame->GetURL() : failed_url,
                            error);
  }

  void OnLoadingStateChange(CefRefPtr<CefBrowser> browser, bool loading, bool, bool) override {
    if (!on_state_) return;
    PublishState(browser);
    if (loading || !failed_url_.empty()) return;
    const auto frame = GetLiveBrowserMainFrame(browser);
    if (!frame) return;
    const auto page = frame->GetURL();
    CefURLParts parts;
    if (!CefParseURL(page, parts)) return;
    const auto origin = CefString(&parts.origin).ToString();
    if (origin.empty() || favicon_page_ == page) return;
    OnFaviconURLChange(browser, {CefString(origin + (origin.back() == '/' ? "" : "/") + "favicon.ico")});
  }

  void OnFaviconURLChange(CefRefPtr<CefBrowser> browser,
                          const std::vector<CefString>& urls) override {
    if (!on_state_) return;
    CefString favicon;
    for (const auto& url : urls) {
      CefURLParts parts;
      if (!CefParseURL(url, parts)) continue;
      const CefString scheme(&parts.scheme);
      if ((scheme == "http" || scheme == "https") &&
          CefString(&parts.username).empty() && CefString(&parts.password).empty()) {
        favicon = url;
        break;
      }
    }
    if (favicon.empty()) return;
    const auto frame = GetLiveBrowserMainFrame(browser);
    if (!frame) return;
    const auto page = frame->GetURL();
    favicon_page_ = page;
    const auto request = ++favicon_request_;
    browser->GetHost()->DownloadImage(favicon, true, 32, false,
        new FaviconDownload([browser, page, request, self = CefRefPtr<BrowserClient>(this)](CefString png) {
          const auto current = GetLiveBrowserMainFrame(browser);
          if (request == self->favicon_request_ && current && current->GetURL() == page) {
            CacheBrowserLoginIcon(browser, page, png);
            self->PublishState(browser, nullptr, &png);
          }
        }));
  }

  CefRefPtr<CefLifeSpanHandler> GetLifeSpanHandler() override { return this; }
  CefRefPtr<CefRequestHandler> GetRequestHandler() override { return this; }
  CefRefPtr<CefCommandHandler> GetCommandHandler() override {
    return on_open_passwords_ || on_view_source_ ? this : nullptr;
  }
  CefRefPtr<CefPermissionHandler> GetPermissionHandler() override { return this; }
  CefRefPtr<CefDownloadHandler> GetDownloadHandler() override { return this; }

  void OnAfterCreated(CefRefPtr<CefBrowser> browser) override {
    ++browser_count;
    if (on_login_) {
      const auto host = browser->GetHost();
      login_observer_ = new LoginCaptureObserver(on_login_, on_first_paint_);
      login_registration_ = host->AddDevToolsMessageObserver(login_observer_);
      host->ExecuteDevToolsMethod(0, "Runtime.enable", nullptr);
    }
    if (on_state_ && on_audio_changed_) {
      const auto host = browser->GetHost();
      navigation_failure_registration_ = host->AddDevToolsMessageObserver(
          new NavigationFailureObserver(
              [self = CefRefPtr<BrowserClient>(this)](CefRefPtr<CefBrowser> source,
                                                     const CefString& url, int code) {
                self->ReportNavigationFailure(source, url, code);
              }));
      if (navigation_failure_registration_) {
        host->ExecuteDevToolsMethod(0, "Page.enable", nullptr);
        host->ExecuteDevToolsMethod(0, "Network.enable", nullptr);
      }
    }
    if (auto created = std::exchange(on_created_, {})) created(browser);
  }

  void OnBeforeClose(CefRefPtr<CefBrowser> browser) override {
    navigation_failure_registration_ = nullptr;
    login_registration_ = nullptr;
    login_observer_ = nullptr;
    --browser_count;
    if (auto closed = std::exchange(on_closed_, {})) closed(browser->GetIdentifier());
  }
  bool OnChromeCommand(CefRefPtr<CefBrowser> browser, int command,
                       cef_window_open_disposition_t) override {
    if (command < 0) return false;
    CEF_DECLARE_COMMAND_ID(IDC_VIEW_SOURCE);
    if (on_view_source_ && command == IDC_VIEW_SOURCE) {
      const auto frame = browser->GetMainFrame();
      if (frame) on_view_source_(frame->GetURL());
      return true;
    }
    if (!on_open_passwords_) return false;
    CEF_DECLARE_COMMAND_ID(IDC_MANAGE_PASSWORDS_FOR_PAGE);
    CEF_DECLARE_COMMAND_ID(IDC_SHOW_PASSWORD_MANAGER);
    CEF_DECLARE_COMMAND_ID(IDC_VIEW_PASSWORDS);
    CEF_DECLARE_COMMAND_ID(IDC_CONTENT_CONTEXT_SHOWALLSAVEDPASSWORDS);
    if (command != IDC_MANAGE_PASSWORDS_FOR_PAGE &&
        command != IDC_SHOW_PASSWORD_MANAGER &&
        command != IDC_VIEW_PASSWORDS &&
        command != IDC_CONTENT_CONTEXT_SHOWALLSAVEDPASSWORDS) return false;
    on_open_passwords_();
    return true;
  }

  bool OnBeforeBrowse(CefRefPtr<CefBrowser> browser, CefRefPtr<CefFrame> frame,
                      CefRefPtr<CefRequest> request, bool user_gesture,
                      bool is_redirect) override {
    if (!frame || !request) return false;
    const auto url = request->GetURL();
    const auto address = url.ToString();
    if (on_open_link_ && frame->IsMain() &&
        (is_redirect || (request->GetTransitionType() & TT_SOURCE_MASK) != TT_EXPLICIT) &&
        (IsPanSouAdRedirect(frame->GetURL(), url) ||
         IsPanSouAdRedirect(request->GetReferrerURL(), url))) return true;
    if (on_download_ && address == kYouTubeVideoAction) {
      const auto page = frame->GetURL().ToString();
      if (frame->IsMain() && user_gesture && !is_redirect &&
          request->GetMethod() == "GET" &&
          page.starts_with("https://www.youtube.com/watch?")) {
        on_download_(page, "clear-youtube");
      }
      return true;
    }
    CefURLParts action_parts, page_parts;
    if (on_download_ && CefParseURL(url, action_parts) &&
        CefString(&action_parts.path) == kWindowsCastPath) {
      if (user_gesture && !is_redirect && request->GetMethod() == "GET" &&
          CefParseURL(frame->GetURL(), page_parts) &&
          CefString(&action_parts.origin) == CefString(&page_parts.origin) &&
          (address.starts_with("https://") || address.starts_with("http://"))) {
        const HWND view = browser->GetHost()->GetWindowHandle();
        if (view && IsWindowVisible(view)) {
          const HWND owner = GetAncestor(view, GA_ROOT);
          ShellExecuteW(owner, L"open", L"ms-settings:display",
                        nullptr, nullptr, SW_SHOWNORMAL);
        }
      }
      return true;
    }
    if (on_download_ && CefParseURL(url, action_parts) &&
        (CefString(&action_parts.path) == kDirectVideoPath ||
         CefString(&action_parts.path) == kHlsVideoPath ||
         CefString(&action_parts.path) == kDashVideoPath)) {
      const auto query = CefString(&action_parts.query).ToString();
      const bool dash = CefString(&action_parts.path) == kDashVideoPath;
      const bool adaptive = dash || CefString(&action_parts.path) == kHlsVideoPath;
      if (query.starts_with("url=") && CefParseURL(frame->GetURL(), page_parts) &&
          CefString(&action_parts.origin) == CefString(&page_parts.origin)) {
        const auto title_start = adaptive ? query.find("&title=", 4) : std::string::npos;
        constexpr auto decode_rules = static_cast<cef_uri_unescape_rule_t>(
            UU_NORMAL | UU_URL_SPECIAL_CHARS_EXCEPT_PATH_SEPARATORS |
            UU_PATH_SEPARATORS);
        const auto media = CefURIDecode(
            query.substr(4, title_start == std::string::npos
                                ? std::string::npos : title_start - 4),
            false, decode_rules);
        const auto media_address = media.ToString();
        if (user_gesture && !is_redirect && request->GetMethod() == "GET" &&
            (media_address.starts_with("http://") ||
             media_address.starts_with("https://")) && filter_(media)) {
          const auto title = title_start == std::string::npos ? std::string() :
              CefURIDecode(query.substr(title_start + 7), false,
                           decode_rules).ToString();
          on_download_(media_address,
                       adaptive ? std::string(dash ? "clear-dash:" : "clear-hls:") +
                                 frame->GetURL().ToString() + "\n" +
                                 (title.empty() ? page_title_ : title) : "");
        }
      }
      return true;
    }
    if (frame->IsMain() && !is_redirect && OpenPasswordsForUrl(url)) return true;
    if (on_download_ && address.starts_with(kDouyinWorkAction)) {
      const auto id = std::string_view(address).substr(kDouyinWorkAction.size());
      if (user_gesture && !is_redirect &&
          frame->GetURL().ToString().starts_with(kDouyinOrigin) &&
          id.size() >= 8 && id.size() <= 30 &&
          id.find_first_not_of("0123456789") == std::string_view::npos) {
        on_download_(std::string(kWorkPrefix) + std::string(id), {});
      }
      return true;
    }
    if (on_download_ && (url == kBilibiliDownloadAction ||
                         url == kDouyinDownloadAction)) {
      const auto page = frame->GetURL().ToString();
      if (user_gesture && !is_redirect &&
          ((url == kBilibiliDownloadAction && page.starts_with(kBilibiliVideoPrefix)) ||
           (url == kDouyinDownloadAction && page.starts_with(kDouyinOrigin)))) {
        on_download_(page, {});
      }
      return true;
    }
    if (!frame->IsMain()) return false;
    if (!filter_(url)) return true;
    // Leave the failed native page hidden until an HTTP response finishes.
    if (!on_download_ || !user_gesture || is_redirect ||
        request->GetMethod() != "GET") return false;
    CefURLParts parts;
    if (!CefParseURL(url, parts)) return false;
    const auto path = CefString(&parts.path).ToString();
    auto name = path.substr(path.find_last_of('/') + 1);
    auto extension = name;
    std::transform(extension.begin(), extension.end(), extension.begin(),
        [](unsigned char ch) { return static_cast<char>(std::tolower(ch)); });
    for (const std::string_view suffix : {".zip", ".7z", ".rar", ".tar", ".gz", ".iso", ".exe", ".msi", ".apk"}) {
      if (extension.ends_with(suffix)) {
        on_download_(url.ToString(),
            CefURIDecode(name, false, UU_NORMAL).ToString());
        return true;
      }
    }
    return false;
  }

  bool OnOpenURLFromTab(CefRefPtr<CefBrowser>, CefRefPtr<CefFrame> frame,
                        const CefString& target_url, cef_window_open_disposition_t disposition,
                        bool user_gesture) override {
    if (OpenPasswordsForUrl(target_url)) return true;
    if (on_open_link_) {
      if (frame && IsPanSouAdRedirect(frame->GetURL(), target_url)) return true;
      switch (disposition) {
        case CEF_WOD_NEW_BACKGROUND_TAB:
        case CEF_WOD_NEW_FOREGROUND_TAB:
        case CEF_WOD_NEW_WINDOW:
        case CEF_WOD_NEW_POPUP:
        case CEF_WOD_OFF_THE_RECORD:
          if (user_gesture && filter_(target_url)) on_open_link_(target_url, disposition);
          return true;
        default:
          return false;
      }
    }
    return !(on_download_ && user_gesture &&
             disposition == CEF_WOD_NEW_PICTURE_IN_PICTURE);
  }

  bool OnBeforePopup(CefRefPtr<CefBrowser> browser, CefRefPtr<CefFrame> frame, int,
                     const CefString& target_url, const CefString&,
                     cef_window_open_disposition_t disposition, bool user_gesture,
                     const CefPopupFeatures&,
                     CefWindowInfo&, CefRefPtr<CefClient>&, CefBrowserSettings&,
                     CefRefPtr<CefDictionaryValue>&, bool*) override {
    if (OpenPasswordsForUrl(target_url)) return true;
    if (on_open_link_ && frame && IsPanSouAdRedirect(frame->GetURL(), target_url)) return true;
    if (on_download_ && user_gesture &&
        disposition == CEF_WOD_NEW_PICTURE_IN_PICTURE) {
      return false;
    }
    if (on_open_link_) {
      if (user_gesture && filter_(target_url)) on_open_link_(target_url, disposition);
      return true;
    }
    if (redirect_popups_ && filter_(target_url)) {
      if (auto main_frame = GetLiveBrowserMainFrame(browser)) main_frame->LoadURL(target_url);
    }
    return true;
  }

  CefRefPtr<CefContextMenuHandler> GetContextMenuHandler() override {
    return on_open_link_ ? this : nullptr;
  }

  bool OnContextMenuCommand(CefRefPtr<CefBrowser>, CefRefPtr<CefFrame>,
                            CefRefPtr<CefContextMenuParams> params,
                            int command_id, EventFlags) override {
    if (!on_open_link_) return false;
    CEF_DECLARE_COMMAND_ID(IDC_CONTENT_CONTEXT_OPENLINKNEWTAB);
    CEF_DECLARE_COMMAND_ID(IDC_CONTENT_CONTEXT_OPENLINKNEWWINDOW);
    CEF_DECLARE_COMMAND_ID(IDC_CONTENT_CONTEXT_OPENLINKOFFTHERECORD);
    cef_window_open_disposition_t disposition;
    if (command_id == IDC_CONTENT_CONTEXT_OPENLINKNEWTAB) {
      disposition = CEF_WOD_NEW_BACKGROUND_TAB;
    } else if (command_id == IDC_CONTENT_CONTEXT_OPENLINKNEWWINDOW) {
      disposition = CEF_WOD_NEW_WINDOW;
    } else if (command_id == IDC_CONTENT_CONTEXT_OPENLINKOFFTHERECORD) {
      disposition = CEF_WOD_OFF_THE_RECORD;
    } else {
      return false;
    }
    const auto url = params->GetLinkUrl();
    if (filter_(url)) on_open_link_(url, disposition);
    return true;
  }

  bool OnRequestMediaAccessPermission(CefRefPtr<CefBrowser> browser,
      CefRefPtr<CefFrame> frame, const CefString& requesting_origin,
      uint32_t requested, CefRefPtr<CefMediaAccessCallback> callback) override {
    if (!on_audio_changed_) {
      callback->Cancel();
      return true;
    }
    constexpr uint32_t device_capture = CEF_MEDIA_PERMISSION_DEVICE_AUDIO_CAPTURE |
                                        CEF_MEDIA_PERMISSION_DEVICE_VIDEO_CAPTURE;
    if (!requested || (requested & ~device_capture)) return false;

    // Apply saved grants only for the top-level HTTPS origin and its own frames.
    // Chromium still handles cross-origin requests and permission prompts.
    const auto main_frame = browser->GetMainFrame();
    CefURLParts request_parts, frame_parts, page_parts;
    if (!frame || !main_frame ||
        !CefParseURL(requesting_origin, request_parts) ||
        !CefParseURL(frame->GetURL(), frame_parts) ||
        !CefParseURL(main_frame->GetURL(), page_parts) ||
        CefString(&request_parts.scheme) != "https") return false;
    const CefString origin(&request_parts.origin);
    if (origin != CefString(&frame_parts.origin) ||
        origin != CefString(&page_parts.origin)) return false;

    const auto context = browser->GetHost()->GetRequestContext();
    if (!context) return false;
    bool all_allowed = true;
    const std::pair<uint32_t, cef_content_setting_types_t> media_settings[] = {
        {CEF_MEDIA_PERMISSION_DEVICE_AUDIO_CAPTURE, CEF_CONTENT_SETTING_TYPE_MEDIASTREAM_MIC},
        {CEF_MEDIA_PERMISSION_DEVICE_VIDEO_CAPTURE, CEF_CONTENT_SETTING_TYPE_MEDIASTREAM_CAMERA},
    };
    for (const auto& [flag, type] : media_settings) {
      if (!(requested & flag)) continue;
      const auto setting = context->GetContentSetting(origin, origin, type);
      if (setting == CEF_CONTENT_SETTING_VALUE_BLOCK) {
        callback->Cancel();
        return true;
      }
      all_allowed &= setting == CEF_CONTENT_SETTING_VALUE_ALLOW;
    }
    if (!all_allowed) return false;
    callback->Continue(requested);
    return true;
  }

  bool OnShowPermissionPrompt(CefRefPtr<CefBrowser>, uint64_t, const CefString&,
      uint32_t, CefRefPtr<CefPermissionPromptCallback> callback) override {
    if (on_audio_changed_) return false;
    callback->Continue(CEF_PERMISSION_RESULT_DENY);
    return true;
  }

  bool CanDownload(CefRefPtr<CefBrowser>, const CefString& url,
                   const CefString& method) override {
    return on_download_ && (method.empty() || method == "GET") && filter_(url);
  }

  bool OnBeforeDownload(CefRefPtr<CefBrowser>, CefRefPtr<CefDownloadItem> item,
                        const CefString& name,
                        CefRefPtr<CefBeforeDownloadCallback>) override {
    if (on_download_ && item && item->IsValid() && filter_(item->GetURL())) {
      on_download_(item->GetURL().ToString(), name.ToString());
    }
    return true;
  }

  bool OnProcessMessageReceived(CefRefPtr<CefBrowser> browser, CefRefPtr<CefFrame> frame,
      CefProcessId source, CefRefPtr<CefProcessMessage> message) override {
    if (message->GetName() == lightly::kTabMediaMessage && source == PID_RENDERER) {
      UpdateMediaState(browser, frame, message->GetArgumentList()->GetBool(0));
      return true;
    }
    if (message->GetName() == kCastCommandMessage && source == PID_RENDERER) {
      if (on_cast_command_ && frame && frame->IsValid()) {
        const auto page = frame->GetURL().ToString();
        const auto command = message->GetArgumentList()->GetString(0);
        if ((page.starts_with("http://") || page.starts_with("https://")) &&
            !command.empty() && command.length() < 32768) {
          frame->ExecuteJavaScript(
              "document.dispatchEvent(new Event('clear-download-cast-received'));",
              page, 1);
          on_cast_command_(frame->GetIdentifier().ToString(), page,
                           command.ToString());
        }
      }
      return true;
    }
    if (message->GetName() != kWorkMessage) return false;
    if (on_message_ && source == PID_RENDERER && frame->IsMain() &&
        filter_(frame->GetURL())) {
      auto value = message->GetArgumentList()->GetString(0);
      if (!value.empty() && value.length() < 32768) {
        on_message_(value.ToString());
      }
    }
    return true;
  }

 private:
  void UpdateMediaState(CefRefPtr<CefBrowser> browser,
                        CefRefPtr<CefFrame> frame, bool playing) {
    if (!on_audio_changed_) return;
    const bool was_playing = !playing_frames_.empty();
    const auto id = frame->GetIdentifier().ToString();
    if (playing) {
      playing_frames_.insert(id);
    } else {
      playing_frames_.erase(id);
    }
    if (was_playing != !playing_frames_.empty()) {
      on_audio_changed_(browser, !playing_frames_.empty());
    }
  }

  void ReportNavigationFailure(CefRefPtr<CefBrowser> browser, const CefString& url,
                               int code) {
    if (!filter_(url)) return;
    if (failed_url_ == url &&
        (failed_error_ == code || !code ||
         (failed_error_ >= 500 && code == ERR_HTTP_RESPONSE_CODE_FAILURE))) return;
    failed_url_ = url;
    failed_error_ = code;
    PublishState(browser);
  }

  void PublishState(CefRefPtr<CefBrowser> browser, const CefString* title = nullptr,
                    const CefString* favicon = nullptr, double progress = -1) {
    if (on_state_) on_state_(browser, title, favicon, progress, failed_url_, failed_error_);
  }

  bool OpenPasswordsForUrl(const CefString& url) {
    if (!on_open_passwords_ || !IsPasswordManagerUrl(url) || filter_(url)) {
      return false;
    }
    on_open_passwords_();
    return true;
  }

  const NavigationFilter filter_;
  const bool redirect_popups_;
  const BrowserMessage on_message_;
  const BrowserState on_state_;
  const BrowserDownload on_download_;
  const BrowserCastCommand on_cast_command_;
  const DevToolsPopup on_devtools_;
  const std::function<void()> on_open_passwords_;
  const BrowserLogin on_login_;
  std::function<void(CefRefPtr<CefBrowser>)> on_created_;
  const std::function<void(double)> on_first_paint_;
  const std::function<void(CefRefPtr<CefBrowser>, bool)> on_audio_changed_;
  const std::function<void(const CefString&)> on_view_source_;
  const std::function<void(CefRefPtr<CefBrowser>, bool)> on_fullscreen_;
  const BrowserOpenLink on_open_link_;
  std::function<void(int)> on_closed_;
  std::set<std::string> playing_frames_;
  std::string page_title_;
  CefRefPtr<LoginCaptureObserver> login_observer_;
  CefRefPtr<CefRegistration> login_registration_;
  CefRefPtr<CefRegistration> navigation_failure_registration_;
  CefString favicon_page_;
  CefString failed_url_;
  int failed_error_ = 0;
  unsigned favicon_request_ = 0;
  IMPLEMENT_REFCOUNTING(BrowserClient);
};
}  // namespace

CefRefPtr<CefFrame> GetLiveBrowserMainFrame(const CefRefPtr<CefBrowser>& browser) {
  // Chrome can detach the main frame before notifying the embedder of closure.
  if (!browser || !browser->IsValid()) return nullptr;
  auto frame = browser->GetMainFrame();
  return frame && frame->IsValid() ? frame : nullptr;
}

void DownloadSiteIcon(CefRefPtr<CefBrowser> browser, const CefString& url,
                      std::function<void(CefString)> done) {
  browser->GetHost()->DownloadImage(url, true, 32, false,
                                    new FaviconDownload(std::move(done)));
}

CefRefPtr<CefApp> CreateCefApp() {
  return new BrowserApp;
}

bool InitializeCef(const CefMainArgs& args, CefRefPtr<CefApp> app, void* sandbox,
                   CefInitializationTiming& timing) {
  if (!sandbox) return false;
  PWSTR local = nullptr;
  if (FAILED(SHGetKnownFolderPath(FOLDERID_LocalAppData, 0, nullptr, &local))) {
    return false;
  }
  const auto profile = std::filesystem::path(local) / L"ClearDownload" / L"CefBrowser";
  CoTaskMemFree(local);
  CefSettings settings;
  settings.command_line_args_disabled = true;
  CefString(&settings.locale) = L"zh-CN";
  CefString(&settings.root_cache_path) = profile.native();
  const auto as_ticks = [](const FILETIME& time) {
    return (static_cast<ULONGLONG>(time.dwHighDateTime) << 32) | time.dwLowDateTime;
  };
  const auto cpu = [&](bool thread) -> std::optional<ULONGLONG> {
    FILETIME created{}, exited{}, kernel{}, user{};
    const bool ok = thread ? GetThreadTimes(GetCurrentThread(), &created, &exited, &kernel, &user)
                           : GetProcessTimes(GetCurrentProcess(), &created, &exited, &kernel, &user);
    if (!ok) return std::nullopt;
    return as_ticks(kernel) + as_ticks(user);
  };
  const auto main_cpu_start = cpu(true);
  const auto process_cpu_start = cpu(false);
  IO_COUNTERS io_start{}, io_end{};
  const bool have_io_start = GetProcessIoCounters(GetCurrentProcess(), &io_start);
  timing.engine_start = GetTickCount64();
  initialized = CefInitialize(args, settings, app, sandbox);
  timing.engine_end = GetTickCount64();
  const auto main_cpu_end = cpu(true);
  const auto process_cpu_end = cpu(false);
  if (main_cpu_start && main_cpu_end) {
    timing.main_thread_cpu_ms = (*main_cpu_end - *main_cpu_start) / 10000.0;
  }
  if (process_cpu_start && process_cpu_end) {
    timing.process_cpu_ms = (*process_cpu_end - *process_cpu_start) / 10000.0;
  }
  if (have_io_start && GetProcessIoCounters(GetCurrentProcess(), &io_end)) {
    timing.io_measured = true;
    timing.read_operations = io_end.ReadOperationCount - io_start.ReadOperationCount;
    timing.read_bytes = io_end.ReadTransferCount - io_start.ReadTransferCount;
    timing.write_operations = io_end.WriteOperationCount - io_start.WriteOperationCount;
    timing.write_bytes = io_end.WriteTransferCount - io_start.WriteTransferCount;
  }
  if (initialized) {
    CefRequestContextSettings context;
    CefString(&context.cache_path) = (profile / L"Profile").native();
    context.persist_session_cookies = true;
    persistent_context = CefRequestContext::CreateContext(context, nullptr);
    timing.context_end = GetTickCount64();
  }
  return initialized;
}

void ShutdownCef() {
  if (!initialized) return;
  const auto pending_deadline = GetTickCount64() + 1000;
  while (browser_count > 0 ||
         (pending_browser_count > 0 && GetTickCount64() < pending_deadline)) {
    CefDoMessageLoopWork();
    Sleep(10);
  }
  persistent_context = nullptr;
  CefShutdown();
  initialized = false;
}

bool OpenCefTabAsync(
    HWND parent, CefRefPtr<CefRequestContext> context,
    NavigationFilter allow_navigation, BrowserState on_state,
    BrowserDownload on_download, BrowserCastCommand on_cast_command,
    DevToolsPopup on_devtools,
    std::function<void()> on_open_passwords, BrowserLogin on_login,
    std::function<void(CefRefPtr<CefBrowser>)> on_created,
    std::function<void(double)> on_first_paint,
    std::function<void(CefRefPtr<CefBrowser>, bool)> on_audio_changed,
    std::function<void(const CefString&)> on_view_source,
    std::function<void(CefRefPtr<CefBrowser>, bool)> on_fullscreen,
    BrowserOpenLink on_open_link,
    std::function<void(int)> on_closed) {
  if (!context || !IsWindow(parent)) return false;
  CefWindowInfo info;
  // Chrome can show the child before OnAfterCreated, even without WS_VISIBLE.
  // Keep its initial bounds outside the parent's client area so any early
  // paint is clipped until FlutterWindow positions it in the web pane.
  RECT client_area{};
  if (!GetClientRect(parent, &client_area)) return false;
  info.SetAsChild(parent, CefRect(client_area.right, client_area.bottom, 1, 1));
  info.style &= ~WS_VISIBLE;
  auto client = new BrowserClient(
      std::move(allow_navigation), true, {}, std::move(on_state),
      std::move(on_download), std::move(on_cast_command), std::move(on_devtools),
      std::move(on_open_passwords), std::move(on_login),
      [created = std::move(on_created)](CefRefPtr<CefBrowser> browser) {
        --pending_browser_count;
        created(browser);
      }, std::move(on_first_paint), std::move(on_audio_changed),
      std::move(on_view_source), std::move(on_fullscreen), std::move(on_open_link),
      std::move(on_closed));
  auto extra_info = CefDictionaryValue::Create();
  extra_info->SetBool(lightly::kTabMediaOption, true);
  if (!CefBrowserHost::CreateBrowser(info, client, CefString(),
                                     CefBrowserSettings(), extra_info, context)) {
    return false;
  }
  ++pending_browser_count;
  return true;
}

void DeferCefInitialization(std::function<bool()> initialize) {
  initialize_on_demand = std::move(initialize);
}

bool IsCefInitialized() {
  return initialized;
}

void PrepareBrowserProfile() {
  PWSTR local = nullptr;
  if (FAILED(SHGetKnownFolderPath(FOLDERID_LocalAppData, 0, nullptr, &local))) {
    return;
  }
  const auto profile = std::filesystem::path(local) / L"ClearDownload" / L"CefBrowser";
  CoTaskMemFree(local);
  DisableChromiumPasswordManager(profile / L"Profile");
}

CefRefPtr<CefRequestContext> BrowserContext(bool persistent) {
  if (auto initialize = std::exchange(initialize_on_demand, {})) {
    initialize();
  }
  if (!initialized) return nullptr;
  if (persistent) return persistent_context;
  return CefRequestContext::CreateContext(CefRequestContextSettings(), nullptr);
}

CefRefPtr<CefBrowser> OpenCefBrowser(
    HWND parent, const CefString& url, CefRefPtr<CefRequestContext> context,
    NavigationFilter allow_navigation, bool redirect_popups,
    const std::wstring& script, BrowserMessage on_message, BrowserState on_state,
    BrowserDownload on_download, DevToolsPopup on_devtools,
    std::function<void()> on_open_passwords, BrowserLogin on_login) {
  if (!context || (!url.empty() && !allow_navigation(url))) return nullptr;
  RECT bounds{};
  GetClientRect(parent, &bounds);
  CefWindowInfo info;
  info.SetAsChild(parent, CefRect(0, 0, bounds.right, bounds.bottom));
  CefBrowserSettings settings;
  CefRefPtr<CefDictionaryValue> extra;
  if (!script.empty()) {
    extra = CefDictionaryValue::Create();
    extra->SetString("workScript", script);
  }
  auto client = new BrowserClient(std::move(allow_navigation), redirect_popups,
                                  std::move(on_message), std::move(on_state),
                                  std::move(on_download), {},
                                  std::move(on_devtools),
                                  std::move(on_open_passwords),
                                  std::move(on_login));
  return CefBrowserHost::CreateBrowserSync(info, client, url, settings, extra, context);
}

void ClearCefSiteStorage(HWND parent, CefRefPtr<CefRequestContext> context,
                         std::string origin, std::function<void(bool)> done) {
  RECT bounds{};
  if (!context || !GetClientRect(parent, &bounds)) {
    done(false);
    return;
  }
  CefWindowInfo info;
  info.SetAsChild(parent, CefRect(bounds.right, bounds.bottom, 1, 1));
  info.style &= ~WS_VISIBLE;
  auto client = new SiteStorageClearer(std::move(origin), done);
  if (!CefBrowserHost::CreateBrowser(info, client, "about:blank",
                                     CefBrowserSettings(), nullptr, context)) {
    done(false);
    return;
  }
  ++pending_browser_count;
}

void ResizeCefBrowser(HWND parent, CefRefPtr<CefBrowser> browser) {
  if (!browser) return;
  RECT area{};
  GetClientRect(parent, &area);
  SetWindowPos(browser->GetHost()->GetWindowHandle(), nullptr, 0, 0,
               area.right, area.bottom, SWP_NOACTIVATE | SWP_NOZORDER);
}
