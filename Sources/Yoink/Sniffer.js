(() => {
  if (window.__yoink) return;
  window.__yoink = true;
  const mediaPattern = /\.(m3u8|mpd|mp4|webm|m4v|mov)(\?|#|$)|\/m3u8\?/i;
  const seen = new Set();
  const documentID = `${Date.now()}-${Math.random()}`;
  const videoIDs = new WeakMap();
  const lastVideoSource = new WeakMap();
  const attemptedSource = new WeakMap();
  const pendingPlayback = new Map();
  let nextVideoID = 0;
  const changes = new MutationObserver(() => observeVideos());
  const ownerID = (video) => {
    if (!videoIDs.has(video)) {
      videoIDs.set(video, String(++nextVideoID));
      changes.observe(video, { childList: true, subtree: true, attributes: true, attributeFilter: ['src'] });
    }
    return videoIDs.get(video);
  };
  const send = (raw, kind, language, videoID) => {
    let url;
    try { url = new URL(String(raw), location.href).href; } catch { return; }
    const key = `${kind}:${videoID || ''}:${url}`;
    if (!/^https?:/.test(url) || seen.has(key)) return;
    if (kind !== 'video') seen.add(key);
    if (kind === 'video' || kind === 'source') seen.add(`net::${url}`);
    window.webkit.messageHandlers.yoink.postMessage({ url, kind, documentID, videoID: videoID || '', language: language || '', page: location.href, title: document.title });
  };
  const check = (raw) => { if (raw && mediaPattern.test(String(raw))) send(raw, 'net'); };

  const originalFetch = window.fetch;
  window.fetch = function (input, ...rest) {
    const url = input instanceof Request ? input.url : input;
    check(url);
    return originalFetch.call(this, input, ...rest).then((response) => {
      const type = response.headers.get('content-type') || '';
      if (/mpegurl/i.test(type)) send(url, 'hls');
      if (/dash\+xml/i.test(type)) send(url, 'dash');
      return response;
    });
  };

  const originalOpen = XMLHttpRequest.prototype.open;
  XMLHttpRequest.prototype.open = function (method, url, ...rest) {
    check(url);
    this.addEventListener('load', () => {
      try {
        if ((this.responseType === '' || this.responseType === 'text') && this.responseText.startsWith('#EXTM3U')) send(url, 'hls');
      } catch {}
    });
    return originalOpen.call(this, method, url, ...rest);
  };

  const playSelectors = [
    '.jw-icon-display', '.vjs-big-play-button', '.plyr__control--overlaid', '.bmpui-ui-hugeplaybacktogglebutton',
    '[aria-label="Play" i]', '[aria-label="Play Video" i]', 'button.play', '.play-button', '#play', '.btn-play',
  ];
  const observeVideos = () => {
    document.querySelectorAll('video track[kind="subtitles"], video track[kind="captions"]').forEach((track) => {
      if (track.src) send(track.src, 'subtitle', track.srclang, ownerID(track.closest('video')));
    });
    document.querySelectorAll('video').forEach((video) => {
      const videoID = ownerID(video);
      const sources = video.querySelectorAll('source[src]');
      const src = video.src || video.currentSrc;
      if (lastVideoSource.get(video) !== src) {
        lastVideoSource.set(video, src);
        if (src) send(src, 'video', '', videoID);
      }
      for (const source of sources) {
        if (source.src) send(source.src, 'source', '', videoID);
      }
    });
  };
  const readinessEvents = ['loadstart', 'loadedmetadata', 'canplay'];
  let attempts = 0;
  let isStopped = false;
  const observe = () => {
    if (isStopped) return;
    observeVideos();
    for (const entry of performance.getEntriesByType('resource')) check(entry.name);
    document.querySelectorAll('video').forEach((video) => {
      if (pendingPlayback.has(video)) return;
      const source = video.srcObject || video.src || video.querySelector('source[src]')?.src || '';
      if (video.paused && attemptedSource.get(video) === source) return;
      attemptedSource.set(video, source);
      video.muted = true;
      video.preload = 'none';
      const videoID = ownerID(video);
      const reportPlayback = (isPending) => window.webkit.messageHandlers.yoink.postMessage({ kind: 'playback', documentID, videoID, isPending });
      const stop = () => {
        if (pendingPlayback.get(video) !== stop) return;
        clearTimeout(timeout);
        video.removeEventListener('playing', onPlaying);
        video.removeEventListener('error', stop);
        pendingPlayback.delete(video);
        if (!isStopped) observeVideos();
        reportPlayback(false);
        video.pause();
      };
      const onPlaying = () => {
        clearTimeout(timeout);
        timeout = setTimeout(stop, 0);
      };
      const isPlaying = !video.paused && video.readyState >= video.HAVE_FUTURE_DATA;
      let timeout = setTimeout(stop, isPlaying ? 250 : 5000);
      pendingPlayback.set(video, stop);
      video.addEventListener('playing', onPlaying, { once: true });
      video.addEventListener('error', stop, { once: true });
      reportPlayback(true);
      if (video.paused) {
        try {
          const playback = video.play();
          if (playback) playback.then(onPlaying, stop);
          else if (video.paused) stop();
        } catch { stop(); }
      }
    });
    if (!attempts) {
      for (const event of readinessEvents) document.addEventListener(event, observeVideos, true);
      window.webkit.messageHandlers.yoink.postMessage({ kind: 'scanned', documentID });
    }
    if (attempts++ % 3 !== 0 || attempts > 30) return;
    for (const selector of playSelectors) document.querySelector(selector)?.click();
    for (const element of document.querySelectorAll('button, a, div[role="button"]')) {
      if (/^\s*(play|watch now)\s*$/i.test(element.textContent || '')) { element.click(); break; }
    }
  };
  document.addEventListener('DOMContentLoaded', () => setTimeout(observe, 0), { once: true });
  const polling = setInterval(observe, 1000);
  window.__yoinkStopDiscovery = () => {
    if (isStopped) return;
    isStopped = true;
    clearInterval(polling);
    changes.disconnect();
    for (const event of readinessEvents) document.removeEventListener(event, observeVideos, true);
    for (const stop of pendingPlayback.values()) stop();
    document.querySelectorAll('video').forEach((video) => { if (!video.paused) video.pause(); });
    for (let i = 0; i < window.frames.length; i++) window.frames[i].postMessage('__yoinkStopDiscovery', '*');
  };
  window.addEventListener('message', (event) => {
    if (event.source === parent && event.data === '__yoinkStopDiscovery') window.__yoinkStopDiscovery();
  });
})();
