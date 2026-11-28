#!/usr/bin/env python3
"""Renders tools/icon.svg to the 512x512 PNG icons using any web browser (no extra packages).

Run it, open http://localhost:8765/ in a browser; the page draws the SVG on a canvas and sends the
PNG back, the script saves it and exits."""
import base64
import http.server
import os
import sys

HERE = os.path.dirname(os.path.abspath(__file__))
ROOT = os.path.dirname(HERE)
OUTPUTS = [os.path.join(ROOT, 'addon', 'service.sharedlibrary', 'resources', 'logo.png'),
           os.path.join(ROOT, 'addon', 'repository.kodisharedlibrary', 'logo.png')]
PORT = int(sys.argv[1]) if len(sys.argv) > 1 else 8765

PAGE = '''<!doctype html><html><head><meta charset="utf-8"><title>Render icon</title></head>
<body style="background:#333;color:#eee;font-family:sans-serif">
<canvas id="c" width="512" height="512"></canvas><p id="s">Rendering...</p>
<script>
const svg = %s;
const img = new Image();
img.onload = async () => {
  const c = document.getElementById('c'), g = c.getContext('2d');
  g.drawImage(img, 0, 0, 512, 512);
  const r = await fetch('/save', {method: 'POST', body: c.toDataURL('image/png')});
  document.getElementById('s').textContent = r.ok ? 'Saved.' : 'Save failed';
};
img.src = 'data:image/svg+xml;base64,' + btoa(unescape(encodeURIComponent(svg)));
</script></body></html>'''


class Handler(http.server.BaseHTTPRequestHandler):
    def do_GET(self):
        with open(os.path.join(HERE, 'icon.svg'), encoding='utf-8') as f:
            import json
            body = (PAGE % json.dumps(f.read())).encode('utf-8')
        self.send_response(200)
        self.send_header('Content-Type', 'text/html; charset=utf-8')
        self.send_header('Content-Length', str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def do_POST(self):
        data = self.rfile.read(int(self.headers['Content-Length'])).decode('ascii')
        png = base64.b64decode(data.split(',', 1)[1])
        for out in OUTPUTS:
            with open(out, 'wb') as f:
                f.write(png)
            print('wrote', out, len(png), 'bytes')
        self.send_response(200)
        self.end_headers()
        self.server.done = True

    def log_message(self, *a):
        pass


if __name__ == '__main__':
    srv = http.server.HTTPServer(('127.0.0.1', PORT), Handler)
    srv.done = False
    print('open http://localhost:%d/' % PORT)
    while not srv.done:
        srv.handle_request()
