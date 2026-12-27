"""Pages for web_check.m, on 127.0.0.1 only. Prints its port."""
import http.server, sys

PAGES = {
    '/plain': '<title>Plain</title>hello',
    '/two': '<title>Two</title>second',
    '/edit': '<title>Edit</title><script>addEventListener("beforeunload", e => { e.preventDefault(); e.returnValue = "" })</script>',
    '/edit-old': '<title>Old</title><script>window.onbeforeunload = () => "unsaved"</script>',
    '/links': '<title>Links</title><a id=blank target=_blank href="/two">x</a><a id=away href="http://localhost:PORT/x">y</a>',
    '/busy': '<title>Busy</title><script>addEventListener("beforeunload", () => { const t = Date.now(); while (Date.now() - t < 4000); })</script>',
}

class H(http.server.BaseHTTPRequestHandler):
    def log_message(self, *a): pass
    def do_GET(self):
        path = self.path.split('?')[0]
        if path == '/away':
            self.send_response(302); self.send_header('Location', 'http://localhost:%d/x' % self.server.server_port); self.end_headers(); return
        body = PAGES.get(path, '<title>Cookies</title>' + (self.headers.get('Cookie') or 'none')).replace('PORT', str(self.server.server_port)).encode()
        self.send_response(200)
        self.send_header('Content-Type', 'application/zip' if path == '/file' else 'text/html')
        if path == '/attached': self.send_header('Content-Disposition', 'attachment; filename=a.html')
        if path == '/sign-in': self.send_header('Set-Cookie', 'who=me; Max-Age=9999')
        self.send_header('Content-Length', str(len(body)))
        self.end_headers()
        self.wfile.write(body)

s = http.server.ThreadingHTTPServer(('127.0.0.1', 0), H)
print(s.server_port, flush=True)
s.serve_forever()
