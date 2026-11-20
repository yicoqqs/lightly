(() => {
  if (window !== window.top || location.origin !== 'https://www.douyin.com') return;
  const workId = location.pathname.match(/^\/video\/(\d+)\/?$/)?.[1];
  if (!workId) return;

  const publishWork = window.clearDownloadPublishWork;
  if (typeof publishWork !== 'function') return;
  const mediaHost = /(^|\.)(douyinvod\.com|douyin\.com|bytecdn\.cn|bytecdn\.com|byteimg\.com|byteimg\.cn|ibytedtos\.com|snssdk\.com|amemv\.com)$/;
  let sent = false;
  const publish = (detail) => {
    if (sent || !detail || String(detail.aweme_id ?? detail.awemeId ?? detail.id) !== workId) return;
    if (detail.images?.length) return;
    const video = detail.video;
    if (!video) return;
    const findUrl = (candidate) => {
      const values = Array.isArray(candidate) ? candidate :
        candidate?.url_list ?? candidate?.urlList ?? [candidate];
      for (const value of values) {
        if (typeof value !== 'string' || !value) continue;
        try {
          const url = new URL(value, location.href);
          if (url.protocol !== 'https:' || !mediaHost.test(url.hostname)) continue;
          if (url.port || url.username || url.password) continue;
          return url.href;
        } catch (_) {}
      }
      return null;
    };
    const options = [];
    for (const variant of (video.bit_rate ?? video.bitRate ?? [])) {
      const address = variant.play_addr ?? variant.playAddr;
      const url = findUrl(address);
      if (!url) continue;
      options.push({
        url,
        width: address?.width,
        height: address?.height,
        bitrate: variant.bit_rate ?? variant.bitRate,
        codec: variant.codec_type ?? variant.codecType,
      });
    }
    let url;
    for (const address of [video.play_addr_h264, video.play_addr, video.playAddr]) {
      const candidate = findUrl(address);
      if (!candidate) continue;
      url ??= candidate;
      if (address?.width > 0 && address?.height > 0) {
        options.push({ url: candidate, width: address.width, height: address.height });
      }
    }
    if (!url && !options.length) return;
    publishWork(JSON.stringify({
      url,
      options: options.slice(0, 16),
      title: String(detail.desc ?? detail.title ?? '').slice(0, 240),
      author: String(detail.author?.nickname ?? '').slice(0, 100),
    }));
    sent = true;
  };

  const readDetailResponse = (data) =>
    publish(data?.aweme_detail ?? data?.awemeDetail ?? data?.data?.aweme_detail);
  const isDetailRequest = (raw) => {
    try {
      const url = new URL(raw, location.href);
      return url.origin === location.origin && /^\/aweme\/v1\/web\/aweme\/detail\/?$/.test(url.pathname);
    } catch (_) {
      return false;
    }
  };

  const originalFetch = window.fetch;
  window.fetch = async function (...args) {
    const response = await originalFetch.apply(this, args);
    if (response.ok && isDetailRequest(response.url)) {
      response.clone().json().then(readDetailResponse).catch(() => {});
    }
    return response;
  };
  const originalSend = XMLHttpRequest.prototype.send;
  XMLHttpRequest.prototype.send = function (...args) {
    this.addEventListener('load', () => {
      if (this.status !== 200 || !isDetailRequest(this.responseURL)) return;
      try {
        readDetailResponse(this.responseType === 'json' ? this.response : JSON.parse(this.responseText));
      } catch (_) {}
    }, { once: true });
    return originalSend.apply(this, args);
  };

  const timer = setInterval(() => {
    if (sent) {
      clearInterval(timer);
      return;
    }
    publish(window.SSR_RENDER_DATA?.app?.videoDetail);
    const text = document.getElementById('RENDER_DATA')?.textContent;
    if (!text) return;
    try {
      publish(JSON.parse(text.startsWith('{') ? text : decodeURIComponent(text))?.app?.videoDetail);
    } catch (_) {}
  }, 500);
})();
