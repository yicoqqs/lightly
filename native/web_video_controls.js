
((sendCast, sendDownload) => {
  if (typeof window.__clearDownloadPlayer === 'function') {
    window.__clearDownloadPlayer();
    return;
  }
  const douyin = location.hostname === 'www.douyin.com';
  const bilibili = location.hostname === 'www.bilibili.com';
  const download = action => {
    if (sendDownload) sendDownload(action);
    else location.href = action;
  };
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
    const windows = sendDownload ? null : actionButton('Windows \u65e0\u7ebf\u663e\u793a');
    const devices = document.createElement('div');
    actions.append(retry, remote);
    if (windows) actions.append(windows);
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
    windows?.addEventListener('click', event => {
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
        download('/.clear-download/youtube-video');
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
        download(id ? '/.clear-download/video?id=' + id : '/.clear-download/video');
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
        download('/.clear-download/' + format + '-video?url=' + encodeURIComponent(manifest) +
            '&title=' + encodeURIComponent(title));
        return;
      }
      if (!url || !/^https?:$/.test(url.protocol)) {
        showMessage('\u5f53\u524d\u89c6\u9891\u6ca1\u6709\u53ef\u76f4\u63a5\u4e0b\u8f7d\u7684\u5730\u5740');
        return;
      }
      download('/.clear-download/direct-video?url=' + encodeURIComponent(url.href));
    });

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
})(typeof sendCast === "function" ? sendCast : undefined,
   typeof sendDownload === "function" ? sendDownload : undefined);
