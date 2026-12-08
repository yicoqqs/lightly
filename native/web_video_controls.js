
((sendCast, sendDownload, videoInfoOnly, probeVideoBitrate) => {
  if (typeof window.__clearDownloadPlayer === 'function') {
    window.__clearDownloadPlayer();
    return;
  }
  const douyin = location.hostname === 'www.douyin.com';
  const bilibili = location.hostname === 'www.bilibili.com';
  const youtubeWatch = () => location.origin === 'https://www.youtube.com' &&
      location.pathname === '/watch' &&
      /^[A-Za-z0-9_-]{11}$/.test(new URLSearchParams(location.search).get('v') || '');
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
  if (!videoInfoOnly) {
    const mediaRequests = new PerformanceObserver(list => {
      for (const entry of list.getEntries()) rememberPlaylist(entry);
    });
    mediaRequests.observe({type: 'resource', buffered: true});
  }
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
  const visibleVideo = (playingOnly = true) => {
    let video;
    let visibleArea = 0;
    const fullscreen = document.fullscreenElement;
    for (const candidate of document.querySelectorAll('video')) {
      if (fullscreen && !fullscreen.contains(candidate)) continue;
      if (playingOnly ? candidate.readyState < 2 || candidate.paused || candidate.ended
                      : !candidate.videoWidth) continue;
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
  const outputResolution = video => {
    const {videoWidth, videoHeight} = video;
    if (!videoWidth || !videoHeight || !video.offsetWidth || !video.offsetHeight) return [];
    const css = getComputedStyle(video);
    const bounds = video.getBoundingClientRect();
    const pixels = key => parseFloat(css[key]) || 0;
    const width = video.clientWidth - pixels('paddingLeft') - pixels('paddingRight');
    const height = video.clientHeight - pixels('paddingTop') - pixels('paddingBottom');
    if (width <= 0 || height <= 0) return [];
    let scale = Math.min(width / videoWidth, height / videoHeight);
    if (css.objectFit === 'none') scale = 1;
    if (css.objectFit === 'scale-down') scale = Math.min(1, scale);
    // Exclude letterboxing and count only the video image inside the content box.
    const fillsBox = css.objectFit === 'fill' || css.objectFit === 'cover';
    const imageWidth = fillsBox ? width : Math.min(width, videoWidth * scale);
    const imageHeight = fillsBox ? height : Math.min(height, videoHeight * scale);
    return [
      Math.round(imageWidth * bounds.width / video.offsetWidth * devicePixelRatio),
      Math.round(imageHeight * bounds.height / video.offsetHeight * devicePixelRatio),
    ];
  };
  const watchVideoMetrics = (video, render) => {
    let previous;
    let previousOutput;
    let fps;
    let bitrate;
    let outputFps;
    let frameRequest;
    let showing = false;
    let fileBitrate;
    let probedSource;
    let sourceGeneration = 0;
    const hasFrameCallbacks = typeof video.requestVideoFrameCallback === 'function';
    const refresh = () => {
      if (!showing) return;
      render({
        sourceSize: [video.videoWidth, video.videoHeight],
        outputSize: outputResolution(video),
        sourceFps: fps,
        outputFps: (video.paused || video.ended) && video.readyState >= 2 ? 0 : outputFps,
        bitrate: bitrate ?? fileBitrate,
      });
    };
    const resetOutput = () => {
      previousOutput = outputFps = undefined;
      refresh();
    };
    const resetSample = () => {
      previous = undefined;
      resetOutput();
    };
    const resetMetrics = () => {
      fps = bitrate = undefined;
      resetSample();
    };
    const resetSource = () => {
      ++sourceGeneration;
      fileBitrate = probedSource = undefined;
      resetMetrics();
    };
    const sampleOutput = (time, frames) => {
      if (video.paused || video.seeking || video.readyState < 2 ||
          !Number.isFinite(time) || !Number.isFinite(frames)) return;
      if (previousOutput && time >= previousOutput.time && frames >= previousOutput.frames) {
        const elapsed = time - previousOutput.time;
        if (elapsed < 1000) return;
        outputFps = (frames - previousOutput.frames) * 1000 / elapsed;
        refresh();
      }
      previousOutput = {time, frames};
    };
    const onFrame = (_, {presentationTime, presentedFrames}) => {
      if (!showing) return;
      frameRequest = video.requestVideoFrameCallback(onFrame);
      sampleOutput(presentationTime, presentedFrames);
    };
    const sample = () => {
      if (video.paused || video.seeking || video.readyState < 3) return;
      const time = video.currentTime;
      if (!Number.isFinite(time)) return;
      const quality = video.getVideoPlaybackQuality?.();
      const frames = quality?.totalVideoFrames ?? video.webkitDecodedFrameCount;
      if (showing && !hasFrameCallbacks) {
        const dropped = quality?.droppedVideoFrames ?? video.webkitDroppedFrameCount;
        sampleOutput(performance.now(), frames - dropped);
      }
      const elapsed = previous ? time - previous.time : 0;
      const sampleDuration = video.duration > 0 ? Math.min(2, Math.max(0.25, video.duration / 2)) : 2;
      if (previous && elapsed >= 0 && elapsed < sampleDuration) return;
      const bytes = video.webkitVideoDecodedByteCount;
      // Use elapsed media time so playback speed does not change the reported rates.
      if (elapsed >= sampleDuration) {
        if (frames > previous.frames) fps = (frames - previous.frames) / elapsed;
        if (bytes > previous.bytes) bitrate = (bytes - previous.bytes) * 8 / elapsed;
        refresh();
      }
      previous = {time, frames, bytes};
    };
    const events = {
      timeupdate: sample, seeking: resetSample, waiting: resetSample, pause: resetSample,
      play: resetOutput, ended: resetOutput, ratechange: resetOutput,
      loadedmetadata: resetSource, emptied: resetSource, resize: resetMetrics,
    };
    for (const [event, listener] of Object.entries(events)) video.addEventListener(event, listener);
    const close = () => {
      showing = false;
      if (frameRequest != null) video.cancelVideoFrameCallback(frameRequest);
      frameRequest = undefined;
      resetOutput();
    };
    return {
      refresh,
      open: () => {
        showing = true;
        if (hasFrameCallbacks) frameRequest = video.requestVideoFrameCallback(onFrame);
        refresh();
      },
      close,
      probe: async () => {
        const source = video.currentSrc;
        if (!probeVideoBitrate || bitrate || !video.videoWidth || !Number.isFinite(video.duration) ||
            !/^https?:\/\//.test(source) || video.mediaKeys || source === probedSource) return;
        probedSource = source;
        const generation = sourceGeneration;
        try {
          const result = await probeVideoBitrate(source);
          if (generation === sourceGeneration && source === video.currentSrc && result > 0) {
            fileBitrate = result;
            refresh();
          }
        } catch {
          // The media URL can require access that is available only to the webpage.
        }
      },
      stop: () => {
        close();
        ++sourceGeneration;
        for (const [event, listener] of Object.entries(events)) video.removeEventListener(event, listener);
      },
    };
  };
  let currentPlayer;
  let currentVideo;
  let currentToolbar;
  let currentActions;
  let castPanelVideo;
  let castingVideo;
  let castingDevice;
  let detach = () => {};
  const attach = () => {
    const actionsEnabled = !videoInfoOnly && !isLivePage();
    const fullscreen = document.fullscreenElement;
    const available = video => video?.isConnected && (!fullscreen || fullscreen.contains(video));
    let video = actionsEnabled && available(castPanelVideo) ? castPanelVideo : visibleVideo();
    if (!video && actionsEnabled && available(castingVideo)) video = castingVideo;
    if (!video && bilibili && hasWork()) {
      const container = document.querySelector('#bilibili-player, .bpx-player-container');
      const candidate = container?.querySelector('video, bwp-video');
      if (available(candidate)) video = candidate;
    }
    video ||= visibleVideo(false);
    const player = video?.parentElement;
    if (player === currentPlayer && video === currentVideo &&
        actionsEnabled === currentActions && (!video || currentToolbar?.isConnected)) return;
    detach();
    detach = () => {};
    currentPlayer = player;
    currentVideo = video;
    currentActions = actionsEnabled;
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
      // The toolbar moves into the site's fullscreen player. Keep the icon
      // artwork outside the reach of the player's SVG styling rules.
      const icon = document.createElement('span');
      icon.setAttribute('aria-hidden', 'true');
      icon.style.cssText = 'display:block;width:25px;height:25px;pointer-events:none';
      const svg = document.createElementNS(svgNamespace, 'svg');
      svg.style.display = 'block';
      svg.setAttribute('width', '25');
      svg.setAttribute('height', '25');
      svg.setAttribute('viewBox', '0 0 24 24');
      const path = document.createElementNS(svgNamespace, 'path');
      path.setAttribute('d', shape);
      path.setAttribute('fill', 'none');
      path.setAttribute('stroke', '#fff');
      path.setAttribute('stroke-width', '2.15');
      path.setAttribute('stroke-linecap', 'round');
      path.setAttribute('stroke-linejoin', 'round');
      const contrast = path.cloneNode();
      contrast.setAttribute('stroke', '#000');
      contrast.setAttribute('stroke-opacity', '.5');
      contrast.setAttribute('stroke-width', '3.9');
      svg.append(contrast, path);
      icon.attachShadow({mode: 'open'}).append(svg);
      control.append(icon);
      return [control, icon];
    };
    const toolbar = currentToolbar = document.createElement('div');
    toolbar.dataset.clearDownloadButton = '';
    toolbar.style.cssText = 'position:fixed;top:0;left:0;z-index:2147483647;' +
        'display:flex;gap:6px;width:max-content;align-items:center;pointer-events:none';
    const [button, icon] = iconButton('\u4e0b\u8f7d\u5f53\u524d\u89c6\u9891',
        'M8.6 2.1H6.7Q2 2.1 2 6.8v10.3q0 4.7 4.7 4.7h10.6Q22 21.8 22 17.1V6.8q0-4.7-4.7-4.7h-1.9' +
        'M12 6.9V16m-3.75-3.65L12 16l3.75-3.65');

    const [cast] = iconButton('\u6295\u5c4f',
        'M4.25 2.75h15.5A2.25 2.25 0 0 1 22 5v11a2.25 2.25 0 0 1-2.25 2.25h-15.5A2.25 2.25 0 0 1 2 16V5a2.25 2.25 0 0 1 2.25-2.25z' +
        'M7.5 21.5h9M5.75 8.5h5.35M8.4 8.5v5.05M12.95 8.5l2.65 5.05 2.65-5.05');
    const infoLabel = '\u89c6\u9891\u4fe1\u606f';
    const [info] = iconButton(infoLabel, 'M21 12a9 9 0 1 1-18 0 9 9 0 1 1 18 0M12 8v4.5m0 3.5v.1');
    button.style.pointerEvents = cast.style.pointerEvents = info.style.pointerEvents = 'auto';
    cast.setAttribute('aria-expanded', 'false');
    cast.setAttribute('aria-haspopup', 'dialog');
    const panel = document.createElement('div');
    panel.setAttribute('role', 'dialog');
    panel.setAttribute('aria-label', '\u6295\u5c4f\u8bbe\u5907');
    const panelStyle = 'display:none;pointer-events:auto;position:absolute;top:calc(100% + 8px);' +
        'left:50%;transform:translateX(-50%);box-sizing:border-box;' +
        'width:min(300px,var(--video-panel-width,300px));max-height:var(--video-panel-height,260px);' +
        'overflow:auto;overscroll-behavior:contain;padding:12px;border:1px solid #ffffff26;' +
        'border-radius:14px;background:#1f2024;color:#fff;box-shadow:0 8px 24px #0006;' +
        'font:13px/1.45 system-ui;text-align:left;writing-mode:horizontal-tb';
    panel.style.cssText = panelStyle;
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
    if (actionsEnabled) toolbar.append(button, cast, panel);

    info.setAttribute('aria-expanded', 'false');
    info.setAttribute('aria-haspopup', 'dialog');
    const infoPanel = document.createElement('div');
    infoPanel.setAttribute('role', 'dialog');
    infoPanel.setAttribute('aria-label', infoLabel);
    infoPanel.style.cssText = panelStyle + ';width:min(248px,var(--video-panel-width,248px));' +
        'background:#17191bed;padding:10px 14px 12px';
    const infoClose = close.cloneNode(true);
    infoClose.style.padding = '0 5px';
    const addMetrics = (label, dismiss) => {
      const sectionHeading = heading.cloneNode();
      const title = document.createElement('span');
      title.style.color = '#80cfbf';
      title.textContent = label;
      sectionHeading.append(title);
      if (dismiss) sectionHeading.append(infoClose);
      infoPanel.append(sectionHeading);
      return ['\u5206\u8fa8\u7387', '\u5e27\u7387', '\u7801\u7387'].map(label => {
        const row = document.createElement('div');
        row.style.cssText = 'display:flex;justify-content:space-between;gap:8px;margin-top:4px';
        const name = document.createElement('span');
        name.style.cssText = 'color:#d2d3da;white-space:nowrap';
        name.textContent = label;
        const value = document.createElement('span');
        value.style.cssText = 'text-align:right;font-variant-numeric:tabular-nums';
        row.append(name, value);
        infoPanel.append(row);
        return value;
      });
    };
    const sourceValues = addMetrics('\u89c6\u9891\u6e90', true);
    const divider = document.createElement('hr');
    divider.style.cssText = 'border:0;border-top:1px solid #ffffff30;margin:8px 0';
    infoPanel.append(divider);
    const outputValues = addMetrics('\u64ad\u653e\u8f93\u51fa', false);
    toolbar.append(info, infoPanel);

    let infoOpen = false;
    const number = new Intl.NumberFormat(undefined, {maximumFractionDigits: 2, useGrouping: false});
    const unavailable = '\u6682\u4e0d\u53ef\u7528';
    const resolution = ([width, height]) => width > 0 && height > 0
        ? `${width} \u00d7 ${height}` : unavailable;
    const frameRate = fps => fps === 0 ? '0 fps'
        : fps > 0 ? `\u2248 ${number.format(fps)} fps` : unavailable;
    const updateMetrics = (values, display) => values.forEach((value, index) => {
      if (value.textContent !== display[index]) value.textContent = display[index];
    });
    const metrics = watchVideoMetrics(video.shadowRoot?.querySelector('video') || video,
        ({sourceSize, outputSize, sourceFps, outputFps, bitrate}) => {
          const rate = bitrate > 0 ? '\u2248 ' + (bitrate >= 1e6
              ? `${number.format(bitrate / 1e6)} Mbps` : `${number.format(bitrate / 1e3)} kbps`) : unavailable;
          updateMetrics(sourceValues, [resolution(sourceSize), frameRate(sourceFps), rate]);
          updateMetrics(outputValues, [
            resolution(outputSize),
            frameRate(outputFps),
            bitrate > 0 ? '\u539f\u7801\u6d41 \u00b7 ' + rate : unavailable,
          ]);
        });
    const closeInfo = () => {
      infoOpen = false;
      metrics.close();
      infoPanel.style.display = 'none';
      info.setAttribute('aria-expanded', 'false');
    };
    const restoreInfoFocus = () => {
      closeInfo();
      info.focus({preventScroll:true});
    };
    infoClose.addEventListener('click', restoreInfoFocus);
    info.addEventListener('pointerdown', event => event.stopPropagation());
    info.addEventListener('click', event => {
      if (!event.isTrusted || !video.isConnected) return;
      event.stopPropagation();
      if (infoOpen) {
        closeInfo();
        return;
      }
      if (panelOpen) closePanel();
      infoOpen = true;
      infoPanel.style.display = 'block';
      info.setAttribute('aria-expanded', 'true');
      metrics.open();
      metrics.probe();
    });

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
      if (infoOpen && !infoPanel.contains(event.target) && !info.contains(event.target)) closeInfo();
    };
    const dismissOnEscape = event => {
      if (event.key !== 'Escape') return;
      if (infoOpen) {
        event.preventDefault();
        event.stopPropagation();
        restoreInfoFocus();
      } else if (panelOpen) {
        closePanel();
        cast.focus({preventScroll:true});
      }
    };
    for (const type of ['pointerdown', 'click']) {
      panel.addEventListener(type, event => event.stopPropagation());
      infoPanel.addEventListener(type, event => event.stopPropagation());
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
      closeInfo();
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
        if (!Array.isArray(state.devices)) selectingQuality = state.preparing === true;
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
            const youtube = youtubeWatch() && !video.mediaKeys;
            const url = chooseQuality || youtube ? null : castTarget();
            const direct = url && !/\.mpd$/i.test(new URL(url).pathname);
            if (!direct && !chooseQuality && !youtube) {
              status.textContent = '\u5f53\u524d\u89c6\u9891\u6682\u4e0d\u652f\u6301\u6295\u5c4f';
              return;
            }
            selectingQuality = chooseQuality || youtube;
            status.textContent = selectingQuality
                ? '\u6b63\u5728\u6253\u5f00\u6e05\u6670\u5ea6\u9009\u62e9\u2026'
                : '\u6b63\u5728\u8fde\u63a5 ' + device.name + '\u2026';
            const title = (navigator.mediaSession?.metadata?.title || document.title).slice(0, 160);
            command('start', {device:device.index, url:direct ? url : null, workId, chooseQuality, youtube, title,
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
    if (actionsEnabled) document.addEventListener('clear-download-cast-state', receiveCastState);
    const acknowledgeCast = () => {
      if (panelOpen && discoveryStage === 0) discoveryStage = 1;
    };
    if (actionsEnabled) document.addEventListener('clear-download-cast-received', acknowledgeCast);
    if (actionsEnabled && castingVideo === video) {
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
      if (youtubeWatch()) {
        download('/.clear-download/youtube-video');
        return;
      }
      if (douyin || (bilibili && hasWork())) {
        const id = douyin && !hasWork()
            ? cardWorkId(visibleVideo() ?? video)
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

    const updatePosition = () => {
      const bounds = video.getBoundingClientRect();
      const visibleTop = Math.max(bounds.top, 0);
      const visibleBottom = Math.min(bounds.bottom, innerHeight);
      const visibleLeft = Math.max(bounds.left, 0);
      const visibleRight = Math.min(bounds.right, innerWidth);
      const top = visibleTop + 12;
      toolbar.style.setProperty('--video-panel-width', Math.max(0, visibleRight - visibleLeft - 12) + 'px');
      toolbar.style.setProperty('--video-panel-height', Math.max(0, visibleBottom - top - 48) + 'px');
      toolbar.style.visibility =
          visibleBottom - top >= toolbar.offsetHeight &&
          visibleRight - visibleLeft >= toolbar.offsetWidth ? 'visible' : 'hidden';
      toolbar.style.left = ((visibleLeft + visibleRight - toolbar.offsetWidth) / 2) + 'px';
      toolbar.style.top = top + 'px';
      metrics.refresh();
    };
    const mountToolbar = () => {
      const fullscreen = document.fullscreenElement;
      const overlay = fullscreen !== video && fullscreen?.contains(video) ? fullscreen : document.body;
      if (toolbar.parentElement !== overlay) overlay.append(toolbar);
      updatePosition();
    };
    let controlsTimer;
    const activityEvents = ['pointermove', 'pointerdown', 'keydown', 'wheel'];
    const showControls = () => {
      clearTimeout(controlsTimer);
      button.style.visibility = '';
      cast.style.visibility = '';
      info.style.visibility = '';
      controlsTimer = setTimeout(() => {
        button.style.visibility = 'hidden';
        cast.style.visibility = 'hidden';
        if (!infoOpen) info.style.visibility = 'hidden';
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
    document.addEventListener('fullscreenchange', mountToolbar);
    detach = () => {
      clearTimeout(messageTimer);
      clearTimeout(controlsTimer);
      metrics.stop();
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
      document.removeEventListener('fullscreenchange', mountToolbar);
      document.removeEventListener('clear-download-cast-state', receiveCastState);
      toolbar.remove();
    };
    showControls();
    mountToolbar();
  };
  window.__clearDownloadPlayer = attach;
  attach();
  const observer = new MutationObserver(attach);
  observer.observe(document.documentElement, {childList:true, subtree:true});
  document.addEventListener('loadedmetadata', attach, true);
  document.addEventListener('loadeddata', attach, true);
  document.addEventListener('playing', attach, true);
  document.addEventListener('pause', attach, true);
  document.addEventListener('ended', attach, true);
  document.addEventListener('emptied', attach, true);
  document.addEventListener('fullscreenchange', attach);
  window.addEventListener('scroll', attach, true);
  if (douyin) {
    window.addEventListener('popstate', attach);
  }
})(typeof sendCast === "function" ? sendCast : undefined,
   typeof sendDownload === "function" ? sendDownload : undefined,
   typeof videoInfoOnly !== "undefined" && videoInfoOnly,
   typeof probeVideoBitrate === "function" ? probeVideoBitrate : undefined);
