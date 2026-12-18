"""Local emulator-only fixture. Pass a synthetic 15s+ MP4, then reverse port 18657."""
import json
import sys
from threading import Timer
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path

ROOT = "http://127.0.0.1:18657"
CASES = [
    dict(name="classic", url=ROOT + "/classic", resetMemory=True, geckoFirst=False, order="system", play=True),
    dict(name="modern", url=ROOT + "/modern", order="system,gecko", play=True),
    dict(name="iframe", url=ROOT + "/outer", order="gecko"),
    dict(name="xhr", url=ROOT + "/blob", geckoFirst=True, order="gecko", manifest=True),
    dict(name="post", url=ROOT + "/playlist", geckoFirst=True, order="gecko", playlist=True),
    dict(name="reverse", url=ROOT + "/old", geckoFirst=True, order="gecko,system", seconds=5),
    dict(name="rememberSystem", url=ROOT + "/classic", order="system"),
    dict(name="settings"),
]
PAGES = {
    "/classic": '<video src="/movie.mp4"></video>',
    "/old": """<video></video><script>
        if (!window.globalThis) document.querySelector('video').src = '/movie.mp4';
    </script>""",
    "/modern": """<!doctype html><body><script>
        const options = {film: {src: '/movie.mp4'}};
        const v = document.createElement('video');
        v.src = globalThis.location.origin + (options.film?.src ?? '/missing');
        document.body.append(v);
    </script>""",
    "/outer": '<iframe src="http://localhost:18657/modern"></iframe>',
    "/blob": """<video></video><script>
      document.querySelector('video').src = URL.createObjectURL(new MediaSource());
      const xhr = new XMLHttpRequest();
      xhr.open('GET', '/master.m3u8?quality=1');
      xhr.responseType = 'arraybuffer';
      xhr.send();
    </script>""",
    "/playlist": """<script>
      fetch('/stream.m3u8', {method:'POST'}).then(r => r.text());
    </script>""",
}


class Handler(BaseHTTPRequestHandler):
    def reply(self, body, mime="text/html", start=None):
        self.send_response(200 if start is None else 206)
        self.send_header("Content-Type", mime)
        if start is not None:
            self.send_header("Content-Range", f"bytes {start}-{len(body)-1}/{len(body)}")
            body = body[start:]
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        try:
            self.wfile.write(body)
        except (ConnectionResetError, BrokenPipeError, ConnectionAbortedError):
            pass

    def do_GET(self):
        if self.path == "/cases":
            self.reply(json.dumps(CASES).encode(), "application/json")
        elif self.path == "/master.m3u8?quality=1":
            self.reply(b"#EXTM3U\n#EXTINF:5,\nsegment.ts\n#EXT-X-ENDLIST\n",
                       "application/vnd.apple.mpegurl")
        elif self.path == "/movie.mp4":
            requested = self.headers.get("Range", "")
            start = int(requested[6:].split("-")[0] or 0) if requested.startswith("bytes=") else None
            self.reply(movie, "video/mp4", start)
        elif self.path in PAGES:
            self.reply(PAGES[self.path].encode())
        else:
            self.send_error(404)

    def do_POST(self):
        if self.path == "/stream.m3u8":
            self.reply(b"#EXTM3U\n#EXTINF:5,\nsegment.ts\n#EXT-X-ENDLIST\n",
                       "application/vnd.apple.mpegurl")
        else:
            self.send_error(404)


if __name__ == "__main__":
    movie = Path(sys.argv[1]).read_bytes()
    if "--check-memory" in sys.argv:
        # After the default run, Gecko is preferred but this host learned system.
        CASES = [
            dict(name="afterRestart", url=ROOT + "/classic", order="system"),
            dict(name="settings"),
            dict(name="afterToggle", url=ROOT + "/classic", order="system"),
        ]
    with ThreadingHTTPServer(("127.0.0.1", 18657), Handler) as server:
        deadline = Timer(180, server.shutdown)
        deadline.daemon = True
        deadline.start()
        try:
            server.serve_forever()
        finally:
            deadline.cancel()
