// Each document can report only media discoveries to its own private session.
(() => {
  const sent = new Set();
  // One bounded, content-free progress sample for slow players.
  let errors = 0;
  addEventListener('error', () => errors++, true);
  setTimeout(() => {
    const detail = [
      'state=' + document.readyState, 'width=' + innerWidth, 'height=' + innerHeight,
      'hidden=' + document.hidden, 'scripts=' + document.scripts.length,
      'frames=' + document.querySelectorAll('iframe').length,
      'video=' + document.querySelectorAll('video').length, 'errors=' + errors,
      'blob=' + !!document.querySelector('video[src^="blob:"]'),
      'hls=' + performance.getEntriesByType('resource').filter(r => /\.m3u8\b/i.test(r.name)).length
    ].join(' ');
    browser.runtime.sendNativeMessage('kazumi', {kind:'status', url:location.href, detail})
      .catch(() => {});
  }, 5000);
  function report(kind, url, playlist) {
    if (!url || url.length > 8192 || !/^https?:\/\//i.test(url)) return;
    const key = kind + ':' + url;
    if (sent.has(key) || sent.size >= 64) return;
    sent.add(key);
    browser.runtime.sendNativeMessage('kazumi', {kind, url, playlist}).catch(() => {});
  }
  function inspect(node) {
    if (node.localName === 'iframe') report('frame', node.src);
    if (node.localName === 'video') {
      node.muted = true;
      report('media', node.currentSrc || node.src);
    }
    if (node.localName === 'source' && node.parentElement?.localName === 'video') {
      report('media', node.src);
    }
  }
  const observer = new MutationObserver(records => {
    for (const item of records) {
      if (item.type === 'attributes') inspect(item.target);
      for (const node of item.addedNodes) {
        if (node.nodeType !== Node.ELEMENT_NODE) continue;
        inspect(node);
        node.querySelectorAll('video, video source, iframe').forEach(inspect);
      }
    }
  });
  observer.observe(document, {subtree:true, childList:true, attributes:true, attributeFilter:['src']});
  document.addEventListener('loadedmetadata', e => inspect(e.target), true);
  document.addEventListener('kazumi-hls', e => {
    if (typeof e.detail !== 'string' || e.detail.length > 4200000) return;
    try {
      const {url, body} = JSON.parse(e.detail);
      if (typeof url !== 'string') return;
      if (body === null) report('media', url);
      else if (typeof body === 'string' && body.length <= 2097152 && /^\s*#EXTM3U(?:\s|$)/.test(body)) {
        report('playlist', url, body);
      }
    } catch (_) {}
  });
})();
