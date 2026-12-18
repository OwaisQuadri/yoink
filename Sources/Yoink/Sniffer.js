(() => {
  if (window.__yoink) return;
  window.__yoink = true;
  const mediaPattern = /\.(m3u8|mpd|mp4|webm|m4v|mov)(\?|#|$)|\/m3u8\?/i;
  const documentID = `${Date.now()}-${Math.random()}`;
  const seenResources = new Set();
  const players = new Map();
  const lastOwnedRequest = new Map();
  let nextRequestID = 0;
  let nextVideoID = 0;
  let isStopped = false;
  let isHidden = true;
  let server = { start: 0, pending: 0 };
  const accessGenerations = new Map();
  window.__yoinkAccessChanged = addresses => {
    for (const url of addresses) accessGenerations.set(url, (accessGenerations.get(url) ?? 0) + 1);
  };
  const withoutFragment = url => {
    const index = url.indexOf('#');
    return index < 0 ? url : url.slice(0, index);
  };
  const post = (kind, fields = {}) => {
    if (!isStopped) window.webkit.messageHandlers.yoink.postMessage({ kind, documentID, page: withoutFragment(location.href), ...fields });
  };
  post('document');
  window.addEventListener('pagehide', () => post('gone'));
  const observeRequest = (raw) => {
    if (isStopped) return;
    let url;
    try { url = withoutFragment(new URL(String(raw), document.baseURI).href); } catch { return; }
    if (!/^https?:/.test(url)) return;
    const attempt = server;
    for (const [video, player] of players) {
      if (player.urls?.includes(url)) report(video, player);
    }
    const requestID = ++nextRequestID;
    const send = kind => {
      if (attempt !== server || isStopped) return;
      seenResources.add(url);
      const isFresh = requestID > (lastOwnedRequest.get(url) ?? 0);
      post(kind, { url, isFresh });
    };
    if (mediaPattern.test(url)) send('net');
    let requestAccess = accessGenerations.get(url);
    let isClassified = false;
    const classify = (type, xhr) => {
      if (isClassified || requestAccess !== accessGenerations.get(url)) return;
      if (/mpegurl/i.test(type)) send('hls');
      else if (/dash\+xml/i.test(type)) send('dash');
      else if (xhr && (xhr.responseType === '' || xhr.responseType === 'text') && xhr.responseText.startsWith('#EXTM3U')) send('hls');
      else return;
      isClassified = true;
    };
    let isPending = false;
    const begin = () => {
      if (isPending || attempt !== server || isStopped) return false;
      requestAccess = accessGenerations.get(url);
      isPending = true;
      if (++attempt.pending === 1) post('pending', { isPending: true });
      return true;
    };
    const finish = () => {
      if (!isPending) return;
      isPending = false;
      if (--attempt.pending === 0 && attempt === server) post('pending', { isPending: false });
    };
    return { classify, begin, finish };
  };

  const originalFetch = window.fetch;
  const requestURL = Object.getOwnPropertyDescriptor(Request.prototype, 'url').get;
  window.fetch = function (input, ...rest) {
    if (isStopped || rest[0]?.yoinkProbe) return originalFetch.call(this, input, ...rest);
    let url = input;
    if (input && typeof input === 'object') {
      try { if ('url' in input) url = requestURL.call(input); } catch {}
    }
    const request = observeRequest(url);
    const result = originalFetch.call(this, input, ...rest);
    if (!request) return result;
    request.begin();
    let pending = 1;
    const settled = () => setTimeout(() => {
      if (--pending === 0) request.finish();
    }, 0);
    const track = promise => {
      if (typeof promise?.then !== 'function') return;
      if (!pending && !request.begin()) return;
      pending++;
      promise.then(settled, settled);
    };
    const observeBody = response => {
      const wrap = (target, name, observe) => {
        const method = target?.[name];
        if (typeof method !== 'function') return;
        Object.defineProperty(target, name, {
          configurable: true, writable: true,
          value: function (...args) {
            const value = method.apply(this, args);
            if (this === target && !isStopped) {
              try { observe(value); } catch {}
            }
            return value;
          }
        });
      };
      for (const name of ['json', 'text', 'arrayBuffer', 'blob', 'formData', 'bytes']) wrap(response, name, track);
      const observeStream = () => wrap(response.body, 'getReader', reader => track(reader.closed));
      wrap(response, 'clone', clone => {
        observeBody(clone);
        observeStream();
      });
      observeStream();
    };
    result.then(response => {
      try {
        request.classify(response.headers.get('content-type'));
        observeBody(response);
      } catch {}
      settled();
    }, settled);
    return result;
  };

  const originalOpen = XMLHttpRequest.prototype.open;
  const originalSend = XMLHttpRequest.prototype.send;
  const requests = new WeakMap();
  const requestEvents = ['readystatechange', 'load', 'error', 'timeout', 'abort'];
  XMLHttpRequest.prototype.open = function (method, url, ...rest) {
    const previous = requests.get(this);
    const request = observeRequest(url);
    if (!request && !previous) return originalOpen.call(this, method, url, ...rest);
    const complete = event => {
      if (event && requests.get(this) !== request) return;
      const isStateChange = event?.type === 'readystatechange';
      if (isStateChange && this.readyState !== XMLHttpRequest.HEADERS_RECEIVED) return;
      if (isStateChange || event?.type === 'load') {
        try {
          request.classify(this.getResponseHeader('content-type'), isStateChange ? null : this);
        } catch {}
        if (isStateChange) return;
      }
      for (const name of requestEvents) this.removeEventListener(name, complete, true);
      if (requests.get(this) === request) requests.delete(this);
      if (event) setTimeout(request.finish, 0);
      else request.finish();
    };
    if (request) {
      request.complete = complete;
      requests.set(this, request);
      for (const name of requestEvents) this.addEventListener(name, complete, true);
    } else requests.delete(this);
    try {
      const result = originalOpen.call(this, method, url, ...rest);
      previous?.complete();
      return result;
    } catch (error) {
      request?.complete();
      if (previous) requests.set(this, previous);
      throw error;
    }
  };
  XMLHttpRequest.prototype.send = function (...args) {
    const request = requests.get(this);
    if (!request?.begin()) return originalSend.apply(this, args);
    try {
      return originalSend.apply(this, args);
    } catch (error) {
      request.finish();
      throw error;
    }
  };

  const playSelectors = [
    '.jw-icon-display', '.vjs-big-play-button', '.plyr__control--overlaid', '.bmpui-ui-hugeplaybacktogglebutton',
    '[aria-label="Play" i]', '[aria-label="Play Video" i]', 'button.play', '.play-button', '#play', '.btn-play',
  ];
  const readinessEvents = ['loadstart', 'loadedmetadata', 'canplay', 'play', 'playing', 'volumechange', 'emptied'];
  let attempts = 0;
  const isStaticVideo = (video) => {
    if (attempts || window !== top || document.readyState === 'loading' || video.srcObject || !/^https?:/.test(video.src)) return false;
    if (document.querySelectorAll('video').length !== 1 || video.querySelector('source')) return false;
    if (document.querySelector(`script, iframe, frame, object, embed, button, a, input, [role="button"], ${playSelectors.join(', ')}`)) return false;
    return ![...document.querySelectorAll('*')].some(element => element.getAttributeNames().some(name => /^on/i.test(name)));
  };
  const report = (video, player) => {
    const selected = withoutFragment(video.src || video.currentSrc);
    const sources = video.srcObject || selected.startsWith('blob:') ? [] :
      [...video.querySelectorAll('source[src]')].map(source => withoutFragment(source.src));
    const isPlaying = !video.paused && video.readyState >= video.HAVE_CURRENT_DATA;
    const current = !video.srcObject && (video.src || isPlaying || !sources.length || sources.includes(selected)) ? selected : '';
    const tracks = [...video.querySelectorAll('track[kind="subtitles"], track[kind="captions"]')]
      .filter(track => track.src).map(track => ({ url: withoutFragment(track.src), language: track.srclang }));
    const state = { videoID: player.id, page: withoutFragment(location.href), current, sources, tracks, isPending: !!player.cancel };
    const snapshot = JSON.stringify(state);
    if (player.snapshot === snapshot) return;
    player.snapshot = snapshot;
    for (const url of player.urls ?? []) lastOwnedRequest.set(url, nextRequestID);
    player.urls = [current, ...sources];
    for (const url of player.urls) lastOwnedRequest.set(url, nextRequestID);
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
        for (const url of player.urls ?? []) lastOwnedRequest.set(url, nextRequestID);
        post('removed', { videoID: player.id });
      }
      return;
    }
    if (!player) {
      player = { id: String(++nextVideoID), isMuted: video.muted };
      players.set(video, player);
    }
    if (isHidden && !video.muted) video.muted = true;
    const source = video.srcObject || withoutFragment(video.src || video.querySelector('source[src]')?.src || '');
    if (player.source === source) return report(video, player);
    player.source = source;
    player.cancel?.();
    if (isHidden && video.paused && isStaticVideo(video)) return report(video, player);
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
    for (const { name, startTime, initiatorType } of performance.getEntriesByType('resource')) {
      if (startTime < server.start || initiatorType === 'fetch' || !/^https?:/.test(name)) continue;
      const url = withoutFragment(name);
      if (seenResources.has(url) || lastOwnedRequest.has(url) || !mediaPattern.test(url)) continue;
      seenResources.add(url);
      post('net', { url, isFresh: false });
    }
  };
  window.__yoinkScan = scan;
  let isScanned = false;
  const observe = (isReady = false) => {
    if (isStopped) return;
    if (!attempts) {
      changes.observe(document, { childList: true, subtree: true, attributeFilter: ['src', 'kind', 'srclang'] });
      for (const event of readinessEvents) document.addEventListener(event, onReady, true);
    }
    scan();
    if (!isScanned && (isReady || document.readyState === 'complete')) {
      isScanned = true;
      post('scanned');
    }
    if (attempts++ % 3 !== 0 || attempts > 30 || !isHidden) return;
    for (const selector of playSelectors) document.querySelector(selector)?.click();
    for (const element of document.querySelectorAll('button, a, div[role="button"]')) {
      if (/^\s*(play|watch now)\s*$/i.test(element.textContent || '')) { element.click(); break; }
    }
  };
  const observeReady = () => setTimeout(() => observe(true), 0);
  const isLoaded = document.readyState === 'complete' ||
    (document.readyState === 'interactive' && performance.getEntriesByType('navigation')[0]?.domContentLoadedEventStart > 0);
  if (isLoaded) observeReady();
  else document.addEventListener('DOMContentLoaded', observeReady, { once: true });
  const polling = setInterval(observe, 1000);
  const broadcast = (command) => {
    for (let i = 0; i < window.frames.length; i++) {
      const frame = window.frames[i];
      if (command === '__yoinkNextServer') {
        let reset;
        try { reset = frame.__yoinkNextServer; } catch {}
        if (typeof reset === 'function') {
          reset();
          continue;
        }
      }
      frame.postMessage(command, '*');
    }
  };
  window.__yoinkNextServer = () => {
    server = { start: performance.now(), pending: 0 };
    seenResources.clear();
    lastOwnedRequest.clear();
    accessGenerations.clear();
    if (window === top) post('server');
    for (const player of players.values()) player.snapshot = null;
    queueMicrotask(scan);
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
