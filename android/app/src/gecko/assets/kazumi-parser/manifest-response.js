// Run in the site's JS world. Only report playlists read by the page itself.
// No native bridge, request headers or request data are exposed to the page.
(() => {
  const methods = new WeakMap();
  // Hls.js may use a blob: URL for <video> and never expose a text
  // response. Mirror the Android parser's GET-only manifest detection.
  function manifest(method, value) {
    if (method !== 'GET') return;
    try {
      const url = new URL(value, document.baseURI);
      if (/\.m3u8$/i.test(url.pathname)) {
        document.dispatchEvent(new CustomEvent('kazumi-hls', {
          detail: JSON.stringify({url: url.href, body: null})
        }));
      }
    } catch (_) {}
  }
  function playlist(url, method, text) {
    if (typeof text !== 'string' || !/^\s*#EXTM3U(?:\s|$)/.test(text)) return;
    if (!url || !method || text.length > 2097152) return;
    const body = method === 'GET' ? null : text;
    document.dispatchEvent(new CustomEvent('kazumi-hls', {detail: JSON.stringify({url, body})}));
  }
  const fetchPage = window.fetch;
  window.fetch = function(input, options) {
    const method = String(options?.method || input?.method || 'GET').toUpperCase();
    const request = fetchPage.apply(this, arguments);
    manifest(method, input instanceof Request ? input.url : input);
    return request.then(response => {
      methods.set(response, method);
      return response;
    });
  };
  const read = Response.prototype.text;
  Response.prototype.text = function() {
    return read.apply(this, arguments).then(value => {
      playlist(this.url, methods.get(this), value);
      return value;
    });
  };
  const open = XMLHttpRequest.prototype.open;
  const send = XMLHttpRequest.prototype.send;
  const urls = new WeakMap();
  XMLHttpRequest.prototype.open = function(method, url) {
    const result = open.apply(this, arguments);
    if (!methods.has(this)) this.addEventListener('load', () => {
      if (!this.responseType || this.responseType === 'text') {
        playlist(this.responseURL, methods.get(this), this.responseText);
      }
    });
    methods.set(this, String(method).toUpperCase());
    urls.set(this, url);
    return result;
  };
  XMLHttpRequest.prototype.send = function() {
    const result = send.apply(this, arguments);
    manifest(methods.get(this), urls.get(this));
    return result;
  };
})();
