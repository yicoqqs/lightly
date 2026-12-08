(() => {
  if (!/^https?:$/.test(location.protocol)) return;

  let storage;
  try {
    storage = window.localStorage;
  } catch {
    return;
  }

  const storageKey = 'lightly.webPlaybackPreferences';
  const read = () => {
    try {
      const saved = JSON.parse(storage.getItem(storageKey));
      return saved && typeof saved === 'object' ? saved : {};
    } catch {
      return {};
    }
  };
  const validVolume = value => Number.isFinite(value) && value >= 0 && value <= 1;
  const validRate = value => Number.isFinite(value) && value > 0;
  const isMedia = element =>
    element instanceof HTMLMediaElement || element?.localName === 'bwp-video';
  const states = new WeakMap();
  let pageActive = true;

  const apply = (media, property, value) => {
    if (!(property in media) || media[property] === value) return;
    try {
      media[property] = value;
    } catch {
      // An individual player can reject a previously accepted rate.
    }
  };

  const restore = (media, playing) => {
    if (!isMedia(media)) return;
    let state = states.get(media);
    if (state) {
      if (!playing || state.played) return;
      state.played = true;
      if (state.restoring) return;
    } else {
      state = {played: playing};
      states.set(media, state);
    }
    state.restoring = true;
    // Let the site's startup handlers set their defaults before restoring ours.
    setTimeout(() => {
      if (pageActive && media.isConnected) {
        const saved = read();
        if (validVolume(saved.volume)) apply(media, 'volume', saved.volume);
        if (typeof saved.muted === 'boolean') apply(media, 'muted', saved.muted);
        if (validRate(saved.rate)) {
          apply(media, 'defaultPlaybackRate', saved.rate);
          apply(media, 'playbackRate', saved.rate);
        }
        state.volume = media.volume;
        state.muted = media.muted;
        state.rate = media.playbackRate;
      }
      state.restoring = false;
    }, 0);
  };

  const save = event => {
    const media = event.target;
    const state = states.get(media);
    if (!pageActive || !state || state.restoring || !media.isConnected) return;
    if (!state.played && !navigator.userActivation?.isActive) return;

    const changes = {};
    if (event.type === 'volumechange') {
      if (validVolume(media.volume) && media.volume !== state.volume) {
        changes.volume = state.volume = media.volume;
      }
      if (typeof media.muted === 'boolean' && media.muted !== state.muted) {
        changes.muted = state.muted = media.muted;
      }
    } else if (validRate(media.playbackRate) && media.playbackRate !== state.rate) {
      changes.rate = state.rate = media.playbackRate;
      apply(media, 'defaultPlaybackRate', state.rate);
    }
    if (!Object.keys(changes).length) return;
    try {
      storage.setItem(storageKey, JSON.stringify({...read(), ...changes}));
    } catch {
      // Site storage may be disabled or full.
    }
  };

  document.addEventListener('loadedmetadata', event => restore(event.target, false), true);
  document.addEventListener('playing', event => restore(event.target, true), true);
  document.addEventListener('volumechange', save, true);
  document.addEventListener('ratechange', save, true);
  window.addEventListener('pagehide', () => { pageActive = false; });
  window.addEventListener('pageshow', () => { pageActive = true; });
  for (const media of document.querySelectorAll('video, audio, bwp-video')) {
    if (media.readyState >= 1) restore(media, !media.paused);
  }
})();
