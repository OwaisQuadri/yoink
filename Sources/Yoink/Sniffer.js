(() => {
  if (window.__yoink) return;
  window.__yoink = true;
  const mediaPattern = /\.(m3u8|mpd|mp4|webm|m4v|mov)(\?|#|$)|\/m3u8\?/i;
  const documentID = `${Date.now()}-${Math.random()}`;
  const seen = new Set();
  const players = new Map();
  let nextVideoID = 0;
  let isStopped = false;
  let isHidden = true;
  let resourceIndex = 0;
  let serverStart = 0;
  const post = (kind, fields = {}) => {
    if (!isStopped) window.webkit.messageHandlers.yoink.postMessage({ kind, documentID, page: location.href, ...fields });
  };
  post('document');
  window.addEventListener('pagehide', () => post('gone'));
  const send = (raw, kind) => {
    if (isStopped) return;
    let url;
    try { url = new URL(String(raw), document.baseURI).href; } catch { return; }
    const key = `${kind}:${url}`;
    if (!/^https?:/.test(url) || seen.has(key)) return;
    seen.add(key);
    post(kind, { url });
  };
  const check = (raw) => { if (raw && mediaPattern.test(String(raw))) send(raw, 'net'); };

  const originalFetch = window.fetch;
  window.fetch = function (input, ...rest) {
    const url = input instanceof Request ? input.url : input;
    const attempt = serverStart;
    check(url);
    return originalFetch.call(this, input, ...rest).then((response) => {
      if (attempt !== serverStart) return response;
      const type = response.headers.get('content-type') || '';
      if (/mpegurl/i.test(type)) send(url, 'hls');
      if (/dash\+xml/i.test(type)) send(url, 'dash');
      return response;
    });
  };

  const originalOpen = XMLHttpRequest.prototype.open;
  XMLHttpRequest.prototype.open = function (method, url, ...rest) {
    const attempt = serverStart;
    check(url);
    this.addEventListener('load', () => {
      if (attempt !== serverStart) return;
      try {
        if ((this.responseType === '' || this.responseType === 'text') && this.responseText.startsWith('#EXTM3U')) send(url, 'hls');
      } catch {}
    }, { once: true });
    return originalOpen.call(this, method, url, ...rest);
  };

  const playSelectors = [
    '.jw-icon-display', '.vjs-big-play-button', '.plyr__control--overlaid', '.bmpui-ui-hugeplaybacktogglebutton',
    '[aria-label="Play" i]', '[aria-label="Play Video" i]', 'button.play', '.play-button', '#play', '.btn-play',
  ];
  const readinessEvents = ['loadstart', 'loadedmetadata', 'canplay', 'play', 'playing', 'volumechange', 'emptied'];
  let attempts = 0;
  const report = (video, player) => {
    const sources = [...video.querySelectorAll('source[src]')].map(source => source.src);
    const current = video.srcObject ? '' : video.src || (sources.includes(video.currentSrc) ? video.currentSrc : '');
    const tracks = [...video.querySelectorAll('track[kind="subtitles"], track[kind="captions"]')]
      .filter(track => track.src).map(track => ({ url: track.src, language: track.srclang }));
    const state = { videoID: player.id, current, sources, tracks, isPending: !!player.cancel };
    const snapshot = JSON.stringify(state);
    if (player.snapshot === snapshot) return;
    player.snapshot = snapshot;
    post('player', state);
  };
  const observeVideo = (video) => {
    if (isStopped) return;
    let player = players.get(video);
    if (!video.isConnected) {
      if (player) {
        player.cancel?.();
        if (isHidden) video.pause();
        players.delete(video);
        post('removed', { videoID: player.id });
      }
      return;
    }
    if (!player) {
      player = { id: String(++nextVideoID), isMuted: video.muted };
      players.set(video, player);
    }
    if (isHidden && !video.muted) video.muted = true;
    const source = video.srcObject || video.src || video.querySelector('source[src]')?.src || '';
    if (player.source === source) return report(video, player);
    player.source = source;
    player.cancel?.();
    const cancel = () => {
      video.removeEventListener('playing', settle);
      video.removeEventListener('error', settle);
      player.cancel = null;
    };
    const settle = () => {
      if (player.cancel !== cancel) return;
      cancel();
      if (!isStopped && video.isConnected) report(video, player);
    };
    player.cancel = cancel;
    video.addEventListener('playing', settle, { once: true });
    video.addEventListener('error', settle, { once: true });
    if ((!video.paused && video.readyState >= video.HAVE_FUTURE_DATA) || (!isHidden && video.paused)) settle();
    if (video.paused && isHidden) {
      if (video.preload !== 'none') video.preload = 'none';
      try {
        const playback = video.play();
        if (playback) playback.then(settle, settle);
        else if (video.paused) settle();
      } catch { settle(); }
    }
    report(video, player);
  };
  const changes = new MutationObserver((records) => {
    const videos = new Set();
    for (const record of records) {
      const owner = record.target.closest?.('video');
      if (owner) videos.add(owner);
      for (const node of [...record.addedNodes, ...record.removedNodes]) {
        if (node.nodeType !== Node.ELEMENT_NODE) continue;
        if (node.matches('video')) videos.add(node);
        for (const video of node.querySelectorAll('video')) videos.add(video);
      }
    }
    videos.forEach(observeVideo);
  });
  const onReady = (event) => {
    if (event.target.matches?.('video')) observeVideo(event.target);
  };
  const scan = () => {
    if (isStopped) return;
    document.querySelectorAll('video').forEach(observeVideo);
    const resources = performance.getEntriesByType('resource');
    for (const entry of resources.slice(resourceIndex)) {
      if (entry.startTime >= serverStart) check(entry.name);
    }
    resourceIndex = resources.length;
  };
  window.__yoinkScan = scan;
  const observe = () => {
    if (isStopped) return;
    if (!attempts) {
      changes.observe(document, { childList: true, subtree: true, attributeFilter: ['src', 'kind', 'srclang'] });
      for (const event of readinessEvents) document.addEventListener(event, onReady, true);
    }
    scan();
    if (!attempts) post('scanned');
    if (attempts++ % 3 !== 0 || attempts > 30 || !isHidden) return;
    for (const selector of playSelectors) document.querySelector(selector)?.click();
    for (const element of document.querySelectorAll('button, a, div[role="button"]')) {
      if (/^\s*(play|watch now)\s*$/i.test(element.textContent || '')) { element.click(); break; }
    }
  };
  document.addEventListener('DOMContentLoaded', () => setTimeout(observe, 0), { once: true });
  const polling = setInterval(observe, 1000);
  const broadcast = (command) => {
    for (let i = 0; i < window.frames.length; i++) window.frames[i].postMessage(command, '*');
  };
  window.__yoinkNextServer = () => {
    serverStart = performance.now();
    seen.clear();
    resourceIndex = performance.getEntriesByType('resource').length;
    if (window === top) post('server');
    broadcast('__yoinkNextServer');
  };
  window.__yoinkShowPage = () => {
    isHidden = false;
    for (const [video, player] of players) video.muted = player.isMuted;
    broadcast('__yoinkShowPage');
  };
  window.__yoinkStopDiscovery = () => {
    if (isStopped) return;
    isStopped = true;
    clearInterval(polling);
    changes.disconnect();
    for (const event of readinessEvents) document.removeEventListener(event, onReady, true);
    for (const player of players.values()) player.cancel?.();
    if (isHidden) document.querySelectorAll('video').forEach(video => video.pause());
    players.clear();
    broadcast('__yoinkStopDiscovery');
  };
  window.addEventListener('message', (event) => {
    if (event.source !== parent) return;
    if (event.data === '__yoinkNextServer') window.__yoinkNextServer();
    if (event.data === '__yoinkStopDiscovery') window.__yoinkStopDiscovery();
    if (event.data === '__yoinkShowPage') window.__yoinkShowPage();
  });
})();
