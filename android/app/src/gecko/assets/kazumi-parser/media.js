// Each document can report only media discoveries to its own private session.
(() => {
  const sent = new Set();
  if (window === top && location.origin === 'https://www.huazidm.com') {
    // Do not interpret a login link in the navigation bar as a player error.
    setTimeout(() => {
      if (document.querySelector('video, iframe')) return;
      const text = document.body?.innerText || '';
      if (text.includes('花子提示') && text.includes('请登录后使用')) {
        report('login', location.href);
      }
    }, 6000);
  }
  if (window === top) document.addEventListener('DOMContentLoaded', () => {
    const status = performance.getEntriesByType('navigation')[0]?.responseStatus;
    if (status === 403 && /^region restricted$/i.test(document.title.trim())) {
      report('region', location.href);
      return;
    }
    // A nested LMM player may list other editions and episodes. Only admit
    // the site's own second line for the selected, identically titled episode.
    if (location.origin !== 'https://www.lmm21.com' || status !== 200) return;
    const path = location.pathname.match(/^\/play\/(\d+)_1_(\d+)\.html$/);
    if (!path) return;
    const links = Array.from(document.querySelectorAll('.module-player-list .scroll-content > a'));
    const current = links.filter(a => a.matches('.selected') && a.href === location.href);
    if (current.length !== 1 || !current[0].title.trim()) return;
    const second = location.origin + '/play/' + path[1] + '_2_' + path[2] + '.html';
    const matches = links.filter(a => a.href === second && a.title === current[0].title &&
      a.textContent.trim() === current[0].textContent.trim());
    if (matches.length === 1) report('mirror', second);
  }, {once:true});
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
      const {url, body, status} = JSON.parse(e.detail);
      if (typeof url !== 'string') return;
      if (status === 403 || status === 404 || status === 410) report('hls' + status, url);
      else if (body === null) report('media', url);
      else if (typeof body === 'string' && body.length <= 2097152 && /^\s*#EXTM3U(?:\s|$)/.test(body)) {
        report('playlist', url, body);
      }
    } catch (_) {}
  });
})();
