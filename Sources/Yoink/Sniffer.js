(() => {
  if (window.__yoink) return;
  window.__yoink = true;
  const mediaPattern = /\.(m3u8|mpd|mp4|webm|m4v|mov)(\?|#|$)|\/m3u8\?/i;
  const seen = new Set();
  const documentID = `${Date.now()}-${Math.random()}`;
  const videoIDs = new WeakMap();
  const lastVideoSource = new WeakMap();
  const started = new WeakSet();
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
      const src = video.src || (sources.length ? '' : video.currentSrc);
      if (lastVideoSource.get(video) !== src) {
        lastVideoSource.set(video, src);
        if (src) send(src, 'video', '', videoID);
      }
      for (const source of sources) {
        if (source.src) send(source.src, 'source', '', videoID);
      }
    });
  };
  let attempts = 0;
  const observe = () => {
    observeVideos();
    for (const entry of performance.getEntriesByType('resource')) check(entry.name);
    document.querySelectorAll('video').forEach((video) => {
      if (started.has(video) && video.paused) return;
      if (video.src || video.querySelector('source[src]') || !video.paused) started.add(video);
      video.muted = true;
      video.preload = 'none';
      const stop = () => {
        video.removeEventListener('playing', onPlaying);
        video.pause();
      };
      const onPlaying = () => {
        started.add(video);
        clearTimeout(timeout);
        setTimeout(stop, 0);
      };
      const timeout = setTimeout(stop, 250);
      video.addEventListener('playing', onPlaying, { once: true });
      if (video.paused) video.play()?.catch(() => {});
    });
    if (attempts++ % 3 !== 0 || attempts > 30) return;
    for (const selector of playSelectors) document.querySelector(selector)?.click();
    for (const element of document.querySelectorAll('button, a, div[role="button"]')) {
      if (/^\s*(play|watch now)\s*$/i.test(element.textContent || '')) { element.click(); break; }
    }
  };
  document.addEventListener('DOMContentLoaded', () => setTimeout(observe, 0), { once: true });
  setInterval(observe, 1000);
})();
