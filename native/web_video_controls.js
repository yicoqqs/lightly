
((sendCast, sendDownload, videoInfoOnly, probeVideoBitrate) => {
  if (typeof window.__clearDownloadPlayer === 'function') {
    window.__clearDownloadPlayer();
    return;
  }
  const douyinOrigin = 'https://www.douyin.com';
  const douyin = location.origin === douyinOrigin;
  // The feed player lives in the main document. Embedded previews can overlap it.
  if (window !== window.top &&
      Array.from(location.ancestorOrigins ?? []).includes(douyinOrigin)) return;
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
  const douyinId = url => {
    const direct = /^\/video\/(\d{8,30})\/?$/.exec(url.pathname);
    if (direct) return direct[1];
    const ids = url.searchParams.getAll('modal_id');
    return /^\/jingxuan\/?$/.test(url.pathname) && ids.length === 1 &&
        /^\d{8,30}$/.test(ids[0]) ? ids[0] : null;
  };
  const hasBilibiliWork = () => bilibili && location.pathname.startsWith('/video/');
  const isLivePage = () => douyin && /^\/live(?:\/|$)/.test(location.pathname);
  const activeFeedCard = video => video.closest('[data-e2e="feed-active-video"]');
  const activeFeedWorkId = video => {
    const id = activeFeedCard(video)?.getAttribute('data-e2e-vid');
    return id && /^\d{8,30}$/.test(id) ? id : null;
  };
  const cardWorkId = video => {
    const activeId = activeFeedWorkId(video);
    if (activeId) return activeId;
    let playerFiber;
    const cards = [];
    for (let element = video; element && element !== document.body; element = element.parentElement) {
      if (element !== video && element.querySelectorAll('video').length !== 1) break;
      for (const name of ['data-aweme-id', 'data-video-id', 'data-item-id']) {
        const id = element.getAttribute(name);
        if (id && /^\d{8,30}$/.test(id)) return id;
      }
      const key = Object.getOwnPropertyNames(element)
          .find(name => name.startsWith('__reactFiber$'));
      if (!playerFiber && key) playerFiber = element[key];
      if (element !== video) cards.push(element);
    }
    // Some recommendation cards expose the work only as player props.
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
    for (const card of cards) {
      const ids = new Set();
      for (const link of card.querySelectorAll('a[href]')) {
        try {
          const url = new URL(link.href, location.href);
          if (url.origin !== douyinOrigin) continue;
          const id = douyinId(url);
          if (id) ids.add(id);
        } catch (_) {}
      }
      if (ids.size) return ids.size === 1 ? ids.values().next().value : null;
    }
    return null;
  };
  const visibleVideo = (playingOnly = true, preferDouyinWork = false) => {
    let video;
    let bestScore = 0;
    let bestWorkPriority = 0;
    const fullscreen = document.fullscreenElement;
    for (const candidate of document.querySelectorAll('video')) {
      if (fullscreen && !fullscreen.contains(candidate)) continue;
      const playing = candidate.readyState >= 2 && !candidate.paused && !candidate.ended;
      if (playingOnly ? !playing : !candidate.videoWidth) continue;
      const rect = candidate.getBoundingClientRect();
      const width = Math.min(rect.right, innerWidth) - Math.max(0, rect.left);
      const height = Math.min(rect.bottom, innerHeight) - Math.max(0, rect.top);
      if (width <= 0 || height <= 0) continue;
      if (preferDouyinWork && (width < 120 || height < 100 ||
          getComputedStyle(candidate).visibility !== 'visible')) continue;
      const score = width * height * (preferDouyinWork && playing ? 3 : 1);
      const workPriority = preferDouyinWork
          ? (activeFeedWorkId(candidate) ? 2 : Number(Boolean(cardWorkId(candidate)))) : 0;
      if (workPriority > bestWorkPriority || (workPriority === bestWorkPriority && score > bestScore)) {
        bestWorkPriority = workPriority;
        bestScore = score;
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
  let currentDouyinFeed;
  let castPanelVideo;
  let castingVideo;
  let castingDevice;
  let detach = () => {};
  const attach = () => {
    const actionsEnabled = !videoInfoOnly && !isLivePage();
    const douyinFeed = douyin && actionsEnabled && !douyinId(new URL(location.href));
    const fullscreen = document.fullscreenElement;
    const available = video => video?.isConnected && (!fullscreen || fullscreen.contains(video));
    // Keep an open cast search attached to its player when feed previews change.
    let video = actionsEnabled && available(castPanelVideo) ? castPanelVideo
        : douyinFeed ? visibleVideo(false, true) : visibleVideo();
    if (!video && actionsEnabled && available(castingVideo)) video = castingVideo;
    if (!video && hasBilibiliWork()) {
      const container = document.querySelector('#bilibili-player, .bpx-player-container');
      const candidate = container?.querySelector('video, bwp-video');
      if (available(candidate)) video = candidate;
    }
    video ||= visibleVideo(false);
    const player = video?.parentElement;
    if (player === currentPlayer && video === currentVideo &&
        actionsEnabled === currentActions && douyinFeed === currentDouyinFeed &&
        (!video || currentToolbar?.isConnected)) return;
    detach();
    detach = () => {};
    currentPlayer = player;
    currentVideo = video;
    currentActions = actionsEnabled;
    currentDouyinFeed = douyinFeed;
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
      return control;
    };
    const toolbar = currentToolbar = document.createElement('div');
    toolbar.dataset.clearDownloadButton = '';
    toolbar.style.cssText = 'position:fixed;top:0;left:0;z-index:2147483647;' +
        'display:flex;gap:6px;width:max-content;align-items:center;pointer-events:none';
    const button = iconButton('\u4e0b\u8f7d\u5f53\u524d\u89c6\u9891',
        'M8.6 2.1H6.7Q2 2.1 2 6.8v10.3q0 4.7 4.7 4.7h10.6Q22 21.8 22 17.1V6.8q0-4.7-4.7-4.7h-1.9' +
        'M12 6.9V16m-3.75-3.65L12 16l3.75-3.65');

    const cast = iconButton('\u6295\u5c4f',
        'M4.25 2.75h15.5A2.25 2.25 0 0 1 22 5v11a2.25 2.25 0 0 1-2.25 2.25h-15.5A2.25 2.25 0 0 1 2 16V5a2.25 2.25 0 0 1 2.25-2.25z' +
        'M7.5 21.5h9M5.75 8.5h5.35M8.4 8.5v5.05M12.95 8.5l2.65 5.05 2.65-5.05');
    const infoLabel = '\u89c6\u9891\u4fe1\u606f';
    const info = iconButton(infoLabel, 'M21 12a9 9 0 1 1-18 0 9 9 0 1 1 18 0M12 8v4.5m0 3.5v.1');
    button.style.pointerEvents = cast.style.pointerEvents = info.style.pointerEvents = 'auto';
    const downloadStatus = document.createElement('div');
    downloadStatus.setAttribute('role', 'status');
    downloadStatus.style.cssText = 'position:absolute;top:calc(100% + 8px);left:50%;' +
        'transform:translateX(-50%);width:max-content;max-width:min(250px,var(--video-panel-width,250px));' +
        'box-sizing:border-box;padding:8px 12px;border-radius:10px;pointer-events:none;' +
        'background:#202124ec;color:white;font:13px/1.45 system-ui;writing-mode:horizontal-tb';
    downloadStatus.hidden = true;
    let messageTimer;
    const clearMessage = () => {
      clearTimeout(messageTimer);
      downloadStatus.hidden = true;
      downloadStatus.textContent = '';
    };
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
    if (actionsEnabled) toolbar.append(button, cast, panel, downloadStatus);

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
      clearMessage();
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
      clearMessage();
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
                ? douyinId(new URL(location.href)) ?? cardWorkId(video) : null;
            const chooseQuality = Boolean(workId || (hasBilibiliWork() && !video.mediaKeys));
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
    const showMessage = message => {
      if (panelOpen) closePanel();
      if (infoOpen) closeInfo();
      clearTimeout(messageTimer);
      downloadStatus.hidden = false;
      downloadStatus.textContent = message;
      messageTimer = setTimeout(clearMessage, 2500);
    };
    button.addEventListener('click', event => {
      if (!event.isTrusted || !video.isConnected) return;
      event.stopPropagation();
      if (youtubeWatch()) {
        download('/.clear-download/youtube-video');
        return;
      }
      if (douyin) {
        const pageId = douyinId(new URL(location.href));
        const workId = pageId ?? cardWorkId(video);
        if (workId) {
          clearMessage();
          download(pageId ? '/.clear-download/video' : '/.clear-download/video?id=' + workId);
        } else {
          showMessage('\u8bf7\u4ece\u5206\u4eab\u83dc\u5355\u590d\u5236\u4f5c\u54c1\u94fe\u63a5');
        }
        return;
      }
      if (hasBilibiliWork()) {
        download('/.clear-download/video');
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

    const placeToolbar = bounds => {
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
    let controlsTimer;
    let positionFrame;
    let previousBounds;
    let stableAt;
    let positionDirty = true;
    const stopFollowingPosition = () => {
      if (positionFrame != null) cancelAnimationFrame(positionFrame);
      positionFrame = undefined;
      previousBounds = undefined;
    };
    const followFeedPosition = now => {
      // The feed slides with CSS transforms, which do not trigger a resize or scroll event.
      const bounds = (activeFeedCard(video) ?? video).getBoundingClientRect();
      if (!previousBounds || ['top', 'bottom', 'left', 'right'].some(
          side => Math.abs(bounds[side] - previousBounds[side]) >= 0.5)) {
        previousBounds = bounds;
        stableAt = now + 100;
        positionDirty = true;
        toolbar.style.visibility = 'hidden';
      }
      if (positionDirty && now >= stableAt) {
        placeToolbar(bounds);
        positionDirty = false;
      }
      positionFrame = controlsTimer != null || panelOpen || infoOpen
          ? requestAnimationFrame(followFeedPosition) : undefined;
    };
    const updatePosition = () => {
      if (douyinFeed && !document.fullscreenElement) {
        positionDirty = true;
        if (positionFrame == null) {
          toolbar.style.visibility = 'hidden';
          positionFrame = requestAnimationFrame(followFeedPosition);
        }
      } else {
        stopFollowingPosition();
        placeToolbar(video.getBoundingClientRect());
      }
    };
    const mountToolbar = () => {
      const fullscreen = document.fullscreenElement;
      const overlay = fullscreen !== video && fullscreen?.contains(video) ? fullscreen : document.body;
      if (toolbar.parentElement !== overlay) overlay.append(toolbar);
      updatePosition();
    };
    const activityEvents = ['pointermove', 'pointerdown', 'keydown', 'wheel'];
    const showControls = () => {
      clearTimeout(controlsTimer);
      button.style.visibility = '';
      cast.style.visibility = '';
      info.style.visibility = '';
      controlsTimer = setTimeout(() => {
        controlsTimer = undefined;
        button.style.visibility = 'hidden';
        cast.style.visibility = 'hidden';
        if (!infoOpen) info.style.visibility = 'hidden';
      }, 2500);
      if (douyinFeed && positionFrame == null) updatePosition();
    };
    for (const type of activityEvents) {
      document.addEventListener(type, showControls, true);
    }
    const resize = new ResizeObserver(updatePosition);
    resize.observe(player);
    resize.observe(video);
    if (douyinFeed) {
      const card = activeFeedCard(video);
      if (card) resize.observe(card);
    }
    window.addEventListener('scroll', updatePosition, true);
    window.addEventListener('resize', updatePosition);
    document.addEventListener('fullscreenchange', mountToolbar);
    detach = () => {
      clearMessage();
      clearTimeout(controlsTimer);
      stopFollowingPosition();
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
  // A feed scroll often triggers dozens of DOM changes in the same frame.
  // Media and fullscreen events below still attach immediately.
  let attachScheduled = false;
  const scheduleAttach = () => {
    if (attachScheduled) return;
    attachScheduled = true;
    requestAnimationFrame(() => {
      attachScheduled = false;
      attach();
    });
  };
  const observer = new MutationObserver(scheduleAttach);
  observer.observe(document.documentElement, douyin
      ? {childList:true, subtree:true, attributeFilter:['data-e2e', 'data-e2e-vid']}
      : {childList:true, subtree:true});
  document.addEventListener('loadedmetadata', attach, true);
  document.addEventListener('loadeddata', attach, true);
  document.addEventListener('playing', attach, true);
  document.addEventListener('pause', attach, true);
  document.addEventListener('ended', attach, true);
  document.addEventListener('emptied', attach, true);
  document.addEventListener('fullscreenchange', attach);
  window.addEventListener('scroll', scheduleAttach, {capture: true, passive: true});
  if (douyin) {
    window.addEventListener('popstate', attach);
  }
})(typeof sendCast === "function" ? sendCast : undefined,
   typeof sendDownload === "function" ? sendDownload : undefined,
   typeof videoInfoOnly !== "undefined" && videoInfoOnly,
   typeof probeVideoBitrate === "function" ? probeVideoBitrate : undefined);
