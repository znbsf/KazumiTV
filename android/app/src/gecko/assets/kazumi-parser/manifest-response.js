// Run in the site's JS world. Only report playlists read by the page itself.
// No native bridge, request headers or request data are exposed to the page.
(() => {
  const methods = new WeakMap();
  // Hls.js may use a blob: URL for <video> and never expose a text
  // response. Mirror the Android parser's GET-only manifest detection.
  function manifest(method, value, status) {
    if (method !== 'GET') return;
    try {
      const url = new URL(value, document.baseURI);
      if ([403, 404, 410].includes(status) && /\.m3u8\b/i.test(url.href)) {
        document.dispatchEvent(new CustomEvent('kazumi-hls', {
          detail: JSON.stringify({url: url.href, status})
        }));
      } else if (status < 400 && /\.m3u8$/i.test(url.pathname)) {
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
    const url = input instanceof Request ? input.url : input;
    const request = fetchPage.apply(this, arguments);
    return request.then(response => {
      if (response.ok) methods.set(response, method);
      manifest(method, url, response.status);
      return response;
    }, error => {
      if (error?.name === 'TypeError') manifest(method, url, 0);
      throw error;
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
  const urls = new WeakMap();
  XMLHttpRequest.prototype.open = function(method, url) {
    const result = open.apply(this, arguments);
    if (!methods.has(this)) {
      this.addEventListener('readystatechange', () => {
        if (this.readyState === 2) manifest(methods.get(this), urls.get(this), this.status);
      });
      // A network failure may have no HTTP status. Preserve the original
      // GET-only candidate for the native player, but never retry a known denial.
      this.addEventListener('error', () => {
        if (!this.status) manifest(methods.get(this), urls.get(this), 0);
      });
      this.addEventListener('load', () => {
        if (this.status < 400 && (!this.responseType || this.responseType === 'text')) {
          playlist(this.responseURL, methods.get(this), this.responseText);
        }
      });
    }
    methods.set(this, String(method).toUpperCase());
    urls.set(this, url);
    return result;
  };
})();
